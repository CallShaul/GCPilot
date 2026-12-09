import Foundation

/// GCP Cloud Billing Catalog (Compute Engine SKUs) — authoritative, live per-region GPU
/// prices, including real spot. Opt-in: when enabled, the per-GPU price comes from here
/// (SkyPilot's H100/A100-80GB spot is unreliable), combined with SkyPilot's CPU+RAM machine
/// base. Validated: A100 on-demand SKU = $2.9339 == SkyPilot's A100 accel.
enum BillingCatalog {
    static let computeService = "6F81-5844-456A"   // Compute Engine

    /// Per-GPU $/hr, by accelerator keyword → region → (on-demand, spot).
    struct GPUPrices {
        struct Cell { var od: Double?; var spot: Double? }
        var byAccel: [String: [String: Cell]] = [:]
        var isEmpty: Bool { byAccel.isEmpty }
        func perGPU(accel: String, region: String, spot: Bool) -> Double? {
            let c = byAccel[accel]?[region]
            return spot ? c?.spot : c?.od
        }
    }

    /// Returns (prices, complete). complete == paginated to the end; a partial result from an
    /// early error is (partial, false) so the caller can cache it only briefly. nil = total failure.
    static func fetch(token: String) async -> (prices: GPUPrices, complete: Bool)? {
        var prices = GPUPrices()
        var pageToken: String?, got = false
        for _ in 0..<12 {   // page cap
            var comp = URLComponents(string: "https://cloudbilling.googleapis.com/v1/services/\(computeService)/skus")!
            comp.queryItems = [.init(name: "pageSize", value: "5000"), .init(name: "currencyCode", value: "USD")]
            if let t = pageToken { comp.queryItems?.append(.init(name: "pageToken", value: t)) }
            guard let url = comp.url else { return nil }
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.timeoutInterval = 30
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return got ? (prices, false) : nil   // mid-fetch failure → partial (don't cache long)
            }
            got = true
            for sku in (obj["skus"] as? [[String: Any]]) ?? [] { absorb(sku, into: &prices) }
            guard let next = obj["nextPageToken"] as? String, !next.isEmpty else { return (prices, true) }
            pageToken = next
        }
        return (prices, false)   // hit the page cap without exhausting → incomplete
    }

    /// Fold one SKU into the table. Public for the self-check. HARD filters (not soft
    /// preference): the on-demand price is ONLY a standalone GPU SKU; spot is ONLY a Spot
    /// Preemptible SKU. DWS "Defined Duration" (a discounted queued product), commitments,
    /// and reservations are excluded entirely — otherwise a region lacking a standalone SKU
    /// would silently adopt the ~half-price DWS rate.
    static func absorb(_ sku: [String: Any], into prices: inout GPUPrices) {
        guard let cat = sku["category"] as? [String: Any],
              (cat["resourceGroup"] as? String) == "GPU",
              let desc = sku["description"] as? String,
              let accel = accelerator(desc),
              !["Commitment", "Reserved", "Calendar", "Sole Tenancy", "Defined Duration", "DWS"].contains(where: desc.contains),
              let usage = cat["usageType"] as? String, usage == "OnDemand" || usage == "Preemptible",
              let regions = sku["serviceRegions"] as? [String],
              let price = unitPrice(sku), price > 0 else { return }
        // Spot iff the description says so (authoritative — some spot SKUs are mislabeled
        // usageType=OnDemand) or usageType is Preemptible.
        let spot = desc.contains("Spot Preemptible") || usage == "Preemptible"
        // On-demand must be the STANDALONE GPU SKU ("… GPU running in <geo>"), never an
        // "attached to … VMs" variant. Anything else falls through to the SkyPilot catalog.
        if !spot && desc.contains("attached to") { return }
        for region in regions {
            var cell = prices.byAccel[accel]?[region] ?? GPUPrices.Cell()
            // Dedup defensively: on-demand keep the higher (never under-report), spot the lower.
            if spot { cell.spot = cell.spot.map { min($0, price) } ?? price }
            else    { cell.od   = cell.od.map   { max($0, price) } ?? price }
            prices.byAccel[accel, default: [:]][region] = cell
        }
    }

    /// Map a SKU description to our accelerator keyword.
    static func accelerator(_ desc: String) -> String? {
        if desc.contains("A100 80GB") { return "A100-80GB" }
        if desc.contains("A100") { return "A100" }
        if desc.contains("H200") { return "H200" }
        if desc.contains("H100") { return (desc.contains("Plus") || desc.contains("Mega")) ? "H100-MEGA" : "H100" }
        if desc.contains("GB200") { return "GB200" }
        if desc.contains("B200") { return "B200" }
        return nil
    }

    /// Per-GPU-hour unit price ($) from a SKU, or nil if it isn't an hourly GPU price.
    static func unitPrice(_ sku: [String: Any]) -> Double? {
        guard let pi = (sku["pricingInfo"] as? [[String: Any]])?.first,
              let pe = pi["pricingExpression"] as? [String: Any],
              (pe["usageUnit"] as? String) == "h",
              let up = (pe["tieredRates"] as? [[String: Any]])?.last?["unitPrice"] as? [String: Any] else { return nil }
        let units = Double((up["units"] as? String) ?? "0") ?? 0
        let nanos = (up["nanos"] as? Double) ?? Double((up["nanos"] as? Int) ?? 0)
        return units + nanos / 1e9
    }
}

