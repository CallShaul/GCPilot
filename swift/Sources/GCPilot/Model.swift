import Foundation
import Combine
import AppKit   // NSSound for price-alert notifications

/// LocalizedError so `localizedDescription` is the message: without it every AppError reached the
/// widget as "The operation couldn't be completed. (GCPilot.AppError error 1.)".
struct AppError: LocalizedError, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
    var errorDescription: String? { description }
}

/// Content geometry. The view lays out responsively at the real width; the window
/// height is pinned to this so nothing clips while the width stays user-resizable.
enum MeterLayout {
    static let maxRows = 6
    static let rowH: CGFloat = 24
    static let rowsCap: CGFloat = 600      // expanded list scrolls beyond this (~25 machines fit first)
    static let baselineWidth: CGFloat = 380   // font/layout reference: scale = width / baseline
    static let defaultWidth: CGFloat = 300     // initial width — below baseline so it starts compact
    static let minWidth: CGFloat = 180         // corner-drag lower bound
    static let maxWidth: CGFloat = 900         // corner-drag upper bound
    /// The panel's height until MeterView first reports its measured one (MeterHeightKey).
    static let seedHeight: CGFloat = 155

    /// Window content size for a view's fitting size on a given screen. Floors the height so a
    /// not-yet-populated view (Team measures ~47pt before its rows load) can't open as a sliver,
    /// and clamps both axes so a tall view opens on-screen instead of off it.
    static func fitted(content: CGSize, screen: CGSize) -> CGSize {
        CGSize(width: min(content.width, screen.width - 40),
               height: min(max(content.height, 200), screen.height - 60))
    }

    /// Where a window at `f` goes to be fully visible: onto the screen area it overlaps most, moved as
    /// little as it takes (one bigger than the area keeps its top-left corner on it); nil when it is on
    /// none, its display unplugged or moved. AppKit coordinates (y is the bottom edge). Tauri's on_screen.
    static func onScreen(_ f: CGRect, areas: [CGRect]) -> CGPoint? {
        let overlap = { (a: CGRect) -> CGFloat in let i = a.intersection(f); return i.isNull ? 0 : i.width * i.height }
        guard let a = areas.max(by: { overlap($0) < overlap($1) }), overlap(a) > 0 else { return nil }
        return CGPoint(x: max(a.minX, min(f.minX, a.maxX - f.width)), y: min(a.maxY - f.height, max(f.minY, a.minY)))
    }
}

/// pth percentile of a series (0–100). Used for the advisor's usage "floor".
func percentile(_ xs: [Double], _ p: Double) -> Double {
    let s = xs.sorted()
    guard !s.isEmpty else { return 0 }
    return s[max(0, min(s.count - 1, Int(p / 100 * Double(s.count - 1))))]
}

/// Human uptime string: "3.4h" under 2 days, "5d 3h" beyond.
func upTimeString(_ seconds: Double) -> String {
    let h = seconds / 3600
    if h < 48 { return String(format: "%.1fh", h) }
    return "\(Int(h) / 24)d \(Int(h) % 24)h"
}

struct Row: Identifiable {
    let id: String          // GCE instance id (unique per box)
    let name: String        // GCE instance name
    let label: String       // GPU config, e.g. "8×H100"
    var machineType = ""    // e.g. a3-highgpu-8g — for cloning
    let region: String
    let spot: Bool          // true for SPOT (and FLEX_START) boxes
    let hr: Double
    let gpus: Int
    var estimated = false   // true when nothing prices it: shown "$?/hr" (hr is 0)
    var project = ""
    var ip = ""             // external/public IP, if the box has one
    var zone = ""           // full zone, for SSH detail
    var ageSeconds: Double = 0     // uptime — used as the plot's "Max" range
    var gpuStats: [GPUStat] = []   // live per-GPU telemetry
    var netIn: Double?             // network bytes/s in (download) and out (upload), Cloud Monitoring
    var netOut: Double?
    var cpuPct: Double?            // whole-box CPU utilization (load/cores), from the SSH probe
    var dws = false                // FLEX_START: priced as spot, but a swap must never recreate it as spot
    var capped = false             // a run-time cap (maxRunDuration / terminationTime): a swap's replacement would have none
    var prov: String { dws ? "dws" : spot ? "spot" : "on-demand" }
}

extension Row {
    /// What the box is, for the ready banner: "8×H200", or "64 cores CPU" from the machine type
    /// (n2-highmem-64, n2-custom-8-32768). A shared-core type (e2-medium) says just "CPU".
    var hardware: String {
        if gpus > 0 { return label.hasSuffix(" od") ? String(label.dropLast(3)) : label }
        let t = machineType.split(separator: "-")
        let i = t.firstIndex(of: "custom").map { $0 + 1 } ?? t.count - 1
        return t.indices.contains(i) ? Int(t[i]).map { "\($0) cores CPU" } ?? "CPU" : "CPU"
    }
    /// How every banner names a box: "gpu-box-1 (8×H100)".
    var tag: String { "\(name) (\(hardware))" }
    /// One box: a name is unique only per zone and project, so a twin elsewhere is another box. Keys the
    /// "closing…" marks. Tauri's close_key.
    var closeKey: String { "\(project)/\(zone)/\(name)" }
    /// This box's row in `rows` (a preempted and rebuilt spot box comes back with a new instance id,
    /// machine type, IP and rate), else itself.
    func live(in rows: [Row]) -> Row { rows.first { $0.closeKey == closeKey } ?? self }
}


/// Best-effort username from a box name: first token that isn't a run-id hash,
/// a shape (h100/8g/a100…), or infra noise (sky/mig/head…).
func userOf(_ name: String) -> String {
    let toks = name.lowercased().split(separator: "-").map(String.init)
    func noise(_ t: String) -> Bool {
        if ["sky", "mig", "vm", "instance", "group", "head", "compute", "worker", "default"].contains(t) { return true }
        // run-id hash: 6+ hex chars, or 4+ with a digit (SkyPilot's sky-3f9a-…)
        if t.count >= 6 || (t.count >= 4 && t.contains(where: \.isNumber)), t.allSatisfy(\.isHexDigit) { return true }
        if isShape(t) { return true }
        if t.allSatisfy(\.isNumber) { return true }
        return false
    }
    return toks.first { !noise($0) } ?? toks.first ?? name
}

