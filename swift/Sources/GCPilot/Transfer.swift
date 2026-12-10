import Foundation

/// Paid data transfer in the billing month: first estimated, then validated. The estimate is Google's
/// live byte counters (Cloud Monitoring) times Google's list prices (the Cloud Storage price list). The
/// Cloud Billing export (BigQuery) then validates it: its bill lines replace the estimate up to each
/// service's newest line. Tauri's transfer.rs.
struct Transfer {
    /// One kind of transfer ("internet", "regions", "zones" or "other"): GiB and dollars.
    struct Part: Equatable { var kind: String; var gib: Double; var usd: Double }
    /// The billing month's short name ("Dec"): Google bills by the month in Pacific time.
    var month = ""
    /// From the billing export: the month's bill lines.
    var validated: [Part] = []
    /// From the live counters, after each service's newest bill line (the whole month without one).
    var estimated: [Part] = []
    /// The newest bill line all estimated services have reached; nil = none read.
    var validatedTo: Date?
    /// Why nothing is validated: "off" (no billing export set) or "failed" (its query failed); "" = read.
    var billing = ""
    /// Projects whose counters could not be read.
    var unread: [String] = []
    /// Some counted bytes have no list price (the price list was not read, or it has no such route).
    var unpriced = false

    // What picks a data-transfer line out of the bill by its SKU name, and its kind: the same patterns
    // as billing.rs (its test checks this file holds each one). FREE drops what the price lists price
    // at $0: ingress, transfer inside a zone, and transfer to Google services.
    static let pick = #"(?i)data transfer|egress|download|inter[ -]?region|inter[ -]?zone|cache fill|replication within"#
    static let free = #"(?i)data transfer in( from| to| via|$)|intra[ -]?zone|to google services"#
    static let internet = #"(?i)internet|^download (worldwide|apac|australia|china)"#
    static let zones = #"(?i)inter[ -]?zone"#
    static let regions = #"(?i)inter[ -]?region|between .+ and |multi-region within|replication within"#

    /// One (service, kind) group of the month's bill lines; `last` = its newest line's end.
    struct Line { let service, kind: String; let gib, usd: Double; let last: Date }

    /// This billing month's bill lines of the scanned projects, grouped by service and kind; nil when
    /// unconfigured or the query fails. Every line, not only transfer ones: a service's newest line
    /// says how far its bill reaches. invoice.month is Google's month, in Pacific time.
    static func bill(table: String, project: String, projects: [String], token: String) async -> [Line]? {
        guard Billing.isSafeTable(table), !project.isEmpty, let ids = Billing.projectList(projects) else { return nil }
        let sql = """
        SELECT service.description AS svc,
          CASE
            WHEN NOT REGEXP_CONTAINS(sku.description, r'\(pick)') OR REGEXP_CONTAINS(sku.description, r'\(free)') THEN 'none'
            WHEN REGEXP_CONTAINS(sku.description, r'\(internet)') THEN 'internet'
            WHEN REGEXP_CONTAINS(sku.description, r'\(zones)') THEN 'zones'
            WHEN REGEXP_CONTAINS(sku.description, r'\(regions)') THEN 'regions'
            ELSE 'other' END AS kind,
          SUM(IF(usage.pricing_unit = 'gibibyte', usage.amount_in_pricing_units, 0)) AS gib,
          SUM((cost + IFNULL((SELECT SUM(c.amount) FROM UNNEST(credits) c), 0)) / currency_conversion_rate) AS usd,
          UNIX_SECONDS(MAX(usage_end_time)) AS last
        FROM `\(table)`
        WHERE invoice.month = FORMAT_TIMESTAMP('%Y%m', CURRENT_TIMESTAMP(), 'America/Los_Angeles')
          AND (_PARTITIONTIME IS NULL OR _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 800 HOUR))
          AND (project.id IN (\(ids)) OR project.number IN (\(ids)))
        GROUP BY svc, kind
        """
        guard let rows = await Billing.query(sql, project: project, token: token) else { return nil }
        return lines(rows)
    }

