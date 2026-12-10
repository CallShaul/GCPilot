import Foundation
import Security

/// Locate a CLI tool (gcloud / git / bash) — one copy for every exec site. A GUI app launched
/// via LaunchServices gets a minimal PATH, so search the usual install dirs, then fall back
/// to asking the user's login shell (which sources their real PATH wherever they installed it).
/// Memoized, as that shell costs up to 5 s a call: a hit while it stays executable, a miss for 5 min
/// (so a gcloud installed meanwhile is still found). Tauri's auth::tool_find.
enum Tool {
    private static let lock = NSLock()
    private static var hits: [String: String] = [:]
    private static var misses: [String: Date] = [:]

    static func find(_ names: [String]) -> String? {
        let key = names.joined(separator: " ")
        lock.lock()
        let (hit, miss) = (hits[key], misses[key])
        lock.unlock()
        if let hit, FileManager.default.isExecutableFile(atPath: hit) { return hit }
        if let miss, Date().timeIntervalSince(miss) < 300 { return nil }
        let found = search(names)
        lock.lock()
        hits[key] = found; misses[key] = found == nil ? Date() : nil
        lock.unlock()
        return found
    }

    private static func search(_ names: [String]) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", home + "/bin", home + "/.local/bin",
                    home + "/google-cloud-sdk/bin", "/opt/google-cloud-sdk/bin",
                    "/usr/local/google-cloud-sdk/bin", "/opt/homebrew/share/google-cloud-sdk/bin",
                    home + "/Downloads/google-cloud-sdk/bin"]
        dirs += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for d in dirs { for n in names where FileManager.default.isExecutableFile(atPath: d + "/" + n) {
            return d + "/" + n
        } }
        for n in names { if let p = viaLoginShell(n) { return p } }   // last resort: user's real PATH
        return nil
    }

    /// Resolve a tool via the user's login+interactive shell so its PATH config is sourced.
    /// stderr → /dev/null (no pipe buffer to deadlock); stdout drained with a 5s timeout.
    private static func viaLoginShell(_ name: String) -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: shell)
        p.arguments = ["-lic", "command -v \(name)"]
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let out = Pipe(); p.standardOutput = out
        guard (try? p.run()) != nil else { return nil }
        var data = Data()
        let g = DispatchGroup(); g.enter()
        DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        if g.wait(timeout: .now() + 5) == .timedOut { p.terminate(); return nil }
        p.waitUntilExit()
        return (String(data: data, encoding: .utf8) ?? "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .last(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }
}

// ============================== EDIT ME ==============================
enum Config {
    /// App version — shown next to the GCPilot title and baked into the .app bundle. This is the
    /// update check's source of truth (origin/main's copy is what both apps compare against), so
    /// bump it in LOCKSTEP with tauri Cargo.toml each release.
    static let version = "1.0.16"

    /// The upstream GitHub repo's raw files, for the in-app "Check for updates" (reads `version` from
    /// Config.swift) when the install clone can't answer. Tauri's config::REPO_SLUG.
    static let configPath = "swift/Sources/GCPilot/Config.swift"
    static let repoRawBase = "https://raw.githubusercontent.com/CallShaul/GCPilot/main/"
    /// Where a downloaded app (no clone to rebuild from) sends Update. Built by .github/workflows/release.yml.
    static let releasesURL = "https://github.com/CallShaul/GCPilot/releases/latest"

    /// The machine-name identifier is a PER-USER setting (a username substring),
    /// entered on first run and editable from right-click → Settings. Stored in the
    /// settings file under this key; empty means "count every box".
    static let nameFilterKey = "nameFilter"

    /// Built-in macOS sound played on a low-utilization alert (see /System/Library/Sounds).
    static let alertSound = "Submarine"

    /// Default poll interval (seconds). Changeable at runtime from the right-click menu.
    static let defaultRefresh = 30

    /// Display only (stable facts, not prices): machineType basename -> (label, GPUs).
    static let display: [String: (label: String, gpus: Int)] = [
        "a3-ultragpu-8g": ("8×H200",    8), "a3-megagpu-8g": ("8×H100-MEGA", 8),
        "a3-highgpu-8g":  ("8×H100",    8), "a3-highgpu-4g": ("4×H100",    4),
        "a3-highgpu-2g":  ("2×H100",    2), "a3-highgpu-1g": ("1×H100",    1),
        "a2-ultragpu-8g": ("8×A100-80", 8), "a2-ultragpu-4g": ("4×A100-80", 4),
        "a2-ultragpu-2g": ("2×A100-80", 2), "a2-ultragpu-1g": ("1×A100-80", 1),
        "a2-highgpu-8g":  ("8×A100-40", 8), "a2-highgpu-4g": ("4×A100-40", 4),
        "a2-highgpu-2g":  ("2×A100-40", 2), "a2-highgpu-1g": ("1×A100-40", 1),
        "a2-megagpu-16g": ("16×A100-40", 16),
        "a4-highgpu-8g":  ("8×B200",    8), "a4x-highgpu-4g": ("4×GB200",   4),
        // g2 bundles L4s (counts: gcloud compute machine-types describe, 2026-09-30)
        "g2-standard-4":  ("1×L4",      1), "g2-standard-8":  ("1×L4",      1),
        "g2-standard-12": ("1×L4",      1), "g2-standard-16": ("1×L4",      1),
        "g2-standard-32": ("1×L4",      1), "g2-standard-24": ("2×L4",      2),
        "g2-standard-48": ("4×L4",      4), "g2-standard-96": ("8×L4",      8),
        // g4 bundles RTX PRO 6000s (the SkyPilot catalog prices RTXPRO6000 ×1/2/4/8)
        "g4-standard-48": ("1×RTX PRO 6000", 1), "g4-standard-96": ("2×RTX PRO 6000", 2),
        "g4-standard-192": ("4×RTX PRO 6000", 4), "g4-standard-384": ("8×RTX PRO 6000", 8),
    ]

