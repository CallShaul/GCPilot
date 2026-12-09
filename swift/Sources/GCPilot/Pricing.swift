import Foundation

/// SkyPilot's public GCP price catalog (skypilot-catalog's `gcp/vms.csv`), downloaded and cached.
/// Columns: InstanceType,vCPUs,MemoryGiB,AcceleratorName,AcceleratorCount,
///          GpuInfo,Region,AvailabilityZone,Price,SpotPrice
///
/// GCP prices a GPU box in TWO parts, and the catalog reflects that with two row kinds:
///   • a MACHINE row (InstanceType set, accelerator blank) = CPU+RAM only, e.g.
///     a3-highgpu-8g = 9.46/hr
///   • an ACCELERATOR row (InstanceType blank, AcceleratorName+Count set) = the GPUs, e.g.
///     H100 ×8 = 33.61/hr
/// The real box price is the SUM. (Validated: a2-highgpu-8g = 5.9 + 23.47 = 29.4 ≈ GCP list.)
struct SkyCatalog {
    private let machines: [MKey: Rate]   // (instanceType, region) -> CPU+RAM base
    private let accels: [AKey: Rate]     // (acceleratorName, count, region) -> GPU cost
    struct MKey: Hashable { let type, region: String }
    struct AKey: Hashable { let accel: String; let count: Int; let region: String }
    struct Rate { let od: Double; let spot: Double? }

    /// Whole-node USD/hr = machine base + accelerator cost, or nil if any part can't be
    /// priced (the box then reads unpriced, `?/hr`). Spot is capped at on-demand, since GCP
    /// spot is never above on-demand and some accelerator spot figures in the catalog are stale.
    /// `attached` names the box's own accelerator for the family whose machine type does NOT
    /// imply the GPUs (n1 + T4/V100): without it those boxes are unpriceable.
    func hourly(instanceType: String, region: String, spot: Bool,
                billing: BillingCatalog.GPUPrices? = nil,
                attached: (name: String, count: Int)? = nil) -> Double? {
        guard let m = machines[MKey(type: instanceType, region: region)] else { return nil }
        let mapped = Self.accelerator(for: instanceType)
            ?? attached.flatMap { $0.count > 0 && !$0.name.isEmpty ? $0 : nil }
        guard let (name, count) = mapped else {
            // Only a known CPU-only family uses its base as the whole price, or an n1 host whose
            // `attached` says it carries no GPUs. Everything else — GPU families, or an n1 with
            // unknown GPUs — returns nil, so the CPU-only base is never passed off as a GPU box's price.
            let noGPUs = Config.gpusAttached(instanceType) && attached?.count == 0
            return Self.isCPUFamily(instanceType) || noGPUs ? (spot ? m.spot : m.od) : nil
        }
        // GPU per-unit price: prefer the Cloud Billing Catalog (live, real spot) when enabled
        // and present for this accelerator+region; else the SkyPilot accelerator row.
        if let g = billing?.perGPU(accel: name, region: region, spot: spot) {
            guard let base = spot ? m.spot : m.od else { return nil }
            return base + Double(count) * g          // authoritative GPU price — no spot cap
        }
        guard let a = accels[AKey(accel: name, count: count, region: region)] else { return nil }
        let od = m.od + a.od
        guard spot else { return od }
        guard let ms = m.spot, let asp = a.spot else { return nil }
        return min(ms + asp, od)   // SkyPilot spot can be stale/above OD → cap
    }

    /// CPU-only machine families (no attachable GPU): every one the SkyPilot catalog prices (2026-09-24).
    /// Excludes n1 (n1 supports attached GPUs). Tauri's pricing::is_cpu_family.
    static func isCPUFamily(_ mt: String) -> Bool {
        ["n2-", "n2d-", "n4-", "n4a-", "n4d-", "e2-", "c2-", "c2d-", "c3-", "c3d-", "c4-", "c4d-", "t2d-", "t2a-",
         "z3-", "m1-", "m3-", "h3-", "h4d-", "f1-", "g1-"]
            .contains { mt.hasPrefix($0) }
    }

    /// Map a GPU machine type to its catalog (acceleratorName, count).
    static func accelerator(for mt: String) -> (name: String, count: Int)? {
        guard let count = Config.display[mt]?.gpus, count > 0 else { return nil }
        let name: String
        if mt.hasPrefix("a2-ultragpu") { name = "A100-80GB" }
        else if mt.hasPrefix("a2-") { name = "A100" }
        else if mt.hasPrefix("a3-megagpu") { name = "H100-MEGA" }
        else if mt.hasPrefix("a3-ultragpu") { name = "H200" }
        else if mt.hasPrefix("a3-") { name = "H100" }
        else if mt.hasPrefix("a4x-") { name = "GB200" }
        else if mt.hasPrefix("a4-") { name = "B200" }
        else if mt.hasPrefix("g2-") { name = "L4" }
        else if mt.hasPrefix("g4-") { name = "RTXPRO6000" }
        else { return nil }
        return (name, count)
    }