    /// jobs.query rows (service, kind, gib, usd, last) → Lines; a row with fewer cells is skipped.
    static func lines(_ rows: [[String]]) -> [Line] {
        rows.compactMap { f in
            guard f.count >= 5 else { return nil }
            return Line(service: f[0], kind: f[1], gib: Double(f[2]) ?? 0, usd: Double(f[3]) ?? 0,
                        last: Date(timeIntervalSince1970: Double(f[4]) ?? 0))
        }
    }

    // MARK: - list prices

    typealias Tiers = [(from: Double, price: Double)]   // (from GiB in the month, $ per GiB)
    struct Route: Hashable { let from, to: String }      // continents, as the price list names them
    struct Prices { var internet: Tiers = []; var regions: [Route: Tiers] = [:] }

    /// Cloud Storage's billing service: its price list holds the internet and region transfer prices.
    static let storageService = "95FF-2EF5-5EA1"
    /// The list price of data Cloud Storage sends to the internet (a Nebius box, a laptop, another cloud).
    static let internetSKU = "Download Worldwide Destinations (excluding Asia & Australia)"

    /// Cloud Storage's price list, every page; nil when the first page fails.
    static func prices(token: String) async -> Prices? {
        var p = Prices(), page: String?, got = false
        for _ in 0..<5 {
            var comp = URLComponents(string: "https://cloudbilling.googleapis.com/v1/services/\(storageService)/skus")!
            comp.queryItems = [.init(name: "pageSize", value: "5000"), .init(name: "currencyCode", value: "USD")]
            if let t = page { comp.queryItems?.append(.init(name: "pageToken", value: t)) }
            guard let url = comp.url else { break }
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.timeoutInterval = 30
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { break }
            got = true
            for sku in (obj["skus"] as? [[String: Any]]) ?? [] { absorb(sku, into: &p) }
            guard let next = obj["nextPageToken"] as? String, !next.isEmpty else { break }
            page = next
        }
        return got ? p : nil
    }

    /// Fold one price-list SKU into `p`, when it is the internet price or a region-to-region one.
    static func absorb(_ sku: [String: Any], into p: inout Prices) {
        guard let desc = sku["description"] as? String, let t = tiers(sku) else { return }
        func name<S: StringProtocol>(_ c: S) -> String { c == "Northern America" ? "North America" : String(c) }
        let within = "Network Data Transfer GCP Inter Region within ", between = "GCP Storage Data Transfer between "
        if desc == internetSKU {
            p.internet = t
        } else if desc.hasPrefix(within) {
            let c = name(desc.dropFirst(within.count))
            p.regions[Route(from: c, to: c)] = t
        } else if desc.hasPrefix(between), let r = desc.range(of: " and ") {
            let a = name(desc[desc.index(desc.startIndex, offsetBy: between.count)..<r.lowerBound]), b = name(desc[r.upperBound...])
            p.regions[Route(from: a, to: b)] = t
            p.regions[Route(from: b, to: a)] = t
        }
    }

    /// A SKU's tiers, when it is priced per GiB.
    static func tiers(_ sku: [String: Any]) -> Tiers? {
        guard let pe = (sku["pricingInfo"] as? [[String: Any]])?.first?["pricingExpression"] as? [String: Any],
              (pe["usageUnit"] as? String) == "GiBy", let rates = pe["tieredRates"] as? [[String: Any]] else { return nil }
        let t: Tiers = rates.map { r in
            let up = r["unitPrice"] as? [String: Any]
            let price = (Double((up?["units"] as? String) ?? "0") ?? 0) + ((up?["nanos"] as? Double) ?? 0) / 1e9
            return ((r["startUsageAmount"] as? Double) ?? 0, price)   // the API leaves a 0 start out
        }.sorted { $0.from < $1.from }
        return t.isEmpty ? nil : t
    }

    /// The cost of `gib` more GiB after `used` GiB this month.
    static func tiered(used: Double, gib: Double, _ t: Tiers) -> Double {
        func cost(_ x: Double) -> Double {
            t.indices.reduce(0) { sum, i in
                let to = i + 1 < t.count ? t[i + 1].from : .infinity
                return sum + (x > t[i].from ? (min(x, to) - t[i].from) * t[i].price : 0)
            }
        }
        return cost(used + gib) - cost(used)
    }