    /// An n1 host carries ATTACHED GPUs its machine type doesn't name (T4 and V100 share
    /// n1-standard-8), so the type alone can't be priced, reversed, or asked about capacity.
    static func gpusAttached(_ mt: String) -> Bool { mt.hasPrefix("n1-") }
}
// =====================================================================

/// The one settings file both apps share (~/.config/gcpilot/gcpilot-settings.json): every setting
/// the user edits, pretty JSON with sorted keys. The other app may write it at any time, so a read
/// reloads when the file's mtime moves, and a write re-reads the file and changes only the keys
/// this app changed. Reads are shaped like UserDefaults' so the accessors below stayed as they
/// were. $GCPILOT_SETTINGS overrides the path (the self-check points it at a temp file).
final class SettingsFile: @unchecked Sendable {   // all state is behind `lock`
    static let shared = SettingsFile(ProcessInfo.processInfo.environment["GCPILOT_SETTINGS"]
        ?? FileManager.default.homeDirectoryForCurrentUser.path + "/.config/gcpilot/gcpilot-settings.json")
    let path: String
    /// A symlink (a dotfiles repo) resolves to its target: the mtime is the target's, and a save writes
    /// there instead of replacing the link. Tauri's shared_path.
    init(_ path: String) { self.path = (path as NSString).resolvingSymlinksInPath }

    private let lock = NSLock()
    private var cache: [String: Any] = [:]
    private var mtime: Date? = .distantPast    // forces the first read

    func object(forKey k: String) -> Any? {
        lock.lock(); defer { lock.unlock() }
        let m = modified()
        // A file that won't parse (a hand-edit gone wrong) keeps the last good read; retried next read.
        if m != mtime, let fresh = load() { cache = fresh; mtime = m }
        return cache[k]
    }
    func string(forKey k: String) -> String? { object(forKey: k) as? String }
    func bool(forKey k: String) -> Bool { object(forKey: k) as? Bool ?? false }
    func array(forKey k: String) -> [Any]? { object(forKey: k) as? [Any] }
    func dictionary(forKey k: String) -> [String: Any]? { object(forKey: k) as? [String: Any] }

    func set(_ v: Any, forKey k: String) { merge([k: v]) }

    /// Re-read the file, apply `changes` (only the keys it lacks, when `fillOnly`) and write it back
    /// atomically; a file that already holds them isn't rewritten. A file that exists but isn't a
    /// JSON object is a hand-edit gone wrong: left alone. True when the file now holds the changes.
    /// ponytail: no cross-process lock, so two apps saving in the same millisecond can drop one
    /// write; add a shared flock on <path>.lock in both apps if that ever bites.
    @discardableResult
    func merge(_ changes: [String: Any], fillOnly: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard var dict = load() else { NSLog("GCPilot: \(path) is not a JSON object — not written"); return false }
        let apply = changes.filter { k, v in dict[k].map { !fillOnly && !($0 as AnyObject).isEqual(v) } ?? true }
        guard !apply.isEmpty else { return true }
        dict.merge(apply) { $1 }
        guard write(dict) else { NSLog("GCPilot: could not write \(path)"); return false }
        // Re-read on the next access rather than stat now: the other app may rename its write in
        // between, and this cache would then carry its mtime without its keys.
        cache = dict; mtime = .distantPast
        return true
    }

    /// [:] when the file doesn't exist yet (or is empty / blank, e.g. a `touch`, or only a UTF-8 BOM,
    /// as Tauri's read_obj), nil when it isn't a JSON object. JSONSerialization skips a BOM itself.
    private func load() -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else {
            return FileManager.default.fileExists(atPath: path) ? nil : [:]
        }
        return String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))).isEmpty
            ? [:] : (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
    private func modified() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }
    /// Temp file beside it, then rename, so the other app never reads half a file. A new dir 0700,
    /// file 0600. An existing dir is tightened only when it is the app's own (~/.config/gcpilot, e.g.
    /// made by a plain `mkdir -p`; best effort, as in Tauri): a symlinked or $GCPILOT_SETTINGS file
    /// may sit in a dotfiles repo or $HOME.
    private func write(_ dict: [String: Any]) -> Bool {
        let fm = FileManager.default, tmp = path + ".\(getpid()).tmp", dir = (path as NSString).deletingLastPathComponent
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              (try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])) != nil else { return false }
        if dir == fm.homeDirectoryForCurrentUser.path + "/.config/gcpilot" {
            _ = try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        }
        guard fm.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(tmp, path) == 0 else { try? fm.removeItem(atPath: tmp); return false }
        return true
    }
}