    /// Fresh local cache → download the public SkyPilot catalog & cache it → stale cache → nil
    /// (every box unpriced, `?/hr`, until a download succeeds).
    static func loadOrFetch() async -> SkyCatalog? {
        if let t = cachedText(maxAgeDays: 7) { return parse(t) }
        if let t = await download() { writeCache(t); return parse(t) }
        return cachedText(maxAgeDays: .greatestFiniteMagnitude).map(parse)
    }

    // MARK: cached / downloaded catalog

    private static var cacheURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GCPilot", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("gcp_vms.csv")
    }

    private static func cachedText(maxAgeDays: Double) -> String? {
        let u = cacheURL
        guard let mod = try? FileManager.default.attributesOfItem(atPath: u.path)[.modificationDate] as? Date,
              Date().timeIntervalSince(mod) <= maxAgeDays * 86_400,
              let t = try? String(contentsOf: u, encoding: .utf8), t.contains("InstanceType") else { return nil }
        return t
    }

    private static func writeCache(_ text: String) { try? text.write(to: cacheURL, atomically: true, encoding: .utf8) }

    /// Download the public GCP catalog. SkyPilot bumps the version dir (v5, v6…), so
    /// probe newest-first and take the first that looks like a real catalog.
    /// ponytail: fixed version window v5…v9; widen if SkyPilot ever jumps past v9.
    private static func download() async -> String? {
        let repo = "https://raw.githubusercontent.com/skypilot-org/skypilot-catalog/master/catalogs"
        for v in stride(from: 9, through: 5, by: -1) {
            guard let url = URL(string: "\(repo)/v\(v)/gcp/vms.csv") else { continue }
            guard let (data, resp) = try? await URLSession.shared.data(from: url),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let t = String(data: data, encoding: .utf8), t.contains("InstanceType"), t.contains("SpotPrice")
            else { continue }
            return t
        }
        return nil
    }

    static func parse(_ text: String) -> SkyCatalog {
        var machines: [MKey: Rate] = [:]
        var accels: [AKey: Rate] = [:]
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        guard !lines.isEmpty else { return SkyCatalog(machines: machines, accels: accels) }
        lines.removeFirst()   // header
        for line in lines {
            let c = line.split(separator: ",", omittingEmptySubsequences: false)
            guard c.count >= 10, let od = Double(c[8]) else { continue }
            let type = String(c[0]), accel = String(c[3]), region = String(c[6])
            let spot = Double(c[9])   // blank -> nil
            if !type.isEmpty {        // machine row: GPU machine base OR a CPU-only machine
                let k = MKey(type: type, region: region)
                machines[k] = machines[k].map { Rate(od: min($0.od, od), spot: minOpt($0.spot, spot)) }
                    ?? Rate(od: od, spot: spot)
            } else if !accel.isEmpty, !accel.hasPrefix("tpu-") {   // accelerator row
                let cnt = Int(Double(c[4]) ?? 0)            // "8" or "8.0"
                guard cnt > 0 else { continue }
                let k = AKey(accel: accel, count: cnt, region: region)
                accels[k] = accels[k].map { Rate(od: min($0.od, od), spot: minOpt($0.spot, spot)) }
                    ?? Rate(od: od, spot: spot)
            }
        }
        return SkyCatalog(machines: machines, accels: accels)
    }

    private static func minOpt(_ a: Double?, _ b: Double?) -> Double? {
        switch (a, b) { case let (x?, y?): return min(x, y); default: return a ?? b }
    }
}

/// A GCE accelerator type in catalog spelling: "nvidia-tesla-t4" → "T4", "nvidia-l4" → "L4".
func accelName(_ accelerator: String) -> String {
    var n = Substring(accelerator)
    for p in ["nvidia-", "tesla-"] where n.hasPrefix(p) { n = n.dropFirst(p.count) }
    return n.uppercased()
}

/// `region(fromZone:)` — "us-central1-b" -> "us-central1".
func region(fromZone zone: String) -> String {
    let p = zone.split(separator: "-")
    return p.count >= 2 ? p.dropLast().joined(separator: "-") : zone
}

// MARK: - self-check

