import SwiftUI
import AppKit

/// Actual rendered height of the widget's content: the window sizes to what's really there, and refits
/// on every change of it.
private struct MeterHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct MeterView: View {
    @ObservedObject var model: MeterModel
    unowned let controller: AppDelegate

    @State private var lastResize: CGSize = .zero
    @State private var detailRow: Row?          // box whose GPU popover is open
    @State private var showUsagePlot = false    // accrued-windows plot popover
    /// The pending request whose cancel confirm is open. The `.alert` hangs off the widget's root:
    /// on macOS an `.alert` inside a view that has its own never presents (measured on this panel:
    /// the outer one shows, the inner one silently doesn't).
    @State private var confirm: PendingBox?

    private let maxRows = MeterLayout.maxRows

    // palette (matches the on-screen mockup)
    private let amber = Color(red: 0.96, green: 0.72, blue: 0.24)
    private let green = Color(red: 0.24, green: 0.81, blue: 0.56)
    private let redC  = Color(red: 0.91, green: 0.45, blue: 0.36)
    private let fg    = Color(red: 0.91, green: 0.93, blue: 0.95)
    private let mut   = Color(red: 0.55, green: 0.58, blue: 0.63)
    private let dim   = Color(red: 0.42, green: 0.46, blue: 0.51)
    private let divC  = Color(white: 0.16)
    private let pend  = Color(red: 0.55, green: 0.62, blue: 0.98)   // pending create requests

    private var snap: Snapshot { model.snapshot }
    private var alerting: Bool { !model.alertingBoxes.isEmpty }
    private var warn: Bool { snap.error == nil && alerting }   // border flags util alerts
    /// The failure is a signed-out Nebius CLI (offline with Nebius alone, or one of N PROJECTS FAILED): a
    /// click signs in (app.js's nebius_sign_in fix).
    private var nebiusSignIn: Bool {
        !model.stale && ([snap.error ?? ""] + snap.projectErrors).contains { $0.contains(Nebius.signInNeeded) }
    }

    /// The failure is GCP's sign-in (offline, or "GCP: …" beside Nebius boxes, GCPClient.live): a click
    /// runs gcloud auth login. A Nebius project's error never is, whatever its words.
    private var gcpSignIn: Bool {
        let gcp = { (e: String) in !e.hasPrefix("Nebius project") && self.isAuthLike(e) }
        if let err = snap.error { return gcp(err) }
        return !model.stale && snap.projectErrors.contains { $0.hasPrefix("GCP: ") && gcp($0) }
    }

    /// Status pill: no projects (amber) > offline (red) > stale / failed projects / billing-failed
    /// (amber) > live (green).
    private var statusLine: (text: String, color: Color, help: String) {
        if snap.error == GCPClient.noProjects {
            return ("NO PROJECTS", amber, errorHelp(GCPClient.noProjects))
        }
        if let err = snap.error {
            return ("OFFLINE", redC, "Not connected — last poll failed. Check "
                    + (err.hasPrefix("Nebius project") ? "the nebius CLI's sign-in" : "gcloud auth") + " / network.")
        }
        // A wedged pass leaves real numbers on screen that are no longer true — say so rather
        // than let the pill keep claiming LIVE.
        if model.stale {
            return ("STALE", amber,
                    "A refresh has not come back for over \(Int(MeterModel.pollDeadline))s, so these "
                    + "numbers are older than one poll — the machine type, IP and rate may all belong "
                    + "to a box that is gone. Retrying every \(model.refresh)s.")
        }
        if !snap.projectErrors.isEmpty {
            let n = snap.projectErrors.count
            return ("\(n) PROJECT\(n > 1 ? "S" : "") FAILED", amber,
                    snap.projectErrors.joined(separator: "\n") + "\n\nBoxes from the other projects are shown.")
        }
        if snap.windows.billingFailed {
            return ("BILLING FAILED", amber,
                    "Your required BigQuery billing export query failed, so accrued windows show GPU-hours "
                    + "of usage instead of dollars. Check the billing table / permissions in Settings.")
        }
        // Only warn about undercounted accrued spend if the user is actually showing it — the
        // accrued-spend grid and leaderboard are opt-in (Settings), off by default.
        if snap.windows.costIncomplete && (model.accruedSpendOn || model.leaderboardOn) {
            return ("COST PARTIAL", amber,
                    "Cloud Logging access was denied for a project holding your boxes (or its audit "
                    + "history ran past the 10,000-entry read cap), so torn-down boxes are missing — the "
                    + "accrued-spend and leaderboard totals undercount real spend. Grant logging.read "
                    + "(or a broader role).")
        }
        return ("LIVE", green,
                "Connected. GCP: boxes from the Compute API, GPU load from Cloud Monitoring. Nebius: boxes "
                + "from the nebius CLI, GPU load over SSH. Updates every \(model.refresh)s.")
    }