    /// The continent a GCP region is in, as the price list names them.
    static func continent(_ r: String) -> String? {
        if r.hasPrefix("us-") || r.hasPrefix("northamerica-") { return "North America" }
        if r.hasPrefix("southamerica-") { return "Latin America" }
        if r.hasPrefix("europe-") { return "Europe" }
        if r == "asia-southeast2" { return "Indonesia" }
        if r.hasPrefix("asia-") { return "Asia" }
        if r.hasPrefix("australia-") { return "Oceania" }
        if r.hasPrefix("me-") { return "Middle East" }
        if r.hasPrefix("africa-") { return "Africa" }
        return nil
    }

    /// "europe-west4-c" → "europe-west4"; nil for a value that is not a zone ("global").
    static func regionOf(_ zone: String) -> String? {
        guard let i = zone.lastIndex(of: "-") else { return nil }
        let r = zone[..<i]
        return zone[zone.index(after: i)...].count == 1 && r.contains("-") ? String(r) : nil
    }

    /// The billing month holding `now`: its first second and its short name. Google bills by the
    /// month in Pacific time. (Tauri has no time-zone database, so transfer.rs spells out the rule.)
    static func billingMonth(_ now: Date) -> (start: Date, name: String) {
        var pt = Calendar(identifier: .gregorian)
        pt.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let names = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        return (pt.dateInterval(of: .month, for: now)!.start, names[pt.component(.month, from: now) - 1])
    }

    // MARK: - live counters

    /// VM traffic by route: bytes to the internet, and bytes to a VM in another region by the two
    /// continents. Traffic inside a region, and to a remote zone Google does not know ("global"), is not
    /// counted. `unknown` = bytes between regions with no continent for one of them.
    struct Routes { var internet = 0.0; var regions: [Route: Double] = [:]; var unknown = 0.0 }

    /// Google's VM flow counter, summed by remote type, remote zone and the VM's zone → Routes.
    static func routes(_ series: [[String: Any]]) -> Routes {
        var r = Routes()
        for s in series {
            let ml = (s["metric"] as? [String: Any])?["labels"] as? [String: Any] ?? [:]
            let rl = (s["resource"] as? [String: Any])?["labels"] as? [String: Any] ?? [:]
            let v = Monitoring.value((s["points"] as? [[String: Any]])?.first) ?? 0
            switch ml["remote_location_type"] as? String {
            case "EXTERNAL": r.internet += v
            case "CLOUD":
                guard let from = regionOf(rl["zone"] as? String ?? ""), let to = regionOf(ml["remote_zone"] as? String ?? ""),
                      from != to else { continue }
                if let a = continent(from), let b = continent(to) { r.regions[Route(from: a, to: b), default: 0] += v } else { r.unknown += v }
            default: break
            }
        }
        return r
    }

    /// One window's Monitoring query: every series summed over [from, to] into one point.
    private static func summed(_ project: String, _ filter: String, group: [String] = [], from: Date, to: Date,
                               _ token: String) async -> [[String: Any]]? {
        let q: [URLQueryItem] = [.init(name: "filter", value: filter),
                                 .init(name: "interval.startTime", value: iso8601.string(from: from)),
                                 .init(name: "interval.endTime", value: iso8601.string(from: to)),
                                 .init(name: "aggregation.alignmentPeriod", value: "\(max(60, Int(to.timeIntervalSince(from))))s"),
                                 .init(name: "aggregation.perSeriesAligner", value: "ALIGN_SUM"),
                                 .init(name: "aggregation.crossSeriesReducer", value: "REDUCE_SUM")]
        return await Monitoring.readSeries(project, q + group.map { .init(name: "aggregation.groupByFields", value: $0) }, token)
    }

    /// Bytes Cloud Storage sent to the internet from `project`'s buckets in [from, to]: its egress quota
    /// counters, which count bits, for regional, multi-region and dual-region buckets.
    private static func storageInternet(_ project: String, from: Date, to: Date, _ token: String) async -> Double? {
        let quota = #"metric.type="serviceruntime.googleapis.com/quota/rate/net_usage" AND resource.type="consumer_quota" "#
            + #"AND metric.label.quota_metric=one_of("storage.googleapis.com/internet_egress_bandwidth","#
            + #""storage.googleapis.com/multiregion_internet_egress_bandwidth")"#
        let dual = #"metric.type="storage.googleapis.com/quota/dualregion_internet_egress_bandwidth/usage""#
        guard let a = await summed(project, quota, from: from, to: to, token),
              let b = await summed(project, dual, from: from, to: to, token) else { return nil }
        return (a + b).reduce(0) { $0 + (Monitoring.value(($1["points"] as? [[String: Any]])?.first) ?? 0) } / 8
    }

