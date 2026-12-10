import Foundation

/// Live per-GPU telemetry for one GPU, from Cloud Monitoring
/// (`compute.googleapis.com/instance/gpu/*`, sampled ~1×/min by GCP).
struct GPUStat: Identifiable {
    let id: Int            // GPU index within the box
    var util: Double?      // SM utilization %
    var powerW: Double?    // power draw, watts
    var tempC: Double?     // temperature, °C
    var memGB: Double?     // memory used (from nvidia-smi over SSH)
    var memTotalGB: Double? // memory total
}

/// RFC 3339 as GCP writes it: `iso8601` formats a query time; parseRFC3339 reads one with or without
/// fractional seconds (GCP sends both). Tauri's gcp::parse_rfc3339.
let iso8601 = ISO8601DateFormatter()
private let iso8601Frac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
}()
func parseRFC3339(_ s: String) -> Date? { iso8601Frac.date(from: s) ?? iso8601.date(from: s) }

enum Monitoring {
    private static let base = "compute.googleapis.com/instance/gpu/"
    // GCP has no native GPU-memory metric (only the Ops Agent reports one, and a box may not
    // run it), so memory is omitted — see MachineDetailView.
    private static let metrics = ["sm_utilization", "power_consumption", "temperature"]

    /// A Monitoring reading is shown only if its newest sample is at most this old. GCP publishes
    /// sm_utilization with a multi-minute lag/gap (idle GPUs especially — measured ~8 min), so an
    /// older "newest" point is STALE: showing it makes a box that just went idle read as still-busy.
    /// A stale reading is dropped (value → nil), so the SSH-probe fallback supplies a live value —
    /// or the row shows "·" when the box isn't reachable — instead of a false number.
    static let freshnessWindow: TimeInterval = 300   // 5 min

    /// Per-box GPU stats keyed by instance_id, for the boxes in `only`: one box is filtered
    /// server-side, more here. Best-effort: returns whatever it can; never throws.
    static func gpuStats(projects: [String], only: Set<String>, token: String) async -> [String: [GPUStat]] {
        guard !only.isEmpty else { return [:] }
        let now = Date()
        // Metric samples ~1×/min with a few-min ingest lag; a 10-min window reliably
        // contains points (shorter windows can return nothing). We take the newest.
        let window: [URLQueryItem] = [.init(name: "interval.startTime", value: iso8601.string(from: now.addingTimeInterval(-600))),
                                      .init(name: "interval.endTime", value: iso8601.string(from: now))]
        let one = only.count == 1 ? " AND resource.label.instance_id=\"\(only.first!)\"" : ""

        // Each GPU is a distinct series by gpu_uuid (gpu_id is always "0" here).
        // instance_id -> gpu_uuid -> partial stat; index assigned after sorting.
        var acc: [String: [String: GPUStat]] = [:]

        // The Monitoring API can't OR multiple metric.type clauses, so query each.
        for project in projects {
            for m in metrics {
                let ts = await timeSeries(project, [.init(name: "filter", value: "metric.type=\"\(base)\(m)\"" + one)] + window, token)
                for s in points(ts, now: now) {
                    guard let inst = s.instance, let uuid = s.uuid, let v = s.value, only.contains(inst) else { continue }
                    var g = acc[inst]?[uuid] ?? GPUStat(id: 0)
                    switch m {
                    case "sm_utilization":    g.util = v
                    case "power_consumption": g.powerW = v
                    case "temperature":       g.tempC = v
                    default: break
                    }
                    acc[inst, default: [:]][uuid] = g
                }
            }
        }

        var out: [String: [GPUStat]] = [:]
        for (inst, byUuid) in acc {
            out[inst] = byUuid.keys.sorted().enumerated().map { i, uuid in
                var g = byUuid[uuid]!; g = GPUStat(id: i, util: g.util, powerW: g.powerW, tempC: g.tempC)
                return g
            }
        }
        return out
    }