    var body: some View {
        GeometryReader { geo in
            // At/above the baseline width the layout is FLUID (rows reflow → long machine names use
            // the extra room). Below baseline, lay out at the baseline width and uniformly scale the
            // whole thing down (fonts shrink together → the compact default). AppDelegate mirrors
            // this scale in the window height.
            let scale = min(1, geo.size.width / MeterLayout.baselineWidth)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color(red: 11 / 255, green: 15 / 255, blue: 20 / 255).opacity(0.92))
                    .overlay(
                        // Rounded, colored border at ALL sizes: the amber→green brand line, red when
                        // a box is under-utilized.
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(
                                warn ? AnyShapeStyle(redC)
                                     : AnyShapeStyle(LinearGradient(colors: [amber, green],
                                                                    startPoint: .topLeading, endPoint: .bottomTrailing)),
                                lineWidth: 1.5)
                    )
                    // Pin the card EXPLICITLY to the panel size (minus a 1pt margin), anchored top-
                    // left. Otherwise the ZStack sizes the card to the 380pt baseline content behind
                    // it, so when the widget is scaled small the card overflows to the right/bottom
                    // and those border edges land off-panel (invisible until you enlarge it).
                    .frame(width: max(0, geo.size.width - 2), height: max(0, geo.size.height - 2),
                           alignment: .topLeading)
                    .padding(1)
                meterBody
                    .frame(width: max(geo.size.width, MeterLayout.baselineWidth), alignment: .topLeading)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: MeterHeightKey.self, value: g.size.height)
                    })
                    .scaleEffect(scale, anchor: .topLeading)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .onPreferenceChange(MeterHeightKey.self) { controller.setMeasuredHeight($0) }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { v in
                        // .global is window-rooted on macOS: moving the panel shrinks the
                        // reported translation, so the raw value IS the remaining delta.
                        controller.moveBy(v.translation.width, v.translation.height)
                    }
            )
            // Drag any of the 4 corners to resize (uniform zoom). Bottom-right shows the hint chevron.
            .overlay(alignment: .topLeading)     { resizeGrip(.topLeft) }
            .overlay(alignment: .topTrailing)    { resizeGrip(.topRight) }
            .overlay(alignment: .bottomLeading)  { resizeGrip(.bottomLeft) }
            .overlay(alignment: .bottomTrailing) { resizeGrip(.bottomRight, showChevron: true) }
            // Menu-bar mode hides the panel: close what a double-click's first press may have opened.
            .onChange(of: model.trayMode) { on in if on { detailRow = nil; confirm = nil; showUsagePlot = false } }
            .alert(item: $confirm) { cancelAlert($0) }
        }
    }

    /// A corner grab-handle: an 18pt hit zone that resizes the widget (uniform zoom). The
    /// bottom-right one draws a small chevron as a discoverability hint; the rest are invisible.
    @ViewBuilder private func resizeGrip(_ c: AppDelegate.Corner, showChevron: Bool = false) -> some View {
        Group {
            if showChevron {
                Image(systemName: "arrow.down.right").font(.system(size: 9, weight: .bold))
                    .foregroundColor(dim).padding(7)
            } else {
                Color.clear
            }
        }
        .frame(width: 18, height: 18)
        .contentShape(Rectangle())
        .highPriorityGesture(
            DragGesture(coordinateSpace: .global)
                .onChanged { v in
                    controller.resizeCorner(c, v.translation.width - lastResize.width,
                                            v.translation.height - lastResize.height)
                    lastResize = v.translation
                }
                .onEnded { _ in lastResize = .zero }
        )
    }

    /// Human summary of a pending request's machine kind: "8×H100 · spot".
    private func pendingKind(_ p: PendingBox) -> String {
        "\(p.count)×\(p.gpu) · \(p.spot ? "spot" : "on-demand")"
    }

    private func cancelAlert(_ p: PendingBox) -> Alert {
        let msg = pendingKind(p) + " — " + (p.failed
            ? "Remove \(p.name) from the list?"
            : "Stop trying to create \(p.name)? If GCP already created it, it will appear as a normal box.")
        return Alert(title: Text(p.failed ? "Dismiss request?" : "Cancel request?"),
                     message: Text(msg),
                     primaryButton: .destructive(Text(p.failed ? "Dismiss" : "Cancel request")) {
                         model.cancelPending(p)
                     },
                     secondaryButton: .cancel(Text(p.failed ? "Keep" : "Keep waiting")))
    }

    private var meterBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Circle().fill(statusLine.color).frame(width: 8, height: 8)
                // Every place that NAMES a re-auth also runs it: a pill that only describes the
                // fix makes the user retype a command the app can launch.
                if gcpSignIn {
                    Button { model.signInToGCP() } label: { Text(statusLine.text) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(statusLine.color)
                        .fixedSize()
                        .hoverTip(statusLine.help + "\n\nClick to run gcloud auth login.")
                } else if nebiusSignIn {
                    Button { model.signInToNebius() } label: { Text(statusLine.text) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundColor(statusLine.color)
                        .fixedSize()
                        .hoverTip(statusLine.help + "\n\nClick to sign in to Nebius: Terminal runs its sign-in, "
                                  + "which opens the page in your browser.")
                } else {
                    Text(statusLine.text)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(statusLine.color)
                        .fixedSize()
                        .hoverTip(snap.error != nil ? errorHelp(snap.error!) : statusLine.help)
                }
                Spacer()
                gcpilotTitle          // centered between the status text and the clock
                Spacer()
                TimelineView(.everyMinute) { ctx in
                    // 24-hour in every locale (en_US would print 03:05 for 15:05 with no AM/PM), as Tauri's tickClock.
                    Text(ctx.date, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
                        .locale(Locale(identifier: "en_GB")))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(dim)
                        .fixedSize()
                        .hoverTip("Current local time. The meter refreshes every \(model.refresh)s.")
                }
            }

            if !model.provisionStatus.isEmpty {
                HStack(spacing: 6) {
                    Text(model.provisionStatus)
                        .font(.system(size: 10, design: .monospaced)).foregroundColor(amber)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)   // wrap, don't clip
                    Spacer(minLength: 4)
                    Button { model.provisionStatus = "" } label: { Text("✕").font(.system(size: 10)) }
                        .buttonStyle(.plain).foregroundColor(dim)
                }.padding(.top, 2)
            }

            if let err = snap.error {
                Text("$—")
                    .font(.system(size: 18, weight: .medium, design: .monospaced))
                    .foregroundColor(amber).padding(.top, 6)
                    .hoverTip(errorHelp(err))
                Text(err)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(redC).lineLimit(2).padding(.top, 2)
                    .textSelection(.enabled)
                    .hoverTip(errorHelp(err))
                if err == GCPClient.noProjects {
                    Button { model.onOpenSettings?() } label: {
                        Text("Open Settings →").font(.system(size: 12, weight: .medium, design: .monospaced))
                    }
                    .buttonStyle(.plain).foregroundColor(green).padding(.top, 4)
                } else if nebiusSignIn {
                    Button { model.signInToNebius() } label: {
                        Text("Sign in to Nebius →").font(.system(size: 12, weight: .medium, design: .monospaced))
                    }
                    .buttonStyle(.plain).foregroundColor(green).padding(.top, 4)
                    .hoverTip("Terminal runs the nebius CLI's sign-in, which opens its page in your browser; "
                              + "then the meter recovers automatically.")
                } else if gcpSignIn {
                    Button { model.signInToGCP() } label: {
                        Text("Sign in to GCP →").font(.system(size: 12, weight: .medium, design: .monospaced))
                    }
                    .buttonStyle(.plain).foregroundColor(green).padding(.top, 4)
                    .hoverTip("Launches `gcloud auth login` in Terminal — complete the browser sign-in, "
                              + "then the meter recovers automatically. (Needs the Google Cloud SDK installed.)")
                }
                if !model.status.isEmpty {
                    Text(model.status)          // what it's doing right now
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(mut).lineLimit(1).padding(.top, 2)
                }
            } else {
                // Side by side, never nested: a hover tip inside another would open both.
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(rateStr(snap.hr))
                            .font(.system(size: 18, weight: .medium, design: .monospaced))
                            .foregroundColor(amber)
                        Text("/hr").font(.system(size: 14, design: .monospaced)).foregroundColor(mut)
                    }
                    .hoverTip("Live spend rate right now: the sum of every counted box's hourly rate (spot or on-demand), from the SkyPilot price catalog. Multiply by hours to project further out.")
                    Spacer()
                    if alerting {
                        Text("⚠ \(model.alertingBoxes.count) low")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundColor(redC)
                            .hoverTip("\(model.alertingBoxes.count) box(es) below your hardware-utilization threshold. See the red rows.")
                    }
                    Text("\(snap.gpus) GPU's")
                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                        .foregroundColor(fg)
                        .hoverTip("Total GPUs across your counted boxes right now (sum of each box's GPU count).")
                }
                .padding(.top, 6)

                VStack(spacing: 4) {
                    idleDiskLine
                    transferLine
                    alertRows
                    pendingRows
                    if model.listExpanded && CGFloat(snap.rows.count) * MeterLayout.rowH > MeterLayout.rowsCap {
                        ScrollView { boxRows }.frame(height: MeterLayout.rowsCap)
                    } else {
                        boxRows
                    }
                    if snap.rows.count > maxRows {
                        Button { model.listExpanded.toggle() } label: {
                            Text(model.listExpanded ? "show less"
                                                    : "+\(snap.rows.count - maxRows) more")
                                .font(.system(size: 12, design: .monospaced)).foregroundColor(dim)
                        }.buttonStyle(.plain)
                        .hoverTip(model.listExpanded ? "Collapse the box list."
                                  : "\(snap.rows.count - maxRows) more box(es) hidden — click to expand (scrolls).")
                    }
                }.padding(.top, 10)

                // Accrued-spend section is opt-in via Settings; when on, it's a collapsible toggle.
                if model.accruedSpendOn {
                    Rectangle().fill(divC).frame(height: 1).padding(.vertical, 8)

                    let usage = snap.windows.billingFailed
                    let hist = { (v: Double) in model.historyLoading ? "…" : fmtWindow(v) }
                    // Collapsible accrued-spend header — mirrors the per-user leaderboard toggle.
                    Button { model.gridExpanded.toggle() } label: {
                        HStack(spacing: 4) {
                            Text(model.gridExpanded ? "▾" : "▸").font(.system(size: 9))
                            Text("ACCRUED \(usage ? "USAGE" : "SPEND")")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                            Spacer()
                        }.foregroundColor(dim).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .hoverTip("Accrued \(usage ? "GPU-hours" : "cost") per window (day / week / month / 6mo / year). "
                              + "Click to \(model.gridExpanded ? "hide" : "show").")
                    if model.gridExpanded {
                        Grid(horizontalSpacing: 12, verticalSpacing: 6) {
                            GridRow {
                                cell("DAY", hist(snap.windows.day), fg)
                                cell("WEEK", hist(snap.windows.week), fg)
                                cell("MONTH", hist(snap.windows.month), fg)
                            }
                            GridRow {
                                cell("6MO", hist(snap.windows.half), fg)
                                cell("YEAR", hist(snap.windows.year), warn ? redC : fg)
                            }
                        }
                        .contentShape(Rectangle())
                        // Activate, as rowView does: else the plot's pickers spend their first click on it.
                        .onTapGesture { showUsagePlot = true; NSApp.activate(ignoringOtherApps: true) }
                        .hoverTip((usage ? "GPU-hours used (billing export failed, so no dollar figure)"
                                         : "Actual accrued cost")
                                  + " over the last 24h, 7 days, ~30 days, ~6 months and ~12 months — real box "
                                  + "lifespans (audit logs for torn-down boxes + current uptime). Not a projection.\n\n"
                                  + "Click for a usage plot (money / GPU-hours) over week / month / 6mo / year.")
                        .popover(isPresented: $showUsagePlot) { UsagePlotView(model: model) }
                    }
                }

                leaderboard
                    .padding(.top, 0)
            }
            // No trailing Spacer: it made this VStack greedy, so the measured height tracked the
            // window instead of the content — the widget grew on expand but never shrank on collapse.
            // The ZStack already top-aligns the content, so nothing is needed here.
        }
        .padding(16)
    }

    @ViewBuilder private var leaderboard: some View {
        if model.leaderboardOn {
            let rows = model.leaderRows
            let usage = snap.windows.billingFailed
            Rectangle().fill(divC).frame(height: 1).padding(.vertical, 8)
            // Collapsed by default — this button (bottom of the widget) expands the board.
            Button { model.leaderExpanded.toggle() } label: {
                HStack(spacing: 4) {
                    Text(model.leaderExpanded ? "▾" : "▸").font(.system(size: 9))
                    Text("\(model.leaderPeriod.rawValue.uppercased()) \(usage ? "USAGE" : "SPEND") · PER USER")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                    Spacer()
                }.foregroundColor(dim).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverTip("Per user over the window, across every box in the scanned projects (GPU boxes only when "
                      + "that is on): real box lifespans from audit logs + current uptime. Click to "
                      + "\(model.leaderExpanded ? "hide" : "show"). Window in Settings.")
            if model.leaderExpanded {
                if rows.isEmpty {
                    Text(model.historyLoading ? "leaderboard loading…" : usage ? "no usage recorded" : "no spend recorded")
                        .font(.system(size: 10, design: .monospaced)).foregroundColor(dim).padding(.top, 3)
                } else {
                    boardColumn(rows.map { ($0.user, fmtWindow($0.spend)) }, usage ? green : amber).padding(.top, 2)
                }
            }
        }
    }

    private func boardColumn(_ items: [(String, String)], _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(items.prefix(model.leaderboardN).enumerated()), id: \.offset) { _, it in
                HStack(spacing: 6) {
                    Text(it.0).foregroundColor(fg).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(it.1).foregroundColor(color)
                }.font(.system(size: 11, design: .monospaced))
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cell(_ label: String, _ value: String, _ color: Color) -> some View {
        HStack {
            Text(label).font(.system(size: 11, design: .monospaced)).foregroundColor(dim)
            Spacer()
            Text(value).font(.system(size: 13, weight: .medium, design: .monospaced)).foregroundColor(color)
        }
    }

    private var boxRows: some View {
        VStack(spacing: 4) {
            ForEach(model.listExpanded ? snap.rows : Array(snap.rows.prefix(maxRows))) { rowView($0) }
        }
    }

    /// Create requests still in flight — shown in a distinct color with live status, above
    /// the real boxes: an hourglass (a warning triangle once failed), the name, then kind and live
    /// status. Click ✕ to cancel. They persist across launches (see MeterModel).
    @ViewBuilder private var pendingRows: some View {
        ForEach(model.pending) { p in
            let c = p.failed ? redC : pend
            HStack(spacing: 6) {
                Image(systemName: p.failed ? "exclamationmark.triangle.fill" : "hourglass")
                    .font(.system(size: 11)).foregroundColor(c)
                Text(p.name)
                    .font(.system(size: 15, weight: .medium, design: .monospaced))
                    .foregroundColor(c).lineLimit(1).minimumScaleFactor(0.6).truncationMode(.head)
                Spacer(minLength: 8)
                Text(pendingKind(p)).font(.system(size: 11, design: .monospaced)).foregroundColor(p.spot ? green : amber)
                Text(p.status)
                    .font(.system(size: 11, design: .monospaced)).foregroundColor(dim)
                    .lineLimit(1).truncationMode(.middle)
                // Only the ✕ asks (as in Tauri and the alert rows): a stray row click must not.
                Text("✕").font(.system(size: 11)).foregroundColor(dim)
                    .onTapGesture { confirm = p }
            }
            .contentShape(Rectangle())
            // hoverTip (not .help): the full status/error renders AND is selectable to copy — a
            // gcloud create failure (e.g. an unsupported disk type) is otherwise truncated on the row.
            .hoverTip("\(p.name) — \(pendingKind(p)), \(p.bootGB)GB disk.\n\nStatus: \(p.status)\n\nRequested "
                  + "\(upTimeString(Date().timeIntervalSince(p.submittedAt))) ago.\n\n"
                  + "Click ✕ to \(p.failed ? "dismiss" : "cancel") this request.")
        }
    }

    /// The billing month's paid data transfer: validated dollars, then the estimate after them.
    @ViewBuilder private var transferLine: some View {
        if let s = snap.windows.transfer?.summary {
            HStack(spacing: 4) {
                Text(s.line)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(s.warn ? amber : .secondary)
                    .fixedSize(horizontal: false, vertical: true)   // a long line wraps at a space, never shrinks or cuts
                Spacer()
            }
            .hoverTip(s.tip)
        }
    }

    /// Disks bill per GB-month whether or not anything runs on them. No dollars on purpose: the
    /// Cloud Billing API may not be enabled, so a $/GB-month figure could be invented.
    @ViewBuilder private var idleDiskLine: some View {
        if !snap.idleDisks.isEmpty {
            let gb = snap.idleDisks.reduce(0) { $0 + $1.sizeGB }
            let size = gb >= 1000 ? String(format: "%.1f TB", Double(gb) / 1000) : "\(gb) GB"
            let detail = snap.idleDisks.map {
                "\($0.name) · \($0.sizeGB) GB \($0.diskType) · \($0.zone) · \(Int($0.ageDays.rounded()))d old · "
                + ($0.attachedTo.isEmpty ? "detached" : "attached to \($0.attachedTo) (not running)")
            }.joined(separator: "\n")
            HStack(spacing: 4) {
                Text("💾 \(snap.idleDisks.count) idle disk\(snap.idleDisks.count > 1 ? "s" : "") · \(size)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(amber)
                Spacer()
            }
            .hoverTip("Billing with nothing running on them — a stopped box keeps its boot disk, and "
                      + "autoDelete only fires on DELETE.\n\n\(detail)\n\nDelete them in the console "
                      + "once you are sure the data is safe.")
        }
    }

    @ViewBuilder private var alertRows: some View {
        ForEach(model.alerts) { a in
            let triggered = a.status == "triggered"
            let cheaper = a.kind == "cheaper"
            let c: Color = triggered ? green : Color(red: 0.96, green: 0.82, blue: 0.25)   // gold, green once hit
            let label = cheaper ? "cheaper watch" : "\(a.gpu)×\(a.count)"
            let kindText = cheaper ? "my boxes\(a.swap ? " · auto-swap" : "")" : "\(a.count)×\(a.gpu) · \(a.prov.rawValue)"
            let statusText = triggered ? "hit $\(String(format: "%.2f", a.hitPrice ?? 0))"
                : cheaper ? "≥ $\(String(format: "%.2f", a.margin)) cheaper · \(a.swap ? "auto-swap" : "notify")"
                : "≤ $\(String(format: "%.2f", a.targetPrice)) · \(a.action == "create" ? "auto" : "notify")"
            HStack(spacing: 6) {
                Image(systemName: "bell.fill").font(.system(size: 11)).foregroundColor(c)
                Text(label)
                    .font(.system(size: 15, weight: .medium, design: .monospaced))
                    .foregroundColor(c).lineLimit(1).minimumScaleFactor(0.6).truncationMode(.head)
                Spacer(minLength: 8)
                Text(kindText)
                    .font(.system(size: 11, design: .monospaced)).foregroundColor(cheaper ? amber : (a.spot ? green : amber))
                Text(statusText)
                    .font(.system(size: 11, design: .monospaced)).foregroundColor(dim)
                    .lineLimit(1).truncationMode(.middle)
                // Only the ✕ deletes (as in Tauri): a row click — say the first of a double-click — must not.
                Text("✕").font(.system(size: 11)).foregroundColor(dim)
                    .onTapGesture { model.cancelAlert(a.name) }
            }
            .contentShape(Rectangle())
            .hoverTip(cheaper
                  ? "Cheaper-price watch on your boxes (≥ $\(String(format: "%.2f", a.margin))/hr saving), then \(a.swap ? "auto-swap" : "notify"). Click ✕ to cancel."
                  : "Price alert: \(a.count)×\(a.gpu) \(a.prov.rawValue) when obtainable at ≤ "
                  + "$\(String(format: "%.2f", a.targetPrice))/hr, then \(a.action == "create" ? "auto-create" : "notify"). "
                  + "Click ✕ to cancel.")
        }
    }

    private func rowView(_ r: Row) -> some View {
        let u = model.utilStat.reduce(r.gpuStats)
        let low = model.alertThreshold > 0
            && MeterModel.isLow(r, stat: model.utilStat, sources: model.utilSources,
                                threshold: model.alertThreshold, countsNet: model.alertCountsNet) == true
        let closing = model.closing.contains(r.closeKey)   // being deleted — show "closing…" (takes ~a minute)
        return HStack(spacing: 6) {
            if closing { Image(systemName: "hourglass").font(.system(size: 11)).foregroundColor(pend) }
            Text(r.name)                               // name, util %, and rate on one line
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .foregroundColor(closing ? pend : (low ? redC : fg))
                .lineLimit(1).minimumScaleFactor(0.6).truncationMode(.head)  // long names clip from the START
            Spacer(minLength: 8)
            if closing {
                Text("closing…").font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundColor(pend)
            } else {
                Text("↑\(upTimeString(r.ageSeconds))")
                    .font(.system(size: 12, design: .monospaced)).foregroundColor(dim)
                utilCell("GPU", u)          // averaged over the box's cards
                utilCell("CPU", r.cpuPct)   // averaged over the box's cores
                if showNet { netCell(r) }
                if !model.note(r.name).isEmpty {
                    Text("✎").font(.system(size: 11)).foregroundColor(dim)
                }
                Text(r.estimated ? "?/hr" : rateStr(r.hr) + "/hr")
                    .font(.system(size: 14, design: .monospaced)).foregroundColor(mut)
                    .frame(minWidth: 56, alignment: .trailing)
            }
        }
        .contentShape(Rectangle())
        .hoverTip(closing ? "\(r.name) — closing (deleting the VM, ~a minute)…" : rowHelp(r))
        .onTapGesture {
            detailRow = r
            // The nonactivating panel never activates the app, and an inactive app spends its first
            // click on activating: without this the popover's buttons and note field miss input.
            NSApp.activate(ignoringOtherApps: true)
        }
        .popover(isPresented: Binding(get: { detailRow?.id == r.id },
                                      set: { if !$0 { detailRow = nil } })) {
            MachineDetailView(model: model, opened: r, dismiss: { detailRow = nil })
        }
    }

    /// One utilization figure with a tiny "GPU"/"CPU" caption above it, colored by the value.
    /// "·" when there's no reading (e.g. GPU cell on a CPU-only box, or an unreachable probe).
    private func utilCell(_ label: String, _ v: Double?) -> some View {
        VStack(spacing: 0) {
            Text(label).font(.system(size: 8, weight: .medium, design: .monospaced)).foregroundColor(dim)
            Text(v.map { "\(Int($0.rounded()))%" } ?? "·")
                .font(.system(size: 13, design: .monospaced)).foregroundColor(utilColor(v))
        }
        .frame(width: 36, alignment: .trailing)
    }

    /// The NET column shows whenever a listed box has a network reading, so GPUs idling on a download
    /// or upload read as such (hiding it while every box was quiet read as "not there").
    private var showNet: Bool { snap.rows.contains { $0.netIn != nil || $0.netOut != nil } }

    /// The faster direction in MB/s under a "NET MB/s" caption: "↓85", "↑0.1" below 10; blue from
    /// MeterModel.netBusyBps up, where it also counts as activity. "·" = no reading for this box.
    private func netCell(_ r: Row) -> some View {
        let (arrow, v) = (r.netOut ?? 0) > (r.netIn ?? 0) ? ("↑", r.netOut) : ("↓", r.netIn)
        let mb = (v ?? 0) / 1e6
        return VStack(spacing: 0) {
            Text("NET MB/s").font(.system(size: 8, weight: .medium, design: .monospaced)).foregroundColor(dim)
            Text(v == nil ? "·" : arrow + (mb < 10 ? String(format: "%.1f", mb) : "\(Int(mb.rounded()))"))
                .font(.system(size: 13, design: .monospaced))
                .foregroundColor((v ?? 0) >= MeterModel.netBusyBps ? .accentColor : dim)
        }
        .frame(width: 44, alignment: .trailing)
    }

    /// Utilization → the shared red→amber→green gradient (MeterModel.utilRGB). The alert state
    /// still shows via the row's red name/border.
    private func utilColor(_ u: Double?) -> Color {
        guard let u else { return dim }
        let c = MeterModel.utilRGB(u)
        return Color(red: c.r, green: c.g, blue: c.b)
    }

    /// A reading as a traffic light for the Team and machine-detail tables: ≥ 50 % green, ≥ 15 %
    /// orange, else red; `none` without one.
    static func utilTint(_ u: Double?, none: Color) -> Color {
        guard let u else { return none }
        return u >= 50 ? .green : (u >= 15 ? .orange : .red)
    }

    private func rowHelp(_ r: Row) -> String {
        // Quote every reading the alert judges on, so a red row explains itself; the GPU aggregate only
        // when a GPU reading is among them.
        let readings = MeterModel.readings(r, stat: model.utilStat, sources: model.utilSources)
        let util = readings.isEmpty ? "hardware util pending"
            : MeterModel.utilText(r, stat: model.utilStat, sources: model.utilSources)
              + (readings.contains { $0.name == "GPU" } ? " (\(model.utilStat.label.lowercased()) GPU)" : "")
        let note = model.note(r.name).isEmpty ? "" : "  “\(model.note(r.name))”"
        let price = r.estimated ? "unpriced (set it in Settings → Manual pricing)" : rateStr(r.hr) + "/hr"
        return "\(r.name) · \(r.label) · \(r.region) · \(r.prov) · up \(upTimeString(r.ageSeconds)) · "
            + "\(price) · \(util)" + netHelp(r) + ". Click for detail." + note
    }

    /// " · network ↓0.02 ↑2.49 MB/s" (Cloud Monitoring, 2-3 min behind); "" with no reading.
    private func netHelp(_ r: Row) -> String {
        guard r.netIn != nil || r.netOut != nil else { return "" }
        return String(format: " · network ↓%.2f ↑%.2f MB/s", (r.netIn ?? 0) / 1e6, (r.netOut ?? 0) / 1e6)
    }

    private func isAuthLike(_ err: String) -> Bool {
        let e = err.lowercased()
        return ["gcloud", "sa key", "auth", "token", "401", "403", "unauthenticated", "permission"]
            .contains(where: e.contains)
    }

    /// Hover explanation for the error/"$—" state — spells out the SA-key/gcloud auth
    /// requirement and the fix when the failure is auth-related.
    private func errorHelp(_ err: String) -> String {
        if err == GCPClient.noProjects { return "No GCP or Nebius projects to scan yet. Add them in Settings › Connection." }
        if err.hasPrefix("Nebius project") {
            return "Last poll failed: \(err)\nCheck your network and that the nebius CLI is signed in."
        }
        guard isAuthLike(err) else {
            return "Last poll failed: \(err)\nCheck your network and that gcloud is authenticated."
        }
        return """
        SA-key error — what's missing

        GCPilot needs GCP access. It tries a service-account key, then the gcloud CLI — \
        this error means neither worked.

        Fix (do ONE):
        • Install Google Cloud SDK, then run:  gcloud auth login
        • Or store a service-account key in the login keychain (see the README), or set its key file's path in Settings → GCP connection.

        Check in Terminal:  which gcloud   and   gcloud auth list
        (If gcloud is installed but not found, update GCPilot: git pull && swift/install.sh)
        """
    }

    /// Whole dollars with US grouping in every locale ($1,234), as Tauri's money().
    private func money(_ v: Double) -> String { "$" + Int(v.rounded()).formatted(.number.locale(Locale(identifier: "en_US"))) }
    /// $/hr with cents (accurate, not rounded to whole dollars).
    private func rateStr(_ v: Double) -> String { String(format: "$%.2f", v) }

    /// Accrued windows: dollars normally, GPU-hours when billing failed.
    private func fmtWindow(_ v: Double) -> String { snap.windows.billingFailed ? gpuHours(v) : money(v) }
    private func gpuHours(_ h: Double) -> String {
        h >= 1000 ? String(format: "%.1fk GPU·h", h / 1000) : "\(Int(h.rounded())) GPU·h"
    }

    private var gcpilotTitle: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            // G, C and Pilot carry the gradient and the letters between them are faint: it reads GCPilot.
            (Text("G") + Text("PU ").foregroundColor(faint(1.0 / 6)) + Text("C")
                + Text("loud ").foregroundColor(faint(0.5)) + Text("Pilot"))
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .tracking(1)
                .foregroundStyle(
                    LinearGradient(colors: [amber, green], startPoint: .leading, endPoint: .trailing)
                        .opacity(0.75))   // 0.75 here and 0.25 faint average the old half-alpha
        }
        // Nothing in this row truncates or wraps: beside a long status (12 PROJECTS FAILED) the title
        // shrinks a little instead. Its height stays fixed: a shrinkable text also shrinks to a short
        // height offer, and the panel takes its height from this content, so the two looped (measured
        // at 100% CPU). The version lives in this tip and in Settings.
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
        .hoverTip("GCPilot v\(Config.version)\(Settings.orgName.isEmpty ? "" : " · \(Settings.orgName)") — live GPU "
              + "spend & utilization on GCP and Nebius. Right-click for the menu; check for updates in Settings.")
    }

    /// The title gradient's color at `t` of the way from amber to green, faint.
    private func faint(_ t: CGFloat) -> Color {
        Color(NSColor(amber).blended(withFraction: t, of: NSColor(green)) ?? NSColor(amber)).opacity(0.25)
    }
}