// MARK: - self-check

/// Guards the SKU → (accelerator, price) parsing.
func billingCatalogDemo() {
    func sku(_ desc: String, _ usage: String, _ units: Int, _ nanos: Int, _ regions: [String]) -> [String: Any] {
        ["description": desc, "serviceRegions": regions,
         "category": ["resourceGroup": "GPU", "usageType": usage],
         "pricingInfo": [["pricingExpression": ["usageUnit": "h",
            "tieredRates": [["unitPrice": ["units": String(units), "nanos": nanos]]]]]]]
    }
    assert(BillingCatalog.accelerator("Nvidia Tesla A100 GPU running in Americas") == "A100")
    assert(BillingCatalog.accelerator("Nvidia Tesla A100 80GB GPU running in Americas") == "A100-80GB")
    assert(BillingCatalog.accelerator("Nvidia H100 80GB GPU attached to Spot Preemptible VMs") == "H100")
    assert(BillingCatalog.accelerator("Nvidia H100 80GB Plus GPU running in Americas") == "H100-MEGA")
    assert(BillingCatalog.accelerator("H200 141GB GPU running in Americas") == "H200")
    assert(BillingCatalog.accelerator("N2 Instance Core") == nil)

    var p = BillingCatalog.GPUPrices()
    BillingCatalog.absorb(sku("Nvidia H100 80GB GPU running in Americas", "OnDemand", 9, 796550569, ["us-central1"]), into: &p)  // standalone OD
    BillingCatalog.absorb(sku("Nvidia H100 80GB GPU attached to DWS Defined Duration VMs running in Americas", "OnDemand", 4, 200760000, ["us-central1"]), into: &p)  // DWS: MUST be ignored
    BillingCatalog.absorb(sku("Nvidia H100 80GB GPU attached to Spot Preemptible VMs running in Americas", "Preemptible", 5, 338700000, ["us-central1"]), into: &p)
    BillingCatalog.absorb(sku("Spot Preemptible A4 Nvidia B200 (1 gpu slice) running in Americas", "OnDemand", 4, 718300000, ["us-central1"]), into: &p)  // mislabeled OnDemand → spot
    BillingCatalog.absorb(sku("A4 Nvidia B200 (1 gpu slice) running in Americas", "OnDemand", 16, 110000000, ["us-central1"]), into: &p)
    BillingCatalog.absorb(sku("Nvidia Tesla A100 GPU running in Reserved something", "OnDemand", 9, 0, ["us-central1"]), into: &p)  // reserved: ignored
    // DWS must NOT lower the standalone on-demand price.
    assert(abs((p.perGPU(accel: "H100", region: "us-central1", spot: false) ?? 0) - 9.796550569) < 0.0001)
    assert(abs((p.perGPU(accel: "H100", region: "us-central1", spot: true) ?? 0) - 5.3387) < 0.0001)
    // Mislabeled "Spot Preemptible … OnDemand" B200 goes to spot, and never pollutes on-demand.
    assert(abs((p.perGPU(accel: "B200", region: "us-central1", spot: false) ?? 0) - 16.11) < 0.0001)
    assert(abs((p.perGPU(accel: "B200", region: "us-central1", spot: true) ?? 0) - 4.7183) < 0.0001)
    print("billingCatalogDemo OK (SKU parse; DWS excluded; mislabeled-spot routed to spot)")
}