    private static func vmRoutes(_ project: String, from: Date, to: Date, _ token: String) async -> Routes? {
        let filter = #"metric.type="networking.googleapis.com/vm_flow/egress_bytes_count" "#
            + #"AND metric.label.remote_location_type=one_of("EXTERNAL","CLOUD")"#
        let group = ["metric.label.remote_location_type", "metric.label.remote_zone", "resource.label.zone"]
        return await summed(project, filter, group: group, from: from, to: to, token).map(routes)
    }

    static let gib = 1024.0 * 1024 * 1024

    /// How far a service's bill reaches: the end of its newest line this month.
    static func reach(_ bill: [Line]?, _ service: String) -> Date? {
        bill?.filter { $0.service == service }.map(\.last).max()
    }

    /// The month's Transfer: the bill (nil = not read) and the counters read after it, priced.
    /// `storage` = Cloud Storage bytes to the internet, `vms` = VM routes, summed over the projects read.
    static func assemble(month: String, bill: [Line]?, billing: String, storage: Double, vms: Routes,
                         prices: Prices?, unread: [String]) -> Transfer {
        var validated: [Part] = []
        for l in bill ?? [] where l.kind != "none" {
            if let i = validated.firstIndex(where: { $0.kind == l.kind }) {
                validated[i].gib += l.gib; validated[i].usd += l.usd
            } else {
                validated.append(Part(kind: l.kind, gib: l.gib, usd: l.usd))
            }
        }
        func used(_ k: String) -> Double { validated.first { $0.kind == k }?.gib ?? 0 }
        var unpriced = vms.unknown > 0
        let netGiB = (storage + vms.internet) / gib
        var netUSD = 0.0
        if let t = prices?.internet, !t.isEmpty { netUSD = tiered(used: used("internet"), gib: netGiB, t) } else { unpriced = unpriced || netGiB > 0 }
        var regionGiB = 0.0, regionUSD = 0.0
        for (route, bytes) in vms.regions {
            regionGiB += bytes / gib
            if let t = prices?.regions[route] { regionUSD += tiered(used: used("regions"), gib: bytes / gib, t) } else { unpriced = true }
        }
        return Transfer(month: month, validated: validated,
                        estimated: [Part(kind: "internet", gib: netGiB, usd: netUSD), Part(kind: "regions", gib: regionGiB, usd: regionUSD)],
                        // Validated through the older of the two reaches: before it, both services' lines are in the bill.
                        validatedTo: [reach(bill, "Cloud Storage"), reach(bill, "Compute Engine")].compactMap { $0 }.min(),
                        billing: billing, unread: unread, unpriced: unpriced)
    }

    /// Read the month: the bill when the export is set, then the counters after each service's newest
    /// line, in every scanned project. nil with no project: there are no counters to read, and a $0
    /// line would read as measured. `prices` runs only after that check, so no project means no call.
    static func month(projects: [String], token: String, prices: () async -> Prices?) async -> Transfer? {
        guard !projects.isEmpty else { return nil }
        let prices = await prices()
        let now = Date(), (start, name) = billingMonth(now)
        var bill: [Line]?, billing = "off"
        if Settings.billingEnabled {
            bill = await Self.bill(table: Settings.billingTable, project: Settings.billingProject, projects: projects, token: token)
            billing = bill == nil ? "failed" : ""
        }
        // The counters of each service are read from where its bill ends.
        let gcsFrom = max(reach(bill, "Cloud Storage") ?? start, start), gceFrom = max(reach(bill, "Compute Engine") ?? start, start)
        var storage = 0.0, vms = Routes(), unread: [String] = []
        for p in projects {
            var a: Double? = 0, b: Routes? = Routes()   // a window under a minute has nothing to read
            if now.timeIntervalSince(gcsFrom) >= 60 { a = await storageInternet(p, from: gcsFrom, to: now, token) }
            if now.timeIntervalSince(gceFrom) >= 60 { b = await vmRoutes(p, from: gceFrom, to: now, token) }
            if a == nil || b == nil { unread.append(p) }
            storage += a ?? 0
            if let b {
                vms.internet += b.internet; vms.unknown += b.unknown
                for (k, v) in b.regions { vms.regions[k, default: 0] += v }
            }
        }
        return assemble(month: name, bill: bill, billing: billing, storage: storage, vms: vms, prices: prices, unread: unread)
    }
}