/// A hover tooltip that works on the nonactivating floating panel: SwiftUI `.help()` / NSView
/// tooltips don't render in an inactive app, and this one normally is. An `.applicationDefined`
/// NSPopover, so it NEVER intercepts a click on its anchor (a transient one makes AppKit eat that
/// click to dismiss itself): it installs no outside-click monitor, show/hide is ours via hover, and
/// clicks pass straight to the control (as the Tauri tip's `pointer-events: none`).
private struct HoverTip: ViewModifier {
    let text: String
    @State private var onTrigger = false   // pointer over the anchor
    @State private var onTip = false       // pointer over the tip itself (so you can move in to read/copy)
    @State private var visible = false
    @State private var token = 0
    /// Crossing the gap between anchor and tip un-hovers both for a moment. Without this grace the
    /// tip vanished the instant the pointer moved, so its Copy button could never be reached.
    private static let grace: TimeInterval = 0.4
    /// A pointer crossing the widget shouldn't light up every tip it passes: only one that stays.
    /// Same wait as the Tauri widget's TIP_DELAY.
    private static let showDelay: TimeInterval = 0.8

    func body(content: Content) -> some View {
        content
            .onHover { onTrigger = $0; settle() }
            // Dual tracking: stay open while the pointer is over the anchor OR the tip, so text
            // inside the tip is selectable/copyable without it closing as you move to it.
            .background(TipAnchor(text: text, show: visible, onTipHover: { onTip = $0; settle() }))
    }