/// A machine shape token (h100, gb200, l4, h200x8, 8g, 80gb), not a handle with digits (bob2, user01).
/// Tauri's windows::is_shape.
func isShape(_ t: String) -> Bool {
    t.range(of: #"^([a-z]{1,2}\d+(x\d+)?|\d+[a-z]{1,2})$"#, options: .regularExpression) != nil
}

/// `s` in GCE name characters: lowercase ASCII letters and digits, runs of anything else as one '-',
/// none at either end. The identifier is kept this way, so it matches the names Add machine builds
/// from it ("Alice.Smith" → "alice-smith"). Tauri's settings::gce_chars.
func gceChars(_ s: String) -> String {
    let mapped = s.lowercased().unicodeScalars.map { ("a"..."z").contains($0) || ("0"..."9").contains($0) ? Character($0) : "-" }
    return String(mapped).split(separator: "-").joined(separator: "-")
}

/// Per-user accrued spend over a window (for the weekly/monthly leaderboard).
struct UserSpend: Identifiable { let user: String; let spend: Double; var id: String { user } }

/// One Committed-Use-Discount recommendation (advisory only — never purchases).
struct CUDRec: Identifiable {
    let gpu: String, region: String
    let workload: String            // "steady on-demand" | "bursty / spot"
    let onDemandFloorGPUs: Double    // almost-always-on on-demand GPUs (the commit candidate)
    let recommend: String            // "Resource CUD 1yr" | "none"
    let monthlySavings: Double
    let worstCaseLiability: Double    // full-term commitment cost if usage drops to zero
    let confidence: String           // high | medium | low
    let rationale: String
    var id: String { "\(gpu)-\(region)" }
}

struct AdvisorReport {
    var recs: [CUDRec] = []
    var totalMonthlySavings = 0.0
    var caveats: [String] = []
}

/// A create-machine request in flight. Persisted (survives app exit/crash) so a spot box
/// that can take hours isn't a ghost the user can't see or cancel. Keyed by instance name.
struct PendingBox: Codable, Identifiable {
    let name: String
    let gpu: String
    let count: Int
    let spot: Bool
    let scope: String       // Provision.Scope rawValue, for resume
    let bootGB: Int
    var status: String      // live progress text ("requesting…", "creating in us-central1…", "failed…")
    var failed: Bool = false
    let submittedAt: Date
    var region: String? = nil   // pre-multi-select single pin; still read so saved requests resume
    var regions: [String]? = nil   // pinned regions (cheapest first); nil/empty = walk the whole area
    /// The regions this request may try — the multi-select pin, or an older saved single one.
    var pinned: [String] { regions ?? region.map { [$0] } ?? [] }
    var swapClose: SwapClose? = nil   // price-swap: the pricier box to delete once THIS one is running
    var runHours: Int? = nil          // "Run for" cap (--max-run-duration); nil/0 = no cap
    var id: String { key }
    /// Name + pricing model: a request is fulfilled only by a running box of the same name AND model
    /// (reconcilePending). createMachine keeps names unique among requests.
    var key: String { pendingKey(name, spot) }
}

/// The in-flight identity for a request: name + pricing-model. One definition so the convention
/// can't drift between PendingBox.key and reconcilePending (which builds it from live rows).
func pendingKey(_ name: String, _ spot: Bool) -> String { "\(name)#\(spot ? "spot" : "od")" }

/// The pricier box a swap-created pending box should replace — deleted only once its replacement
/// is confirmed running (reconcilePending), so a swap never loses the old box before its cheaper one.
struct SwapClose: Codable { let name: String; let zone: String; let project: String }

/// A price alert: watch a GPU config for a region that is BOTH ≤ a target $/hr AND obtainable,
/// then notify (sound + popup) or auto-create. Persisted so a long watch survives restarts.
struct PriceAlert: Codable, Identifiable {
    let name: String            // unique id + label
    var kind: String = "target" // "target" (watch a config for a target $/hr) | "cheaper" (watch my boxes)
    let gpu: String
    let count: Int
    let spot: Bool
    var prov: Provisioning { spot ? .spot : .onDemand }
    let scope: String           // Provision.Scope rawValue
    let targetPrice: Double
    var margin: Double = 0       // cheaper: fire when one of my boxes could be ≥ this many $/hr cheaper
    var swap: Bool = false       // cheaper: auto-create the cheaper box + delete the pricier once it's up
    let action: String          // "notify" | "create"
    var bootGB: Int = 500       // boot-disk size for the auto-created box (create action only)
    var status: String = "watching"   // "watching" | "triggered"
    var lastChecked: Date = .distantPast
    var hitPrice: Double? = nil
    var id: String { name }
}

enum LeaderPeriod: String, CaseIterable, Identifiable {
    case week = "Weekly", month = "Monthly", half = "6-month", year = "Yearly"
    var id: String { rawValue }
    var hours: Double { switch self { case .week: 168; case .month: 730; case .half: 4380; case .year: 8760 } }
}

struct Snapshot {
    var rows: [Row] = []
    var gpus = 0
    var hr = 0.0
    var windows = Windows()            // the slow pass's accrued windows, carried onto every live one
    var idleDisks: [IdleDisk] = []     // disks billing with nothing running on them
    var projectErrors: [String] = []   // "project X: reason" for each project that failed to list
    var allRows: [Row] = []            // every org GPU box (for the team view)
    var error: String? = nil

    init() {}
    init(error: String) { self.error = error }

    static let connecting = Snapshot(error: "connecting…")
    static func failure(_ m: String) -> Snapshot { Snapshot(error: m) }
    /// An error on screen that is an outage. "connecting…" is the launch screen, not one: counted as
    /// one, a single failed first pass put GCP OFFLINE up at once, with no second chance.
    var offline: Bool { error != nil && error != Snapshot.connecting.error }
}

/// A disk that keeps billing while no running box uses it. A spot preemption with termination
/// action STOP leaves the box TERMINATED and the boot disk ATTACHED — `autoDelete` only fires on
/// instance DELETE — so it never looks stray in a disks-list sweep, and can bill that way for weeks.
struct IdleDisk {
    let name: String, zone: String, diskType: String, attachedTo: String
    let sizeGB: Int, ageDays: Double
}

/// One box's lifespan (your boxes only) — the raw data behind the usage-over-time plot.
struct CostInterval { let start: Date; let end: Date; let rate: Double; let gpus: Int }

struct UsagePoint: Identifiable { let t: Date; let v: Double; var id: Date { t } }

/// The usage plot over the last `hours`: for each of 200 buckets, the mean Σ rate ($/hr), or Σ gpus, of
/// `ivs`, weighted by how much of the bucket each covers, so a box shorter than a bucket still counts. A
/// point holds its bucket (stepEnd); a closing one at `now` holds the last instead of dropping to 0.
/// Tauri's usage-plot.js series().
func usageSeries(_ ivs: [CostInterval], hours: Double, gpus: Bool, now: Date) -> [UsagePoint] {
    let span = hours * 3600, n = 200, step = span / Double(n), start = now.addingTimeInterval(-span)
    let buckets = (0..<n).map { i in
        let t = start.addingTimeInterval(Double(i) * step), e = t.addingTimeInterval(step)
        return UsagePoint(t: t, v: ivs.reduce(0.0) { acc, iv in
            acc + (gpus ? Double(iv.gpus) : iv.rate) * max(0, min(iv.end, e).timeIntervalSince(max(iv.start, t)))
        } / step)
    }
    return buckets + [UsagePoint(t: now, v: buckets[n - 1].v)]
}

/// Result of the slow pass: accrued cost (or GPU-hours, if billing failed) per window +
/// the per-user leaderboard.
struct Windows {
    var day = 0.0, week = 0.0, month = 0.0, half = 0.0, year = 0.0
    var spendBoard: [LeaderPeriod: [UserSpend]] = [:]   // per-user spend/usage, per window
    /// The required BigQuery billing export failed: the windows are GPU-hours, never reconstructed
    /// estimates passed off as exact dollars.
    var billingFailed = false
    var costIncomplete = false          // audit-log access denied → history undercounts
    var costIntervals: [CostInterval] = []   // your boxes' raw lifespans, for the usage plot
    var transfer: Transfer?             // the billing month's paid data transfer: estimated, then validated
}

@MainActor
final class MeterModel: ObservableObject {
    @Published var snapshot = Snapshot.connecting
    // Copies of settings-file values (defaults until loadFileSettings reads the file).
    @Published var refresh = Config.defaultRefresh
    @Published var keepOnTop = true
    @Published var trayMode = false        // widget hidden; the menu-bar icon is the whole UI
    @Published var widgetOpacity = 1.0    // widget window transparency (0.3–1.0), persisted
    @Published var nameFilter = ""        // machine-name identifier, in GCE name characters; "" = every box
    @Published var watchList: [String] = []   // extra IPs/names always shown, even if not "mine"
    @Published var utilStat = UtilStat.average         // reduce a box's GPUs to one % for display/alert
    @Published var utilSources = UtilSources.both      // which hardware readings the alert judges on
    @Published var alertCountsNet = true               // a box moving data isn't idle (MeterModel.isLow)
    @Published var alertThreshold = 50.0   // %, 0 = alerts off
    @Published var alertDurationMin = 5    // must stay below threshold this long to fire

    // Idle auto-close (opt-in, destructive): deletes a box idle below its own threshold.
    @Published var autoCloseEnabled = false
    @Published var autoCloseThreshold = 10.0
    @Published var autoCloseDurationMin = 30

    @Published var accruedSpendOn = false  // show the accrued-spend grid section (off by default)
    @Published var leaderboardOn = false   // show the monthly-spend-per-user leaderboard (off by default)
    @Published var leaderboardN = 5
    @Published var leaderPeriod = LeaderPeriod.month
    @Published var notifyOn = true         // preemption / box-ready banners
    @Published var listExpanded = true     // start showing ALL machines (window auto-fits them); user can collapse
    @Published var leaderExpanded = false  // leaderboard starts collapsed; button expands it
    @Published var gridExpanded = false    // accrued-spend grid collapsed by default; expandable

    @Published var status = ""             // phase text shown on the connecting screen
    /// A pass outlived `pollDeadline`, so what's on screen is older than one refresh. Surfaced by
    /// the status pill: numbers that stopped moving must never look live.
    @Published var stale = false
    /// No windows pass has landed yet (show "…", never a $0 nothing computed), as Tauri's history_loaded.
    /// Every winCache change is followed by a `snapshot` publish, which re-renders the views.
    var historyLoading: Bool { winCache == nil }

    /// Colored event banner (preemption = orange, box ready = green). Set by AppDelegate.
    var onNotify: ((String, NotifyKind) -> Void)?
    enum NotifyKind { case ready, preempt }
    /// Sign-in banner (orange, Sign in button): a cloud's sign-in ran out (detectSignIn), and its end.
    /// Set by AppDelegate.
    var onSignIn: ((SignIn, String) -> Void)?
    var onSignInCleared: (() -> Void)?
    enum SignIn { case gcp, nebius }

    /// Live per-GPU detail for the open box popover (refreshed on its own timer).
    @Published var detail: [GPUStat] = []
    @Published var detailSys: SysStat?     // box-level CPU/RAM/disk
    @Published var detailGPUError: String? // nvidia-smi's complaint when the box answers but its GPUs don't
    @Published var detailTick = 0          // bumps each detail refresh so the plot re-queries

    /// Set by AppDelegate to surface a low-utilization alert (on-screen banner + sound).
    var onAlert: ((String) -> Void)?

    /// Set by AppDelegate: an idle box's auto-close countdown ran out and it is deleted now — the red
    /// banner and sound an auto-close always had.
    var onAutoClose: ((String) -> Void)?

    /// Set by AppDelegate: the running auto-close countdowns changed (one started, was cancelled, ran
    /// out or stopped). Each gets a banner with its live m:ss and Cancel; [] hides them.
    var onCountdowns: (([CloseCountdown]) -> Void)?
    /// An auto-close countdown as its banner shows it: `text` takes the seconds left to the delete.
    struct CloseCountdown { let id: String; let until: Date; let text: (TimeInterval) -> String }

    /// Set by AppDelegate: a price event (a hit, an auto-create, a swap) — a green banner, no sound
    /// of its own (the caller played Glass), as Tauri's "price" toast.
    var onPrice: ((String) -> Void)?

    /// Set by AppDelegate: every box that had a low-util banner is back at/above threshold — dismiss it.
    var onAlertsCleared: (() -> Void)?

    /// Set by AppDelegate: a newer GCPilot version exists in the repo — show the update popup.
    /// Carries the latest version string.
    var onUpdateAvailable: ((String) -> Void)?

    /// Set by AppDelegate to apply the widget-window opacity live when the Settings slider moves.
    var onWidgetOpacity: ((Double) -> Void)?

    /// Set by AppDelegate: keepOnTop or trayMode changed in the file (the other app, or a hand-edit).
    var onWindowSettings: (() -> Void)?

    /// Set by AppDelegate: open the Settings window (the no-projects state's button).
    var onOpenSettings: (() -> Void)?

    /// Set by AppDelegate: a positive "cheaper option found" banner (green) with a Request action
    /// that runs the swap on demand. The closure performs the swap when the user taps Request.
    var onCheaperFound: ((_ message: String, _ request: @escaping () -> Void) -> Void)?

    /// True until the user has ever saved an identifier — triggers the first-run prompt.
    let isFirstRun: Bool

    private var timer: Timer?
    private var updateTimer: Timer?
    private var detailTimer: Timer?
    private var detailBox: Row?
    private var freshStats: [String: (stats: [GPUStat], sys: SysStat?, at: Date)] = [:]   // real-time SSH GPU+CPU util per box id (short-lived)
    private var probeFailedAt: [String: Date] = [:]   // box id → its last failed SSH probe (see probeDue)
    private var probeHistory: [String: [(at: Date, v: [GPUStat])]] = [:] // locally-sampled SSH util, for boxes GCP has no Monitoring history for
    private var sysHistory: [String: [(at: Date, v: SysStat)]] = [:]     // locally-sampled CPU/RAM — GCP publishes no series for either
    private var belowSince: [String: Date] = [:]   // box id -> when it first went below threshold
    private var fired: Set<String> = []            // boxes already alerted this low episode

    // Add-machine menu caches: reopening the menu re-fetched prices, obtainability and 30-day
    // preemption for every region (dozens of gcloud calls) each time. Cache them briefly so a
    // reopen within the TTL is instant; keyed so a different GPU/count/spot/scope re-fetches.
    static let addMenuTTL: TimeInterval = 60
    private var offeredZonesCache: [String: (v: [String], at: Date)] = [:]                    // mt|accelerator
    private var regionPricesCache: [String: (v: [(region: String, hr: Double?)], at: Date)] = [:]  // gpu|count|spot|scope|zones
    private var availabilityCache: [String: (v: Provisioner.Availability, at: Date)] = [:]  // gpu|count|prov|region
    private var closeBelowSince: [String: Date] = [:]   // auto-close idle tracking
    private var closeFired: Set<String> = []
    private var countdowns: [String: CloseCountdown] = [:]   // box id -> its auto-close countdown
    /// Seconds an auto-close banner counts down before the delete, for a Cancel. Tauri's AUTO_CLOSE_COUNTDOWN.
    nonisolated static let autoCloseCountdown: TimeInterval = 120
    /// id -> name last poll (preemption/ready detection); nil = not baselined yet (see boxEvents).
    private var knownBoxes: [String: String]?
    /// What the box list depends on besides the identifier (projects, watch list): a change
    /// re-baselines knownBoxes, as Tauri's settings_changed does.
    private var boxScope: [String] = []
    private var historyInputs = ""                  // Settings.historyInputs as last applied
    private var winCache: Windows?
    private var winAt: Date?                        // last audit-window computation
    /// Bumped wherever winCache is reset: a recompute begun under the settings before is dropped.
    private var winGen = 0
    /// Consecutive polls each absent box has been missing for (see boxEvents).
    private var misses: [String: Int] = [:]
    private var polling = false
    private var pollGen = 0                   // the pass that owns `polling`; an abandoned one's answer is dropped
    private var pollStartedAt = Date.distantPast
    private var repoll = false                // a refresh asked for mid-pass: it runs when the pass ends
    /// Longest the live pass (box list, GPU metrics, idle disks — each bounded) may take. Past this
    /// it is wedged: abandoned rather than waited on, and the rows read STALE until a pass comes back.
    static let pollDeadline: TimeInterval = 150
    private var checkingAlerts = false        // the price-alert check runs beside the polls, one at a time…
    private var computingWindows = false      // …and so does the windows recompute
    /// Consecutive failed passes: one failure keeps the last numbers, a second reports the outage.
    private var failStreak = 0
    /// Pure, so the tolerance is checkable without a network (see selfcheck.sh).
    nonisolated static func reportOffline(failStreak: Int, alreadyOffline: Bool) -> Bool {
        alreadyOffline || failStreak >= 2
    }
    private let client = GCPClient()

    init() {
        Settings.migrate()
        let ud = UserDefaults.standard   // app state
        isFirstRun = SettingsFile.shared.object(forKey: Config.nameFilterKey) == nil
        boxNotes = ud.dictionary(forKey: "boxNotes") as? [String: String] ?? [:]
        if let data = ud.data(forKey: "pendingBoxes"),
           let p = try? JSONDecoder().decode([PendingBox].self, from: data) { pending = p }
        if let data = ud.data(forKey: "priceAlerts"),
           let a = try? JSONDecoder().decode([PriceAlert].self, from: data) { alerts = a }
        loadFileSettings()
    }

    /// Assign only a changed value: every @Published write re-renders, and a change is what the
    /// caller acts on.
    private func update<T: Equatable>(_ kp: ReferenceWritableKeyPath<MeterModel, T>, _ v: T) -> Bool {
        guard self[keyPath: kp] != v else { return false }
        self[keyPath: kp] = v
        return true
    }

    /// The settings this model keeps a copy of, read from the file: at launch, at every poll (the
    /// other app or a hand-edit may have changed them, as Tauri re-reads per poll) and after a Save.
    /// What changed resets what depends on it; before start() there is nothing to reset.
    func loadFileSettings() {
        let d = SettingsFile.shared, started = timer != nil
        // A hand-edited interval under 5 s reads as 5 (both apps).
        if update(\.refresh, max(5, d.object(forKey: "refresh") as? Int ?? Config.defaultRefresh)), started { schedule() }
        let top = update(\.keepOnTop, d.object(forKey: "keepOnTop") as? Bool ?? true)
        let tray = update(\.trayMode, d.object(forKey: "trayMode") as? Bool ?? false)
        if top || tray { onWindowSettings?() }
        if update(\.widgetOpacity, Settings.widgetOpacity) { onWidgetOpacity?(widgetOpacity) }
        if update(\.nameFilter, gceChars(d.string(forKey: Config.nameFilterKey) ?? "")), started {
            winCache = nil; winAt = nil; winGen += 1      // history depends on the identifier
            // Boxes appear/disappear by design: re-baseline so that churn fires no ready / gone
            // banners, and drop the old filter's numbers now rather than when the new ones load.
            knownBoxes = nil; misses = [:]
            snapshot = Snapshot()
        }
        _ = update(\.watchList, Settings.watchList)
        // A new project or watch list makes boxes appear/disappear by design: no ready / gone banners.
        if update(\.boxScope, Settings.projectIDs + Settings.nebiusProjects.map { "\($0.region)=\($0.project)" } + ["\u{0}"] + Settings.watchList + ["\(Settings.gpuOnly)"]), started {
            knownBoxes = nil; misses = [:]
        }
        if update(\.historyInputs, Settings.historyInputs), started { winCache = nil; winAt = nil; winGen += 1 }
        let a = [update(\.utilStat, UtilStat(rawValue: d.string(forKey: "utilStat") ?? "") ?? .average),
                 update(\.utilSources, UtilSources(rawValue: d.string(forKey: "utilSources") ?? "") ?? .both),
                 update(\.alertCountsNet, d.object(forKey: "alertCountsNet") as? Bool ?? true),
                 update(\.alertThreshold, max(0, min(100, d.object(forKey: "alertThreshold") as? Double ?? 50))),
                 update(\.alertDurationMin, max(1, d.object(forKey: "alertDurationMin") as? Int ?? 5))]
        if a.contains(true) { belowSince.removeAll(); fired.removeAll() }   // re-evaluate under the new rule
        let c = [update(\.autoCloseEnabled, d.object(forKey: "autoCloseEnabled") as? Bool ?? false),
                 update(\.autoCloseThreshold, max(0, min(100, d.object(forKey: "autoCloseThreshold") as? Double ?? 10))),
                 update(\.autoCloseDurationMin, max(1, d.object(forKey: "autoCloseDurationMin") as? Int ?? 30))]
        // A new rule (auto-close off included) stops every countdown: none deletes under the old one.
        if c.contains(true) { closeBelowSince.removeAll(); closeFired.removeAll(); stepCountdowns(idle: [], now: Date()) }
        _ = update(\.accruedSpendOn, d.object(forKey: "accruedSpendOn") as? Bool ?? false)
        _ = update(\.leaderboardOn, d.object(forKey: "leaderboardOn") as? Bool ?? false)
        _ = update(\.leaderboardN, max(1, min(10, d.object(forKey: "leaderboardN") as? Int ?? 5)))
        _ = update(\.leaderPeriod, LeaderPeriod(rawValue: d.string(forKey: "leaderPeriod") ?? "") ?? .month)
        _ = update(\.notifyOn, d.object(forKey: "notifyOn") as? Bool ?? true)
    }

    /// A Save (or Load…) the settings file refused: it won't read or parse, or can't be written. Tauri's NOT_SAVED.
    static let notSaved = "not saved: the settings file can't be read as JSON or can't be written — check it"

    /// The Settings window's Save: only the fields the user changed, so an untouched one never
    /// reverts what the other app wrote meanwhile (settings.js sends the same diff). Strings are
    /// trimmed; the Slack webhook goes to the keychain, never the file.
    func applySettings(_ changed: [String: Any]) {
        var file = changed.mapValues { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? $0 }
        if let hook = file.removeValue(forKey: "slackWebhook") as? String, !Keychain.set("slackWebhook", hook) {
            provisionStatus = "not saved: the Slack webhook could not be stored in the keychain"
        }
        file = withoutKeys(file)
        guard !file.isEmpty else { return }
        if !SettingsFile.shared.merge(Settings.routeToProfile(file)) { provisionStatus = Self.notSaved }
        loadFileSettings()   // what changed resets what depends on it (the history among it)
        refreshNow()
    }

    /// Every Save and Load… goes through this: `changes` without the values that hold a key
    /// (Settings.holdsKey), a secret a plain file must not keep, said once (the README has the keychain
    /// way). Tauri's drop_keys.
    func withoutKeys(_ changes: [String: Any]) -> [String: Any] {
        let kept = changes.filter { !Settings.holdsKey($0.key, $0.value) }
        if kept.count < changes.count {
            provisionStatus = "not saved: that is a key, not a path to one — keep keys in the OS keychain"
        }
        return kept
    }

    // MARK: box notes (persisted per box name)
    @Published var boxNotes: [String: String] = [:]
    func note(_ name: String) -> String { boxNotes[name] ?? "" }
    func setNote(_ name: String, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { boxNotes[name] = nil } else { boxNotes[name] = t }
        UserDefaults.standard.set(boxNotes, forKey: "boxNotes")
    }

    /// Widget-window opacity: persist and apply live (AppDelegate sets the panel's alpha).
    func setWidgetOpacity(_ v: Double) {
        let c = min(1.0, max(0.3, v))
        widgetOpacity = c
        Settings.setWidgetOpacity(c)
        onWidgetOpacity?(c)
    }

    /// Watch list: follow a box by IP or name substring even when it isn't "mine". Persisted; a
    /// refresh re-applies the filter (GCPClient reads Settings.watchList) so it shows/hides at once.
    /// Both start from the file, so an entry the other app added meanwhile is kept.
    func addWatch(_ s: String) {
        let e = s.trimmingCharacters(in: .whitespacesAndNewlines)
        watchList = Settings.watchList
        guard !e.isEmpty, !watchList.contains(e) else { return }
        watchList.append(e)
        SettingsFile.shared.set(watchList, forKey: "watchList")
        refreshNow()
    }
    func removeWatch(_ s: String) {
        watchList = Settings.watchList.filter { $0 != s }
        SettingsFile.shared.set(watchList, forKey: "watchList")
        refreshNow()
    }
    /// Watch-list entries this row matches (by name or IP). Empty = not followed via the watch list.
    func watchMatches(_ row: Row) -> [String] { Settings.watchMatches(name: row.name, ip: row.ip) }

    /// POST a line to `hook`, else the Slack Incoming Webhook in the keychain (no-op if unset). Read
    /// per post, so a webhook the other app saved is used without a restart.
    func slackPost(_ text: String, to hook: String? = nil) {
        let url = (hook ?? Keychain.get("slackWebhook") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.hasPrefix("https://"), let u = URL(string: url),
              let body = try? JSONSerialization.data(withJSONObject: ["text": text]) else { return }
        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        URLSession.shared.dataTask(with: req).resume()   // fire-and-forget
    }

    /// The leaderboard rows to show for the current period (per-user accrued spend).
    var leaderRows: [UserSpend] {
        snapshot.windows.spendBoard[leaderPeriod] ?? []
    }

    /// Whether the identifier `filter` owns box `name` — what auto-close, swaps and the SSH probe may
    /// touch: the identifier as whole dash-separated part(s) of the name ("alice" never owns
    /// malice-h100-8g), or behind the "g" machineName puts before one that starts with a digit, followed
    /// by a machine shape (h100, e2, 8g) or a GPU key (rtx-pro-6000, cpu-n2-standard), as machineName
    /// builds it: "alex" never owns alex-chen-h100-8g. Never a watch-list box (someone else's by
    /// definition), and nothing while the identifier is empty (the rows are then every box in the
    /// projects). Tauri's owns.
    nonisolated static func owns(_ name: String, _ filter: String) -> Bool {
        guard !filter.isEmpty else { return false }
        let n = name.lowercased()
        func shaped(_ rest: Substring) -> Bool {   // `rest` ends in "-"
            isShape(String(rest.prefix { $0 != "-" })) || Provision.gpus.contains { rest.hasPrefix(gceChars($0.name) + "-") }
        }
        let hay = "-" + n + "-", pat = "-" + filter + "-"
        var from = hay.startIndex
        while let r = hay.range(of: pat, range: from..<hay.endIndex) {   // every place it stands, not the first only
            if shaped(hay[r.upperBound...]) { return true }
            from = hay.index(after: r.lowerBound)
        }
        return filter.first?.isNumber == true && n.hasPrefix("g" + filter + "-") && shaped(n.dropFirst(filter.count + 2) + "-")
    }

    /// Auto-delete a box the identifier owns (owns) that stays idle below its own threshold for its
    /// duration. Opt-in and destructive — once per idle episode, after a banner that counts down
    /// `autoCloseCountdown` and whose Cancel keeps the box. Idle is the alert's
    /// own rule (isLow: the selected GPU/CPU sources, network traffic as activity): GPU use alone deleted
    /// boxes busy downloading weights or captioning through an API. A poll with no reading ends the
    /// episode — a delete needs an unbroken idle stretch, not a low reading at each end of a gap.
    private func evaluateAutoClose() {
        let now = Date()
        guard autoCloseEnabled, autoCloseThreshold > 0 else {
            closeBelowSince.removeAll(); closeFired.removeAll(); stepCountdowns(idle: [], now: now); return
        }
        let rows = snapshot.rows.filter { Self.owns($0.name, nameFilter) }
        let readings: [(id: String, low: Bool?)] = rows.map { r in
            (r.id, Self.isLow(r, stat: utilStat, sources: utilSources, threshold: autoCloseThreshold, countsNet: alertCountsNet) ?? false)
        }
        let e = Self.lowEpisodes(since: &closeBelowSince, fired: &closeFired, readings: readings,
                                 dur: TimeInterval(autoCloseDurationMin * 60), now: now)
        stepCountdowns(idle: Set(readings.filter { $0.low == true }.map(\.id)), now: now)
        let (thr, mins) = (autoCloseThreshold, autoCloseDurationMin)
        let started = rows.filter { e.fire.contains($0.id) && countdowns[$0.id] == nil }
        for r in started {
            let tag = r.tag
            countdowns[r.id] = CloseCountdown(id: r.id, until: now + Self.autoCloseCountdown) {
                Self.autoCloseText(tag, threshold: thr, minutes: mins, left: $0)
            }
        }
        guard !started.isEmpty else { return }
        NSSound(named: NSSound.Name(Config.alertSound))?.play()   // the banner asks for a decision now
        publishCountdowns()
        // The delete at 0 (a quarter second late, so the wall clock has passed it too). A poll that finds
        // the box still idle after it closes it as well; a cancelled or stopped countdown is no longer there.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.autoCloseCountdown + 0.25) { [weak self] in
            self?.stepCountdowns(idle: nil, now: Date())
        }
    }

    /// One step of the auto-close countdowns (box id -> when its delete is due). At a poll `idle` holds
    /// the boxes still idle under the current rule; between polls it is nil (nothing new is known). A
    /// countdown whose box is no longer idle (recovered, gone, or auto-close off) stops; one that is
    /// due closes. Pure, so selfcheck.sh pins it. Tauri's countdown_step.
    nonisolated static func countdownStep(_ due: [String: Date], idle: Set<String>?, now: Date) -> (close: [String], stop: [String]) {
        var close: [String] = [], stop: [String] = []
        for (id, at) in due {
            if let idle, !idle.contains(id) { stop.append(id) } else if now >= at { close.append(id) }
        }
        return (close.sorted(), stop.sorted())
    }

    /// The countdown banner's Cancel: no delete, and the box's idle time starts again from `now`, so it
    /// can be auto-closed only after another full idle duration. Pure, so selfcheck.sh pins it.
    /// Tauri's restart_idle.
    nonisolated static func restartIdle(_ id: String, since: inout [String: Date], fired: inout Set<String>, now: Date) {
        since[id] = now
        fired.remove(id)
    }

    /// The auto-close banner: with `left` (seconds to the delete) its countdown, without it the delete
    /// itself, worded as before the countdown existed. Tauri's auto_close_text.
    nonisolated static func autoCloseText(_ tag: String, threshold: Double, minutes: Int, left: TimeInterval? = nil) -> String {
        guard let left else { return "AUTO-CLOSING \(tag): idle < \(Int(threshold))% for \(minutes) min" }
        let s = max(0, Int(left.rounded(.up)))
        return "AUTO-CLOSING \(tag) in \(s / 60):\(String(format: "%02d", s % 60)) — idle < \(Int(threshold))% for \(minutes) min"
    }

    /// The countdown banner's Cancel (restartIdle). Moot once the countdown ran out or stopped.
    func cancelAutoClose(_ id: String) {
        guard countdowns.removeValue(forKey: id) != nil else { return }
        Self.restartIdle(id, since: &closeBelowSince, fired: &closeFired, now: Date())
        publishCountdowns()
    }

    /// Stop the countdowns whose box is no longer idle and delete the boxes whose countdown ran out, by
    /// the close path and with the notices an auto-close always had.
    private func stepCountdowns(idle: Set<String>?, now: Date) {
        let s = Self.countdownStep(countdowns.mapValues(\.until), idle: idle, now: now)
        guard !s.close.isEmpty || !s.stop.isEmpty else { return }
        for id in s.close + s.stop { countdowns[id] = nil }
        publishCountdowns()
        for id in s.close {
            // Not listed (the app offline): nothing is deleted, and the next poll that sees the box still
            // idle counts down again. One you closed meanwhile is left to that close.
            guard let r = snapshot.rows.first(where: { $0.id == id && Self.owns($0.name, nameFilter) }) else {
                closeFired.remove(id); continue
            }
            guard !closing.contains(r.closeKey) else { continue }
            let msg = Self.autoCloseText(r.tag, threshold: autoCloseThreshold, minutes: autoCloseDurationMin)
            onAutoClose?(msg); slackPost("🗑️ " + msg)
            closeMachine(r)
        }
    }

    private func publishCountdowns() {
        onCountdowns?(countdowns.values.sorted { ($0.until, $0.id) < ($1.until, $1.id) })
    }

    /// One low-utilization episode per box, for the alert and auto-close alike: a low reading (true)
    /// arms `since`, and once it has held `dur` the box fires, once. No reading (nil) carries the
    /// timer; a recovery (false) or a box gone ends the episode. Returns the boxes to fire now and the
    /// fired ones whose episode ended. Pure, so selfcheck.sh pins it. Tauri's low_episodes.
    nonisolated static func lowEpisodes(since: inout [String: Date], fired: inout Set<String>,
                                        readings: [(id: String, low: Bool?)], dur: TimeInterval, now: Date)
        -> (fire: [String], ended: [String]) {
        var fire: [String] = [], going = Set<String>()
        for (id, low) in readings where low != false {
            going.insert(id)
            guard low == true else { continue }
            let start = since[id] ?? now
            since[id] = start
            if now.timeIntervalSince(start) >= dur, fired.insert(id).inserted { fire.append(id) }
        }
        var ended: [String] = []
        for id in Array(since.keys) where !going.contains(id) {
            since[id] = nil
            if fired.remove(id) != nil { ended.append(id) }
        }
        return (fire, ended)
    }

    /// Box appear/disappear events between two polls. A single absence is NOT a deletion: a box must
    /// stay missing `missesBeforeGone` polls in a row to be announced gone, and one that returns inside
    /// that window never left. `known` nil = not baselined yet (launch, or a filter / project change):
    /// this poll only records the fleet, while a known-EMPTY fleet is baselined, so a first box is ready
    /// like any other. A list that isn't `complete` (a project failed to list: its boxes would read as gone,
    /// then ready again) changes nothing. Returns the names to announce. Pure, so selfcheck.sh pins it.
    /// Tauri's tally.
    // ponytail: while any project fails to list, every box's events wait (for good, if one never lists);
    // keep the baseline per project if that bites
    nonisolated static let missesBeforeGone = 2
    nonisolated static func boxEvents(known: [String: String]?, misses: [String: Int], current: [String: String],
                                      complete: Bool)
        -> (ready: [String], gone: [String], known: [String: String]?, misses: [String: Int]) {
        guard complete else { return ([], [], known, misses) }
        guard let known else { return ([], [], current, [:]) }
        var misses = misses
        for id in current.keys { misses[id] = nil }                       // back (or never left)
        for id in known.keys where current[id] == nil { misses[id, default: 0] += 1 }
        let gone = misses.filter { $0.value >= missesBeforeGone }.keys.sorted()
        // A still-missing box stays known, so its absence keeps counting; an announced one is dropped.
        var next = current.merging(known.filter { misses[$0.key] != nil }) { a, _ in a }
        for id in gone { misses[id] = nil; next[id] = nil }
        return (current.filter { known[$0.key] == nil }.map(\.value).sorted(), gone.map { known[$0] ?? $0 }, next, misses)
    }

    /// The sign-ins a poll's failure asks for (the widget's Sign in links, the sign-in banner): Nebius's for
    /// a signed-out CLI, gcloud's for GCP's (offline, or "GCP: …" beside Nebius boxes, GCPClient.live). A
    /// Nebius project's error is never GCP's, whatever its words. Tauri's sign_in_need.
    nonisolated static func signIns(_ s: Snapshot) -> (gcp: Bool, nebius: Bool) {
        let gcp = { (e: String) in !e.hasPrefix("Nebius project") && isAuthLike(e) }
        return (s.error.map(gcp) ?? s.projectErrors.contains { $0.hasPrefix("GCP: ") && gcp($0) },
                ([s.error ?? ""] + s.projectErrors).contains { $0.contains(Nebius.signInNeeded) })
    }

    /// An error a sign-in may fix (app.js isAuthLike).
    nonisolated static func isAuthLike(_ err: String) -> Bool {
        let e = err.lowercased()
        return ["gcloud", "sa key", "auth", "token", "401", "403", "unauthenticated", "permission"]
            .contains(where: e.contains)
    }

    nonisolated static let gcpSignInNotice = "gcloud sign-in needed — GCP boxes can't be listed until you sign in"
    nonisolated static let nebiusSignInNotice = "Nebius sign-in needed — Nebius boxes can't be listed until you sign in"
    /// The cloud the sign-in banner was last raised for (nil: none needed), so it opens once per episode.
    private var signInShown: SignIn?
    /// For each snapshot the widget shows: the sign-in banner opens when a cloud's sign-in runs out
    /// (Nebius's first) and goes when it is back. The widget keeps its Sign in link meanwhile.
    private func detectSignIn() {
        let n = Self.signIns(snapshot)
        let need: SignIn? = n.nebius ? .nebius : n.gcp ? .gcp : nil
        guard need != signInShown else { return }
        signInShown = need
        guard let need else { onSignInCleared?(); return }
        if notifyOn { onSignIn?(need, need == .nebius ? Self.nebiusSignInNotice : Self.gcpSignInNotice) }
    }

    private func detectEvents() {
        // uniquingKeysWith, not uniqueKeysWithValues: a duplicate id is a FATAL error.
        // Values are tags ("name (8×H100)"), so a gone box still says what hardware it was.
        let current = Dictionary(snapshot.rows.map { ($0.id, $0.tag) }, uniquingKeysWith: { a, _ in a })
        let e = Self.boxEvents(known: knownBoxes, misses: misses, current: current,
                               complete: Self.trayBoxes(snapshot) != nil)   // the tray's "count unknown" rule
        knownBoxes = e.known; misses = e.misses
        guard notifyOn else { return }
        for name in e.gone {
            onNotify?("\(name) is gone — preempted or deleted", .preempt)
            slackPost("⚡ \(name) is gone — preempted or deleted")
        }
        for name in e.ready {
            onNotify?("\(name) is ready", .ready)
            slackPost("✅ \(name) is ready")
        }
    }

    /// Is this box's hardware idle? ONE rule for the alert timer, the red rows and the "N low"
    /// count. Every selected source that reported a number must be below the threshold, so with
    /// "Both" a busy CPU keeps an idle GPU quiet — a box preprocessing data is not waste.
    ///
    /// A source that reported nothing this poll abstains rather than vetoing: CPU comes from the
    /// SSH probe, which many boxes never answer, and treating "no reading" as "not idle" would
    /// silence the alert entirely on those. nil = nothing reported at all, which is not the same
    /// as busy — the caller carries its timer instead of resetting it.
    nonisolated static func isLow(_ r: Row, stat: UtilStat, sources: UtilSources, threshold: Double,
                                  countsNet: Bool = false) -> Bool? {
        // Counting network traffic as activity, a box downloading or uploading is busy, not idle.
        if countsNet, netText(r) != nil { return false }
        let vals = readings(r, stat: stat, sources: sources).map(\.pct)
        return vals.isEmpty ? nil : vals.allSatisfy { $0 < threshold }
    }

    /// The readings behind that verdict, in display order — what the banner and tooltips quote.
    nonisolated static func readings(_ r: Row, stat: UtilStat, sources: UtilSources) -> [(name: String, pct: Double)] {
        var out: [(String, Double)] = []
        if sources.usesGPU, let g = stat.reduce(r.gpuStats) { out.append(("GPU", g)) }
        if sources.usesCPU, let c = r.cpuPct { out.append(("CPU", c)) }
        return out
    }

    /// "GPU 0%, CPU 3%" — empty when the box reported nothing.
    nonisolated static func utilText(_ r: Row, stat: UtilStat, sources: UtilSources) -> String {
        readings(r, stat: stat, sources: sources)
            .map { "\($0.name) \(Int($0.pct.rounded()))%" }.joined(separator: ", ")
    }

    /// Utilization → a red(0%)→amber(50%)→green(100%) gradient, purely a function of the value so
    /// both apps agree (Tauri's utilColor has the same stops, tray.rs util_rgb the icon's). One
    /// definition for the widget's util cells (soft red, readable as text) and the menu-bar icon,
    /// which passes `iconRed`: the soft red filling the whole oval read as orange.
    nonisolated static func utilRGB(_ u: Double, red red3: (Double, Double, Double) = (0.91, 0.45, 0.36))
        -> (r: Double, g: Double, b: Double) {
        let amber3 = (0.96, 0.72, 0.24), green3 = (0.24, 0.81, 0.56)
        let t = max(0, min(100, u)) / 100
        let (a, b, k) = t < 0.5 ? (red3, amber3, t / 0.5) : (amber3, green3, (t - 0.5) / 0.5)
        return (a.0 + (b.0 - a.0) * k, a.1 + (b.1 - a.1) * k, a.2 + (b.2 - a.2) * k)
    }
    nonisolated static let iconRed = (0.843, 0.0, 0.082)   // #D70015: #FF3B30 still read orange at 6%
    /// The processor mark drawn white on the icon's 24×17 pt oval (AppDelegate.drawChip), in pt: a
    /// rounded-square outline (side, corner radius, stroke width), `pins` round-capped pins on each
    /// side (`gap` apart, pinLen long, pinW wide) and a solid die in the middle. An original drawing,
    /// no icon set. Tauri's tray::CHIP holds the same numbers.
    nonisolated static let chip = (side: 7.4, corner: 1.2, frame: 1.3, pins: 3, gap: 2.1, pinLen: 1.9, pinW: 1.1,
                                   die: 2.6, dieCorner: 0.4)
    /// The white edge inside the icon's oval, in pt (AppDelegate.utilBar), so the badge shows on a menu bar
    /// of its own colour (2026-12-10: a blue badge on a blue bar was barely seen). Tauri's tray::RING.
    nonisolated static let ring = 1.0

    /// One box's reading for the menu-bar bar and its hover: a GPU box's mean GPU util, a CPU-only
    /// box's CPU %. nil = no reading.
    /// A box's network rate is shown from this many bytes/s: idle traffic (agents, SSH) measured
    /// at most 0.16 MB/s on 9 running boxes (2026-10-28), so a download or upload stands out.
    nonisolated static let netBusyBps: Double = 1_000_000

    /// "↓85 MB/s", "↑12 MB/s" or "↓85 ↑12 MB/s": the directions moving at least netBusyBps. nil = idle
    /// or no reading. Explains GPUs sitting idle while the box downloads or uploads.
    nonisolated static func netText(_ r: Row) -> String? {
        let parts = [("↓", r.netIn), ("↑", r.netOut)].compactMap { arrow, v in
            v.flatMap { $0 >= netBusyBps ? "\(arrow)\(Int(($0 / 1e6).rounded()))" : nil }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ") + " MB/s"
    }

    nonisolated static func boxUtil(_ r: Row) -> Double? {
        r.gpus > 0 ? UtilStat.average.reduce(r.gpuStats) : r.cpuPct
    }

    /// The menu-bar bar's fill: the mean over the boxes that have a reading; nil = none do.
    // ponytail: unweighted per-box mean; weight by GPU count or $/hr if a cheap box masks an idle big one
    nonisolated static func trayUtil(_ rows: [Row]) -> Double? {
        let v = rows.compactMap(boxUtil)
        return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
    }

    /// The menu-bar number: boxes billing now. nil = a gray icon with "?", the count unknown:
    /// offline (a signed-out gcloud fails the whole pass) or a project failed to list (the widget's
    /// N PROJECTS FAILED), so the rows are only a lower bound. Same rule as Tauri's tray::tray_boxes.
    nonisolated static func trayBoxes(_ s: Snapshot) -> Int? {
        s.error == nil && s.projectErrors.isEmpty ? s.rows.count : nil
    }

    /// The menu-bar total above the count: the boxes' $/hr rounded to whole dollars (86.72 reads "87$",
    /// 86.49 "86$"). nil while the count is unknown or zero. Tauri's tray::tray_cost.
    nonisolated static func trayCost(_ s: Snapshot) -> String? {
        guard let n = trayBoxes(s), n > 0 else { return nil }
        return "\(Int(s.hr.rounded()))$"
    }

    /// The menu-bar hover: a header, then every box, one line each — after a "box count unknown"
    /// line per project that failed to list. The Tauri tray tip prints the same text (both pin the
    /// same fixture).
    nonisolated static func trayTip(_ s: Snapshot) -> String {
        if let err = s.error { return "GCPilot · OFFLINE — \(err)" }
        let head = s.projectErrors.map { "⚠ \($0) — box count unknown\n" }.joined()
        if s.rows.isEmpty { return head + "GCPilot · no boxes running" }
        let pct = { (v: Double) in "\(Int(v.rounded()))%" }
        let n = s.rows.count
        var lines = ["GCPilot · \(n) box\(n == 1 ? "" : "es")" + (trayUtil(s.rows).map { " · avg \(pct($0))" } ?? "")
                     + String(format: " · $%.2f/hr", s.hr)]
        for r in s.rows {
            let util = boxUtil(r).map { (r.gpus > 0 ? "GPU " : "CPU ") + pct($0) } ?? "util —"
            lines.append("\(r.name) · \(r.label) · \(r.prov) · \(util) · "
                         + (r.estimated ? "$?/hr" : String(format: "$%.2f/hr", r.hr)) + (netText(r).map { " · \($0)" } ?? ""))
        }
        return head + lines.joined(separator: "\n")
    }

    /// Fire once when a box stays below the threshold (on the chosen sources) for the
    /// configured duration; reset when it recovers. Called after each poll.
    private func evaluateAlerts() {
        guard alertThreshold > 0 else { belowSince.removeAll(); fired.removeAll(); return }
        let now = Date()
        let e = Self.lowEpisodes(since: &belowSince, fired: &fired,
                                 readings: snapshot.rows.map { ($0.id, Self.isLow($0, stat: utilStat, sources: utilSources,
                                                                                    threshold: alertThreshold, countsNet: alertCountsNet)) },
                                 dur: TimeInterval(alertDurationMin * 60), now: now)
        for r in snapshot.rows where e.fire.contains(r.id) {
            let mins = Int(now.timeIntervalSince(belowSince[r.id] ?? now) / 60)
            let msg = "\(r.tag): hardware util \(Self.utilText(r, stat: utilStat, sources: utilSources)) "
                + "(< \(Int(alertThreshold))%) for \(mins) min"
            onAlert?(msg); slackPost("⚠️ " + msg)
        }
        if !e.ended.isEmpty, fired.isEmpty { onAlertsCleared?() }   // all alerting boxes recovered → drop the banner
    }

    /// Boxes whose hardware utilization is below a positive threshold, by the same rule the
    /// alert fires on.
    var alertingBoxes: [Row] {
        guard alertThreshold > 0 else { return [] }
        return snapshot.rows.filter {
            Self.isLow($0, stat: utilStat, sources: utilSources, threshold: alertThreshold, countsNet: alertCountsNet) == true
        }
    }

    // MARK: popover detail — live via nvidia-smi/SSH (real-time, has memory), with a
    // Cloud Monitoring fallback. Refreshes every 30s while open.

    /// gcloud SSH argv for a box, routed per Settings › SSH via: Open in Terminal runs it, Copy SSH copies
    /// sshCommand, the same words space-joined. Tauri's ssh_argv. A Nebius box: ssh to its listed IP ([] without one).
    func sshArgv(_ row: Row) -> [String] {
        if Nebius.region(row.zone) != nil { return Nebius.sshArgv(id: row.id, ip: row.ip) ?? [] }
        return ["gcloud", "compute", "ssh", row.name, "--zone", row.zone, "--project", row.project] + Settings.sshViaFlags
    }
    func sshCommand(_ row: Row) -> String { sshArgv(row).joined(separator: " ") }

    func openDetail(row: Row) {
        detailBox = row
        detailGPUError = nil
        detail = row.gpuStats          // instant Monitoring data (no memory) while SSH runs
        detailSys = sysHistory[row.id]?.last?.v   // last probe (≤90s old) so CPU/RAM show at once
        refreshDetail()
        detailTimer?.invalidate()
        detailTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshDetail() }
        }
    }

    func closeDetail() {
        detailTimer?.invalidate(); detailTimer = nil; detailBox = nil
    }

    private func refreshDetail() {
        guard let b = detailBox else { return }
        Task {
            let probe = await GPUProbe.smi(b)
            var gpus = probe.gpus
            if gpus.isEmpty, Nebius.region(b.zone) == nil { gpus = (try? await client.gpuDetail(project: b.project, instanceId: b.id)) ?? [] }
            if detailBox?.id == b.id {
                if !gpus.isEmpty { detail = gpus }
                if probe.sys != nil { detailSys = probe.sys; detailGPUError = probe.gpuError }   // a failed SSH keeps the last verdict
            }
            if !probe.gpus.isEmpty || probe.sys != nil {
                // Real-time SSH util for this box (never the Monitoring fallback: that is what the row
                // already shows). The main window's % comes from Cloud Monitoring, which lags a few
                // minutes, so a busy box reads 0% there until it catches up. Overlay this reading onto
                // the row now, and remember it briefly (see overlayFreshStats) so the next lagged poll
                // doesn't revert the row to the stale value the user just disproved. Tauri's gpu_detail.
                recordProbe(b.id, probe)
                if let i = snapshot.rows.firstIndex(where: { $0.id == b.id }) {
                    if !probe.gpus.isEmpty { snapshot.rows[i].gpuStats = probe.gpus }
                    snapshot.rows[i].cpuPct = probe.sys?.cpuPct
                }
            }
            detailTick &+= 1   // nudge the plot to re-query too
        }
    }

    /// Per-GPU history for the popover plot (queried live from GCP). CPU/RAM have no GCP series at
    /// all, so they skip the query and fall through to the locally-sampled probes.
    func history(project: String, id: String, metric: PlotMetric, seconds: Double) async -> [Int: [(Date, Double)]] {
        guard !metric.localOnly, !Settings.nebiusProjects.contains(where: { $0.project == project }) else { return [:] }
        return (try? await client.gpuHistory(project: project, instanceId: id, metric: metric, seconds: seconds)) ?? [:]
    }

    func start() {
        schedule()
        refreshNow()
        scheduleUpdateChecks()
    }

    /// Auto-update check: once ~30s after launch (let the widget settle first), then every 24h.
    private func scheduleUpdateChecks() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.checkForUpdate() }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkForUpdate() }   // a main-run-loop timer
        }
    }

    /// Prompt only when a newer version exists AND it isn't the one the user dismissed with "Later".
    private func checkForUpdate() {
        Task { @MainActor in
            guard let r = await Updater.check(), r.newer, r.latest != Settings.dismissedUpdateVersion else { return }
            onUpdateAvailable?(r.latest)
        }
    }

    /// Refreshes the live pass (boxes + per-GPU utilization). The historical windows
    /// keep their 10-min cache — they barely move and the audit query is slow. Asked for mid-pass,
    /// it runs once that pass ends (as Tauri's wake permit), never dropped.
    func refreshNow() {
        if polling { repoll = true }
        Task { await poll() }
    }

    // MARK: create / close machines (destructive — always confirmed in the UI first)

    // didSet, so EVERY assignment gets the expiry.
    @Published var provisionStatus = "" { didSet { armProvisionExpiry() } }
    private var provisionTimer: Timer?

    /// How long a banner message stays, or nil to keep it until something replaces it. One ending
    /// in "…" is work in progress ("closing <box>…"), so it waits for its outcome. The sign-in hint
    /// has to outlast a browser round-trip (a successful poll also clears it). Everything else is a
    /// one-off result and must not sit there for the rest of the session. Mirrored in app.js.
    nonisolated static func provisionTTL(_ msg: String) -> TimeInterval? {   // pure: callable off-main
        if msg.isEmpty || msg.hasSuffix("…") { return nil }
        return msg == signInHint ? 120 : 10
    }

    private func armProvisionExpiry() {
        provisionTimer?.invalidate(); provisionTimer = nil
        let msg = provisionStatus
        guard let ttl = Self.provisionTTL(msg) else { return }
        provisionTimer = Timer.scheduledTimer(withTimeInterval: ttl, repeats: false) { [weak self] _ in
            Task { @MainActor in
                if self?.provisionStatus == msg { self?.provisionStatus = "" }   // unless it moved on
            }
        }
    }
    /// Set by signInToGCP; cleared by the first poll that succeeds (auth recovered). Matched by
    /// value so a poll never wipes a close/create message the user still needs to read.
    nonisolated static let signInHint = "complete sign-in in Terminal; the meter recovers automatically"
    @Published var pending: [PendingBox] = []   // persisted create requests in flight
    /// The menu-bar's orange bottom-left number: this app's create requests still trying to get a box
    /// (a failed one waits for a dismiss, not a box). Same rule as Tauri's tray_placing.
    var trayPlacing: Int { pending.filter { !$0.failed }.count }
    @Published var alerts: [PriceAlert] = []    // persisted price-alert watches
    @Published var closing: Set<String> = []    // closeKeys of boxes being deleted (shown as "closing…")
    private var createTasks: [String: Task<Void, Never>] = [:]
    private var resumedPending = false          // resume persisted requests once, after first poll

    // MARK: CUD advisor (advisory only — never purchases)
    @Published var advisorReport: AdvisorReport?
    @Published var advisorLoading = false
    @Published var advisorFloorPct: Double = 7   // risk: 7 conservative … 30 aggressive
    private var advisorGen = 0

    func runAdvisor() {
        advisorGen += 1
        let my = advisorGen, floorPct = advisorFloorPct
        advisorLoading = true
        Task {
            let r = try? await client.advisor(lookbackDays: 60, floorPct: floorPct)
            guard my == advisorGen else { return }   // a newer Risk value's run owns the report
            advisorReport = r; advisorLoading = false
        }
    }

    /// Full instance name: <identifier>-<gpu>-<count>g-<suffix> (<count>c for a CPU type, whose count is
    /// vCPUs), as a name GCE takes ([a-z]([-a-z0-9]{0,61}[a-z0-9])?). Tauri's make_machine_name.
    func machineName(gpu: String, count: Int, suffix: String) -> String {
        Self.machineName(id: nameFilter, gpu: gpu, count: count, suffix: suffix)
    }
    /// gceChars, a "g" in front unless it starts with a letter, at most 63 chars.
    nonisolated static func machineName(id: String, gpu: String, count: Int, suffix: String) -> String {
        var n = gceChars("\(id.isEmpty ? "gpu" : id)-\(gpu)-\(count)\(Provision.gpu(gpu)?.isCPU == true ? "c" : "g")-\(suffix)")
        if !(n.unicodeScalars.first.map { ("a"..."z").contains($0) } ?? false) { n = "g" + n }
        return String(n.prefix(63)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// One-click GCP sign-in: launch `gcloud auth login` in Terminal so the user completes
    /// the browser OAuth flow (it can't be fully silent). The next poll auto-recovers once
    /// they're authed (live() clears the cached token on 401). No-op if gcloud isn't found.
    func signInToGCP() {
        provisionStatus = "opening gcloud auth login…"
        Task {
            let gcloud = await Task.detached { Tool.find(["gcloud"]) }.value   // resolve off-main (5s fallback)
            if let gcloud {   // as Tauri's sign_in, a terminal that won't open is said
                provisionStatus = Exec.openInTerminal([gcloud, "auth", "login"]) ? Self.signInHint
                    : "can't open a terminal for \(gcloud) — run: gcloud auth login"
            } else {
                provisionStatus = "gcloud not found — install Google Cloud SDK first"
            }
        }
    }

    /// One-click Nebius sign-in from the status pill, as Tauri's nebius_sign_in: the CLI's own sign-in
    /// runs in Terminal and opens its page in the browser (a first run makes the profile too). The
    /// project error clears on the first refresh after the CLI holds a token.
    func signInToNebius() {
        provisionStatus = "opening the Nebius sign-in…"
        Task {
            let (argv, say) = await Nebius.signInCommand()   // off-main: the CLI's token check
            guard let argv else { provisionStatus = say; refreshNow(); return }
            provisionStatus = Exec.openInTerminal(argv) ? Self.signInHint
                : "can't open a terminal — run: nebius " + argv.dropFirst().joined(separator: " ")
        }
    }

    func closeMachine(_ row: Row) {
        // A swap still building this box's replacement is moot once the box goes: its new box would run unasked.
        for p in pending where p.swapClose.map({ $0.name == row.name && $0.zone == row.zone && $0.project == row.project }) == true {
            cancelPending(p)
        }
        closing.insert(row.closeKey)      // mark the row "closing…" immediately (delete takes ~a minute)
        provisionStatus = "closing \(row.name)…"
        Task {
            let r = await (Nebius.region(row.zone) == nil ? Provisioner.close(project: row.project, zone: row.zone, name: row.name)
                                                          : Nebius.close(id: row.id))
            if r.ok {
                provisionStatus = "closed \(row.name)"
                refreshNow()              // box vanishes on the next poll; cleaned up there
            } else {
                closing.remove(row.closeKey)   // failed — un-mark so the row looks normal again
                provisionStatus = "close failed: \(r.message.prefix(80))"
            }
        }
    }

    /// Queue a create; false when refused (that name is already requested or running), so an alert or
    /// a swap that called it acts as if nothing was bought.
    @discardableResult
    func createMachine(gpu: String, count: Int, scope: Provision.Scope,
                       provisioning: Provisioning, suffix: String,
                       bootGB: Int, regions: [String] = [], swapClose: SwapClose? = nil, runHours: Int = 0) -> Bool {
        let spot = provisioning == .spot
        let name = machineName(gpu: gpu, count: count, suffix: suffix)
        // One name is one box, of either pricing model: GCE names are unique per zone, so a second request
        // would stop at the zone holding the first ("already exists") or make a twin elsewhere. Tauri's
        // create_machine_inner.
        guard !pending.contains(where: { $0.name == name && !$0.failed }) else {
            provisionStatus = "\(name) is already being requested"; return false
        }
        for p in pending where p.name == name { cancelPending(p) }   // a failed request of this name: clear it, resubmit
        guard !snapshot.rows.contains(where: { $0.name == name }) else {
            provisionStatus = "\(name) is already running"; return false
        }
        let p = PendingBox(name: name, gpu: gpu, count: count, spot: spot, scope: scope.rawValue,
                           bootGB: bootGB, status: "requesting…", submittedAt: Date(), regions: regions,
                           swapClose: swapClose, runHours: runHours)
        pending.insert(p, at: 0); savePending()
        startCreate(p)
        return true
    }

    /// Per-region $/hr for a prospective box in `scope`, cheapest first (unpriced regions last), so the
    /// Add-machine picker can surface the cheapest region for the same hardware. A CPU type's regions
    /// come from where GCP offers it (Provision.zones). Tauri's region_prices.
    func regionPrices(gpu: String, count: Int, provisioning: Provisioning,
                      scope: Provision.Scope) async -> [(region: String, hr: Double?)] {
        guard let spec = Provision.gpu(gpu) else { return [] }
        let spot = provisioning == .spot
        var out: [(region: String, hr: Double?)] = []
        if let mt = spec.machineTypes[count] {
            let live = spec.isCPU ? await offeredZonesCached(spec, count: count) : []
            var seen = Set<String>(); var regions: [String] = []
            for z in Provision.zones(spec, scope, live: live) {
                let r = region(fromZone: z); if seen.insert(r).inserted { regions.append(r) }
            }
            // An n1 host is priced with the GPUs it will carry; bundled types ignore `attached`.
            out = await client.regionPrices(mt: mt, spot: spot, regions: regions, attached: (accelName(spec.accelerator), count))
        }
        if spot {
            out += await Nebius.quote(gpu: gpu, count: count, scope: scope, projects: Settings.nebiusProjects).map { ($0.region, $0.now) }
        }
        return out.sorted { sortPrice($0, $1) }
    }

    /// Cheapest first, unpriced regions last, name as the tiebreak.
    private func sortPrice(_ a: (region: String, hr: Double?), _ b: (region: String, hr: Double?)) -> Bool {
        switch (a.hr, b.hr) {
        case let (x?, y?): return x < y
        case (_?, nil):    return true      // priced regions before unpriced
        case (nil, _?):    return false
        case (nil, nil):   return a.region < b.region
        }
    }

    // MARK: add-machine caches (60s TTL) — reused by AddMachineView so reopening is instant

    private func fresh<T>(_ e: (v: T, at: Date)?) -> T? {
        e.flatMap { Date().timeIntervalSince($0.at) < Self.addMenuTTL ? $0.v : nil }
    }

    /// Cheapest-region prices for this hardware, cached 60s.
    func regionPricesCached(gpu: String, count: Int, provisioning: Provisioning,
                            scope: Provision.Scope) async -> [(region: String, hr: Double?)] {
        let key = "\(gpu)|\(count)|\(provisioning.rawValue)|\(scope.rawValue)|\(Settings.provisionZones.joined(separator: ","))"
        if let v = fresh(regionPricesCache[key]) { return v }
        let v = await regionPrices(gpu: gpu, count: count, provisioning: provisioning, scope: scope)
        // Only a priced answer is worth remembering: a failed one would pin an all-"—" table for 60 s.
        if v.contains(where: { $0.hr != nil }) { regionPricesCache[key] = (v, Date()) }
        return v
    }

    /// Zones offering this shape (GCPClient.offeredZones), cached 60s per machine type (and GPU, for
    /// an n1 host).
    func offeredZonesCached(_ spec: Provision.GPU, count: Int) async -> [String] {
        guard let mt = spec.machineTypes[count] else { return [] }
        let key = "\(mt)|\(spec.accelerator)"
        if let v = fresh(offeredZonesCache[key]) { return v }
        // No project: [] uncached, so one set next shows at once (Tauri's offered_cached).
        guard !Settings.provisionProject.isEmpty else { return [] }
        let v = await client.offeredZones(machineType: mt, accelerator: spec.accelerator)
        offeredZonesCache[key] = (v, Date())
        return v
    }

    /// The fresh (<60s) availability (obtainability/preempt/quota) of `regions` for this selection, each
    /// region timed on its own, as Tauri's add_avail_cache. May be partial — a mid-load window exit
    /// leaves whatever regions had landed (see mergeAvailability).
    func cachedAvailability(key: String, regions: [String]) -> [String: Provisioner.Availability] {
        var out: [String: Provisioner.Availability] = [:]
        for r in regions { out[r] = fresh(availabilityCache["\(key)|\(r)"]) }
        return out
    }

    /// Cache one region's availability as it arrives, so exiting the menu mid-load still remembers
    /// the regions that already loaded (reopen fetches only the ones still missing).
    func mergeAvailability(key: String, _ a: Provisioner.Availability) {
        availabilityCache["\(key)|\(a.region)"] = (a, Date())
    }

    /// Drop all add-machine caches (call when the provision profile changes — project/SA/image
    /// change the prices, zones and availability).
    func clearAddMenuCache() { offeredZonesCache = [:]; regionPricesCache = [:]; availabilityCache = [:] }

    // MARK: pending create requests (persisted; survive exit/crash; cancelable)

    private func savePending() {
        if let data = try? JSONEncoder().encode(pending) { UserDefaults.standard.set(data, forKey: "pendingBoxes") }
    }

    /// Update the visible status. In-memory only for transient progress — the text is
    /// re-derived on resume, so it isn't worth a UserDefaults write per line; the terminal
    /// `failed` state IS persisted (it survives restart and shouldn't auto-resume).
    private func setPendingStatus(_ key: String, _ status: String, failed: Bool = false) {
        guard let i = pending.firstIndex(where: { $0.key == key }) else { return }
        pending[i].status = status
        if failed { pending[i].failed = true; savePending() }
    }

    private func removePending(_ key: String) { pending.removeAll { $0.key == key }; savePending() }

    /// Cancel an in-flight (or failed) request: stop the retry loop and drop the record.
    /// If GCP already created the box, it will simply appear as a normal box on the next poll.
    func cancelPending(_ p: PendingBox) {
        createTasks[p.key]?.cancel(); createTasks[p.key] = nil
        removePending(p.key)
    }

    // MARK: price alerts (persisted; watch a config for an obtainable region ≤ a target $/hr)

    private func saveAlerts() {
        if let data = try? JSONEncoder().encode(alerts) { UserDefaults.standard.set(data, forKey: "priceAlerts") }
    }

    func createAlert(gpu: String, count: Int, prov: Provisioning, scope: Provision.Scope, targetPrice: Double, action: String, bootGB: Int) {
        let a = PriceAlert(name: "alert-\(gpu)-\(count)g-\(prov.rawValue)-\(Int(Date().timeIntervalSince1970))",
                           gpu: gpu, count: count, spot: prov == .spot, scope: scope.rawValue,
                           targetPrice: targetPrice, action: action == "create" ? "create" : "notify",
                           bootGB: bootGB > 0 ? bootGB : 500)
        alerts.insert(a, at: 0); saveAlerts()
    }

    /// A "cheaper than my boxes" watch: fires when a box the identifier owns in the provisioning project
    /// (checkCheaper) could be ≥ margin $/hr cheaper elsewhere. swap = auto-recreate it there and retire the pricier.
    func createCheaperAlert(scope: Provision.Scope, margin: Double, swap: Bool, bootGB: Int) {
        let a = PriceAlert(name: "cheaper-\(Int(Date().timeIntervalSince1970))", kind: "cheaper",
                           gpu: "", count: 0, spot: true, scope: scope.rawValue, targetPrice: 0,
                           margin: max(0, margin), swap: swap, action: swap ? "create" : "notify",
                           bootGB: bootGB > 0 ? bootGB : 500)
        alerts.insert(a, at: 0); saveAlerts()
    }

    func cancelAlert(_ name: String) { alerts.removeAll { $0.name == name }; saveAlerts() }

    /// Per-poll checker (throttled per-alert): for each watching alert, find the cheapest region at
    /// or under the target, confirm it's obtainable, then notify (sound + popup) or auto-create.
    private func checkAlerts() async {
        let now = Date()
        for al in alerts where al.status == "watching" && now.timeIntervalSince(al.lastChecked) >= 120 {
            if let i = alerts.firstIndex(where: { $0.name == al.name }) { alerts[i].lastChecked = now; saveAlerts() }
            if al.kind == "cheaper" { await checkCheaper(al); continue }
            guard let spec = Provision.gpu(al.gpu) else { continue }   // a type this build doesn't list
            let mt = spec.machineTypes[al.count] ?? ""   // "" = no GCP machine type (Nebius only)
            let priced = await regionPrices(gpu: al.gpu, count: al.count, provisioning: al.prov,
                                            scope: Provision.Scope(rawValue: al.scope) ?? .all)
            let candidates = priced.compactMap { r -> (String, Double)? in
                guard let hr = r.hr, hr <= al.targetPrice else { return nil }
                return (r.region, hr)
            }
            if let hit = await firstObtainable(candidates, mt: mt, spot: al.spot) { fireAlert(al, region: hit.region, price: hit.price) }
        }
    }

    // ponytail: only the 6 cheapest regions are checked per alert per pass (each advice call up to 12 s); widen or page through if alerts stall
    static let obtainabilityProbes = 6

    /// The first obtainable of `priced` (cheapest first, as regionPrices returns them).
    private func firstObtainable(_ priced: [(String, Double)], mt: String, spot: Bool) async -> (region: String, price: Double)? {
        let projects = Settings.adviceProjects
        for (region, price) in priced.prefix(Self.obtainabilityProbes) {
            // shortcut: a Nebius region is taken on its price alone; ask Nebius's capacity advisor (it needs a login) if hits fail to create.
            if Nebius.region(region) != nil { return (region, price) }
            let ob = await Provisioner.obtainability(machineType: mt, region: region, projects: projects, spot: spot)
            if Provisioner.obtainable(ob?.score, mt: mt, spot: spot) { return (region, price) }
        }
        return nil
    }

    /// Still a watch: a check awaits prices and advice for up to a minute, and a ✕ meanwhile must win.
    private func isWatching(_ al: PriceAlert) -> Bool { alerts.contains { $0.name == al.name && $0.status == "watching" } }

    private func fireAlert(_ al: PriceAlert, region: String, price: Double) {
        guard isWatching(al) else { return }
        let text = "\(al.count)×\(al.gpu) \(al.prov.rawValue) available in \(region) at $\(String(format: "%.2f", price))/hr"
        if al.action == "create" {
            // Refused (that name is already requested or running): no box bought, so keep watching.
            guard createMachine(gpu: al.gpu, count: al.count, scope: Provision.Scope(rawValue: al.scope) ?? .all,
                                provisioning: al.prov, suffix: "alert", bootGB: al.bootGB, regions: [region]) else { return }
            NSSound(named: NSSound.Name("Glass"))?.play()
            onPrice?("Creating \(al.gpu) — " + text)
            alerts.removeAll { $0.name == al.name }
        } else {
            NSSound(named: NSSound.Name("Glass"))?.play()
            onPrice?("Price alert: " + text)
            if let i = alerts.firstIndex(where: { $0.name == al.name }) {
                alerts[i].status = "triggered"; alerts[i].hitPrice = price
            }
        }
        saveAlerts()
    }

    /// "Cheaper" alert: for each box the identifier owns (owns) in the provisioning project — a swap builds
    /// its replacement there, from the active profile — find the cheapest obtainable region for that exact
    /// machine type + pricing model, and flag any that could be ≥ margin cheaper.
    private func checkCheaper(_ al: PriceAlert) async {
        // Never a DWS box (a swap would recreate it as a preemptible spot box), nor a capped one (its
        // replacement would run with no cap).
        let rows = snapshot.rows.filter { Self.owns($0.name, nameFilter) && $0.project == Settings.provisionProject && !$0.dws && !$0.capped }
        guard !rows.isEmpty else { return }
        let scope = Provision.Scope(rawValue: al.scope) ?? .all
        // One cheapest-obtainable (region, price) per distinct (machine type, pricing model).
        var cheapest: [String: (region: String, price: Double)] = [:], seen = Set<String>()
        for r in rows where seen.insert("\(r.machineType)#\(r.spot)").inserted {
            guard let (gpuKey, count) = Provision.from(machineType: r.machineType) else { continue }
            let priced = await regionPrices(gpu: gpuKey, count: count, provisioning: r.spot ? .spot : .onDemand, scope: scope)
            let cands = priced.compactMap { p -> (String, Double)? in p.hr.map { (p.region, $0) } }
            cheapest["\(r.machineType)#\(r.spot)"] = await firstObtainable(cands, mt: r.machineType, spot: r.spot)
        }
        // Pick the box with the biggest qualifying saving (in a cheaper, different region), skipping boxes mid-swap.
        let swapping = Set(pending.compactMap { $0.swapClose?.name })
        var best: (row: Row, region: String, price: Double, saving: Double)? = nil
        for r in rows where r.hr > 0 && !swapping.contains(r.name) {
            guard let c = cheapest["\(r.machineType)#\(r.spot)"], c.region != r.region else { continue }
            let saving = r.hr - c.price
            if saving >= al.margin, saving > 0, best == nil || saving > best!.saving {
                best = (r, c.region, c.price, saving)
            }
        }
        if let b = best { fireCheaper(al, box: b.row, region: b.region, price: b.price, saving: b.saving) }
    }

    private func fireCheaper(_ al: PriceAlert, box: Row, region: String, price: Double, saving: Double) {
        guard isWatching(al) else { return }
        let s = { (v: Double) in String(format: "%.2f", v) }
        if al.swap {
            guard swapBox(box, to: region, scope: al.scope, bootGB: al.bootGB) else { return }   // refused: nothing to announce
            NSSound(named: NSSound.Name("Glass"))?.play()
            onPrice?("Swap: \(box.tag) → \(region) (save $\(s(saving))/hr). Creating the cheaper box; the pricier one is deleted once it's up.")
        } else {
            NSSound(named: NSSound.Name("Glass"))?.play()
            if let i = alerts.firstIndex(where: { $0.name == al.name }) {
                alerts[i].status = "triggered"; alerts[i].hitPrice = price
            }
            saveAlerts()
            // Positive, actionable banner (green + "Request") — clicking Request runs the swap on demand.
            onCheaperFound?("\(box.tag) could be $\(s(saving))/hr cheaper in \(region) ($\(s(price)) vs $\(s(box.hr)))") { [weak self] in
                self?.swapBox(box, to: region, scope: al.scope, bootGB: al.bootGB)
            }
        }
    }

    /// Recreate `box`'s config in a cheaper `region`, tagged to retire the pricier box once the
    /// replacement is confirmed running (via swapClose). Used by auto-swap and the on-demand Request.
    /// Named for its region: a box a swap made already holds "-swap", and its own swap must not
    /// collide with it (a swap's target is never the box's own region). False when nothing was queued.
    @discardableResult
    func swapBox(_ box: Row, to region: String, scope: String, bootGB: Int) -> Bool {
        // The box may be gone, or closing, since the check (or the banner) that offered the swap.
        guard snapshot.rows.contains(where: { $0.id == box.id }), !closing.contains(box.closeKey),
              let (gpuKey, count) = Provision.from(machineType: box.machineType) else { return false }
        return createMachine(gpu: gpuKey, count: count, scope: Provision.Scope(rawValue: scope) ?? .all,
                             provisioning: box.spot ? .spot : .onDemand, suffix: "swap-\(region)", bootGB: bootGB,
                             regions: [region],
                             swapClose: SwapClose(name: box.name, zone: box.zone, project: box.project))
    }

    /// Drive one request: walk zones for capacity (spot retries for a long time), updating
    /// its persisted status; on success drop it (the real box appears via polling); on a
    /// hard failure mark it failed (stays visible until the user dismisses it).
    private func startCreate(_ p: PendingBox, resumed: Bool = false) {
        guard let spec = Provision.gpu(p.gpu) else {   // saved by a build listing another type: never a stand-in
            setPendingStatus(p.key, "✗ unknown machine type \(p.gpu)", failed: true); return
        }
        // Strong `self`: the model is an app-lifetime @MainActor object (Sendable, never
        // deallocs), so a strong capture avoids the Swift-6 captured-`var self` warning that
        // a nested [weak self] triggers, with no real retain concern.
        createTasks[p.key] = Task { [self] in
            let live = await offeredZonesCached(spec, count: p.count)
            // Pinned regions walk only their zones in the request's area, in the request's order (the price
            // table's); otherwise the area. The zones setting, when set, replaces the GPU's own zone list.
            let area = Provision.zones(spec, Provision.Scope(rawValue: p.scope) ?? .all, live: live)
            // A pinned Nebius region is a zone of its own (Nebius.create).
            let walk = p.pinned.isEmpty ? area : p.pinned.flatMap { r in Nebius.region(r) != nil ? [r] : area.filter { region(fromZone: $0) == r } }
            // Only zones GCP offers the machine type in: gcloud fails anywhere else with a non-capacity
            // error, which would cost a full pass before reaching a good zone.
            let zones = Provision.offeredOnly(walk, offered: live, strict: !Settings.provisionZones.isEmpty)
            let ok = await Provisioner.create(name: p.name, gpu: spec, count: p.count, spot: p.spot, zones: zones,
                                              bootGB: p.bootGB, runHours: p.runHours ?? 0,
                                              rounds: p.spot ? 1000 : 5, resumed: resumed) { s in
                Task { @MainActor in self.setPendingStatus(p.key, s) }
            }
            // A cancelled task must touch NOTHING: cancelPending/reconcilePending already
            // cleaned up, and (since a replacement is only created after a cancel) a newer
            // same-key task may now own this entry — clobbering it would orphan an
            // uncancelable loop. gcloud can't be killed mid-create, so this resumes late.
            guard !Task.isCancelled else { return }
            createTasks[p.key] = nil
            guard pending.contains(where: { $0.key == p.key }) else { return }
            if ok {
                // A swap's entry stays until reconcilePending sees its box running: only then is the
                // pricier box retired. gcloud returns before any poll can list the new box.
                if p.swapClose == nil { removePending(p.key) }
                refreshNow()
            } else {
                // Keep the specific gcloud "✗ …" line the progress closure captured so the user
                // sees WHY it failed; only fall back to the generic text if there wasn't one
                // (mirrors the Tauri side, which preserves the error).
                let cur = pending.first(where: { $0.key == p.key })?.status ?? ""
                setPendingStatus(p.key, cur.hasPrefix("✗") ? cur : "failed — tap to dismiss", failed: true)
            }
        }
    }

    /// On launch, resume interrupted (non-failed) requests — the previous session's loop
    /// died with the app, so restart it. Fulfilled ones are dropped by reconcilePending().
    private func resumePending() {
        for p in pending where !p.failed && createTasks[p.key] == nil {
            setPendingStatus(p.key, "resuming…")
            startCreate(p, resumed: true)   // its box may exist already: the walk looks before it creates
        }
    }

    /// A pending box whose real instance now exists (created while we were away, or just
    /// finished) is fulfilled — stop its loop and drop the record. By key: only a running box of
    /// the request's own name AND pricing model fulfils it.
    private func reconcilePending() {
        let live = Set(snapshot.rows.map { pendingKey($0.name, $0.spot) })
        for p in pending where live.contains(p.key) {
            createTasks[p.key]?.cancel(); createTasks[p.key] = nil
            // Swap replacement is now running → retire its pricier box (only if it still exists: that very
            // box, as a same-named one may run in another zone).
            if let sc = p.swapClose,
               let old = snapshot.rows.first(where: { $0.name == sc.name && $0.zone == sc.zone && $0.project == sc.project }) {
                onPrice?("Cheaper replacement is up — retiring the pricier \(old.tag).")
                closeMachine(old)
            }
            removePending(p.key)
        }
    }

    private func schedule() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Double(refresh), repeats: true) { [weak self] _ in
            Task { await self?.poll() }
        }
    }

    /// A cached probe reading is re-probed once older than probeTTL but stays on screen until
    /// probeKeep, which must outlast the re-probe (a result is only picked up by the NEXT poll).
    nonisolated static let probeTTL: TimeInterval = 90   // re-probe when the cached reading is older than this
    static let probeKeep: TimeInterval = 180    // …but keep displaying it until this
    nonisolated static let probeRetry: TimeInterval = 30 // a FAILED probe is retried after this (> the probe's 25 s timeout)
    private var probing: Set<String> = []      // box ids with a probe in flight

    /// Whether a box is due an SSH probe: no reading newer than probeTTL, and no failed try newer than
    /// probeRetry. A failure (a just-booted box refuses SSH for seconds) used to be stored as "no
    /// reading" for probeTTL: the box sat gray for 90 s while the other app, probing seconds later,
    /// read it. Tauri's probe_due.
    nonisolated static func probeDue(readAt: Date?, failedAt: Date?, now: Date) -> Bool {
        !(readAt.map { now.timeIntervalSince($0) < probeTTL } ?? false)
            && !(failedAt.map { now.timeIntervalSince($0) < probeRetry } ?? false)
    }

    /// Overlay recent real-time SSH GPU stats onto rows so a box the user just inspected keeps
    /// showing its true utilization instead of reverting to the minutes-lagged Cloud Monitoring
    /// value on the next poll. Readings older than probeKeep are dropped.
    private func overlayFreshStats(_ snap: inout Snapshot) {
        let cutoff = Date().addingTimeInterval(-Self.probeKeep)
        freshStats = freshStats.filter { $0.value.at > cutoff }
        guard !freshStats.isEmpty else { return }
        for i in snap.rows.indices where freshStats[snap.rows[i].id] != nil {
            let f = freshStats[snap.rows[i].id]!
            if !f.stats.isEmpty { snap.rows[i].gpuStats = f.stats }
            snap.rows[i].cpuPct = f.sys?.cpuPct
            // The probe's own 1-s network sample is minutes fresher than Monitoring's rate: it wins.
            if let n = f.sys, n.netIn != nil { (snap.rows[i].netIn, snap.rows[i].netOut) = (n.netIn, n.netOut) }
        }
    }

    /// SSH-probe every box for live GPU + CPU utilization. Cloud Monitoring publishes GPU
    /// sm_utilization only for full 8-GPU A3 nodes (and even then ~8 min stale) and has NO CPU
    /// metric at all here, so the nvidia-smi/free/loadavg probe is the only live source for both.
    /// Result lands in freshStats and is overlaid onto the rows. Bounded per poll; probeTTL throttles.
    /// Off with sshProbe, and while the identifier is empty (the rows are then every box in the projects);
    /// only boxes the identifier owns (owns) or the watch list follows: on a box or project without OS
    /// Login, gcloud adds your key to its metadata, which on someone else's box is not yours to do.
    private func probeUninstrumented(_ snap: Snapshot) {
        guard Settings.sshProbe, !nameFilter.isEmpty else { return }
        let now = Date()
        let need = snap.rows.filter { r in
            (Self.owns(r.name, nameFilter) || !Settings.watchMatches(name: r.name, ip: r.ip).isEmpty)
                && !r.name.isEmpty && !r.zone.isEmpty && !probing.contains(r.id)
                && Self.probeDue(readAt: freshStats[r.id]?.at, failedAt: probeFailedAt[r.id], now: now)
        }.prefix(8)   // ponytail: cap SSH fan-out per poll; raise if fleets get large
        for b in need {
            probing.insert(b.id)
            Task {
                let probe = await GPUProbe.smi(b)
                probing.remove(b.id)
                // EVERY outcome, a failed probe too: else an unreachable box is re-probed every poll.
                recordProbe(b.id, probe)   // picked up by overlayFreshStats next poll
            }
        }
    }

    /// One SSH probe's reading: onto its row for probeKeep (overlayFreshStats), and into the plot's local
    /// GPU and CPU/RAM histories. A probe that read nothing (SSH refused or timed out) keeps the last
    /// good reading on screen and only marks the box for a retry after probeRetry (probeDue). Tauri's
    /// record_probe.
    private func recordProbe(_ id: String, _ probe: Probe) {
        if probe.gpus.isEmpty && probe.sys == nil { probeFailedAt[id] = Date(); return }
        probeFailedAt[id] = nil
        freshStats[id] = (probe.gpus, probe.sys, Date())
        if let sys = probe.sys { roll(&sysHistory, id, sys) }
        if !probe.gpus.isEmpty { roll(&probeHistory, id, probe.gpus) }
    }

    /// Append one sample to a per-box rolling history (kept ~6h / 400 pts) — GPU stats and
    /// box-level CPU/RAM both roll the same way, and this is the only history either has for the
    /// boxes GCP publishes no Monitoring series for (partial A3, A100, and CPU/RAM everywhere).
    private func roll<T>(_ hist: inout [String: [(at: Date, v: T)]], _ id: String, _ v: T) {
        var buf = hist[id] ?? []
        buf.append((Date(), v))
        let cutoff = Date().addingTimeInterval(-6 * 3600)
        buf.removeAll { $0.at < cutoff }
        if buf.count > 400 { buf.removeFirst(buf.count - 400) }
        hist[id] = buf
    }

    /// Locally-sampled history projected to the plot's shape: keyed by GPU index for the GPU
    /// metrics, a single series keyed 0 for box CPU/RAM. `seconds` bounds the window.
    func probeHistorySeries(id: String, metric: PlotMetric, seconds: Double) -> [Int: [(Date, Double)]] {
        let cutoff = Date().addingTimeInterval(-seconds)
        var out: [Int: [(Date, Double)]] = [:]
        if metric.localOnly {
            for e in sysHistory[id] ?? [] where e.at >= cutoff {
                let ram = e.v.memUsedGB.flatMap { u in e.v.memTotalGB.map { t in t > 0 ? u / t * 100 : 0 } }
                if let v = metric == .cpu ? e.v.cpuPct : ram { out[0, default: []].append((e.at, v)) }
            }
        } else {
            for e in probeHistory[id] ?? [] where e.at >= cutoff {
                for g in e.v {
                    let v: Double? = metric == .util ? g.util : (metric == .power ? g.powerW : g.tempC)
                    if let v { out[g.id, default: []].append((e.at, v)) }
                }
            }
        }
        return out
    }

    private func poll() async {
        loadFileSettings()
        if polling {
            guard Date().timeIntervalSince(pollStartedAt) > Self.pollDeadline else { return }
            stale = true
        }
        polling = true; repoll = false; pollStartedAt = Date(); pollGen += 1
        let my = pollGen, startFilter = nameFilter
        let progress: @Sendable (String) -> Void = { [weak self] p in
            Task { @MainActor in self?.status = p }
        }
        var snap: Snapshot
        // Fast pass first so the widget appears in seconds…
        do { snap = try await client.live(nameFilter: startFilter, progress: progress) }
        catch {
            guard endPass(my) else { return }
            status = ""
            failStreak += 1
            guard Self.reportOffline(failStreak: failStreak, alreadyOffline: snapshot.offline) else { return }
            snapshot = Snapshot.failure(error.localizedDescription.prefix(120).description)
            detectSignIn()      // OFFLINE with one cloud alone: its sign-in ran out?
            return
        }
        // A pass begun under another identifier holds the OLD one's boxes: applying them would fire
        // "box ready" for re-appearing boxes. Refetch instead.
        if startFilter != nameFilter { repoll = true }
        guard endPass(my), startFilter == nameFilter else { return }
        status = ""
        stale = false                                                   // a pass came back
        failStreak = 0
        if provisionStatus == Self.signInHint { provisionStatus = "" }   // auth recovered
        overlayFreshStats(&snap)   // keep an inspected box's real-time SSH util instead of the lagged Monitoring 0%
        probeUninstrumented(snap)  // SSH-probe boxes GCP emits no GPU metric for (partial A3, A100, …)
        // The last-known windows ride along: a live() snapshot has none, so DAY/WEEK/… keep their numbers
        // while the slow recompute runs.
        if let w = winCache { snap.windows = w }
        snapshot = snap
        pruneBoxState(snap)
        closing.formIntersection(Set(snap.rows.map(\.closeKey)))   // drop "closing…" once the box is gone
        reconcilePending()      // drop pending requests whose box now exists…
        if !resumedPending { resumedPending = true; resumePending() }   // …then resume the rest, once
        detectSignIn()          // the sign-in banner
        detectEvents()          // preemption / box-ready notifications
        evaluateAlerts()
        evaluateAutoClose()     // opt-in idle auto-delete
        // The slow work runs beside the polls, each one at a time: price watches (throttled per alert,
        // up to 6 advice calls each) and the audit windows (~1 min; recomputed at most every 10 min).
        if !checkingAlerts { checkingAlerts = true; Task { await checkAlerts(); checkingAlerts = false } }
        if !computingWindows, winAt.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
            computingWindows = true
            Task { await recomputeWindows(); computingWindows = false }
        }
    }

    /// Forget per-box probe state for boxes no longer listed: a deleted box kept its samples (up to
    /// 400 a series) for the app's whole lifetime.
    private func pruneBoxState(_ snap: Snapshot) {
        let live = Set((snap.rows + snap.allRows).map(\.id))
        probeHistory = probeHistory.filter { live.contains($0.key) }
        sysHistory = sysHistory.filter { live.contains($0.key) }
        probeFailedAt = probeFailedAt.filter { live.contains($0.key) }
        freshStats = freshStats.filter { live.contains($0.key) }
    }

    /// End pass `my`: false when it was abandoned past pollDeadline (a newer pass owns the screen);
    /// else free the slot, and run a refresh asked for meanwhile.
    private func endPass(_ my: Int) -> Bool {
        guard my == pollGen else { return false }
        polling = false
        if repoll { repoll = false; refreshNow() }
        return true
    }

    /// The accrued windows, onto the live snapshot. One computed under settings that have changed since
    /// (winGen: the identifier or a history input) is dropped and recomputed.
    private func recomputeWindows() async {
        let gen = winGen
        guard let w = try? await client.windows() else { return }
        guard gen == winGen else { refreshNow(); return }
        winCache = w; winAt = Date()
        snapshot.windows = w
    }
}
