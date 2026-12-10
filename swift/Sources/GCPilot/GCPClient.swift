import Foundation
import Security

// MARK: - Service account key loading

struct ServiceAccount {
    let clientEmail: String
    let privateKeyPEM: String
    let tokenURI: String

    static func load() async throws -> ServiceAccount { try await parse(keyJSON()) }

    static func parse(_ json: Data) throws -> ServiceAccount {
        guard let obj = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let email = obj["client_email"] as? String,
              let pk = obj["private_key"] as? String else {
            throw AppError("service-account JSON missing client_email / private_key")
        }
        let tokenURI = (obj["token_uri"] as? String) ?? "https://oauth2.googleapis.com/token"
        return ServiceAccount(clientEmail: email, privateKeyPEM: pk, tokenURI: tokenURI)
    }

    /// 1) Keychain  2) Settings SA-key path  3) $GCP_SA_KEY  4) ~/.config/gcpilot/sa-key.json
    private static func keyJSON() async throws -> Data {
        if let d = await fromKeychain() { return d }
        let fm = FileManager.default
        let path = !Settings.saKeyPath.isEmpty ? Settings.saKeyPath
            : (ProcessInfo.processInfo.environment["GCP_SA_KEY"]
               ?? (fm.homeDirectoryForCurrentUser.path + "/.config/gcpilot/sa-key.json"))
        if let d = fm.contents(atPath: path) { return d }
        throw AppError("no SA key in Keychain (service 'GCPilot', account 'saKey') or at \(path)")
    }

    /// Reads the key via `security` — works from an unsigned binary with no entitlements. The item
    /// the READMEs have you store: service "GCPilot", account "saKey" (the Tauri app reads the same).
    private static func fromKeychain() async -> Data? {
        let r = await Exec.run("/usr/bin/security", ["find-generic-password", "-s", "GCPilot", "-a", "saKey", "-w"], timeout: 10)
        let s = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard r.status == 0, !s.isEmpty else { return nil }
        // `security -w` hex-encodes secrets containing newlines — a key JSON stored as the
        // multi-line file rather than squashed to one line. JSON always contains non-hex chars ({, "),
        // so an all-hex string can only be the encoded form.
        if s.count.isMultiple(of: 2), s.allSatisfy(\.isHexDigit) {
            var bytes = [UInt8](); bytes.reserveCapacity(s.count / 2)
            var i = s.startIndex
            while i < s.endIndex {
                let j = s.index(i, offsetBy: 2)
                guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
                bytes.append(b); i = j
            }
            return Data(bytes)
        }
        return s.data(using: .utf8)
    }
}

// MARK: - RS256 signing (Security framework)

enum RSA {
    static func signRS256(_ message: Data, pemPKCS8 pem: String) throws -> Data {
        // SecItemImport takes PKCS#8 PEM directly (nil keychain -> floating key,
        // no entitlements, no keychain write).
        var fmt = SecExternalFormat.formatUnknown
        var type = SecExternalItemType.itemTypePrivateKey
        var items: CFArray?
        let status = SecItemImport(Data(pem.utf8) as CFData, nil, &fmt, &type, [], nil, nil, &items)
        guard status == errSecSuccess, let key = (items as? [SecKey])?.first else {
            throw AppError("key import failed (status \(status))")
        }
        var err: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(
            key, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, &err) else {
            throw AppError("signing failed (\(errString(err)))")
        }
        return sig as Data
    }

    private static func errString(_ e: Unmanaged<CFError>?) -> String {
        guard let e = e else { return "unknown" }
        return String(describing: e.takeRetainedValue())
    }
}

// MARK: - GCP client