// MARK: - the widget line

extension Transfer {
    /// The widget line, its hover text, and whether something is missing (amber). Tauri's app.js
    /// transferSummary writes the same words; both self-checks hold the same expected text.
    var summary: (line: String, tip: String, warn: Bool) {
        func sum(_ p: [Part]) -> (gib: Double, usd: Double) { p.reduce((0, 0)) { ($0.0 + $1.gib, $0.1 + $1.usd) } }
        func num(_ v: Double, _ places: Int) -> String { v.formatted(.number.precision(.fractionLength(places)).locale(Locale(identifier: "en_US"))) }
        func usd(_ v: Double) -> String { "$" + num(v, 2) }   // cents: a transfer bill is often a few dollars
        func size(_ g: Double) -> String { num(g, 1) + " GiB" }
        let labels = ["internet": "To the internet", "regions": "Between regions", "zones": "Between zones",
                      "other": "Other (CDN, Interconnect, snapshots)"]
        func rows(_ p: [Part], _ mark: String) -> String {
            let shown = p.filter { $0.gib > 0 || $0.usd > 0 }
            return shown.isEmpty ? "  none" : shown.map { "  \(labels[$0.kind] ?? $0.kind): \(size($0.gib)) · \(mark)\(usd($0.usd))" }.joined(separator: "\n")
        }
        let low = unpriced || !unread.isEmpty, plus = low ? "+" : ""
        let est = "~\(usd(sum(estimated).usd))\(plus) estimated"
        let line = "⇅ Transfer \(month): " + (billing.isEmpty ? "\(usd(sum(validated).usd)) validated + \(est)"
                                                   : "\(est) · " + (billing == "off" ? "not validated" : "validation failed"))
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX"); fmt.dateFormat = "MMM d, HH:mm"
        var tip = ["Paid data transfer in Google's billing month (\(month)), in every scanned project.",
                   "First it estimates: Google's live traffic counters (Cloud Monitoring) times Google's list prices, read every 10 minutes.\n"
                   + "Then it validates: the billing export's billed cost replaces the estimate, up to its newest bill line (a few hours to a day behind)."]
        switch billing {
        case "": tip.append("Validated, from the billing export" + (validatedTo.map { ", through \(fmt.string(from: $0))" } ?? "") + ":\n" + rows(validated, ""))
        case "off": tip.append("Not validated: no billing export is set (Settings › Cloud Billing export).")
        default: tip.append("Not validated: the billing export query failed, so this is the estimate only.")
        }
        tip.append((billing.isEmpty && validatedTo != nil ? "Estimated, since then:\n" : "Estimated, since the month began:\n") + rows(estimated, "~"))
        tip.append("The estimate counts traffic to the internet (other clouds, such as Nebius, included) and between regions. "
                   + "Traffic between zones, and a box that reads a bucket in another region, show only once validated.")
        if !unread.isEmpty { tip.append("Counters not read in \(unread.joined(separator: ", ")) (Cloud Monitoring refused or failed; tried again in 10 minutes), so the estimate is low.") }
        if unpriced { tip.append("Some traffic has no list price (the price list was not read, or it has no such route), so the estimate is low.") }
        return (line, tip.joined(separator: "\n\n"), low || billing == "failed")
    }
}

// MARK: - self-check