/// Runnable via a tiny harness (not called by the app). Guards CSV parsing + lookup.
func pricingDemo() {
    // Two row kinds: machine (CPU+RAM) + accelerator (the GPUs). Real price is the sum.
    let csv = """
    InstanceType,vCPUs,MemoryGiB,AcceleratorName,AcceleratorCount,GpuInfo,Region,AvailabilityZone,Price,SpotPrice
    a3-highgpu-8g,208,1872,,,,us-central1,us-central1-a,9.46006,5.15632
    ,,,H100,8,,us-central1,us-central1-a,33.60609,42.7096
    a2-highgpu-8g,96,680,,,,us-central1,us-central1-a,5.9,3.1
    ,,,A100,8,,us-central1,us-central1-a,23.47126,12.3192
    n2-standard-8,8,32,,,,us-central1,us-central1-a,0.38804,0.09411
    c4d-standard-8,8,31,,,,us-central1,us-central1-a,0.36999,0.1573
    n1-standard-16,16,60,,,,us-central1,us-central1-a,0.76,0.35672
    ,,,T4,1,,us-central1,us-central1-a,0.35,0.1905
    g2-standard-4,4,16,,,,us-central1,us-central1-a,0.28,0.08
    g2-standard-24,24,96,,,,us-central1,us-central1-a,0.88075,0.52834
    ,,,L4,2,,us-central1,us-central1-a,1.12008,0.672
    ,,,V100,1,,us-central1,us-central1-a,2.48,1.4734
    n1-standard-8,8,30,,,,us-central1,us-central1-a,0.38,0.22791
    """
    let cat = SkyCatalog.parse(csv)
    func approx(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 0.001 } ?? false }
    assert(approx(cat.hourly(instanceType: "a3-highgpu-8g", region: "us-central1", spot: false), 43.06615)) // 9.46+33.61
    assert(approx(cat.hourly(instanceType: "a3-highgpu-8g", region: "us-central1", spot: true), 43.06615))  // spot capped at OD
    assert(approx(cat.hourly(instanceType: "a2-highgpu-8g", region: "us-central1", spot: false), 29.37126)) // 5.9+23.47
    assert(approx(cat.hourly(instanceType: "a2-highgpu-8g", region: "us-central1", spot: true), 15.4192))   // 3.1+12.32
    assert(approx(cat.hourly(instanceType: "n2-standard-8", region: "us-central1", spot: false), 0.38804))  // CPU: base IS the price
    assert(approx(cat.hourly(instanceType: "n2-standard-8", region: "us-central1", spot: true), 0.09411))
    assert(approx(cat.hourly(instanceType: "c4d-standard-8", region: "us-central1", spot: false), 0.36999))  // "c4-" isn't "c4d-"
    // g2 bundles its L4s: the machine type names them (2×L4 on g2-standard-24).
    assert(approx(cat.hourly(instanceType: "g2-standard-24", region: "us-central1", spot: false), 2.00083))  // 0.88075+1.12008
    assert(cat.hourly(instanceType: "g2-standard-4", region: "us-central1", spot: false) == nil)  // no L4×1 row → its base alone is not the price
    assert(cat.hourly(instanceType: "a3-highgpu-8g", region: "asia-south1", spot: false) == nil)  // no rows there
    // ATTACHED GPUs (n1+T4): the machine type says nothing, so only the box's accelerator prices it.
    assert(cat.hourly(instanceType: "n1-standard-16", region: "us-central1", spot: true) == nil)
    assert(approx(cat.hourly(instanceType: "n1-standard-16", region: "us-central1", spot: true,
                             billing: nil, attached: ("T4", 1)), 0.54722))   // 0.35672+0.1905
    assert(approx(cat.hourly(instanceType: "n1-standard-16", region: "us-central1", spot: false,
                             billing: nil, attached: ("T4", 1)), 1.11))      // 0.76+0.35
    assert(approx(cat.hourly(instanceType: "n1-standard-8", region: "us-central1", spot: false,
                             billing: nil, attached: (accelName("nvidia-tesla-v100"), 1)), 2.86))   // 0.38+2.48
    // An n1 box listed with no guestAccelerators is CPU-only: its base is the price.
    assert(approx(cat.hourly(instanceType: "n1-standard-8", region: "us-central1", spot: false,
                             billing: nil, attached: ("", 0)), 0.38))
    assert(accelName("nvidia-l4") == "L4" && accelName("nvidia-tesla-t4") == "T4")
    assert(region(fromZone: "us-central1-b") == "us-central1")
    print("pricingDemo OK (machine+accel for GPU, base for CPU, GPU-family guard)")
}
