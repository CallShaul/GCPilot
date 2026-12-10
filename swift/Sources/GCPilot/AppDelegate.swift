import AppKit
import Combine
import SwiftUI
import ServiceManagement
import os

/// Login-item registration via ServiceManagement (macOS 13+). Works from a bundled
/// .app (GCPilot.app); a no-op error is logged if run from a bare binary.
enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }
    static func set(_ on: Bool) {
        guard on != enabled else { return }   // register() on a registered item fails (kSMErrorAlreadyRegistered)
        do { try on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
        catch { NSLog("GCPilot login-item toggle failed: \(error.localizedDescription)") }
    }
}

/// The widget, the toasts and the hover tip are borderless, non-activating panels (never key) in an
/// accessory app that never becomes frontmost: accept first mouse, so the first click reaches the
/// control instead of being spent on focusing the window.
class FirstMouseHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// NSHostingView drops right-clicks on a nonactivating panel, so `.menu` never
/// shows. Pop the context menu ourselves on rightMouseDown.
final class MenuHostingView: FirstMouseHostingView<MeterView> {
    var contextMenu: NSMenu?
    override func rightMouseDown(with event: NSEvent) {
        if let m = contextMenu { NSMenu.popUpContextMenu(m, with: event, for: self) }
        else { super.rightMouseDown(with: event) }
    }
    required init(rootView: MeterView) { super.init(rootView: rootView) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = MeterModel()
    private var panel: NSPanel!
    private var settingsWindow: NSWindow?
    private var updateWindow: NSWindow?
    private var updatePollTimer: Timer?
    private var toast: NSPanel?
    private var alertShowing = false   // the shared toast panel currently holds a low-util alert (not a price toast)
    /// The cheaper-found banner's own panel: only its Close / Request dismiss it, so a later alert or
    /// price toast can't wipe the swap offer (Tauri stacks each toast).
    private var cheaper: NSPanel?
    private var notify: NSPanel?
    private var signInShowing = false   // the notify panel holds the sign-in banner (a recovery takes only it down)
    /// The auto-close countdowns' own panel too: no later banner may hide a Cancel.
    private var countdown: NSPanel?
    private var statusItem: NSStatusItem?   // menu-bar icon, always there; only the widget toggles
    private var traySink: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installEditMenu()   // so ⌘X/⌘C/⌘V/⌘A work in Settings text fields (accessory app has no menu bar)
        let hosting = MenuHostingView(rootView: MeterView(model: model, controller: self))
        hosting.contextMenu = buildMenu()

        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Settings.widgetWidth, height: MeterLayout.seedHeight),
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = false     // dragging handled in SwiftUI
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.acceptsMouseMovedEvents = true   // feeds the .onHover tracking hoverTip uses on this non-key panel
        panel.minSize = NSSize(width: MeterLayout.minWidth, height: 120)
        panel.alphaValue = model.widgetOpacity   // remembered transparency
        panel.contentView = hosting