/// The same cases as transfer.rs's tests, and the bill patterns on real SKU names.
func transferDemo() {
    func at(_ s: String) -> Date { iso8601.date(from: s)! }
    // Google's month starts at Pacific midnight: 08:00 UTC in PST (Dec–Mar), 07:00 UTC in PDT (Apr–Nov).
    assert(Transfer.billingMonth(at("2026-12-01T07:59:00Z")) == (at("2026-11-01T07:00:00Z"), "Nov"))
    assert(Transfer.billingMonth(at("2026-12-01T08:00:00Z")) == (at("2026-12-01T08:00:00Z"), "Dec"))
    assert(Transfer.billingMonth(at("2027-01-01T07:00:00Z")) == (at("2026-12-01T08:00:00Z"), "Dec"))
    assert(Transfer.billingMonth(at("2026-07-01T07:00:00Z")) == (at("2026-07-01T07:00:00Z"), "Jul"))
    assert(Transfer.billingMonth(at("2026-03-01T08:00:00Z")).name == "Mar")

    // The bill's CASE, on real SKU names of the Compute Engine and Cloud Storage price lists (2026-12-10).
    func kind(_ sku: String) -> String {
        func has(_ p: String) -> Bool { sku.range(of: p, options: .regularExpression) != nil }
        if !has(Transfer.pick) || has(Transfer.free) { return "none" }
        return has(Transfer.internet) ? "internet" : has(Transfer.zones) ? "zones" : has(Transfer.regions) ? "regions" : "other"
    }
    let cases = [("Download Worldwide Destinations (excluding Asia & Australia)", "internet"),
                 ("Network Internet Data Transfer Out from Americas to Americas", "internet"),
                 ("Network Inter Zone Data Transfer Out", "zones"),
                 ("Network Inter Region Data Transfer Out from Americas to EMEA", "regions"),
                 ("GCP Storage Data Transfer between Northern America and Europe", "regions"),
                 ("Asynchronous Replication Inter-region Network Data Transfer - Europe", "regions"),
                 ("Cloud Interconnect - Local Data Transfer in Africa", "other"),   // paid, not ingress
                 ("Cloud CDN Cache Fill from Asia Pacific to Europe", "other"),
                 ("Network Internet Data Transfer In from Americas to Americas", "none"),   // ingress
                 ("Network Inter Zone Data Transfer In", "none"),
                 ("Network Intra Zone Data Transfer Out", "none"),   // $0
                 ("Network Data Transfer to Google Services from Americas to Americas", "none"),   // $0
                 ("N2 Instance Core running in Americas", "none")]
    for (sku, k) in cases { assert(kind(sku) == k, "\(sku): \(kind(sku)), not \(k)") }

    // Prices and tiers as the price list gives them (the API leaves a 0 start out).
    func sku(_ d: String, _ unit: String, _ rates: [(Double, Int)]) -> [String: Any] {
        let r: [[String: Any]] = rates.map { from, nanos in
            var t: [String: Any] = ["unitPrice": ["units": "0", "nanos": Double(nanos)]]
            if from > 0 { t["startUsageAmount"] = from }
            return t
        }
        return ["description": d, "pricingInfo": [["pricingExpression": ["usageUnit": unit, "tieredRates": r]]]]
    }
    var p = Transfer.Prices()
    Transfer.absorb(sku(Transfer.internetSKU, "GiBy", [(0, 0), (100, 120_000_000), (1024, 110_000_000), (10240, 80_000_000)]), into: &p)
    Transfer.absorb(sku("Network Data Transfer GCP Inter Region within Northern America", "GiBy", [(0, 0), (100, 20_000_000)]), into: &p)
    Transfer.absorb(sku("GCP Storage Data Transfer between Northern America and Europe", "GiBy", [(0, 0), (100, 50_000_000)]), into: &p)
    Transfer.absorb(sku("Download China", "GiBy", [(0, 230_000_000)]), into: &p)                  // not the internet price
    Transfer.absorb(sku("Standard Storage US Multi-region", "GiBy.mo", [(0, 26_000_000)]), into: &p) // not per GiB
    assert(p.internet.map(\.price) == [0, 0.12, 0.11, 0.08] && p.regions.count == 3)
    assert(p.regions[.init(from: "Europe", to: "North America")] != nil)
    assert(abs(Transfer.tiered(used: 0, gib: 1024, p.internet) - 110.88) < 1e-9)    // (1,024 − 100) × $0.12
    assert(abs(Transfer.tiered(used: 0, gib: 10240, p.internet) - 1124.64) < 1e-9)
    assert(abs(Transfer.tiered(used: 1000, gib: 50, p.internet) - (24 * 0.12 + 26 * 0.11)) < 1e-9)
    assert(Transfer.continent("asia-southeast2") == "Indonesia" && Transfer.continent("mars-1") == nil)
    assert(Transfer.regionOf("europe-west4-c") == "europe-west4" && Transfer.regionOf("global") == nil)

    // VM flow series → routes, shaped as the API answered on 2026-12-10.
    func flow(_ t: String, _ rz: String, _ z: String, _ v: String) -> [String: Any] {
        ["metric": ["labels": ["remote_location_type": t, "remote_zone": rz]], "resource": ["labels": ["zone": z]],
         "points": [["value": ["int64Value": v]]]]
    }
    let r = Transfer.routes([flow("EXTERNAL", "REMOTE_IS_EXTERNAL", "europe-west4-c", "1000"),
                             flow("CLOUD", "global", "us-central1-a", "50"),           // remote zone unknown
                             flow("CLOUD", "us-central1-b", "us-central1-a", "70"),    // same region
                             flow("CLOUD", "europe-west4-a", "us-east4-c", "300"),
                             flow("CLOUD", "us-west1-a", "us-east4-c", "200"),
                             flow("CLOUD", "mars-1-a", "us-east4-c", "9")])
    assert(r.internet == 1000 && r.unknown == 9)
    assert(r.regions[.init(from: "North America", to: "Europe")] == 300 && r.regions[.init(from: "North America", to: "North America")] == 200)

    // Validated lines first, the estimate priced after them; no price list = unpriced, never $0 passed off.
    let g = Transfer.gib, d = Date(timeIntervalSince1970: 100)
    let bill = [Transfer.Line(service: "Cloud Storage", kind: "internet", gib: 1000, usd: 108, last: d),
                Transfer.Line(service: "Compute Engine", kind: "internet", gib: 24, usd: 2.88, last: d),
                Transfer.Line(service: "Compute Engine", kind: "regions", gib: 99, usd: 0, last: d),
                Transfer.Line(service: "Compute Engine", kind: "none", gib: 0, usd: 9999, last: d)]
    var vms = Transfer.Routes(internet: 26 * g)
    vms.regions[.init(from: "North America", to: "Europe")] = 2 * g
    let t = Transfer.assemble(month: "Dec", bill: bill, billing: "", storage: 24 * g, vms: vms, prices: p, unread: [])
    assert(t.validatedTo == d)
    assert(t.validated.map(\.kind) == ["internet", "regions"] && t.validated[0].gib == 1024 && abs(t.validated[0].usd - 110.88) < 1e-9)
    assert(t.estimated[0].gib == 50 && abs(t.estimated[0].usd - 50 * 0.11) < 1e-9)   // past 1,024 validated GiB
    assert(abs(t.estimated[1].usd - 0.05) < 1e-9 && !t.unpriced)                     // 1 of 2 GiB past the free 100
    let none = Transfer.assemble(month: "Dec", bill: nil, billing: "off", storage: 5 * g, vms: .init(), prices: nil, unread: ["p"])
    assert(none.validatedTo == nil && none.unpriced && none.estimated[0].usd == 0 && none.validated.isEmpty && none.unread == ["p"])
    assert(Transfer.lines([["Cloud Storage", "internet", "1024.5", "110.94", "1765396800"], ["short"]]).count == 1)

    // The widget's words, the same as app.js transferSummary's (selfcheck.mjs holds the same lines).
    let s = t.summary
    assert(s.line == "⇅ Transfer Dec: $110.88 validated + ~$5.55 estimated" && !s.warn, s.line)
    assert(s.tip.contains("First it estimates") && s.tip.contains("Then it validates"))
    assert(s.tip.contains("  To the internet: 1,024.0 GiB · $110.88\n  Between regions: 99.0 GiB · $0.00"))
    assert(s.tip.contains("Estimated, since then:\n  To the internet: 50.0 GiB · ~$5.50\n  Between regions: 2.0 GiB · ~$0.05"))
    let n = none.summary
    assert(n.line == "⇅ Transfer Dec: ~$0.00+ estimated · not validated" && n.warn, n.line)
    assert(n.tip.contains("Estimated, since the month began:\n  To the internet: 5.0 GiB · ~$0.00") && n.tip.contains("Counters not read in p"))
    print("transferDemo OK (billing month, bill patterns, list prices, VM routes, estimate after the bill)")
}