/// Secrets never go in the settings file: login-keychain generic passwords under service
/// "GCPilot", the same item the Tauri app's keyring crate reads and writes.
enum Keychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "GCPilot",
         kSecAttrAccount as String: account]
    }
    static func get(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    /// Store `value` ("" removes it). True when the keychain now holds it ("": holds none).
    @discardableResult
    static func set(_ account: String, _ value: String) -> Bool {
        if value.isEmpty {   // a failed delete leaves the old secret in place: never read as removed
            let s = SecItemDelete(query(account) as CFDictionary)
            return s == errSecSuccess || s == errSecItemNotFound
        }
        guard value != get(account) else { return true }
        SecItemDelete(query(account) as CFDictionary)
        var q = query(account)
        q[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}

/// User-editable settings, read from the shared settings file (with Config defaults). Read from
/// both the actor and the UI, so kept as plain accessors.
enum Settings {
    private static let d = SettingsFile.shared
    private static let app = UserDefaults.standard   // app state, not settings: widget width, dismissed update

    /// Projects to scan — split on , ; and any whitespace (a CRLF hand-edit, a pasted no-break space),
    /// each once.
    static var projectIDs: [String] {
        var seen = Set<String>()
        return (d.string(forKey: "projectIDs") ?? "")
            .split(whereSeparator: { ",;".contains($0) || $0.isWhitespace }).map(String.init)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// Nebius projects as (region, project id), from "eu-north1=project-e00…" entries split as projectIDs: a
    /// Nebius project lives in one region. Empty = Nebius off (no prices, boxes or calls). Tauri's nebius_projects.
    static var nebiusProjects: [(region: String, project: String)] {
        (d.string(forKey: "nebiusProjects") ?? "").split(whereSeparator: { ",;".contains($0) || $0.isWhitespace })
            .compactMap { t in
                let kv = t.split(separator: "=", maxSplits: 1).map(String.init)
                return kv.count == 2 ? (kv[0], kv[1]) : nil
            }
    }

    /// The projects capacity advice is asked in: the provisioning project first, then the scan
    /// projects, each once (advice is GCP-wide, so any project that may ask will do).
    static var adviceProjects: [String] {
        var out = [provisionProject]
        for p in projectIDs where !out.contains(p) { out.append(p) }
        return out
    }

    /// Extra boxes to always show on the widget even when they don't match the name filter — each
    /// an IP or a name substring (case-insensitive), followed regardless of ownership.
    static var watchList: [String] {
        (d.array(forKey: "watchList") ?? []).compactMap { $0 as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Watch-list entries that match a box (by name or IP). Empty = not on the watch list.
    static func watchMatches(name: String, ip: String) -> [String] {
        let n = name.lowercased(), i = ip.lowercased()
        return watchList.filter { e in
            let el = e.lowercased()
            return !el.isEmpty && (n.contains(el) || (!i.isEmpty && i.contains(el)))
        }
    }

    /// Widget window opacity (0.3–1.0), set by the Settings slider. Remembered across launches.
    static var widgetOpacity: Double {
        let v = d.object(forKey: "widgetOpacity") as? Double ?? 1.0
        return min(1.0, max(0.3, v))
    }
    static func setWidgetOpacity(_ v: Double) { d.set(min(1.0, max(0.3, v)), forKey: "widgetOpacity") }

    /// Widget width in points (drives the uniform scale). Remembered across launches; corner-drag
    /// updates it. Defaults to the compact initial width.
    static var widgetWidth: CGFloat {
        let v = app.object(forKey: "widgetWidth") as? Double ?? Double(MeterLayout.defaultWidth)
        return CGFloat(min(Double(MeterLayout.maxWidth), max(Double(MeterLayout.minWidth), v)))
    }
    static func setWidgetWidth(_ v: CGFloat) {
        app.set(Double(min(MeterLayout.maxWidth, max(MeterLayout.minWidth, v))), forKey: "widgetWidth")
    }

    /// Optional service-account key file path, used when the keychain holds no saKey. Empty =
    /// $GCP_SA_KEY, then ~/.config/gcpilot/sa-key.json, then the gcloud login.
    static var saKeyPath: String { trimmed("saKeyPath") }
    /// A setting's value that holds a service-account key (its JSON or its PEM, pasted in): its text, or a
    /// list's (a profile's) as JSON, says "private_key" or "PRIVATE KEY"; a saKeyPath also when it is no path
    /// at all: it starts with "{", or is longer than a path can be (PATH_MAX is 1024 bytes), as the key's
    /// JSON base64-encoded is. Those two are saKeyPath's only: a subnet may start with "{region}", and
    /// projectIDs can pass 1 KB. Save, Load…, the migration and the team template drop such a value, so a
    /// key never lands in the plain settings file. Tauri's settings::holds_key.
    static func holdsKey(_ key: String, _ value: Any) -> Bool {
        var text = value as? String ?? ""
        if JSONSerialization.isValidJSONObject(value), let d = try? JSONSerialization.data(withJSONObject: value) {
            text = String(decoding: d, as: UTF8.self)
        }
        return text.contains("private_key") || text.contains("PRIVATE KEY")
            || (key == "saKeyPath" && (text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") || text.utf8.count > 1024))
    }

    /// Only boxes that carry GPUs: running CPU-only VMs (GKE nodes, servers) stay off the widget, Team
    /// GPU usage and the leaderboard. Off by default, so data-prep CPU boxes show with their cost.
    static var gpuOnly: Bool { d.object(forKey: "gpuOnly") as? Bool ?? false }
    /// SSH-probe the shown boxes for live GPU/CPU every ~90 s. On by default; off for a project without
    /// OS Login, where gcloud adds your key to its metadata.
    static var sshProbe: Bool { d.object(forKey: "sshProbe") as? Bool ?? true }

    /// Local git clone the app was installed from (install.sh writes it into the file) — the most
    /// reliable "check for updates" source, and one that works for a private fork (reuses the clone's creds).
    static var repoPath: String { trimmed("repoPath") }

    /// Version the user chose "Later" on in the auto-update popup — don't nag again for it
    /// (a newer version than this still prompts). Empty = never dismissed.
    static var dismissedUpdateVersion: String { app.string(forKey: "dismissedUpdateVersion") ?? "" }
    static func setDismissedUpdateVersion(_ v: String) { app.set(v, forKey: "dismissedUpdateVersion") }

    /// Organization name, shown small next to the title. Part of the shared settings file.
    static var orgName: String { trimmed("orgName") }

    /// Use GCP's Cloud Billing Catalog for live per-region GPU prices (incl. real spot)
    /// instead of the SkyPilot catalog's GPU component. Opt-in; default off.
    static var useBillingCatalog: Bool { d.bool(forKey: "useBillingCatalog") }

    /// Cloud Billing export to BigQuery. When enabled + a table is set, cost windows
    /// come from the billing export (billing-exact) instead of audit-log reconstruction.
    static var billingEnabled: Bool { d.object(forKey: "billingEnabled") as? Bool ?? false }
    static var billingTable: String {   // fully-qualified `project.dataset.table`
        (d.string(forKey: "billingTable") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// BigQuery job-run project (billing is queried from here). Defaults to the table's project.
    static var billingProject: String {
        let p = trimmed("billingProject")
        return p.isEmpty ? String(billingTable.split(separator: ".").first ?? "") : p
    }

    /// Manual whole-node $/hr overrides, region-aware: region -> machineType -> $/hr, kept
    /// separately for spot and on-demand. Region-scoped so an override for one region never
    /// mis-prices boxes elsewhere (other regions keep using the catalog). Overrides win.
    static var priceOverridesSpot: [String: [String: Double]] { nestedPrices("priceOverridesSpot") }
    static var priceOverridesOnDemand: [String: [String: Double]] { nestedPrices("priceOverridesOnDemand") }
    static func priceOverride(mt: String, region: String, spot: Bool) -> Double? {
        (spot ? priceOverridesSpot : priceOverridesOnDemand)[region]?[mt]
    }
    private static func nestedPrices(_ key: String) -> [String: [String: Double]] {
        guard let outer = d.dictionary(forKey: key) else { return [:] }
        var out: [String: [String: Double]] = [:]
        for (region, v) in outer {   // entry by entry, as Tauri's price_override: a quoted "3.1" drops only itself
            if let inner = (v as? [String: Any])?.compactMapValues({ $0 as? Double }) { out[region] = inner }
        }
        return out
    }

    // Provisioning (create machine) — all deployment-specific, so user-defined in
    // Settings with no defaults baked into the code. Empty image/project = can't create.
    //
    // A named profile (provisionProfiles[] + active provisionProfile) bundles all of these so
    // users toggle between environments (e.g. prod vs dev). When no profiles are
    // defined we fall back to the flat legacy provision* keys (backward compatible).
    private static func activeProfileObj() -> [String: Any]? {
        guard let arr = d.array(forKey: "provisionProfiles") as? [[String: Any]], !arr.isEmpty else { return nil }
        return arr[activeProfileIndex(arr)]
    }
    /// The entry named provisionProfile, else the first: what the accessors read and a Save writes.
    private static func activeProfileIndex(_ arr: [[String: Any]]) -> Int {
        let want = trimmed("provisionProfile")
        return arr.firstIndex { !want.isEmpty && ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == want } ?? 0
    }
    private static func profileField(_ field: String, legacy: String) -> String {
        if let p = activeProfileObj(),
           let v = (p[field] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty {
            return v
        }
        return trimmed(legacy)
    }
    /// Names of the configured profiles (in file order), for the picker.
    static var provisionProfileNames: [String] {
        guard let arr = d.array(forKey: "provisionProfiles") as? [[String: Any]] else { return [] }
        return arr.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    /// The resolved active profile name (falls back to the first defined profile).
    static var activeProvisionProfile: String {
        let names = provisionProfileNames
        let want = trimmed("provisionProfile")
        if names.contains(want) { return want }
        return names.first ?? ""
    }
    static func setProvisionProfile(_ name: String) {
        d.set(name, forKey: "provisionProfile")
    }

    /// The project as set (profile, else flat key) — what Settings shows and edits.
    static var provisionProjectSetting: String { profileField("project", legacy: "provisionProject") }
    static var provisionProject: String {
        let p = provisionProjectSetting
        return p.isEmpty ? (projectIDs.first ?? "") : p          // fall back to a scan project
    }
    static var provisionServiceAccount: String { profileField("serviceAccount", legacy: "provisionServiceAccount") }  // "" = default compute SA
    static var provisionImage: String { profileField("image", legacy: "provisionImage") }                              // required to create
    static var provisionStartupScript: String { profileField("startupScript", legacy: "provisionStartupScript") }      // gs:// or https URL
    static var provisionExtraMetadata: String { profileField("extraMetadata", legacy: "provisionExtraMetadata") }      // "k=v,k=v" free-form
    static var provisionNetwork: String {
        let n = profileField("network", legacy: "provisionNetwork"); return n.isEmpty ? "default" : n
    }
    static var provisionSubnet: String { profileField("subnet", legacy: "provisionSubnet") }
    /// Shared-VPC host project of the subnet; "" = the subnet is in the create project.
    static var provisionSubnetProject: String { profileField("subnetProject", legacy: "provisionSubnetProject") }
    static var provisionExternalIP: Bool { profileFlag("externalIP", legacy: "provisionExternalIP", true) }
    static var provisionOSLogin: Bool { profileFlag("osLogin", legacy: "provisionOSLogin", true) }
    static var provisionInstallGPUDriver: Bool { profileFlag("installGPUDriver", legacy: "provisionInstallGPUDriver", true) }
    static var provisionLabels: String { profileField("labels", legacy: "provisionLabels") }            // "k=v,k2=v2"
    static var provisionNetworkTags: String { profileField("networkTags", legacy: "provisionNetworkTags") }  // "a,b"
    /// The only zones a create tries ("us-central1-a, europe-west4-b"); empty = the GPU's own list.
    static var provisionZones: [String] {
        profileField("zones", legacy: "provisionZones")
            .split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }
    /// What GCP does to a preempted spot box, or one at its run-time cap: "DELETE" or "STOP".
    static var provisionSpotTermination: String {
        profileField("spotTermination", legacy: "provisionSpotTermination").uppercased() == "STOP" ? "STOP" : "DELETE"
    }
    /// How `gcloud compute ssh` reaches a box: "auto" (gcloud decides), "iap" or "internal".
    static var provisionSSHVia: String {
        let v = profileField("sshVia", legacy: "provisionSSHVia"); return ["iap", "internal"].contains(v) ? v : "auto"
    }
    /// The flag that routes the GPU probe, Copy SSH and Open in Terminal that way.
    static var sshViaFlags: [String] {
        switch provisionSSHVia {
        case "iap": return ["--tunnel-through-iap"]
        case "internal": return ["--internal-ip"]
        default: return []
        }
    }
    /// A bool field of the active profile, else the flat legacy key, else `def`.
    private static func profileFlag(_ field: String, legacy: String, _ def: Bool) -> Bool {
        activeProfileObj()?[field] as? Bool ?? d.object(forKey: legacy) as? Bool ?? def
    }
    /// Boot-disk type outside the Hyperdisk families (pd-balanced…); "" = pd-ssd (Provisioner.diskType).
    static var provisionBootDiskType: String { profileField("bootDiskType", legacy: "provisionBootDiskType") }
    /// Extra `gcloud compute instances create` flags, whitespace-separated, for what an org policy or a
    /// reservation needs (e.g. --shielded-secure-boot); Provisioner.createFlags says which pass. Settings
    /// shows it read-only. Tauri's provision_create_flags.
    static var provisionCreateFlags: String { profileField("createFlags", legacy: "provisionCreateFlags") }
    /// Boot-disk size (GB) Add machine and price alerts start from: 100 unless set, 20…4000.
    static var provisionBootDiskGB: Int {
        min(4000, max(20, activeProfileObj()?["bootDiskGB"] as? Int ?? d.object(forKey: "provisionBootDiskGB") as? Int ?? 100))
    }

    /// The Settings window's provisioning keys → the active profile's field names (profileField).
    private static let profileFields = [
        "provisionProject": "project", "provisionServiceAccount": "serviceAccount", "provisionImage": "image",
        "provisionStartupScript": "startupScript", "provisionExtraMetadata": "extraMetadata",
        "provisionNetwork": "network", "provisionSubnet": "subnet", "provisionSubnetProject": "subnetProject",
        "provisionExternalIP": "externalIP", "provisionSSHVia": "sshVia", "provisionOSLogin": "osLogin",
        "provisionInstallGPUDriver": "installGPUDriver", "provisionLabels": "labels",
        "provisionNetworkTags": "networkTags", "provisionZones": "zones", "provisionSpotTermination": "spotTermination",
    ]
    /// A Save's changes with the provisioning keys moved into the active profile when profiles are in
    /// use: it shadows the flat keys, so an edit written there would never apply. Tauri's
    /// Settings::route_to_profile.
    static func routeToProfile(_ changes: [String: Any]) -> [String: Any] {
        guard var arr = d.array(forKey: "provisionProfiles") as? [[String: Any]], !arr.isEmpty else { return changes }
        let i = activeProfileIndex(arr)
        var out = changes
        for (key, field) in profileFields { if let v = out.removeValue(forKey: key) { arr[i][field] = v } }
        if out.count != changes.count { out["provisionProfiles"] = arr }
        return out
    }

    /// What the accrued history is computed from, as one comparable string: a change to any of these
    /// (a Save, or the other app's write) recomputes the windows now, as Tauri's settings_changed.
    static var historyInputs: String {
        let keys = ["projectIDs", "nebiusProjects", "priceOverridesSpot", "priceOverridesOnDemand", "useBillingCatalog",
                    "billingEnabled", "billingTable", "billingProject", "gpuOnly"]
        let v = Dictionary(uniqueKeysWithValues: keys.map { ($0, d.object(forKey: $0) ?? NSNull()) })
        return (try? JSONSerialization.data(withJSONObject: v, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private static func trimmed(_ key: String) -> String {
        (d.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Settings that make sense to share with a teammate (deployment/team config) — the
    /// provisioning template, projects, billing, and manual pricing: what Save to file… exports
    /// and the team template fills. Deliberately excludes personal items: the machine-name
    /// identifier, the Slack webhook, and alert prefs.
    static let shareableKeys = [
        "orgName",
        "useBillingCatalog",
        "projectIDs", "nebiusProjects",
        "provisionProfile", "provisionProfiles",
        "provisionProject", "provisionServiceAccount", "provisionImage",
        "provisionStartupScript", "provisionExtraMetadata",
        "provisionNetwork", "provisionSubnet", "provisionSubnetProject", "provisionExternalIP", "provisionSSHVia",
        "provisionOSLogin", "provisionInstallGPUDriver", "provisionLabels", "provisionNetworkTags",
        "provisionZones", "provisionSpotTermination", "provisionBootDiskGB", "provisionBootDiskType", "provisionCreateFlags",
        "billingEnabled", "billingTable", "billingProject",
        "priceOverridesSpot", "priceOverridesOnDemand",
    ]

    /// Every key the settings file holds — all the Settings window, the right-click menu and the
    /// name/watch fields edit. App state (price alerts, box notes, pending boxes, widget width,
    /// dismissed update) stays in UserDefaults; the Slack webhook lives in the keychain.
    static let fileKeys = shareableKeys + [
        Config.nameFilterKey, "watchList", "saKeyPath", "repoPath", "refresh", "keepOnTop", "trayMode",
        "widgetOpacity", "utilStat", "utilSources", "alertCountsNet", "alertThreshold", "alertDurationMin",
        "autoCloseEnabled", "autoCloseThreshold", "autoCloseDurationMin",
        "accruedSpendOn", "leaderboardOn", "leaderboardN", "leaderPeriod", "notifyOn", "sshProbe", "gpuOnly",
    ]

    /// First thing at launch: the old settings into the file, the Slack webhook into the keychain,
    /// then the team template (<repoPath>/gcpilot-settings.json) fills shareable keys still missing.
    /// Not with $GCPILOT_SETTINGS: UserDefaults and the keychain are the real ones, and the once-only
    /// stamp would land in the real domain while the settings went to the override.
    static func migrate() {
        guard ProcessInfo.processInfo.environment["GCPILOT_SETTINGS"] == nil else { return }
        let ud = UserDefaults.standard
        let r = migrate(old: ud.dictionaryRepresentation()) {
            Keychain.get("slackWebhook") != nil || Keychain.set("slackWebhook", $0)
        }
        if r.migrated { ud.set(true, forKey: "settingsMigrated") }
        if r.dropHook { ud.removeObject(forKey: "slackWebhook") }   // only once the keychain holds it
        // A key pasted as the path (older builds stored whatever was typed there): never read from here again.
        if ud.string(forKey: "saKeyPath").map({ holdsKey("saKeyPath", $0) }) == true { ud.removeObject(forKey: "saKeyPath") }
    }

    /// The launch migration over `old` (this app's UserDefaults): its settings fill only the keys the
    /// file lacks, so a file the other app made is never overwritten, and only once (settingsMigrated),
    /// so a key later removed from the file stays removed. A file with no personal key but repoPath is an
    /// old build's team seed (those builds read this path as one, under this store), so there the store's
    /// shareable keys win, as they did then. `stash` stores the webhook (true once the keychain holds it).
    /// A value holding a pasted key (holdsKey) stays out, as Save drops it. The team template fills every
    /// launch, its keys checked the same way. Tauri's settings::migrate matches.
    static func migrate(old: [String: Any], into file: SettingsFile = .shared,
                        stash: (String) -> Bool) -> (migrated: Bool, dropHook: Bool) {
        let keep = old.filter { fileKeys.contains($0.key) && !holdsKey($0.key, $0.value) }
        let seed = !fileKeys.contains { !shareableKeys.contains($0) && $0 != "repoPath" && file.object(forKey: $0) != nil }
        let migrated = old["settingsMigrated"] as? Bool == true
            || (file.merge(keep.filter { shareableKeys.contains($0.key) }, fillOnly: !seed)
                && file.merge(keep.filter { !shareableKeys.contains($0.key) }, fillOnly: true))
        let dropHook = (old["slackWebhook"] as? String).map { $0.isEmpty || stash($0) } ?? false
        let repo = (file.string(forKey: "repoPath") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !repo.isEmpty, let data = FileManager.default.contents(atPath: repo + "/gcpilot-settings.json"),
           let team = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            file.merge(team.filter { shareableKeys.contains($0.key) && !holdsKey($0.key, $0.value) }, fillOnly: true)
        }
        return (migrated, dropHook)
    }
}

// ── Provisioning (create / close machines) ─────────────────────────────────────
// Deployment-specific inputs (project, image, service account, metadata, network,
// boot disk) are USER settings — see Config.Settings.provision*. Only the generic,
// public GPU/zone catalog lives here.
enum Provision {
    /// A provisionable GPU type: accelerator, per-GPU VRAM (GB; 0 for CPU), the machine type per
    /// count, and the zones GCP offers it in (gcloud compute accelerator-types list, 2026-09-30; a
    /// create also intersects them with the live list). For CPU-only types (empty
    /// `accelerator`), the count is the number of vCPUs.
    struct GPU: Identifiable {
        let name: String, accelerator: String, vramGB: Int
        let machineTypes: [Int: String]
        let zones: [String]
        var id: String { name }
        var isCPU: Bool { accelerator.isEmpty }
        /// GCP's counts, and with Nebius set up Nebius's (B300 has only those).
        var counts: [Int] { Set(machineTypes.keys).union(Settings.nebiusProjects.isEmpty ? [] : Nebius.counts(name)).sorted() }
        /// Total RAM for a CPU machine of `vcpus` vCPUs (GB/vCPU by family). CPU only.
        func ramGB(_ vcpus: Int) -> Int { vcpus * (name.contains("highmem") ? 8 : 4) }

        /// Type-dropdown label: GPUs show per-GPU VRAM; CPU families show their vCPU + RAM ranges
        /// (the exact size is the vCPU count picked below) so you can see cores/RAM before choosing.
        var menuLabel: String {
            if isCPU, let lo = counts.first, let hi = counts.last {
                return "\(name) · \(lo)–\(hi) vCPU · \(ramGB(lo))–\(ramGB(hi)) GB RAM"
            }
            // a4x is Arm64 (gcloud compute machine-types describe): an x86_64 boot image can't start it.
            return (vramGB > 0 ? "\(name) · \(vramGB)GB" : name) + (name == "GB200" ? " · needs an arm64 image" : "")
        }
    }

    /// US first, then the rest, as every table.
    static let h100Zones = [
        "us-central1-a", "us-central1-b", "us-central1-c", "us-east4-a", "us-east4-b", "us-east4-c", "us-east5-a",
        "us-west1-a", "us-west1-b", "us-west4-a", "asia-east1-c", "asia-northeast1-b", "asia-northeast1-c",
        "asia-northeast3-a", "asia-northeast3-c", "asia-south1-b", "asia-south1-c", "asia-south2-b",
        "asia-southeast1-b", "asia-southeast1-c", "australia-southeast1-c", "australia-southeast2-b",
        "europe-north1-c", "europe-west1-b", "europe-west1-c", "europe-west2-b", "europe-west2-c", "europe-west3-a",
        "europe-west3-c", "europe-west4-b", "europe-west4-c", "europe-west9-c", "northamerica-northeast2-c"]

    /// CPU machines run nearly everywhere: a create takes the live list (Provision.zones), and this
    /// representative set (region drives price) only stands in without it.
    static let cpuZones = ["us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f",
                           "us-east1-b", "us-east4-a", "us-west1-a", "europe-west1-b",
                           "europe-west4-a", "asia-southeast1-a", "asia-northeast1-a"]

    static let gpus: [GPU] = [
        GPU(name: "H100", accelerator: "nvidia-h100-80gb", vramGB: 80,
            machineTypes: [1: "a3-highgpu-1g", 2: "a3-highgpu-2g", 4: "a3-highgpu-4g", 8: "a3-highgpu-8g"],
            zones: h100Zones),
        // a3-megagpu-8g, not its GPU: 21 of the H100's zones (machine-types list and the SkyPilot catalog).
        GPU(name: "H100-MEGA", accelerator: "nvidia-h100-mega-80gb", vramGB: 80, machineTypes: [8: "a3-megagpu-8g"],
            zones: ["us-central1-a", "us-central1-b", "us-central1-c", "us-east4-a", "us-east4-b", "us-east4-c",
                    "us-east5-a", "us-west1-a", "us-west1-b", "us-west4-a", "asia-east1-c", "asia-northeast1-b",
                    "asia-southeast1-b", "asia-southeast1-c", "australia-southeast1-c", "europe-north1-c",
                    "europe-west1-b", "europe-west1-c", "europe-west3-c", "europe-west4-b", "europe-west4-c"]),
        GPU(name: "H200", accelerator: "nvidia-h200-141gb", vramGB: 141, machineTypes: [8: "a3-ultragpu-8g"],
            zones: ["us-central1-b", "us-east4-b", "us-east5-a", "us-south1-b", "us-west1-c",
                    "europe-west1-b", "europe-west4-a", "asia-south1-b", "asia-south2-c"]),
        GPU(name: "A100", accelerator: "nvidia-tesla-a100", vramGB: 40,
            machineTypes: [1: "a2-highgpu-1g", 2: "a2-highgpu-2g", 4: "a2-highgpu-4g",
                           8: "a2-highgpu-8g", 16: "a2-megagpu-16g"],
            zones: ["us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f", "us-east1-b", "us-west1-b",
                    "us-west3-b", "us-west4-b", "asia-northeast1-a", "asia-northeast1-c", "asia-northeast3-a",
                    "asia-northeast3-b", "asia-southeast1-a", "asia-southeast1-b", "asia-southeast1-c",
                    "europe-west4-a", "europe-west4-b", "me-west1-a", "me-west1-c"]),
        GPU(name: "A100-80", accelerator: "nvidia-a100-80gb", vramGB: 80,
            machineTypes: [1: "a2-ultragpu-1g", 2: "a2-ultragpu-2g", 4: "a2-ultragpu-4g", 8: "a2-ultragpu-8g"],
            zones: ["us-central1-a", "us-central1-c", "us-east4-c", "us-east5-a", "us-east5-b",
                    "europe-west4-a", "asia-southeast1-c"]),
        GPU(name: "B200", accelerator: "nvidia-b200", vramGB: 180, machineTypes: [8: "a4-highgpu-8g"],
            zones: ["us-central1-b", "us-east1-b", "us-east1-d", "us-east4-b", "us-south1-b", "us-west2-c",
                    "us-west3-b", "us-west3-c", "asia-northeast1-b", "asia-south2-c", "asia-southeast1-b",
                    "europe-north1-b", "europe-north1-c", "europe-west1-b", "europe-west4-b"]),
        // Nebius only (Nebius.swift): GCP has no B300 machine type. 270 GB: docs.nebius.com/compute/virtual-machines/types.
        GPU(name: "B300", accelerator: "nvidia-b300", vramGB: 270, machineTypes: [:], zones: []),
        // 186 GB: a4x-highgpu-4g's 744 GB over its 4 GPUs (GCP's GPU machine table).
        GPU(name: "GB200", accelerator: "nvidia-gb200", vramGB: 186, machineTypes: [4: "a4x-highgpu-4g"],
            zones: ["us-central1-a", "us-central1-b", "us-east1-d", "us-east4-b", "europe-west4-b"]),
        GPU(name: "L4", accelerator: "nvidia-l4", vramGB: 24,
            machineTypes: [1: "g2-standard-4", 2: "g2-standard-24", 4: "g2-standard-48", 8: "g2-standard-96"],
            zones: ["us-central1-a", "us-central1-b", "us-central1-c", "us-east1-b", "us-east1-c", "us-east1-d",
                    "us-east4-a", "us-east4-c", "us-west1-a", "us-west1-b", "us-west1-c", "us-west4-a",
                    "us-west4-c", "asia-east1-a", "asia-east1-b", "asia-east1-c", "asia-northeast1-a",
                    "asia-northeast1-b", "asia-northeast1-c", "asia-northeast3-a", "asia-northeast3-b",
                    "asia-south1-a", "asia-south1-b", "asia-south1-c", "asia-southeast1-a", "asia-southeast1-b",
                    "asia-southeast1-c", "europe-west1-b", "europe-west1-c", "europe-west2-a", "europe-west2-b",
                    "europe-west3-a", "europe-west3-b", "europe-west4-a", "europe-west4-b", "europe-west4-c",
                    "europe-west6-b", "europe-west6-c", "me-central2-a", "me-central2-c",
                    "northamerica-northeast1-b", "northamerica-northeast1-c", "northamerica-northeast2-a",
                    "northamerica-northeast2-b"]),
        // The zones the SkyPilot catalog prices RTXPRO6000 in, 2026-09-30.
        GPU(name: "RTX-PRO-6000", accelerator: "nvidia-rtx-pro-6000", vramGB: 96,
            machineTypes: [1: "g4-standard-48", 2: "g4-standard-96", 4: "g4-standard-192", 8: "g4-standard-384"],
            zones: ["us-central1-b", "us-central1-c", "us-central1-f", "us-east1-b", "us-east1-d", "us-east4-b",
                    "us-east4-c", "us-east5-a", "us-east5-b", "us-east5-c", "us-south1-a", "us-south1-b", "us-west1-a",
                    "us-west1-b", "us-west1-c", "us-west3-a", "us-west4-a", "us-west4-b", "us-west4-c", "asia-east1-a",
                    "asia-east1-b", "asia-south1-c", "asia-south2-a", "asia-south2-c", "asia-southeast1-a",
                    "asia-southeast1-b", "asia-southeast1-c", "asia-southeast2-b", "asia-southeast2-c",
                    "europe-north1-a", "europe-north1-b", "europe-north1-c", "europe-west1-b", "europe-west1-c",
                    "europe-west10-b", "europe-west2-b", "europe-west2-c", "europe-west4-a", "europe-west4-b",
                    "europe-west4-c", "europe-west8-b", "europe-west8-c", "me-central2-a"]),
        // T4 and V100 ride an n1 host with --accelerator (8 vCPUs per GPU, within GCP's per-count n1 limits).
        GPU(name: "T4", accelerator: "nvidia-tesla-t4", vramGB: 16,
            machineTypes: [1: "n1-standard-8", 2: "n1-standard-16", 4: "n1-standard-32"],
            zones: ["us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f", "us-east1-b", "us-east1-c",
                    "us-east1-d", "us-east4-a", "us-east4-b", "us-east4-c", "us-west1-a", "us-west1-b",
                    "us-west2-b", "us-west2-c", "us-west3-b", "us-west4-a", "us-west4-b", "asia-east1-a",
                    "asia-east1-c", "asia-east2-a", "asia-east2-c", "asia-northeast1-a", "asia-northeast1-c",
                    "asia-northeast3-b", "asia-northeast3-c", "asia-south1-a", "asia-south1-b", "asia-southeast1-a",
                    "asia-southeast1-b", "asia-southeast1-c", "asia-southeast2-a", "asia-southeast2-b",
                    "australia-southeast1-a", "australia-southeast1-c", "europe-central2-b", "europe-central2-c",
                    "europe-west1-b", "europe-west1-c", "europe-west1-d", "europe-west2-a", "europe-west2-b",
                    "europe-west3-b", "europe-west4-a", "europe-west4-b", "europe-west4-c", "me-west1-b",
                    "me-west1-c", "northamerica-northeast1-c", "southamerica-east1-a", "southamerica-east1-b",
                    "southamerica-east1-c"]),
        GPU(name: "V100", accelerator: "nvidia-tesla-v100", vramGB: 16,
            machineTypes: [1: "n1-standard-8", 2: "n1-standard-16", 4: "n1-standard-32", 8: "n1-standard-64"],
            zones: ["us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f", "us-east1-b", "us-east1-c",
                    "us-west1-a", "us-west1-b", "asia-east1-c", "europe-west4-a", "europe-west4-b", "europe-west4-c"]),
        // CPU-only (no accelerator). "count" = vCPUs; RAM by family (standard 4GB/vCPU, highmem 8).
        GPU(name: "CPU n2-standard", accelerator: "", vramGB: 0,
            machineTypes: [2: "n2-standard-2", 4: "n2-standard-4", 8: "n2-standard-8",
                           16: "n2-standard-16", 32: "n2-standard-32", 64: "n2-standard-64"], zones: cpuZones),
        GPU(name: "CPU n2-highmem", accelerator: "", vramGB: 0,
            machineTypes: [2: "n2-highmem-2", 4: "n2-highmem-4", 8: "n2-highmem-8",
                           16: "n2-highmem-16", 32: "n2-highmem-32"], zones: cpuZones),
        GPU(name: "CPU e2-standard", accelerator: "", vramGB: 0,
            machineTypes: [2: "e2-standard-2", 4: "e2-standard-4", 8: "e2-standard-8",
                           16: "e2-standard-16", 32: "e2-standard-32"], zones: cpuZones),
    ]

    /// nil for a type this build doesn't list (a saved request or alert from another build): never a
    /// stand-in, which would buy the wrong box. Tauri's config::provision_gpu.
    static func gpu(_ name: String) -> GPU? { gpus.first { $0.name == name } }

    /// Run-duration choices (hours) for the Add-machine "Run for" control.
    static let runDurationChoices = [1, 2, 4, 8, 12, 24, 48, 72, 168]

    /// Reverse a machine type back to (GPU name, count), e.g. "a3-megagpu-8g" → ("H100-MEGA", 8) —
    /// rebuilds a create request from a running box (price-swap). nil for an n1 host:
    /// n1-standard-8 is both a 1×T4 and a 1×V100.
    static func from(machineType mt: String) -> (gpu: String, count: Int)? {
        guard !Config.gpusAttached(mt) else { return nil }
        for g in gpus { for (c, m) in g.machineTypes where m == mt { return (g.name, c) } }
        return nil
    }

    /// The Area picker. Raw values are saved in pending boxes and alerts, and match Tauri's.
    enum Scope: String, CaseIterable, Identifiable {
        case all = "All areas", us = "US only", intl = "International", americas = "Americas",
             europe = "Europe", apac = "Asia-Pacific", me = "Middle East", africa = "Africa"
        var id: String { rawValue }
        /// Whether `zone` is in this area, by its region prefix (config::in_scope).
        func contains(_ zone: String) -> Bool {
            switch self {
            case .all: return true
            case .us: return zone.hasPrefix("us-")
            case .intl: return !zone.hasPrefix("us-")
            case .americas: return ["us-", "northamerica-", "southamerica-"].contains(where: zone.hasPrefix)
            case .europe: return zone.hasPrefix("europe-")
            case .apac: return ["asia-", "australia-"].contains(where: zone.hasPrefix)
            case .me: return zone.hasPrefix("me-")
            case .africa: return zone.hasPrefix("africa-")   // CPU types only: no GPU zone there
            }
        }
    }
    /// The zones a create may try in `scope`: the zones setting when set, else the GPU's own list. A CPU
    /// type takes `live` instead (the zones GCP offers its machine type in; empty = unknown), as it runs
    /// nearly everywhere: cpuZones only stands in without it. config::zones_for.
    static func zones(_ gpu: GPU, _ scope: Scope, live: [String] = []) -> [String] {
        let custom = Settings.provisionZones
        return (!custom.isEmpty ? custom : gpu.isCPU && !live.isEmpty ? live : gpu.zones).filter(scope.contains)
    }

    /// `zones` limited to those GCP offers the GPU in (`offered`, the live list; empty = unknown). A
    /// static table that matches none of them falls back to itself; the user's own list (`strict`) doesn't.
    static func offeredOnly(_ zones: [String], offered: [String], strict: Bool) -> [String] {
        guard !offered.isEmpty else { return zones }
        let nebius = { (z: String) in Nebius.region(z) != nil }   // not GCP's to offer
        let live = zones.filter { offered.contains($0) || nebius($0) }
        return live.allSatisfy(nebius) && !strict ? zones : live
    }
}

/// How a box is bought: spot (preemptible, ~⅓ the price) or on-demand.
enum Provisioning: String, CaseIterable, Identifiable {
    case spot, onDemand = "on-demand"
    var id: String { rawValue }
    var label: String { self == .onDemand ? "On-demand" : "Spot" }
}