    /// One series' newest reading.
    /// Per-box network rate in bytes/s, (in, out) keyed by instance id (a name is unique only per zone, so
    /// two boxes of one name would sum into one rate): the newest 1-min rate of
    /// compute.googleapis.com/instance/network/{received,sent}_bytes_count. GCP records it for every
    /// VM with no agent, 2-3 min behind (measured 2026-10-28). Best-effort: never throws.
    static func netStats(projects: [String], token: String) async -> [String: (rx: Double, tx: Double)] {
        let now = Date(), iso = ISO8601DateFormatter()
        var out: [String: (rx: Double, tx: Double)] = [:]
        for project in projects {
            for m in ["received", "sent"] {
                var c = URLComponents(string: "https://monitoring.googleapis.com/v3/projects/\(project)/timeSeries")!
                c.queryItems = [
                    .init(name: "filter", value: "metric.type=\"compute.googleapis.com/instance/network/\(m)_bytes_count\""),
                    .init(name: "interval.startTime", value: iso.string(from: now.addingTimeInterval(-600))),
                    .init(name: "interval.endTime", value: iso.string(from: now)),
                    .init(name: "aggregation.alignmentPeriod", value: "60s"),
                    .init(name: "aggregation.perSeriesAligner", value: "ALIGN_RATE"),
                    .init(name: "aggregation.crossSeriesReducer", value: "REDUCE_SUM"),
                    .init(name: "aggregation.groupByFields", value: "resource.label.instance_id"),
                ]
                guard let url = c.url else { continue }
                var req = URLRequest(url: url)
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                guard let (data, resp) = try? await URLSession.shared.data(for: req),
                      (resp as? HTTPURLResponse)?.statusCode == 200 else { continue }
                for (id, v) in netRates(data, now: now) {
                    var e = out[id] ?? (0, 0)
                    if m == "received" { e.rx = v } else { e.tx = v }
                    out[id] = e
                }
            }
        }
        return out
    }

    /// Pure, so selfcheck.sh pins it: instance id → its newest rate, if within freshnessWindow.
    static func netRates(_ data: Data, now: Date) -> [String: Double] {
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        var out: [String: Double] = [:]
        for s in root?["timeSeries"] as? [[String: Any]] ?? [] {
            let newest = (s["points"] as? [[String: Any]])?.first   // the API returns newest first
            guard let id = ((s["resource"] as? [String: Any])?["labels"] as? [String: Any])?["instance_id"] as? String,
                  let end = ((newest?["interval"] as? [String: Any])?["endTime"] as? String).flatMap(parseRFC3339),
                  now.timeIntervalSince(end) <= freshnessWindow,
                  let v = (newest?["value"] as? [String: Any])?["doubleValue"] as? Double else { continue }
            out[id] = v
        }
        return out
    }

    struct Point { let instance: String?, uuid: String?, value: Double? }

    /// The timeSeries of one Monitoring query; [] on any failure (telemetry is best-effort).
    private static func timeSeries(_ project: String, _ query: [URLQueryItem], _ token: String) async -> [[String: Any]] {
        await readSeries(project, query, token) ?? []
    }

    /// The timeSeries a query returns, nil when the read failed (a query that matches nothing answers
    /// 200 with no `timeSeries`: an empty list). Tauri's gcp::read_series.
    static func readSeries(_ project: String, _ query: [URLQueryItem], _ token: String) async -> [[String: Any]]? {
        guard var c = URLComponents(string: "https://monitoring.googleapis.com/v3/projects/\(project)/timeSeries") else { return nil }
        c.queryItems = query
        guard let url = c.url else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return root["timeSeries"] as? [[String: Any]] ?? []
    }

    /// Each series' newest point (raw points come newest first), its value nil when that point is
    /// older than freshnessWindow or has no parseable time: a stale point must not show as live.
    static func points(_ series: [[String: Any]], now: Date) -> [Point] {
        series.map { s in
            let ml = (s["metric"] as? [String: Any])?["labels"] as? [String: Any] ?? [:]
            let rl = (s["resource"] as? [String: Any])?["labels"] as? [String: Any] ?? [:]
            let newest = (s["points"] as? [[String: Any]])?.first
            let fresh = ((newest?["interval"] as? [String: Any])?["endTime"] as? String)
                .flatMap(parseRFC3339).map { now.timeIntervalSince($0) <= freshnessWindow } ?? false
            return Point(instance: rl["instance_id"] as? String, uuid: ml["gpu_uuid"] as? String,
                         value: fresh ? value(newest) : nil)
        }
    }

    /// A point's number: doubleValue, or int64Value (sent as a string).
    static func value(_ p: [String: Any]?) -> Double? {
        let v = p?["value"] as? [String: Any]
        return v?["doubleValue"] as? Double ?? (v?["int64Value"] as? String).flatMap(Double.init)
    }

    // MARK: history (per-GPU time series for the popover plot)