actor GCPClient {
    private var cachedToken: (value: String, exp: Date)?
    private var lastAll: [Box] = []        // every running box, gpuOnly or not (the windows' and advisor's running set)
    private var lastPrefix = ""
    private var catalogCache: (cat: SkyCatalog?, at: Date)?
    private var billingCache: (prices: BillingCatalog.GPUPrices?, at: Date, complete: Bool)?
    private var billingGPU: BillingCatalog.GPUPrices?   // live GPU prices for the current pass; nil = use SkyPilot
    private var transferPrices: (prices: Transfer.Prices?, at: Date)?   // Cloud Storage's transfer prices; nil = failed

    /// Parsed price catalog, memoized so we don't re-read/parse the whole CSV on every
    /// poll or re-probe the CDN on the live() critical path. Refresh every 6h when we
    /// have prices; retry every 10 min while we have none (offline first run).
    private func priceCatalog() async -> SkyCatalog? {
        if let c = catalogCache,
           Date().timeIntervalSince(c.at) < (c.cat == nil ? 600 : 6 * 3600) { return c.cat }
        let cat = await SkyCatalog.loadOrFetch()
        catalogCache = (cat, Date())
        return cat
    }

    /// Live GPU prices from the Cloud Billing Catalog (opt-in), memoized 6h. Sets `billingGPU`
    /// for the current pass so rate() picks it up. No-op (nil) when the toggle is off.
    private func refreshBilling(token: String) async {
        guard Settings.useBillingCatalog else { billingGPU = nil; return }
        if let c = billingCache {
            let ttl: TimeInterval = c.complete ? 6 * 3600 : 600   // partial/failed → retry soon
            if Date().timeIntervalSince(c.at) < ttl { billingGPU = c.prices; return }
        }
        var r = await BillingCatalog.fetch(token: token)
        // A viewer SA key usually can't read the billing SKU catalog (it's GLOBAL public pricing,
        // not project data), so when the SA path yields nothing, refetch with the user's gcloud
        // login — WITHOUT touching cachedToken, so SA auth still drives every other request.
        if (r?.prices.isEmpty ?? true), (try? await ServiceAccount.load()) != nil, let g = try? await gcloudTokenRaw() {
            r = await BillingCatalog.fetch(token: g)
        }
        billingGPU = r?.prices
        billingCache = (r?.prices, Date(), r?.complete ?? false)
    }

    /// Cloud Storage's transfer prices, 6h TTL (10min after a failure). A viewer SA key may not read the
    /// price list, so a failed SA read tries the gcloud login, as refreshBilling does.
    private func refreshTransferPrices(token: String) async -> Transfer.Prices? {
        if let c = transferPrices, Date().timeIntervalSince(c.at) < (c.prices == nil ? 600 : 6 * 3600) { return c.prices }
        var p = await Transfer.prices(token: token)
        if p == nil, (try? await ServiceAccount.load()) != nil, let g = try? await gcloudTokenRaw() {
            p = await Transfer.prices(token: g)
        }
        transferPrices = (p, Date())
        return p
    }

    /// Fast pass, with a one-shot auth retry: a cached token that GCP later rejects (401/403
    /// — e.g. the gcloud session expired) is dropped and refetched. That auto-recovers once
    /// the user reauths, and turns a raw "HTTP 401" into gcloudToken()'s clear reauth message.
    /// GCP down never hides the Nebius boxes, as a Nebius project that fails never hides GCP's: they
    /// show, with "GCP: <reason>" as a project error.
    func live(nameFilter: String, progress: @Sendable (String) -> Void) async throws -> Snapshot {
        do { return try await liveOnce(nameFilter: nameFilter, gcp: true, progress: progress) }
        catch {
            var failure = error
            if isAuthError(error) {
                cachedToken = nil
                do { return try await liveOnce(nameFilter: nameFilter, gcp: true, progress: progress) }
                catch { failure = error }
            }
            guard !Settings.projectIDs.isEmpty, !Settings.nebiusProjects.isEmpty,
                  var snap = try? await liveOnce(nameFilter: nameFilter, gcp: false, progress: progress) else { throw failure }
            snap.projectErrors.insert("GCP: \(failure.localizedDescription)", at: 0)
            return snap
        }
    }

    private func isAuthError(_ e: Error) -> Bool {
        let s = String(describing: e)
        return s.contains("HTTP 401") || s.contains("HTTP 403")
    }

    static let noProjects = "no projects set — Settings › Connection"

    /// Per-project listings → those that answered + "project X: reason" for the rest, so one
    /// denied / deleted / API-disabled project no longer blanks the others. Throws only when every
    /// project failed (the first reason — auth errors keep their "HTTP 401/403" for the retry).
    static func mergeProjects<T>(_ results: [(String, Result<T, Error>)]) throws -> (ok: [(String, T)], errors: [String]) {
        var ok: [(String, T)] = [], errors: [String] = []
        for (p, r) in results {
            switch r {
            case .success(let v): ok.append((p, v))
            case .failure(let e): errors.append("project \(p): \(e.localizedDescription)")
            }
        }
        if ok.isEmpty, let first = errors.first { throw AppError(first) }
        return (ok, errors)
    }

    /// Live meter data (boxes, rate, GPU utilization). Reports each phase via `progress`. `gcp` false
    /// reads Nebius alone (live(): GCP is down).
    private func liveOnce(nameFilter: String, gcp: Bool, progress: @Sendable (String) -> Void) async throws -> Snapshot {
        let projects = gcp ? Settings.projectIDs : [], nebius = Settings.nebiusProjects
        guard !projects.isEmpty || !nebius.isEmpty else { throw AppError(Self.noProjects) }   // else a silent $0 "LIVE"
        // Nebius alone needs no GCP sign-in: with no GCP project, no GCP read below asks anything.
        var token = ""
        if !projects.isEmpty {
            progress("authenticating…")
            token = try await accessToken()
            await refreshBilling(token: token)
        }
        let catalog = await priceCatalog()
        // A substring, so the identifier works wherever it appears in a box name and needs no
        // separators; the model keeps it in GCE name characters (gceChars), as GCE names are.
        let prefix = nameFilter   // "" = no filter
        lastPrefix = prefix
        var all: [Box] = []                          // every running GPU box (for the leaderboard)
        var listed: [(String, Result<[Data], Error>)] = []
        for project in projects {
            progress("listing instances — \(project)…")
            do { listed.append((project, .success(try await list(project: project, token: token)))) }
            catch { listed.append((project, .failure(error))) }
        }
        let (ok, listErrors) = try Self.mergeProjects(listed)
        var projectErrors = listErrors
        for (project, pages) in ok { for data in pages { Self.collect(data, project: project, into: &all) } }
        all = Self.dedupe(all)
        var nebiusAnswered = false
        for (region, p) in nebius {
            progress("listing instances — Nebius \(p)…")
            do { all += try await Nebius.list(project: p, region: region); nebiusAnswered = true }
            catch { projectErrors.append("Nebius project \(p): \(error.localizedDescription)") }
        }
        // No project of either cloud answered: offline, as mergeProjects is for GCP's, never a $0 LIVE.
        if ok.isEmpty, !nebiusAnswered, let first = projectErrors.first { throw AppError(first) }
        if !nebius.isEmpty { _ = await Nebius.spotPrices() }   // rate() reads them for the Nebius rows
        // Every running box, before gpuOnly: a CPU box missing here would read as stopped, its disk as
        // idle and its audit history as billing until now.
        let running = all
        if Settings.gpuOnly { all = all.filter { $0.gpus > 0 } }
        // "Mine" = name-filter match, PLUS any watch-list box (an IP/name the user follows even
        // though it isn't theirs). Empty filter already shows everything, so watch is moot there.
        let boxes = prefix.isEmpty ? all : all.filter { b in
            b.name.lowercased().contains(prefix) || !Settings.watchMatches(name: b.name, ip: b.ip).isEmpty
        }
        progress("reading GPU utilization…")
        let answered = ok.map { $0.0 }
        // Only a project holding one of the boxes has a series to give (a failed one's boxes aren't listed).
        let stats = await Monitoring.gpuStats(projects: answered.filter(Set(all.map(\.project)).contains),
                                              only: Set(all.map(\.id)), token: token)
        // Network in/out per box, so GPUs idling on a download or upload read as such.
        let net = await Monitoring.netStats(projects: answered.filter(Set(all.map(\.project)).contains), token: token)
        lastAll = running
        var snap = build(boxes, stats: stats, catalog: catalog)
        snap.projectErrors = projectErrors
        snap.allRows = makeRows(all, stats, catalog)
        snap.rows = Self.withNet(snap.rows, net)
        snap.allRows = Self.withNet(snap.allRows, net)
        // Disks keep billing per GB-month with nothing running on them. Name-filtered like the
        // rows, so the widget stays about YOUR spend.
        snap.idleDisks = await idleDisks(running: Set(running.map { "\($0.zone)/\($0.name)" }), prefix: prefix, projects: answered)
        return snap
    }

    /// Slow pass — accrued cost per window from a year of audit-log history + current
    /// uptime, and this month's data transfer. Run after live() so the widget shows immediately.
    func windows() async throws -> Windows {
        let projects = Settings.projectIDs
        // Nebius alone: no GCP sign-in, and no audit, transfer or billing read (each lists no project).
        var token = ""
        if !projects.isEmpty {
            token = try await accessToken()
            await refreshBilling(token: token)
        }
        let catalog = await priceCatalog()
        let now = Date()
        // Every box's history (the leaderboard is org-wide); windowedCost keeps yours for the windows.
        let audit = await Audit.events(projects: projects,
                                       since: now.addingTimeInterval(-365 * 24 * 3600), token: token)
        // Any logs-denied project may hold a box of yours that ran and was deleted: no running box shows it.
        let incomplete = !audit.deniedProjects.isEmpty
        // Always reconstructed from the audit logs: the money windows, the per-user board, AND the box
        // lifespans the usage-over-time plot needs. Unpriced = GPU-hours.
        func reconstruct(priced: Bool) -> Windows {
            var w = Self.windowedCost(events: audit.events, all: lastAll, prefix: lastPrefix, now: now, priced: priced,
                                      gpuOnly: Settings.gpuOnly) {
                self.rate(catalog, mt: $0, region: $1, spot: $2, attached: $3).hr
            }
            w.costIncomplete = incomplete
            return w
        }
        let moved = await Transfer.month(projects: projects, token: token,
                                         prices: { await self.refreshTransferPrices(token: token) })
        var auditW = reconstruct(priced: true)
        auditW.transfer = moved
        guard Settings.billingEnabled, !projects.isEmpty else { return auditW }

        // Billing-exact path (Cloud Billing export to BigQuery) — override the grid/board
        // money with exact figures, but keep the audit intervals for the plot.
        if var w = await Billing.windows(table: Settings.billingTable, project: Settings.billingProject,
                                         projects: projects, prefix: lastPrefix, token: token) {
            w.costIntervals = auditW.costIntervals
            w.costIncomplete = incomplete
            w.transfer = moved
            return w
        }
        // The user REQUIRED billing but it failed — don't pass reconstructed estimates off
        // as exact dollars; show GPU-hours of usage instead and flag it.
        var w = reconstruct(priced: false)
        w.billingFailed = true
        w.transfer = moved
        return w
    }

    /// The advisor's complete audit history for (projects, lookback days), kept 10 min: a Risk change only
    /// re-runs the math on it. Tauri's Client.advisor_events.
    private var advisorEvents: (events: [AuditEvent], projects: [String], days: Int, at: Date)?

    /// Commitment (CUD) advisor — billing-account-wide, from OBSERVED usage history.
    /// Advisory only; never purchases. `floorPct` is the conservative usage percentile.
    func advisor(lookbackDays: Int, floorPct: Double) async throws -> AdvisorReport {
        let token = try await accessToken()
        await refreshBilling(token: token)
        let catalog = await priceCatalog()
        let now = Date(), projects = Settings.projectIDs
        let events: [AuditEvent]
        if let c = advisorEvents, c.projects == projects, c.days == lookbackDays, now.timeIntervalSince(c.at) < 600 {
            events = c.events
        } else {
            // A year back, as windows(): a box started before the lookback and still running past its start
            // needs its insert, or the advisor misses the hours it ran inside the lookback.
            let audit = await Audit.events(projects: projects, since: now.addingTimeInterval(-365 * 24 * 3600),
                                           token: token)
            // No history at all (Logging denied or failed) is no report, not one that reads "nothing to commit";
            // a partial one is used, not kept.
            if audit.events.isEmpty && !audit.deniedProjects.isEmpty { throw AppError("no usage history: Logging denied or failed") }
            if audit.deniedProjects.isEmpty { advisorEvents = (audit.events, projects, lookbackDays, now) }
            events = audit.events
        }
        return Self.advise(events: events, running: lastAll, lookbackDays: lookbackDays,
                           floorPct: floorPct, now: now) {
            self.rate(catalog, mt: $0, region: $1, spot: false, attached: $2).hr
        }
    }

    /// The CUD math over observed usage: on-demand vs spot GPU segments per (GPU, region) — the audit
    /// runs plus the running boxes — and the `floorPct` percentile of the on-demand GPUs running in
    /// each hour as the commit candidate. `rate(mt, region, attached)` is the on-demand node $/hr
    /// (0 = unpriced). Tauri's advisor::advise.
    static func advise(events: [AuditEvent], running: [Box], lookbackDays: Int, floorPct: Double, now: Date,
                       rate: (String, String, (name: String, count: Int)) -> Double) -> AdvisorReport {
        let H = lookbackDays * 24
        let windowStart = now.addingTimeInterval(-Double(H) * 3600)
        struct Seg { let start, end: Date; let spot: Bool; let gpus: Int; let perGpuOD: Double }
        var byDim: [String: [Seg]] = [:]
        func add(_ mt: String, _ attached: (name: String, count: Int), _ region: String, _ spot: Bool, _ start: Date, _ end: Date) {
            // An n1 host carries ATTACHED GPUs its type doesn't name (T4, V100): keyed, counted and priced by
            // them; any other GPU type by its catalog accelerator (every g2 is an L4).
            let n1 = Config.gpusAttached(mt) && attached.count > 0 && !attached.name.isEmpty
            guard let (key, gpus) = n1 ? attached : SkyCatalog.accelerator(for: mt) else { return }
            byDim["\(key)|\(region)", default: []].append(Seg(start: start, end: end, spot: spot, gpus: gpus,
                                                              perGpuOD: rate(mt, region, attached) / Double(max(1, gpus))))
        }
        for (o, end) in runs(events: events, running: running, now: now) { add(o.mt, (o.accel, o.gpus), o.region, o.spot, o.time, end) }
        for b in running { add(b.mt, (b.accel, b.gpus), b.region, b.spot, now.addingTimeInterval(-b.age), now) }

        var report = AdvisorReport()
        for (dim, ss) in byDim {
            let p = dim.split(separator: "|"); let key = String(p[0]); let region = p.count > 1 ? String(p[1]) : ""
            var odHourly = [Double](repeating: 0, count: H); var ods: [Double] = []; var spotHours = 0.0
            for s in ss {
                let a = max(s.start, windowStart), b = min(s.end, now)
                guard b > a else { continue }
                let i0 = max(0, Int(a.timeIntervalSince(windowStart) / 3600))
                let i1 = min(H, Int(b.timeIntervalSince(windowStart) / 3600))
                if s.spot { spotHours += Double(s.gpus * max(0, i1 - i0)) }
                else { for h in i0..<i1 { odHourly[h] += Double(s.gpus) }; ods.append(s.perGpuOD) }
            }
            let floor = percentile(odHourly, floorPct)
            let stability = Double(odHourly.filter { $0 >= floor && $0 > 0 }.count) / Double(H)
            let perGpuOD = percentile(ods, 50)
            if floor >= 1, perGpuOD > 0 {
                let discount = 0.37   // GPU 1-yr resource CUD estimate (3-yr downgraded per refresh risk)
                let savings = floor * perGpuOD * discount * 730
                let liability = floor * perGpuOD * (1 - discount) * 730 * 12   // full 1-yr term
                let conf = lookbackDays >= 45 && stability >= 0.95 ? "high"
                         : (lookbackDays >= 30 && stability >= 0.85 ? "medium" : "low")
                report.recs.append(CUDRec(gpu: key, region: region, workload: "steady on-demand",
                    onDemandFloorGPUs: floor, recommend: conf == "low" ? "Resource CUD 1yr (thin data)" : "Resource CUD 1yr",
                    monthlySavings: savings, worstCaseLiability: liability, confidence: conf,
                    rationale: "\(Int(floor)) on-demand \(key) GPU(s) run almost always in \(region) — commit the floor (1yr; 3yr avoided for GPU refresh risk)."))
                report.totalMonthlySavings += savings
            } else if spotHours > 0 {
                report.recs.append(CUDRec(gpu: key, region: region, workload: "bursty / spot",
                    onDemandFloorGPUs: 0, recommend: "none", monthlySavings: 0, worstCaseLiability: 0,
                    confidence: "—", rationale: "Spot usage (already ~⅓ of on-demand, cheaper than any CUD) with no steady on-demand floor — don't commit."))
            }
        }
        // Equal savings by (GPU, region), as Tauri's stable sort over its BTreeMap: one order in both apps.
        report.recs.sort { $0.monthlySavings != $1.monthlySavings ? $0.monthlySavings > $1.monthlySavings
                                                                  : ($0.gpu, $0.region) < ($1.gpu, $1.region) }
        report.caveats = [
            "Estimated from OBSERVED usage (audit history), not the BigQuery billing export — directional, not billing-exact.",
            "CUD discount ~37% (1yr) is an estimate. Spot is NOT CUD-eligible; commitments are NON-CANCELLABLE for the full term.",
            "Single billing account, analyzed alone (CUDs never pool across accounts). A commitment is a price discount, not a capacity guarantee.",
        ]
        return report
    }

    /// Live per-GPU telemetry for one box (used by the detail popover's own refresh).
    func gpuDetail(project: String, instanceId: String) async throws -> [GPUStat] {
        let token = try await accessToken()
        return await Monitoring.gpuStats(projects: [project], only: [instanceId], token: token)[instanceId] ?? []
    }

    /// Per-GPU history of one metric for the popover plot (queried live from GCP).
    func gpuHistory(project: String, instanceId: String, metric: PlotMetric,
                    seconds: Double) async throws -> [Int: [(Date, Double)]] {
        let token = try await accessToken()
        return await Monitoring.history(project: project, instanceId: instanceId,
                                        metric: metric, seconds: seconds, token: token)
    }

    /// The aggregated running-instance list for one project, every page.
    private func list(project: String, token: String) async throws -> [Data] {
        let url = "https://compute.googleapis.com/compute/v1/projects/\(project)/aggregated/instances"
            + "?filter=status%3DRUNNING&maxResults=500"
        return try await Self.allPages { try await self.get(url, page: $0, token: token) }
    }

    /// Zones GCP offers this shape in (where the type is available, not live spot capacity): by machine
    /// type, which a create needs (a3-megagpu-8g is in fewer zones than its GPU); an n1 host by the GPU it
    /// carries. The aggregated list filtered server-side — gcloud's --filter pages every type of every
    /// zone and filters locally (~37 s, against ~3 s) — as gcloud's active account, as every zone check.
    /// [] on any failure.
    func offeredZones(machineType mt: String, accelerator: String) async -> [String] {
        let project = Settings.provisionProject
        guard !project.isEmpty, let token = try? await gcloudTokenRaw() else { return [] }
        let (collection, name) = Config.gpusAttached(mt) ? ("acceleratorTypes", accelerator) : ("machineTypes", mt)
        let url = "https://compute.googleapis.com/compute/v1/projects/\(project)/aggregated/\(collection)"
            + "?filter=name%3D\(name)&fields=items/*/\(collection)/zone,nextPageToken"
        guard let pages = try? await Self.allPages({ try await self.get(url, page: $0, token: token) }) else { return [] }
        return Self.offeredZones(pages, collection: collection)
    }

    /// The zones of an aggregated list whose entry holds `collection`, from the `items` keys
    /// ("zones/us-central1-a"): an acceleratorTypes entry's own zone field is a full URL.
    static func offeredZones(_ pages: [Data], collection: String) -> [String] {
        var zones = Set<String>()
        for data in pages {
            let items = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["items"] as? [String: Any] ?? [:]
            for (key, v) in items where !(((v as? [String: Any])?[collection] as? [Any]) ?? []).isEmpty {
                zones.insert(key.hasPrefix("zones/") ? String(key.dropFirst("zones/".count)) : key)
            }
        }
        return zones.sorted()
    }

    /// `fetch(pageToken)` from the first page until one has no nextPageToken (or repeats the last).
    static func allPages(_ fetch: (String?) async throws -> Data) async throws -> [Data] {
        var pages: [Data] = [], page: String?
        while true {
            let data = try await fetch(page)
            pages.append(data)
            let next = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["nextPageToken"] as? String
            guard let next, !next.isEmpty, next != page else { return pages }
            page = next
        }
    }

    /// One page of a Compute list (`url` already holds a query): a JSON object, else a throw — an
    /// unreadable 200 must not read as a project with no boxes.
    private func get(_ url: String, page: String?, token: String) async throws -> Data {
        var urlStr = url
        if let page { urlStr += "&pageToken=" + (page.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? page) }
        guard let u = URL(string: urlStr) else { throw AppError("bad project ID") }
        var req = URLRequest(url: u)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw AppError("no response") }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard http.statusCode == 200 else {
            // GCP's own sentence ("…API has not been used in project…") over the raw JSON body.
            let msg = (obj?["error"] as? [String: Any])?["message"] as? String ?? String(decoding: data, as: UTF8.self)
            throw AppError("HTTP \(http.statusCode): \(msg.prefix(120))")
        }
        guard obj != nil else { throw AppError("unreadable instance list") }
        return data
    }

    private func accessToken() async throws -> String {
        if let c = cachedToken, c.exp > Date().addingTimeInterval(60) { return c.value }
        // Prefer a viewer SA key (no reauth prompts); else fall back to the user's
        // gcloud login, which needs no SA-create permission but reauths ~daily.
        guard let sa = try? await ServiceAccount.load() else { return try await gcloudToken() }
        let jwt = try makeJWT(sa)

        guard let tokenURL = URL(string: sa.tokenURI) else {
            throw AppError("bad token_uri in key JSON")
        }
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = ("grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer&assertion=\(jwt)")
            .data(using: .utf8)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tok = obj["access_token"] as? String else {
            let body = String(data: data, encoding: .utf8)?.prefix(160) ?? ""
            throw AppError("token exchange: \(body)")
        }
        let ttl = (obj["expires_in"] as? Int) ?? 3600
        cachedToken = (tok, Date().addingTimeInterval(Double(ttl)))
        return tok
    }

    /// User-credential token via the gcloud CLI (handles refresh + reauth itself).
    private func gcloudToken() async throws -> String {
        let tok = try await gcloudTokenRaw()
        cachedToken = (tok, Date().addingTimeInterval(50 * 60))   // gcloud tokens ~1h
        return tok
    }

    /// Mint a gcloud user token WITHOUT caching it — used by the billing-catalog fallback and the zone
    /// check so it can't clobber the SA-preferred `cachedToken` that drives every other request.
    /// Killed past 25 s, as the other gcloud reads and Tauri's gcloud_token_raw: a hung gcloud must not
    /// hold a pass's token forever.
    private func gcloudTokenRaw() async throws -> String {
        let r = await Provisioner.run(["auth", "print-access-token"], timeout: 25)
        let tok = r.message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard r.ok, tok.count > 40 else {
            throw AppError(Tool.find(["gcloud"]) == nil ? "gcloud not found — install Google Cloud SDK, then run: gcloud auth login"
                                                         : "gcloud auth failed — run: gcloud auth login")
        }
        return tok
    }

    private func makeJWT(_ sa: ServiceAccount) throws -> String {
        let now = Int(Date().timeIntervalSince1970)
        let header: [String: Any] = ["alg": "RS256", "typ": "JWT"]
        let claims: [String: Any] = [
            "iss": sa.clientEmail,
            // Least privilege: Compute/Monitoring/Logging read-only; BigQuery needs the
            // job-create ("bigquery") scope since jobs.query creates a query job — the
            // readonly scope can't run it. Scoped per-service, not cloud-platform-wide.
            "scope": "https://www.googleapis.com/auth/compute.readonly "
                + "https://www.googleapis.com/auth/monitoring.read "
                + "https://www.googleapis.com/auth/logging.read "
                + "https://www.googleapis.com/auth/cloud-billing.readonly "
                + "https://www.googleapis.com/auth/bigquery",
            "aud": sa.tokenURI,
            "iat": now,
            "exp": now + 3600,
        ]
        let h = b64url(try JSONSerialization.data(withJSONObject: header))
        let c = b64url(try JSONSerialization.data(withJSONObject: claims))
        let signingInput = "\(h).\(c)"
        let sig = try RSA.signRS256(Data(signingInput.utf8), pemPKCS8: sa.privateKeyPEM)
        return "\(signingInput).\(b64url(sig))"
    }

    private func b64url(_ d: Data) -> String {
        d.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    struct Box {
        let id: String, name: String, mt: String
        let region: String, zone: String
        let spot: Bool, gpus: Int, project: String, ip: String, age: Double
        /// guestAccelerators' type in catalog spelling ("T4", "L4"…), empty when it lists none. Only an
        /// n1 host needs it: `SkyCatalog.accelerator` names a bundled type's GPUs from its machine type.
        let accel: String
        var dws = false   // FLEX_START (DWS): no price (see priced), never swapped (MeterModel.checkCheaper)
        var capped = false   // a run-time cap (scheduling maxRunDuration / terminationTime): never swapped either
    }

    /// Disks nothing running is using, in `projects` (those whose listing answered: elsewhere every
    /// running box's disk would read as idle). Cached for `diskTTL` per identifier and project list —
    /// disks change on the scale of days, so a poll-rate sweep would shell out to gcloud every 30s for
    /// nothing. A failed or absent gcloud keeps the last answer rather than claiming there are none.
    private static let diskTTL: TimeInterval = 600
    private var lastDisks: (disks: [IdleDisk], at: Date, key: String)?
    private func idleDisks(running: Set<String>, prefix: String, projects: [String]) async -> [IdleDisk] {
        let key = ([prefix] + projects).joined(separator: "\n")
        let last = lastDisks?.key == key ? lastDisks : nil
        if let last, Date().timeIntervalSince(last.at) < Self.diskTTL { return last.disks }
        var out: [IdleDisk] = []
        var ok = false
        for project in projects {
            let r = await Provisioner.run(["compute", "disks", "list", "--project", project,
                                           "--format=json(name,zone,sizeGb,type,users,creationTimestamp)"], timeout: 25)
            guard r.ok, let arr = try? JSONSerialization.jsonObject(with: Data(r.message.utf8)) as? [[String: Any]]
            else { continue }
            ok = true
            out += Self.idleFrom(arr, running: running, now: Date())
                .filter { prefix.isEmpty || $0.name.lowercased().contains(prefix) }
        }
        guard ok else { return last?.disks ?? [] }
        out.sort { $0.sizeGB > $1.sizeGB }
        lastDisks = (out, Date(), key)
        return out
    }

    /// The rule, split out so it is checkable without gcloud: a disk is idle unless one of its
    /// users is RUNNING — by zone/name, as names are only unique per zone. Detached disks (no users at
    /// all) are idle too.
    static func idleFrom(_ arr: [[String: Any]], running: Set<String>, now: Date) -> [IdleDisk] {
        func base(_ s: String) -> String { String(s.split(separator: "/").last ?? "") }
        func zoneName(_ url: String) -> String {   // …/zones/<z>/instances/<n> → "<z>/<n>"
            let p = url.split(separator: "/")
            guard let z = p.firstIndex(of: "zones"), z + 1 < p.count, let n = p.last else { return "" }
            return "\(p[z + 1])/\(n)"
        }
        return arr.compactMap { d in
            let users = d["users"] as? [String] ?? []
            guard !users.contains(where: { running.contains(zoneName($0)) }) else { return nil }
            let size = (d["sizeGb"] as? Int) ?? Int((d["sizeGb"] as? String) ?? "0") ?? 0
            let age = (d["creationTimestamp"] as? String).flatMap(parseRFC3339).map { now.timeIntervalSince($0) / 86_400 } ?? 0
            return IdleDisk(name: d["name"] as? String ?? "",
                            zone: base(d["zone"] as? String ?? ""),
                            diskType: base(d["type"] as? String ?? ""),
                            attachedTo: users.map(base).joined(separator: ", "),
                            sizeGB: size, ageDays: age)
        }
    }

    /// Collect one project's running boxes (unfiltered; the caller applies gpuOnly and the name filter).
    static func collect(_ data: Data, project: String, into boxes: inout [Box]) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let items = root["items"] as? [String: Any] ?? [:]
        let now = Date()

        for (_, scopeAny) in items {
            guard let scope = scopeAny as? [String: Any],
                  let insts = scope["instances"] as? [[String: Any]] else { continue }
            for inst in insts {
                guard (inst["status"] as? String) == "RUNNING" else { continue }
                let name = inst["name"] as? String ?? ""
                let mt = String((inst["machineType"] as? String ?? "").split(separator: "/").last ?? "")
                let accel = Self.guestAccel(inst)
                let gpus = Config.display[mt]?.gpus ?? accel.count

                let zone = String((inst["zone"] as? String ?? "").split(separator: "/").last ?? "")
                let spot = Self.isSpot(inst["scheduling"] as? [String: Any])
                let sched = inst["scheduling"] as? [String: Any]
                let dws = sched?["provisioningModel"] as? String == "FLEX_START"
                let capped = sched?["maxRunDuration"] != nil || sched?["terminationTime"] != nil
                let id = inst["id"] as? String ?? name
                // The external IP, else the internal one: a box made without one (shared VPC, IAP) still
                // has an address to watch, copy and SSH by.
                let nic = (inst["networkInterfaces"] as? [[String: Any]])?.first
                let ip = (nic?["accessConfigs"] as? [[String: Any]])?.first?["natIP"] as? String
                    ?? nic?["networkIP"] as? String ?? ""

                // Uptime = time since the box last STARTED, not since it was created. A spot box
                // created with terminationAction=STOP keeps its disk across a preemption and is
                // restarted, so creationTimestamp reports the original create (days ago) while the
                // box has only been running since its last start. Fall back to creation if never stopped.
                let age = ((inst["lastStartTimestamp"] as? String) ?? (inst["creationTimestamp"] as? String))
                    .flatMap(parseRFC3339).map { now.timeIntervalSince($0) } ?? 0
                boxes.append(Box(id: id, name: name, mt: mt, region: region(fromZone: zone), zone: zone,
                                 spot: spot, gpus: gpus, project: project, ip: ip, age: age,
                                 accel: accel.name, dws: dws, capped: capped))
            }
        }
    }

    /// Each row's network rate, by instance id: a name is unique only per zone, so a twin's rate is not its own.
    static func withNet(_ rows: [Row], _ net: [String: (rx: Double, tx: Double)]) -> [Row] {
        rows.map { r in var r = r; (r.netIn, r.netOut) = (net[r.id]?.rx, net[r.id]?.tx); return r }
    }

    private func makeRows(_ boxes: [Box], _ stats: [String: [GPUStat]], _ catalog: SkyCatalog?) -> [Row] {
        boxes.map { b in
            let (each, est) = Self.priced(b) { rate(catalog, mt: b.mt, region: b.region, spot: b.spot, attached: (b.accel, b.gpus)) }
            // An n1 host names its row by the GPUs attached to it.
            let base = Config.display[b.mt]?.label ?? (b.accel.isEmpty || b.gpus <= 0 ? b.mt : "\(b.gpus)×\(b.accel)")
            let label = base + (b.spot ? "" : " od")
            return Row(id: b.id, name: b.name, label: label, machineType: b.mt, region: b.region,
                       spot: b.spot, hr: each, gpus: b.gpus, estimated: est,
                       project: b.project, ip: b.ip, zone: b.zone, ageSeconds: b.age, gpuStats: stats[b.id] ?? [],
                       dws: b.dws, capped: b.capped)
        }.sorted { $0.hr > $1.hr }
    }

    /// A row's $/hr from the catalog, except DWS: it has no rate here, and the catalog would read it
    /// as spot list, which is not what DWS bills, so a DWS box shows no price. Client::make_row.
    nonisolated static func priced(_ b: Box, catalog: () -> (hr: Double, estimated: Bool)) -> (hr: Double, estimated: Bool) {
        b.dws ? (0, true) : catalog()
    }

    /// One instance, one box, for every consumer (rows, windows, advisor): a project entered under
    /// both its id and its number lists its boxes twice. Tauri's merge_projects.
    static func dedupe(_ boxes: [Box]) -> [Box] {
        var seen = Set<String>()
        return boxes.filter { seen.insert($0.id).inserted }
    }

    private func build(_ boxes: [Box], stats: [String: [GPUStat]], catalog: SkyCatalog?) -> Snapshot {
        let rows = makeRows(boxes, stats, catalog)
        var s = Snapshot()
        s.rows = rows
        s.gpus = rows.reduce(0) { $0 + $1.gpus }
        s.hr = rows.reduce(0.0) { $0 + $1.hr }   // live rate now; windows set via windowedCost
        return s
    }

    private static func isGPU(_ mt: String) -> Bool {
        ["a2-", "a3-", "a4-", "a4x-", "g2-", "g4-"].contains { mt.hasPrefix($0) }   // every Config.display family
    }

    /// Actual accrued cost per window from real box lifespans: audit-log create/delete
    /// intervals (torn-down boxes) plus currently-running boxes by their uptime.
    /// `rate(mt, region, spot, attached)` is $/hr (0 when unpriced) — the attached GPUs are what
    /// price an n1 host.
    /// `all` is every running box, gpuOnly or not: one missing from it would read as dead and be billed
    /// until now. `gpuOnly` (Settings.gpuOnly) keeps CPU-only boxes out of the windows and the board.
    static func windowedCost(events: [AuditEvent], all: [Box], prefix: String, now: Date, priced: Bool, gpuOnly: Bool,
                             rate: (String, String, Bool, (name: String, count: Int)) -> Double) -> Windows {
        typealias IV = (start: Date, end: Date, rate: Double, gpus: Int, user: String, mine: Bool)
        var intervals: [IV] = []
        func mine(_ name: String) -> Bool { prefix.isEmpty || name.lowercased().contains(prefix) }

        for (o, end) in runs(events: events, running: all, now: now) {
            // GPU boxes always (their GPU-hours count unpriced); any other once it's priced, unless
            // gpuOnly keeps CPU-only boxes out.
            let r = rate(o.mt, o.region, o.spot, (o.accel, o.gpus))
            if o.gpus > 0 || isGPU(o.mt) || (!gpuOnly && r > 0) {
                intervals.append((o.time, end, r, o.gpus, userOf(o.name), mine(o.name)))
            }
        }
        for b in all where !gpuOnly || b.gpus > 0 {   // currently-running boxes: exact lifespan from age
            intervals.append((now.addingTimeInterval(-b.age), now, rate(b.mt, b.region, b.spot, (b.accel, b.gpus)),
                              b.gpus, userOf(b.name), mine(b.name)))
        }

        // `factor`: $ (rate) for money, or GPUs for GPU-hours — the display windows/board
        // use the requested `priced` unit.
        let factor: (IV) -> Double = priced ? { $0.rate } : { Double($0.gpus) }
        func overlap(_ iv: IV, _ hours: Double) -> Double {
            let ov = min(iv.end, now).timeIntervalSince(max(iv.start, now.addingTimeInterval(-hours * 3600)))
            return ov > 0 ? factor(iv) * ov / 3600 : 0
        }
        func cost(_ h: Double) -> Double { intervals.reduce(0) { $0 + ($1.mine ? overlap($1, h) : 0) } }
        func byUser(_ h: Double) -> [UserSpend] {
            var m: [String: Double] = [:]
            for iv in intervals { m[iv.user, default: 0] += overlap(iv, h) }
            return m.map { UserSpend(user: $0.key, spend: $0.value) }
                .filter { $0.spend > 0 }.sorted { $0.spend > $1.spend }
        }

        var w = Windows()
        w.day = cost(24); w.week = cost(168); w.month = cost(730); w.half = cost(4380); w.year = cost(8760)
        for p in LeaderPeriod.allCases { w.spendBoard[p] = byUser(p.hours) }
        // Raw lifespans of your boxes (clamped to now) — the usage-over-time plot buckets
        // these into a real time series at whatever resolution/range it wants.
        w.costIntervals = intervals.filter(\.mine)
            .map { CostInterval(start: $0.start, end: min($0.end, now), rate: $0.rate, gpus: $0.gpus) }
        return w
    }

    /// Every run of a box in the audit events: from an insert, or a start (a stopped box restarted:
    /// its entry names no machine type, so it resumes the box's last run's shape), to the end after it
    /// — or to `now` for a run that ended with no log, unless the box is still in `running` (by
    /// zone/name), whose uptime covers it. By box: project/zone/name, as GCE names are only unique per
    /// project and zone, and the events of two boxes must not interleave. The windows and the advisor
    /// both walk these. Tauri's windows.rs.
    static func runs(events: [AuditEvent], running: [Box], now: Date) -> [(open: AuditEvent, end: Date)] {
        var byBox: [String: [AuditEvent]] = [:]
        for e in events { byBox["\(e.project)/\(e.zone)/\(e.name)", default: []].append(e) }
        let live = Set(running.map { "\($0.zone)/\($0.name)" })
        var out: [(open: AuditEvent, end: Date)] = []
        for evs in byBox.values {
            var open: AuditEvent?, last: AuditEvent?
            for e in evs.sorted(by: { $0.time < $1.time }) {
                if e.insert, open == nil {
                    if e.mt.isEmpty, var l = last { l.time = e.time; open = l } else { open = e }
                } else if !e.insert, let o = open {
                    out.append((o, e.time)); last = o; open = nil
                }
            }
            if let o = open, !live.contains("\(o.zone)/\(o.name)") { out.append((o, now)) }
        }
        return out
    }

    /// Per-box $/hr: manual override (Settings → Manual pricing) first, then the SkyPilot
    /// catalog (machine + accelerator; the Cloud Billing Catalog's per-GPU price when it's on). No
    /// hard-coded prices — if neither can price it, return unpriced (hr 0, estimated) and let the UI
    /// show "?" so nothing is invented. The rows, the windows, the advisor and the Add-machine prices
    /// all route through here.
    private func rate(_ catalog: SkyCatalog?, mt: String, region: String, spot: Bool,
                      attached: (name: String, count: Int)? = nil) -> (hr: Double, estimated: Bool) {
        if let o = Settings.priceOverride(mt: mt, region: region, spot: spot) { return (o, false) }   // region-scoped manual price wins
        if let c = catalog, let hr = c.hourly(instanceType: mt, region: region, spot: spot,
                                              billing: billingGPU, attached: attached) { return (hr, false) }
        if let a = attached, let hr = Nebius.hourly(platform: mt, region: region, spot: spot, gpus: a.count) { return (hr, false) }
        return (0, true)   // unpriced — set it in Settings → Manual pricing
    }

    /// Per-region $/hr for one machine type (manual override → SkyPilot catalog + optional billing),
    /// for the Add-machine price picker. nil = unpriced. Reuses the memoized catalog/billing so the
    /// picker never blocks on the network. `attached` prices an n1 host with the GPUs it will carry.
    func regionPrices(mt: String, spot: Bool, regions: [String],
                      attached: (name: String, count: Int)) async -> [(region: String, hr: Double?)] {
        let cat = await priceCatalog()
        return regions.map { region in
            let p = rate(cat, mt: mt, region: region, spot: spot, attached: attached)
            return (region, p.estimated ? nil : p.hr)
        }
    }

    /// Priced as spot: SPOT, FLEX_START (DWS) and a legacy preemptible VM (`scheduling.preemptible`,
    /// e.g. a GKE --preemptible pool), which GCP bills at spot prices. Also reads an audit insert
    /// request's scheduling. gcp::is_spot.
    // shortcut: a DWS (FLEX_START) row shows no price (priced) and its past spend counts at spot; price it from the "DWS Defined Duration" SKUs if DWS boxes need $/hr
    static func isSpot(_ sched: [String: Any]?) -> Bool {
        let pm = sched?["provisioningModel"] as? String
        return pm == "SPOT" || pm == "FLEX_START" || sched?["preemptible"] as? Bool == true
    }

    /// guestAccelerators[0] as (catalog accelerator name, count): the count is an Int or a numeric
    /// string; the name is the type basename in catalog spelling ("nvidia-tesla-t4" -> "T4",
    /// "nvidia-l4" -> "L4"). Only the ATTACHED family (n1) needs the name — bundled ones are
    /// named from the machine type by `SkyCatalog.accelerator`. Also reads an audit insert request.
    static func guestAccel(_ inst: [String: Any]) -> (name: String, count: Int) {
        guard let a = (inst["guestAccelerators"] as? [[String: Any]])?.first else { return ("", 0) }
        let count = (a["acceleratorCount"] as? Int) ?? Int((a["acceleratorCount"] as? String) ?? "0") ?? 0
        return (accelName(String((a["acceleratorType"] as? String ?? "").split(separator: "/").last ?? "")), count)
    }
}