        applyOnTop()
        positionTopRight()
        if !model.trayMode { panel.orderFrontRegardless() }   // tray mode: the menu-bar icon is the UI
        // No `menu` on the icon: AppKit opens one on mouse-down, and a double-click could never be
        // told apart (statusClicked opens it instead).
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem?.button?.target = self
        statusItem?.button?.action = #selector(statusClicked)
        statusItem?.button?.sendAction(on: [.leftMouseDown, .leftMouseUp, .rightMouseUp])
        // The menu-bar bar and its hover follow every model change: each snapshot, and the requests
        // still being placed (a create, a cancel), which no snapshot carries. objectWillChange fires
        // before the change lands, so the redraw reads the model on the next main-loop turn.
        traySink = model.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.updateTrayIcon() } }
        updateTrayIcon()
        // Double-click the widget = menu-bar mode; double-click in any other window or popover closes
        // it. A local monitor sees every press, whichever SwiftUI view it lands on; on the widget the
        // second press is swallowed so it can't hit a row too.
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] e in
            let (count, at) = (e.clickCount, e.locationInWindow)
            let swallow = MainActor.assumeIsolated { () -> Bool in
                guard let self, count == 2, let win = e.window else { return false }
                if win === self.panel { self.toggleTrayMode(); return true }
                // A hidden countdown would still delete its box: only Cancel (or its end) removes it.
                if win === self.countdown { return false }
                Self.closeOnDoubleClick(win, at: at)
                return false
            }
            return swallow ? nil : e
        }

        // Re-fit when the widget lands on a different display (internal↔external) or its backing
        // scale changes: the OS can clamp the panel shorter than its content and nothing else re-runs
        // the content-driven fit, so a row gets clipped. fitContentHeight restores the content height.
        for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification] {
            NotificationCenter.default.addObserver(forName: name, object: panel, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fitContentHeight() }   // queue: .main
            }
        }

        model.onAlert = { [weak self] msg in self?.showAlert(msg, bg: .orange) }   // low util: box gone's orange
        model.onAutoClose = { [weak self] msg in self?.showAlert(msg, bg: ToastView.red) }
        model.onCountdowns = { [weak self] list in self?.showCountdowns(list) }
        model.onAlertsCleared = { [weak self] in
            guard let self, self.alertShowing else { return }   // recovered → drop the banner (unless a price toast replaced it)
            self.toast?.orderOut(nil); self.alertShowing = false
        }
        model.onPrice = { [weak self] msg in self?.showPriceToast(msg) }
        model.onWidgetOpacity = { [weak self] v in self?.panel.alphaValue = v }
        model.onWindowSettings = { [weak self] in self?.applyWindowState() }
        model.onCheaperFound = { [weak self] msg, request in self?.showCheaperToast(msg, request) }
        model.onNotify = { [weak self] msg, kind in self?.showNotify(msg, kind) }
        model.onSignIn = { [weak self] cloud, msg in self?.showSignIn(cloud, msg) }
        model.onSignInCleared = { [weak self] in
            guard let self, self.signInShowing else { return }   // a later ready / gone banner stays
            self.notify?.orderOut(nil); self.signInShowing = false
        }
        model.onUpdateAvailable = { [weak self] latest in self?.showUpdatePrompt(latest) }
        model.onOpenSettings = { [weak self] in self?.showSettings() }
        model.start()
        if model.isFirstRun { showSettings() }   // prompt for the machine identifier
    }

    /// The positive banner green (box ready, cheaper price, price events): yellow read as a warning.
    private static let green = Color(red: 0.16, green: 0.55, blue: 0.36)

    /// Preemption (orange) / box-ready (green) banner. Auto-dismisses.
    private func showNotify(_ msg: String, _ kind: MeterModel.NotifyKind) {
        signInShowing = false
        let preempt = kind == .preempt
        presentToast(ToastView(text: msg, bg: preempt ? .orange : Self.green,
                               icon: preempt ? "bolt.slash.fill" : "checkmark.circle.fill",
                               onClose: { [weak self] in self?.notify?.orderOut(nil) }),
                     into: &notify, top: 96, linger: 8)
    }

    /// Sign-in banner (orange, Sign in button) in the notify panel. It lingers `alertLinger` (the widget
    /// keeps its Sign in link), and the sign-in coming back takes it down.
    private func showSignIn(_ cloud: MeterModel.SignIn, _ msg: String) {
        let close = { [weak self] in self?.notify?.orderOut(nil); self?.signInShowing = false }
        presentToast(ToastView(text: msg, bg: .orange, icon: "key.fill", actionTitle: "Sign in",
                               onAction: { [weak self] in
                                   if cloud == .nebius { self?.model.signInToNebius() } else { self?.model.signInToGCP() }
                                   close()
                               },
                               onClose: close),
                     into: &notify, top: 96, linger: Self.alertLinger)
        signInShowing = true
    }

    // MARK: auto-update popup

    /// A newer version exists — show the "Update available" window beside the widget (once).
    private func showUpdatePrompt(_ latest: String) {
        guard updateWindow == nil else { return }   // already prompting
        let p = UpdatePrompt(latest: latest)   // kept alive by its view
        p.onLater  = { [weak self] in Settings.setDismissedUpdateVersion(latest); self?.closeUpdateWindow() }
        p.onClose  = { [weak self] in self?.closeUpdateWindow() }   // error close: don't dismiss the version
        p.onUpdate = { [weak self, weak p] in if let p { self?.startUpdate(p) } }

        let vc = NSHostingController(rootView: UpdateView(p: p))
        let w = NSWindow(contentViewController: vc)
        w.styleMask = [.titled, .closable]
        w.title = "GCPilot Update"
        w.isReleasedWhenClosed = false
        w.delegate = self                         // reset state on ANY close (incl. the title-bar button)
        sizeToContent(w, vc)
        styleAsPopup(w)                           // float above everything when the widget is on-top
        placeNearWidget(w)
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)   // accessory app: pull the prompt to the front
        updateWindow = w
    }

    /// Any close of the update window (Later/Close buttons OR the title-bar ✗) resets state, so a
    /// future 24h check can prompt again — otherwise the `updateWindow == nil` guard would wedge.
    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === updateWindow else { return }
        updatePollTimer?.invalidate(); updatePollTimer = nil
        updateWindow = nil
    }

    /// Kick off the silent rebuild and stream its progress into the popup. install.sh kills and
    /// relaunches this app at the end, so a successful run simply replaces us mid-"installing".
    private func startUpdate(_ p: UpdatePrompt) {
        guard p.canSelfUpdate else {   // a downloaded app: the release page has the new .dmg
            if let u = URL(string: Config.releasesURL) { NSWorkspace.shared.open(u) }
            closeUpdateWindow(); return
        }
        let progressFile = NSTemporaryDirectory() + "gcpilot_update_progress"
        try? "".write(toFile: progressFile, atomically: true, encoding: .utf8)
        p.updating = true
        p.phase = "pulling"
        guard Updater.performUpdate(repoPath: Settings.repoPath, progressFile: progressFile) else {
            p.phase = "ERROR: couldn't launch the updater (no repo clone found)"; return
        }
        updatePollTimer?.invalidate()
        updatePollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak p] _ in
            guard let s = try? String(contentsOfFile: progressFile, encoding: .utf8), !s.isEmpty else { return }
            MainActor.assumeIsolated { p?.phase = s }   // a main-run-loop timer
        }
    }

    private func closeUpdateWindow() { updateWindow?.close() }   // windowWillClose does the state reset

    /// Low-utilization alert (orange) or an auto-close's delete (red): elegant system sound + a banner.
    /// It fires once per box and the
    /// widget keeps the state (⚠ N low, red rows, warn border), so the banner is the attention, not
    /// the record: it lingers `alertLinger`.
    private func showAlert(_ msg: String, bg: Color) {
        NSSound(named: NSSound.Name(Config.alertSound))?.play()
        alertShowing = true
        presentToast(ToastView(text: msg, bg: bg, onClose: { [weak self] in self?.toast?.orderOut(nil); self?.alertShowing = false }),
                     into: &toast, linger: Self.alertLinger)
    }

    /// The auto-close countdowns, one red banner each with its live m:ss and Cancel, below the other
    /// banners. They stay until Cancel, the delete, or the box no longer idle; [] hides them.
    private func showCountdowns(_ list: [MeterModel.CloseCountdown]) {
        guard !list.isEmpty else { countdown?.orderOut(nil); return }
        let model = model
        presentToast(TimelineView(.periodic(from: .now, by: 1)) { tl in
            VStack(spacing: 6) {
                ForEach(list, id: \.id) { c in
                    ToastView(text: c.text(c.until.timeIntervalSince(tl.date)), actionTitle: "Cancel",
                              onAction: { model.cancelAutoClose(c.id) })
                }
            }
        }, into: &countdown, top: 152)
    }

    /// How long a util alert stays on screen. Long enough to read and copy the box name, short
    /// enough that an idle box doesn't park a red banner over everything for hours.
    private static let alertLinger: TimeInterval = 30

    /// A cheaper option was found — positive GREEN banner with Request (runs the swap on demand)
    /// and Close. Sound already played by the model, so don't double it.
    private func showCheaperToast(_ msg: String, _ request: @escaping () -> Void) {
        presentToast(ToastView(
            text: msg,
            bg: Self.green,
            icon: "dollarsign.circle.fill",
            actionTitle: "Request",
            onAction: { [weak self] in request(); self?.cheaper?.orderOut(nil) },
            onClose: { [weak self] in self?.cheaper?.orderOut(nil) }), into: &cheaper)
    }

    /// A price event (a hit, an auto-create, a swap): a green banner, no sound (the model played
    /// Glass), gone after `alertLinger` — Tauri's "price" toast.
    private func showPriceToast(_ msg: String) {
        alertShowing = false   // a util recovery must not dismiss it
        presentToast(ToastView(text: msg, bg: Self.green, icon: "bell.fill",
                               onClose: { [weak self] in self?.toast?.orderOut(nil) }),
                     into: &toast, linger: Self.alertLinger)
    }

    /// Show a toast view in the floating panel `slot` (top-center of the main screen, `top` pt down),
    /// made on first use. With `linger`, it hides after that long unless a newer toast replaced it.
    private func presentToast<V: View>(_ view: V, into slot: inout NSPanel?, top: CGFloat = 40, linger: TimeInterval? = nil) {
        let host = FirstMouseHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        let size = host.fittingSize
        let p = slot ?? {
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.level = .floating; panel.isOpaque = false
            panel.backgroundColor = .clear; panel.hasShadow = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            return panel
        }()
        slot = p
        p.contentView = host
        p.setContentSize(size)
        if let vf = NSScreen.main?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: vf.midX - size.width / 2, y: vf.maxY - size.height - top))
        }
        p.orderFrontRegardless()
        guard let linger else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + linger) { [weak p, weak host] in
            if let p, let host, p.contentView === host { p.orderOut(nil) }
        }
    }

    // MARK: menu

    /// An accessory (LSUIElement) app shows no menu bar, but AppKit still routes ⌘-key equivalents
    /// through NSApp.mainMenu to the key window's first responder. Without a mainMenu carrying the
    /// standard Edit items, Cut/Copy/Paste/Select All never reach a text field's field editor — so
    /// ⌘V does nothing in Settings. Installing this (hidden) Edit menu enables them app-wide.
    private func installEditMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()                       // item 0 is the conventional app menu
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit GCPilot", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")  // uppercase ⇒ ⇧⌘Z
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        NSApp.mainMenu = main
    }

    private func buildMenu() -> NSMenu {
        let m = NSMenu()

        // The widget toggle always comes first, in both menus.
        let tray = NSMenuItem(title: model.trayMode ? "Show Widget" : "Hide Widget",
                              action: #selector(toggleTrayMode), keyEquivalent: "")
        tray.target = self
        tray.toolTip = "Hidden, the menu-bar icon — a badge filled to your boxes' average utilization — "
            + "is the whole UI. Hover it for every box, click it for this menu, double-click it for the widget."
        m.addItem(tray)

        if !model.trayMode {   // there is no floating widget to keep on top in tray mode
            let onTop = NSMenuItem(
                title: "Keep on top of other windows",
                action: #selector(toggleOnTop), keyEquivalent: "")
            onTop.target = self
            onTop.toolTip = "On: floats above all windows and shows on every Space / over full-screen apps. "
                + "Off: behaves like a normal window (can go behind others, current Space only)."
            onTop.state = model.keepOnTop ? .on : .off
            m.addItem(onTop)
        }

        m.addItem(.separator())

        let add = NSMenuItem(title: "🖥️  Add machine…", action: #selector(showAddMachine), keyEquivalent: "n")
        add.target = self
        m.addItem(add)

        let alert = NSMenuItem(title: "🔔  Create price alert…", action: #selector(showPriceAlert), keyEquivalent: "")
        alert.target = self
        m.addItem(alert)

        let team = NSMenuItem(title: "Team GPU usage…", action: #selector(showTeam), keyEquivalent: "")
        team.target = self
        m.addItem(team)

        let advisor = NSMenuItem(title: "Commitment advisor…", action: #selector(showAdvisor), keyEquivalent: "")
        advisor.target = self
        m.addItem(advisor)

        let refresh = NSMenuItem(title: "Refresh now", action: #selector(refreshNow), keyEquivalent: "")
        refresh.target = self
        m.addItem(refresh)

        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        m.addItem(settings)

        m.addItem(.separator())

        m.addItem(withTitle: "Exit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        return m
    }

    /// Rebuild the widget's menu so its check mark and tray title read the current state.
    private func refreshMenuStates() {
        (panel.contentView as? MenuHostingView)?.contextMenu = buildMenu()   // the status menu is built per click
    }

    @objc private func toggleOnTop() {
        model.keepOnTop.toggle()
        SettingsFile.shared.set(model.keepOnTop, forKey: "keepOnTop")
        applyOnTop()
        refreshMenuStates()
    }

    /// Tray mode hides the widget and leaves the menu-bar icon as the whole UI; leaving it shows the
    /// widget again where it was. Polling, alerts and toasts don't care either way.
    @objc private func toggleTrayMode() {
        model.trayMode.toggle()
        SettingsFile.shared.set(model.trayMode, forKey: "trayMode")
        applyWindowState()
    }

    /// Float and show or hide the widget per the model: after a toggle here, or after the other app
    /// changed keepOnTop / trayMode in the shared file.
    private func applyWindowState() {
        applyOnTop()
        if model.trayMode { panel.orderOut(nil) }
        else if !panel.isVisible { rescueOffscreenPanel(); panel.orderFrontRegardless() }
        refreshMenuStates()
    }

    /// A hidden panel keeps its frame when its display is unplugged or moved (AppKit moves only visible
    /// windows), so before showing it or placing a window beside it, move it fully onto the screen it
    /// overlaps most, or top-right when it is on none. A panel partly on a screen counts too.
    private func rescueOffscreenPanel() {
        guard let p = MeterLayout.onScreen(panel.frame, areas: NSScreen.screens.map(\.visibleFrame)) else {
            positionTopRight(); return
        }
        if p != panel.frame.origin { panel.setFrameOrigin(p) }
    }

    /// Opening GCPilot.app again leaves tray mode: the way back when the menu bar hides its icon
    /// (notch overflow, or the app switched off under System Settings → Menu Bar).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if model.trayMode { toggleTrayMode() }
        return false
    }

    @objc private func refreshNow() { model.refreshNow() }

    /// Open one popup beside the widget, in place of the last: sized to its content as it loads
    /// (resizable), or once to its view's own frame when `fixed`. `content` is handed the popup's dismiss.
    private func openPopup<V: View>(_ title: String, fixed: Bool = false,
                                    _ content: (_ dismiss: @escaping () -> Void) -> V) {
        settingsWindow?.close()
        let dismiss: () -> Void = { [weak self] in self?.settingsWindow?.close(); self?.settingsWindow = nil }
        let vc = NSHostingController(rootView: content(dismiss))
        let w = NSWindow(contentViewController: vc)
        w.styleMask = fixed ? [.titled, .closable] : [.titled, .closable, .resizable]
        w.title = title
        w.isReleasedWhenClosed = false
        if fixed { w.setContentSize(vc.view.fittingSize) } else { sizeToContent(w, vc) }   // sized BEFORE placing, or it can overlap the widget
        placeNearWidget(w)
        settingsWindow = w
        styleAsPopup(w)
        NSApp.activate(ignoringOtherApps: true)   // accessory app must activate to take input
        w.makeKeyAndOrderFront(nil)
    }

    @objc private func showAdvisor() { openPopup("Commitment Advisor") { _ in AdvisorView(model: model) } }
    @objc private func showTeam() { openPopup("Team GPU usage") { _ in TeamView(model: model) } }
    @objc private func showPriceAlert() { openPopup("Create Price Alert") { PriceAlertView(model: model, dismiss: $0) } }
    @objc private func showAddMachine() { openPopup("Add Machine") { AddMachineView(model: model, dismiss: $0) } }

    // MARK: content-sized windows

    /// The window being kept at its content size, and the size we last applied to it. One popup is open
    /// at a time (openPopup closes the previous), so one slot is enough.
    // ponytail: one slot — the update prompt takes it from an open popup, which then stops growing; key the fit per window if that bites
    private var fitTarget: (window: NSWindow, vc: NSViewController)?
    private var fitApplied: NSSize = .zero
    private var fitSink: AnyCancellable?

    /// Size `w` to its SwiftUI content so it opens with everything visible, clamped to the widget's
    /// screen. A view taller than the screen still scrolls (so does any window the user shrinks) —
    /// it just no longer opens pre-scrolled.
    ///
    /// Team, Advisor and the add-machine availability table fill in AFTER the window opens (a Team
    /// window with no rows yet measures ~47pt), so the fit is re-applied whenever the model
    /// publishes — until the user resizes the window, from which point their size wins.
    private func sizeToContent(_ w: NSWindow, _ vc: NSViewController) {
        fitTarget = (w, vc)
        fitApplied = .zero
        applyContentSize()
        fitSink = model.objectWillChange
            .throttle(for: .milliseconds(250), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in
                // Closed: stop refitting (and holding) it.
                guard let self, self.fitTarget?.window.isVisible == true else { self?.fitSink = nil; self?.fitTarget = nil; return }
                self.applyContentSize()
            }
    }

    private func applyContentSize() {
        guard let (w, vc) = fitTarget else { return }
        // Any size we didn't apply ourselves means the user dragged the frame — stop refitting.
        if fitApplied != .zero, w.contentRect(forFrameRect: w.frame).size != fitApplied {
            fitSink = nil; fitTarget = nil; return
        }
        vc.view.layoutSubtreeIfNeeded()
        let fit = vc.view.fittingSize
        let vf = (panel.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = MeterLayout.fitted(content: fit, screen: vf.size)
        guard abs(size.width - fitApplied.width) > 1 || abs(size.height - fitApplied.height) > 1 else { return }
        w.setContentSize(size)
        fitApplied = size
    }

    /// Open `w` right beside the widget, on the SAME screen as the widget (never another display)
    /// and NEVER on top of it. Tries left, right, below, then above the widget, picking the first
    /// side where the window fits fully on-screen; each candidate is clamped on its secondary axis.
    private func placeNearWidget(_ w: NSWindow) {
        rescueOffscreenPanel()   // tray mode: the hidden widget's frame still anchors, as in Tauri
        guard let screen = panel.screen ?? NSScreen.main else { w.center(); return }
        let vf = screen.visibleFrame
        let wf = panel.frame                 // the widget
        let s = w.frame.size
        let g: CGFloat = 12
        func cx(_ x: CGFloat) -> CGFloat { max(vf.minX + 8, min(x, vf.maxX - s.width - 8)) }
        func cy(_ y: CGFloat) -> CGFloat { max(vf.minY + 8, min(y, vf.maxY - s.height - 8)) }
        // (origin, fits?) beside the widget — a side "fits" when the window stays on-screen there.
        let candidates: [(NSPoint, Bool)] = [
            (NSPoint(x: wf.minX - g - s.width, y: cy(wf.maxY - s.height)), wf.minX - g - s.width >= vf.minX + 8),   // left
            (NSPoint(x: wf.maxX + g,           y: cy(wf.maxY - s.height)), wf.maxX + g + s.width <= vf.maxX - 8),   // right
            (NSPoint(x: cx(wf.minX), y: wf.minY - g - s.height), wf.minY - g - s.height >= vf.minY + 8),            // below
            (NSPoint(x: cx(wf.minX), y: wf.maxY + g),            wf.maxY + g + s.height <= vf.maxY - 8),            // above
        ]
        if let fit = candidates.first(where: { $0.1 }) { w.setFrameOrigin(fit.0); return }
        // Nothing fits beside it — use whichever horizontal side has more room (still clamped).
        let x = (wf.minX - vf.minX) >= (vf.maxX - wf.maxX) ? cx(wf.minX - g - s.width) : cx(wf.maxX + g)
        w.setFrameOrigin(NSPoint(x: x, y: cy(wf.maxY - s.height)))
    }

    /// Settings holds far more than a screenful, so it keeps a fixed frame (SettingsView's).
    @objc private func showSettings() {
        openPopup("GCPilot Settings", fixed: true) { SettingsView(model: model, dismiss: $0) }
    }

    // MARK: window behaviour

    private func applyOnTop() {
        // Name says what it does: on = floats above everything, everywhere; off = normal window.
        panel.level = model.keepOnTop ? .floating : .normal
        panel.collectionBehavior = model.keepOnTop
            ? [.canJoinAllSpaces, .fullScreenAuxiliary]
            : []
        if let sw = settingsWindow { styleAsPopup(sw) }   // keep the open popup in sync with the toggle
        if let uw = updateWindow { styleAsPopup(uw) }
    }

    /// Give a popup (Settings, Add machine, price alert, team, advisor) the widget's on-top
    /// behavior: when keep-on-top is on it floats above everything (so clicking elsewhere can't
    /// bury it), normal otherwise.
    private func styleAsPopup(_ w: NSWindow) {
        w.level = model.keepOnTop ? .floating : .normal
        w.collectionBehavior = model.keepOnTop ? [.canJoinAllSpaces, .fullScreenAuxiliary] : []
    }

    /// Icon = the boxes' average utilization as the badge; hover = every box (MeterModel.trayTip).
    private var drawnPlacing = 0
    private func updateTrayIcon() {
        guard let b = statusItem?.button else { return }
        // A snapshot publishes about twice a poll with the same rows; the tip holds every rounded %,
        // so an unchanged tip and placing count are an unchanged icon.
        let s = model.snapshot, placing = model.trayPlacing
        let tip = MeterModel.trayTip(s)
        guard b.toolTip != tip || b.image == nil || placing != drawnPlacing else { return }
        let boxes = MeterModel.trayBoxes(s)
        b.image = Self.utilBar(boxes == nil ? nil : MeterModel.trayUtil(s.rows), boxes: boxes, cost: MeterModel.trayCost(s),
                               placing: placing)
        b.toolTip = tip
        drawnPlacing = placing
    }

    /// 18 pt tall: a 24×17 oval coloured by u in the util-cell gradient (red idle →
    /// green busy; blue only with no boxes at all, gray with boxes but no reading yet) with a white
    /// chip on it (drawChip) and a white edge inside its rim (MeterModel.ring),
    /// the number of boxes billing now at its bottom-right and their rounded total
    /// (MeterModel.trayCost) at its top-right, both outside the oval, in the bar's label colour (black
    /// on a light bar, white on a dark one; resolved per draw, so it follows a switch), and the
    /// requests still trying to get a box (MeterModel.trayPlacing; none at 0) orange at its
    /// bottom-left, the oval moved right for it. boxes
    /// nil = the count is unknown (MeterModel.trayBoxes): a gray oval and "?". Not a template image:
    /// the colour is the point.
    private static func utilBar(_ u: Double?, boxes: Int?, cost: String?, placing: Int) -> NSImage {
        let font = NSFont.systemFont(ofSize: 8, weight: .heavy)
        let label = { (s: String) in NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: NSColor.labelColor]) }
        let text = label(boxes.map(String.init) ?? "?")
        // The total's "$" in the regular weight: only the number is bold.
        let total = cost.map { c -> NSAttributedString in
            let s = NSMutableAttributedString(attributedString: label(c)), r = (c as NSString).range(of: "$")
            if r.location != NSNotFound { s.addAttribute(.font, value: NSFont.systemFont(ofSize: 8, weight: .regular), range: r) }
            return s
        }
        let width = max(text.size().width, total?.size().width ?? 0)
        let waiting = placing > 0
            ? NSAttributedString(string: String(placing), attributes: [.font: font, .foregroundColor: NSColor.systemOrange]) : nil
        let lw = ceil(waiting?.size().width ?? 0)
        let img = NSImage(size: NSSize(width: lw + 25 + ceil(width), height: 18), flipped: false) { _ in
            waiting?.draw(at: NSPoint(x: 0, y: font.descender))   // bottom-left; the rest moves right for it
            let shift = NSAffineTransform()
            shift.translateX(by: lw, yBy: 0)
            shift.concat()
            let oval = NSRect(x: 0.5, y: 0.5, width: 24, height: 17)
            let c = u.map { MeterModel.utilRGB($0, red: MeterModel.iconRed) }
            (boxes == 0 ? noBoxBlue : c.map { NSColor(red: $0.r, green: $0.g, blue: $0.b, alpha: 1) } ?? NSColor(white: 0.45, alpha: 1)).setFill()
            NSBezierPath(ovalIn: oval).fill()
            let edge = NSBezierPath(ovalIn: oval.insetBy(dx: MeterModel.ring / 2, dy: MeterModel.ring / 2))
            edge.lineWidth = MeterModel.ring   // inside the oval: the badge keeps its size and place
            NSColor.white.setStroke()
            edge.stroke()
            drawChip(at: NSPoint(x: oval.midX, y: oval.midY))
            text.draw(at: NSPoint(x: oval.maxX, y: font.descender))   // baseline on the image's bottom edge
            if let total { total.draw(at: NSPoint(x: oval.maxX, y: 18 - total.size().height)) }   // line top on the top edge
            return true
        }
        img.accessibilityDescription = "GCPilot"
        return img
    }

    private static let noBoxBlue = NSColor(red: 0, green: 122 / 255, blue: 1, alpha: 1)   // Tauri's tray fill for 0 boxes

    /// The white processor mark centred on the oval, from MeterModel.chip's numbers.
    private static func drawChip(at c: NSPoint) {
        let k = MeterModel.chip
        let square = { (side: Double, r: Double) in
            NSBezierPath(roundedRect: NSRect(x: c.x - side / 2, y: c.y - side / 2, width: side, height: side), xRadius: r, yRadius: r)
        }
        NSColor.white.set()
        let frame = square(k.side, k.corner)
        frame.lineWidth = k.frame
        frame.stroke()
        square(k.die, k.dieCorner).fill()
        let pins = NSBezierPath()
        pins.lineWidth = k.pinW
        pins.lineCapStyle = .round
        let (h, e) = (k.side / 2, k.side / 2 + k.pinLen)   // a pin runs from the outline's middle outwards
        for i in 0..<k.pins {
            let o = (Double(i) - Double(k.pins - 1) / 2) * k.gap
            for (a, b) in [((o, h), (o, e)), ((o, -h), (o, -e)), ((h, o), (e, o)), ((-h, o), (-e, o))] {
                pins.move(to: NSPoint(x: c.x + a.0, y: c.y + a.1))
                pins.line(to: NSPoint(x: c.x + b.0, y: c.y + b.1))
            }
        }
        pins.stroke()
    }

    /// A double-click anywhere closes the popup it lands in: a titled window as its close button
    /// does, a popover (machine details, usage plot) through its NSPopover so SwiftUI's binding
    /// follows, a borderless toast banner by hiding it. Only a field you type in keeps it open,
    /// since a double-click there selects a word. It used to skip every control and every piece
    /// of selectable text too, which covered the box name, the IP and the buttons, so a popup
    /// often would not close (Shaul, 2026-11-26: "by double clicking anywhere").
    private static func closeOnDoubleClick(_ win: NSWindow, at p: NSPoint) {
        // One line per double-click, so "it didn't close" can be read back: `log show --last 10m
        // --predicate 'subsystem == "io.github.callshaul.gcpilot"'`.
        func note(_ what: String) { dblLog.notice("double-click in \(String(describing: type(of: win)), privacy: .public) at \(p.x), \(p.y): \(what, privacy: .public)") }
        guard let hit = win.contentView?.hitTest(p) else { note("no view there (title bar)"); return }   // the title bar keeps its zoom
        let chain = Array(sequence(first: hit as NSResponder, next: { $0.nextResponder }))
        if chain.contains(where: { ($0 as? NSText)?.isEditable == true || ($0 as? NSTextField)?.isEditable == true }) { note("in a text field, kept"); return }
        if let pop = chain.lazy.compactMap({ $0 as? NSPopover }).first { note("closing popover"); pop.performClose(nil) }
        else if win.styleMask.contains(.titled) { note("closing window"); win.performClose(nil) }
        else { note("hiding banner"); win.orderOut(nil) }   // a toast banner (the widget never reaches here)
    }
    private static let dblLog = Logger(subsystem: "io.github.callshaul.gcpilot", category: "double-click")

    private var pendingStatusMenu: DispatchWorkItem?

    /// Double-click = show / hide the widget (Show Widget / Hide Widget); a single click opens the
    /// menu once the double-click interval has passed; a right-click opens it at once.
    @objc private func statusClicked() {
        pendingStatusMenu?.cancel(); pendingStatusMenu = nil
        guard let e = NSApp.currentEvent else { return }
        if e.type == .leftMouseDown { return }   // only cancels: a 2nd press held past the interval must not open the menu
        if e.type == .rightMouseUp { showStatusMenu(); return }
        if e.clickCount > 1 {   // a triple-click must not toggle back again
            if e.clickCount == 2 { toggleTrayMode() }
            return
        }
        let w = DispatchWorkItem { [weak self] in self?.showStatusMenu() }
        pendingStatusMenu = w
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: w)
    }

    private func showStatusMenu() {
        guard let it = statusItem else { return }
        it.menu = buildMenu()
        it.button?.performClick(nil)   // tracks the menu until it closes
        it.menu = nil
    }

    private func positionTopRight() {
        guard let screen = NSScreen.main else { return }
        let vf = screen.visibleFrame
        let s = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: vf.maxX - s.width - 20, y: vf.maxY - s.height - 20))
    }

    /// Called from SwiftUI drag gestures. View-space deltas (down/right positive).
    func moveBy(_ dx: CGFloat, _ dy: CGFloat) {
        var o = panel.frame.origin
        o.x += dx
        o.y -= dy                       // AppKit origin is bottom-left
        panel.setFrameOrigin(o)
    }

    /// Real measured content height reported by MeterView (nil until the first layout, which the
    /// panel's seed height stands in for).
    private var measuredHeight: CGFloat?

    /// User-chosen window height from a corner drag (nil = auto-fit the content). Clamped to never
    /// go below the content, so the widget can grow taller (empty card space below) but never clip.
    private var userHeight: CGFloat?

    func setMeasuredHeight(_ h: CGFloat) {
        guard h > 20 else { return }                     // ignore transient zero during layout
        guard measuredHeight.map({ abs($0 - h) > 0.5 }) ?? true else { return }
        measuredHeight = h
        fitContentHeight()
    }

    /// Content height for a given width: at/above baseline the UI is fluid (measured height already
    /// reflects the reflow); below baseline the whole UI scales down uniformly (MeterView), so the
    /// window height scales the same way.
    private func height(forWidth w: CGFloat) -> CGFloat {
        (measuredHeight ?? MeterLayout.seedHeight) * min(1, w / MeterLayout.baselineWidth)
    }

    enum Corner { case topLeft, topRight, bottomLeft, bottomRight }

    /// Corner-drag resize in BOTH dimensions (incremental view-space deltas; dy is +down). The
    /// opposite corner is anchored so the widget grows away from the grabbed one. Width scales the
    /// UI (below baseline) / reflows it (above); height is free but clamped to ≥ the content so it
    /// can grow past it (empty card space, border still wraps) but never clip it.
    func resizeCorner(_ c: Corner, _ dx: CGFloat, _ dy: CGFloat) {
        var f = panel.frame
        let left = (c == .topLeft || c == .bottomLeft)
        let top = (c == .topLeft || c == .topRight)
        // width
        let grow = left ? -dx : dx
        let newW = max(MeterLayout.minWidth, min(MeterLayout.maxWidth, f.size.width + grow))
        let dW = newW - f.size.width
        // height — top corners grow with an upward drag (-dy), bottom corners with a downward one
        let contentH = height(forWidth: newW)
        let newH = max(contentH, f.size.height + (top ? -dy : dy))
        userHeight = newH > contentH + 0.5 ? newH : nil   // back to auto-fit once shrunk to content
        if left { f.origin.x -= dW }                        // anchor the right edge
        if !top { f.origin.y += (f.size.height - newH) }    // bottom corners keep the top anchored
        f.size = NSSize(width: newW, height: newH)          // top corners keep the bottom (origin.y) anchored
        panel.setFrame(f, display: true)
        // Saved at every step, as the Tauri app saves at every resize: SwiftUI calls no onEnded for a
        // cancelled drag, so a save there alone can lose the new width for the next launch.
        Settings.setWidgetWidth(newW)
    }

    /// Keep the panel height at the content height (or the user's taller chosen height), anchored at
    /// the top: on each measured height and display change; never shrinks below the content.
    private func fitContentHeight() {
        var f = panel.frame
        let contentH = height(forWidth: f.size.width)
        let newH = max(userHeight ?? contentH, contentH)
        guard abs(newH - f.size.height) > 0.5 else { return }
        f.origin.y += (f.size.height - newH)
        f.size.height = newH
        panel.setFrame(f, display: true)
    }
}