    /// One metric's history for a box: per-GPU series over `seconds` back from now.
    /// Data comes live from GCP (retained for weeks), so no local storage is needed.
    /// Returns GPU index (0-based by sorted uuid) -> [(time, value)] ascending.
    static func history(project: String, instanceId: String, metric: PlotMetric,
                        seconds: Double, token: String) async -> [Int: [(Date, Double)]] {
        let now = Date()
        let bucket = max(60, Int(seconds / 200))   // ~200 points, scales up to the Max range
        let ts = await timeSeries(project, [
            .init(name: "filter", value: "metric.type=\"\(base)\(metric.rawValue)\" AND resource.label.instance_id=\"\(instanceId)\""),
            .init(name: "interval.startTime", value: iso8601.string(from: now.addingTimeInterval(-seconds))),
            .init(name: "interval.endTime", value: iso8601.string(from: now)),
            .init(name: "aggregation.alignmentPeriod", value: "\(bucket)s"),
            .init(name: "aggregation.perSeriesAligner", value: "ALIGN_MEAN"),
        ], token)

        // group series by gpu_uuid, then index 0-based by sorted uuid
        var byUuid: [String: [(Date, Double)]] = [:]
        for s in ts {
            guard let uuid = ((s["metric"] as? [String: Any])?["labels"] as? [String: Any])?["gpu_uuid"] as? String else { continue }
            let seq: [(Date, Double)] = (s["points"] as? [[String: Any]] ?? []).compactMap { p in
                guard let t = (p["interval"] as? [String: Any])?["endTime"] as? String,
                      let date = parseRFC3339(t), let v = value(p) else { return nil }
                return (date, v)
            }.sorted { $0.0 < $1.0 }
            if !seq.isEmpty { byUuid[uuid] = seq }
        }
        var out: [Int: [(Date, Double)]] = [:]
        for (i, uuid) in byUuid.keys.sorted().enumerated() { out[i] = byUuid[uuid] }
        return out
    }
}

/// A plottable machine metric. The first three are Cloud Monitoring series (per GPU); CPU and RAM
/// are box-level and exist only in the locally-sampled SSH probes — GCP publishes neither here.
enum PlotMetric: String, CaseIterable, Identifiable {
    case util = "sm_utilization"
    case power = "power_consumption"
    case temperature = "temperature"
    case cpu = "cpu"
    case ram = "ram"
    var id: String { rawValue }
    /// Short, because the segmented picker has to fit five of them.
    var label: String {
        switch self {
        case .util: return "GPU"; case .power: return "PWR"; case .temperature: return "TMP"
        case .cpu: return "CPU"; case .ram: return "RAM"
        }
    }
    /// No Cloud Monitoring series exists — never query GCP for it, plot the local probes instead.
    var localOnly: Bool { self == .cpu || self == .ram }
}

/// How far back the popover plot reaches. "Max" = GCP's full retention (~6 weeks);
/// the query returns whatever the box actually has.
enum PlotRange: String, CaseIterable, Identifiable {
    case m10 = "10m", m30 = "30m", h1 = "1h", h2 = "2h", h6 = "6h", h12 = "12h", h24 = "24h", max = "Max"
    var id: String { rawValue }
    var seconds: Double {
        switch self {
        case .m10: return 600;    case .m30: return 1800;  case .h1: return 3600
        case .h2: return 7200;    case .h6: return 21600;  case .h12: return 43200
        case .h24: return 86400;  case .max: return 42 * 24 * 3600
        }
    }
}

// MARK: - aggregation choice

/// Which hardware readings the low-utilization alert looks at. `both` is the strict one: a busy
/// CPU keeps an idle GPU from alerting, so a box preprocessing data on CPU is not called waste.
enum UtilSources: String, CaseIterable, Identifiable {
    case gpu, cpu, both
    var id: String { rawValue }
    var label: String { self == .both ? "Both" : rawValue.uppercased() }
    var usesGPU: Bool { self != .cpu }
    var usesCPU: Bool { self != .gpu }
}

/// How to reduce a box's per-GPU utilization to one number (for display + alerts).
enum UtilStat: String, CaseIterable, Identifiable {
    case average, median, min, max
    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    func reduce(_ stats: [GPUStat]) -> Double? {
        let v = stats.compactMap(\.util).sorted()
        guard !v.isEmpty else { return nil }
        switch self {
        case .average: return v.reduce(0, +) / Double(v.count)
        case .median:  return v[v.count / 2]
        case .min:     return v.first
        case .max:     return v.last
        }
    }
}