    private func settle() {
        token += 1
        let mine = token
        if onTrigger || onTip {
            if visible { return }        // already open — the pointer is just crossing to the tip
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.showDelay) {
                guard token == mine, onTrigger || onTip else { return }   // moved on before it was due
                visible = true
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.grace) {
            guard token == mine, !onTrigger, !onTip else { return }   // a newer hover owns the tip
            visible = false
        }
    }
}

/// The tip's contents: the text, plus the Copy button that is the only way to get it out (the
/// panel closes on mouse-move, and ⌘C needs a key window this borderless panel never becomes).
private struct TipContent: View {
    let text: String
    let onHover: (Bool) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text).font(.system(size: 11))
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            CopyButton(text: text, help: "Copy this text").font(.system(size: 10)).buttonStyle(.borderless)
        }
        .padding(12)
        .frame(width: 320, alignment: .leading)
        .onHover(perform: onHover)
    }
}

private struct TipAnchor: NSViewRepresentable {
    let text: String
    let show: Bool
    let onTipHover: (Bool) -> Void
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ v: NSView, context: Context) {
        let pop = context.coordinator.pop
        if show, !pop.isShown, v.window != nil {
            // A popover on the non-key widget: its ⧉ needs first mouse too (FirstMouseHostingView).
            let host = NSViewController()
            host.view = FirstMouseHostingView(rootView: TipContent(text: text, onHover: onTipHover))
            host.view.layoutSubtreeIfNeeded()
            pop.contentViewController = host
            pop.contentSize = host.view.fittingSize
            pop.show(relativeTo: v.bounds, of: v, preferredEdge: .maxY)
        } else if !show, pop.isShown {
            pop.performClose(nil)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator {
        // applicationDefined = no outside-click monitor, so the tip never eats a click on its
        // anchor, while still taking a text selection inside it.
        let pop: NSPopover = {
            let p = NSPopover(); p.behavior = .applicationDefined; p.animates = false; return p
        }()
    }
}

extension View { func hoverTip(_ text: String) -> some View { modifier(HoverTip(text: text)) } }
