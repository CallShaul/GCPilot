import Foundation

/// Creates and deletes GPU boxes via the gcloud CLI (nonisolated, continuation-
/// based so the multi-minute create never blocks an actor). These are destructive/cost
/// operations — always gate on a user confirmation before calling.
enum Provisioner {
    /// Delete (close) a VM. Returns (ok, message).
    static func close(project: String, zone: String, name: String) async -> (ok: Bool, message: String) {
        await run(["compute", "instances", "delete", name, "--zone", zone, "--project", project, "--quiet"])
    }

    /// Try to create a box, walking `zones`: a failure another zone can't fix stops the walk, any
    /// other moves on to the next zone, and zones that were only out of capacity are walked again
    /// (up to `rounds`, `pause` apart). The final message names each zone's reason. Returns true once
    /// one lands. A box of the name that already exists counts as landed, so no second one is made
    /// elsewhere: a `resumed` request (restarted after a quit) looks for one before its walk, and any walk
    /// looks after a create whose answer was lost. `runHours` > 0 caps the box's run time
    /// (--max-run-duration); 0 = no cap. `gcloud` runs one create and `find` looks the name up in some
    /// zones (the self-check scripts both).
    static func create(name: String, gpu: Provision.GPU, count: Int, spot: Bool, zones: [String],
                       bootGB: Int, runHours: Int, rounds: Int, pause: TimeInterval = 30, resumed: Bool = false,
                       gcloud: ([String]) async -> (ok: Bool, message: String) = { await run($0) },
                       find: (([String]) async -> Found)? = nil,
                       progress: @escaping @Sendable (String) -> Void) async -> Bool {
        // A walk of Nebius regions only (pinned ones) needs none of the GCP settings.
        let gcp = zones.isEmpty || zones.contains { Nebius.region($0) == nil }
        guard !gcp || gpu.machineTypes[count] != nil else { progress("✗ bad GPU count"); return false }
        guard !gcp || !Settings.provisionProject.isEmpty else { progress("✗ set a provisioning project in Settings"); return false }
        guard !gcp || !Settings.provisionImage.isEmpty else { progress("✗ set a boot image in Settings → Provisioning"); return false }
        guard !zones.isEmpty else { progress("✗ no zone offers this machine in the chosen regions"); return false }
        if gcp { do { _ = try createFlags(Settings.provisionCreateFlags) } catch { progress(error.localizedDescription); return false } }
        // Every zone's command, built now: a Save or a profile switch during an hours-long spot walk must
        // not mix two profiles' flags into one request (Tauri snapshots them in ProvCfg).
        let nebius = Settings.nebiusProjects, project = Settings.provisionProject
        let argv = Dictionary(zones.map { ($0, createArgs(name: name, gpu: gpu, count: count, spot: spot, zone: $0,
                                                           bootGB: bootGB, runHours: runHours)) },
                              uniquingKeysWith: { a, _ in a })
        let find = find ?? { await lookup(name: name, zones: $0, project: project, nebius: nebius) }
        // The run of this request the app quit in may have made the box already.
        if resumed {
            switch await find(zones) {
            case .zone(let z): progress("✓ \(name) created in \(z)"); return true
            case .unknown(let why): progress("✗ \(name): could not check whether it was already created — \(why)"); return false
            case .nowhere: break
            }
        }
        let maxRounds = max(1, rounds)
        var walk = zones
        var fails: [(zone: String, why: String)] = []   // zones no retry can fix
        for round in 1...maxRounds {
            if Task.isCancelled { return false }        // request was cancelled by the user
            var stocked: [String] = []
            for z in walk {
                if Task.isCancelled { return false }
                progress("creating \(name) in \(z)…\(maxRounds > 1 ? " (try \(round))" : "")")
                let (ok, err) = await (Nebius.region(z) == nil ? gcloud(argv[z] ?? [])
                    : runHours > 0 ? (ok: false, message: "Nebius boxes take no Run-for cap")   // a cap ignored would bill on unseen
                    : Nebius.create(name: name, gpu: gpu.name, count: count, spot: spot, region: z, bootGB: bootGB, projects: nebius))
                if ok { progress("✓ \(name) created in \(z)"); return true }
                switch classify(err) {
                case .stockout: stocked.append(z)
                case .transient:   // the create may have gone through: look before this name is tried anywhere again
                    switch await find([z]) {
                    case .zone(let found): progress("✓ \(name) created in \(found)"); return true
                    case .nowhere: stocked.append(z)
                    case .unknown:   // its reason is the lost connection's own, already on screen
                        progress("✗ \(name): lost contact while creating it in \(z) — check whether it exists before you try again")
                        return false
                    }
                case .skip: fails.append((z, gcloudReason(err)))
                case .fatal: progress("✗ \(name): \(gcloudReason(err))"); return false
                }
            }
            walk = stocked
            if walk.isEmpty { break }                   // every zone failed for a reason waiting won't fix
            // Waited a full pass with no capacity — pause before retrying (cancellable).
            if round < maxRounds {
                progress("no \(spot ? "spot " : "")capacity yet — retrying (try \(round + 1))…")
                try? await Task.sleep(nanoseconds: UInt64(pause * 1e9))
            }
        }
        let noCap = "no \(spot ? "spot " : "")capacity after \(maxRounds) tries"
        progress(fails.isEmpty ? "✗ \(name): \(noCap)"
                 : "✗ \(name): no zone worked — \(zoneReport(fails + walk.map { ($0, noCap) }))")
        return false
    }

    /// The `gcloud compute instances create` argv for one zone, from the settings as they are now.
    /// Tauri's create_args.
    static func createArgs(name: String, gpu: Provision.GPU, count: Int, spot: Bool, zone z: String,
                           bootGB: Int, runHours: Int) -> [String] {
        let mt = gpu.machineTypes[count] ?? ""
        // Machine types that bundle local SSDs (gcloud compute machine-types describe → bundledLocalSsds).
        // ponytail: extend the prefix list when another bundled-SSD family is added to the catalog.
        let localSSD = ["a3-", "a2-ultragpu", "a4-", "a4x-"].contains(where: mt.hasPrefix)
        var args = ["compute", "instances", "create", name, "--zone", z, "--project", Settings.provisionProject,
                    "--machine-type", mt]
        args += modeArgs(spot: spot, isCPU: gpu.isCPU, term: Settings.provisionSpotTermination, runHours: runHours,
                         localSSD: localSSD)
        args += imageArgs(Settings.provisionImage)
        args += ["--boot-disk-size=\(max(1, bootGB))", "--boot-disk-type=\(diskType(mt))", "--scopes=cloud-platform"]
        args += netArgs(zone: z) + ["--metadata", metadata(isCPU: gpu.isCPU)]
        args += (try? createFlags(Settings.provisionCreateFlags)) ?? []   // create has failed on a refused one
        if !gpu.isCPU { args += ["--accelerator", "type=\(gpu.accelerator),count=\(count)"] }
        if !Settings.provisionServiceAccount.isEmpty { args += ["--service-account", Settings.provisionServiceAccount] }
        return args
    }

    /// The createFlags setting's tokens, each `--flag` or `--flag=value` (a value goes after "="). One that
    /// reads a local file (every gcloud flag that does ends in -file: --metadata-from-file, --flags-file,
    /// --csek-key-file, --node-affinity-file…) or moves the create to another identity, project or zone
    /// throws instead, as a teammate's settings file (Load…, the team template) sets the key unseen: create
    /// fails on it, and createArgs then passes none. Tauri's create_flags.
    static func createFlags(_ s: String) throws -> [String] {
        try s.split(whereSeparator: \.isWhitespace).map { t in
            let flag = String(t.prefix { $0 != "=" })
            guard t.range(of: #"^--[a-z][a-z0-9-]*(=\S*)?$"#, options: .regularExpression) != nil, !flag.hasSuffix("-file"),
                  !["--impersonate-service-account", "--account", "--configuration", "--project", "--billing-project",
                    "--zone"].contains(flag) else { throw AppError("✗ createFlags: \(flag) is not allowed") }
            return String(t)
        }
    }

    /// The provisioning-model + maintenance flags. Spot: preemptible, `term` (DELETE / STOP) on
    /// preemption, no live-migrate. On-demand: STANDARD; GPUs can't live-migrate (TERMINATE), CPU
    /// boxes can (MIGRATE). A run-time cap (`runHours` > 0) ends the box the same `term` way; STOP at a
    /// cap on a type with local SSDs is rejected unless they are discarded (gcloud's own help says so).
    static func modeArgs(spot: Bool, isCPU: Bool, term: String, runHours: Int, localSSD: Bool) -> [String] {
        var v = ["--provisioning-model=\(spot ? "SPOT" : "STANDARD")"]
        if spot || runHours > 0 { v.append("--instance-termination-action=\(term)") }
        if runHours > 0 { v.append("--max-run-duration=\(runHours)h") }
        if runHours > 0, term == "STOP", localSSD { v.append("--discard-local-ssds-at-termination-timestamp=true") }
        v.append("--maintenance-policy=\(isCPU && !spot ? "MIGRATE" : "TERMINATE")")
        return v
    }

    /// `projects/P/global/images/family/F` → the family's newest image in P; anything else is an image.
    static func imageArgs(_ image: String) -> [String] {
        guard image.hasPrefix("projects/"),
              let r = image.range(of: "/global/images/family/") else { return ["--image", image] }
        let project = image[image.index(image.startIndex, offsetBy: 9)..<r.lowerBound]
        return ["--image-family=\(image[r.upperBound...])", "--image-project=\(project)"]
    }

    /// The `--metadata` value: base (driver on GPU boxes unless turned off, oslogin TRUE/FALSE),
    /// then whichever deployment bits are set.
    static func metadata(isCPU: Bool) -> String {
        var meta = "enable-oslogin=\(Settings.provisionOSLogin ? "TRUE" : "FALSE")"
        if !isCPU && Settings.provisionInstallGPUDriver { meta = "install-nvidia-driver=True," + meta }
        if !Settings.provisionStartupScript.isEmpty { meta += ",startup-script-url=\(Settings.provisionStartupScript)" }
        if !Settings.provisionExtraMetadata.isEmpty { meta += "," + Settings.provisionExtraMetadata }
        return meta
    }

    /// The boot-disk type: Hyperdisk where GCP requires it — A3 Ultra (H200), A4 (B200), A4X (GB200) and
    /// G4 (RTX PRO 6000) reject pd-ssd — else the bootDiskType setting, else pd-ssd. build_disk_type.
    /// ponytail: extend the prefix list if GCP rejects pd-ssd for another family.
    static func diskType(_ mt: String) -> String {
        ["a3-ultragpu", "a4-", "a4x-", "g4-"].contains(where: mt.hasPrefix) ? "hyperdisk-balanced"
            : Settings.provisionBootDiskType.isEmpty ? "pd-ssd" : Settings.provisionBootDiskType
    }

    /// Network flags for a create in `zone`. A subnet carries its own network, so it goes alone: with
    /// `--network` too, gcloud requires the subnet to be in that network, and a blank Network reads
    /// as "default". `{region}` in the subnet name is the zone's region (gpu-{region} → gpu-us-east4),
    /// for a VPC whose subnets are named per region. A shared-VPC host project's subnet goes by its full
    /// path (region from the zone). Labels / tags are comma lists.
    static func netArgs(zone: String) -> [String] {
        let subnet = Settings.provisionSubnet.replacingOccurrences(of: "{region}", with: region(fromZone: zone))
        let host = Settings.provisionSubnetProject
        var v = subnet.isEmpty ? ["--network=\(Settings.provisionNetwork)"]
            : host.isEmpty ? ["--subnet=\(subnet)"]
            : ["--subnet=projects/\(host)/regions/\(region(fromZone: zone))/subnetworks/\(subnet)"]
        if !Settings.provisionExternalIP { v.append("--no-address") }
        for (flag, list) in [("--labels", Settings.provisionLabels), ("--tags", Settings.provisionNetworkTags)] {
            let items = list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !items.isEmpty { v.append("\(flag)=\(items.joined(separator: ","))") }
        }
        return v
    }

    /// What one zone's failed create means for the rest of the walk.
    enum Fail {
        case stockout   // no capacity right now: next zone, and this one again next round
        case transient  // a dropped connection or a server error: the box may exist, so look it up first
        case skip       // quota, org policy, not offered here: next zone, not retried
        case fatal      // no other zone can fix it (bad argument, image missing, no permission): stop
    }

    /// Where a box of a name is: in a zone, nowhere looked, or unknown (the lookup failed, and why).
    enum Found: Equatable { case zone(String), nowhere, unknown(String) }

    /// Where box `name` already is, in any state: for GCP zones one listing of the provisioning project
    /// (any zone), for each Nebius region its project. Names match exactly here, not by gcloud's filter.
    /// A failed listing is asked again, 3 tries 10 s apart, then reads unknown with the last error.
    /// Tauri's find_box.
    static func lookup(name: String, zones: [String], project: String,
                       nebius: [(region: String, project: String)]) async -> Found {
        var f = Found.unknown("")
        for attempt in 1...3 {
            f = await lookupOnce(name: name, zones: zones, project: project, nebius: nebius)
            guard case .unknown = f, attempt < 3 else { return f }
            try? await Task.sleep(nanoseconds: 10_000_000_000)
        }
        return f
    }

    private static func lookupOnce(name: String, zones: [String], project: String,
                                   nebius: [(region: String, project: String)]) async -> Found {
        if zones.contains(where: { Nebius.region($0) == nil }) {
            let r = await run(["compute", "instances", "list", "--project=\(project)", "--filter=name=\(name)",
                               "--format=value(name,zone.basename())"], timeout: 60)
            guard r.ok else { return .unknown(gcloudReason(r.message)) }
            for line in r.message.split(whereSeparator: \.isNewline) {
                let f = line.split(whereSeparator: \.isWhitespace)
                if f.count == 2, f[0] == name { return .zone(String(f[1])) }
            }
        }
        for r in zones.compactMap(Nebius.region) {
            guard let p = nebius.first(where: { $0.region == r })?.project else { continue }   // no project: no box there
            let l = await Nebius.cli(["compute", "instance", "list", "--parent-id", p, "--all", "--format", "json"], timeout: 60)
            guard l.ok else { return .unknown(l.message) }   // the CLI's error, as Nebius.cli gives it
            let items = Nebius.object(Data(l.message.utf8))["items"] as? [[String: Any]] ?? []
            if items.contains(where: { ($0["metadata"] as? [String: Any])?["name"] as? String == name }) { return .zone(Nebius.prefix + r) }
        }
        return .nowhere
    }

    // ponytail: substring match on gcloud's English error text; add a pattern when a new one shows up.
    static func classify(_ err: String) -> Fail {
        let low = err.lowercased()
        func has(_ pats: [String]) -> Bool { pats.contains(where: low.contains) }
        if has(["zone_resource_pool_exhausted", "enough resources" /* Nebius: "Not enough resources" */, "resource availability",
                "currently unavailable", "stockout"]) { return .stockout }
        // A dropped connection or a GCP-side 5xx: the zone may well work on the next pass, but the create
        // may also have gone through.
        if has(["connectionerror", "max retries exceeded", "failed to establish a new connection", "timed out",
                "service unavailable", "backend error", "internal error"]) { return .transient }
        // A zonal / regional resource missing (machine or GPU type not offered in this zone, a subnet
        // that exists in other regions) — checked first, as these also read "invalid" / "not found".
        let missing = has(["not found", "cannot be found", "does not exist", "not available"])
        // A project-wide quota, or a box of this name left in some zone (a stopped one): no zone fixes
        // those. A leftover boot disk of the name ('…/disks/x' already exists) is zonal, so it skips.
        if (has(["quota"]) && has(["globally", "all_regions"])) || (has(["already exists"]) && has(["/instances/"])) {
            return .fatal
        }
        // Of the org-policy constraints only the location one, and the shared-VPC subnet one (a subnet's
        // path names its region), depend on the zone: any other (external IPs, trusted images…) no zone fixes.
        if has(["quota", "constraints/gcp.resourcelocations", "constraints/compute.restrictsharedvpcsubnetworks",
                "org policy", "organization policy", "locations/"])
            || (missing && has(["zones/", "regions/", " in zone", " in region"])) { return .skip }
        if missing || has(["invalid", "permission", "forbidden", "does not have access", "has not been used",
                           "is disabled", "unrecognized arguments", "argument --", "reauth", "active account",
                           "constraints/"]) {
            return .fatal
        }
        return .skip
    }

    /// "zone, zone: why; zone: why" — zones that failed the same way share one entry.
    static func zoneReport(_ fails: [(zone: String, why: String)]) -> String {
        var groups: [(why: String, zones: [String])] = []
        for f in fails {
            if let i = groups.firstIndex(where: { $0.why == f.why }) { groups[i].zones.append(f.zone) }
            else { groups.append((f.why, [f.zone])) }
        }
        return groups.map { "\($0.zones.joined(separator: ", ")): \($0.why)" }.joined(separator: "; ")
    }

    /// Human reason from a gcloud stderr. gcloud prints a useless header ("… Could not fetch
    /// resource:") then the real cause on following "- …" bullet lines (quota exceeded / resource
    /// not found / permission). Keep the header + those detail lines so the user sees WHY — not
    /// just the header. Capped so the status row stays readable.
    static func gcloudReason(_ err: String) -> String {
        let lines = err.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = lines.first else { return "create failed" }
        let details = lines.dropFirst().filter { $0.hasPrefix("-") }
        return String(([first] + details).joined(separator: " ").prefix(240))
    }

    // MARK: availability signals (GCP advice API)

    /// Per-region availability for the Add-machine picker. quotaLimit/quotaUsage are `var`: when
    /// they come back from the newer Cloud Quotas API (see below) only the limit is known at fetch
    /// time - the caller fills in `quotaUsage` afterwards from GCPilot's own live fleet inventory.
    struct Availability {
        let region: String; let obtainability: Double?; let estUptimeHrs: Double?; let preemptionRate: Double?
        var quotaLimit: Double?; var quotaUsage: Double?
    }

    /// Spot obtainability advice for one region: `(score 0..1, best zone, estimated uptime secs)`, from
    /// `gcloud beta compute advice capacity`. Advice is a GCP-wide zonal signal, so we try each
    /// candidate project in turn and use the first that answers — this lets a profile whose project
    /// lacks `compute.advice.capacity` (e.g. a project you can query but not administer, 403) still
    /// show availability by borrowing a project that has it. nil if none answer; for on-demand (the API
    /// takes only SPOT or FLEX_START); and for an n1 host: the API takes only a machine type, so it
    /// would answer about the bare VM, not its GPUs.
    static func obtainability(machineType mt: String, region: String, projects: [String], spot: Bool) async -> (score: Double, zone: String, uptimeSecs: Double)? {
        guard spot, !region.isEmpty, !Config.gpusAttached(mt) else { return nil }
        return await firstAnswer(projects) {
            ["beta", "compute", "advice", "capacity", "--provisioning-model=SPOT",
             "--instance-selection-machine-types=\(mt)", "--target-distribution-shape=ANY", "--size=1",
             "--region=\(region)", "--project=\($0)", "--format=json"]
        }.flatMap(parseObtainability)
    }

    /// `advice capacity --format=json` → (obtainability, the best zone, estimated uptime in seconds).
    static func parseObtainability(_ json: String) -> (score: Double, zone: String, uptimeSecs: Double)? {
        guard let rec = (object(json)?["recommendations"] as? [[String: Any]])?.first,
              let scores = rec["scores"] as? [String: Any],
              let score = (scores["obtainability"] as? NSNumber)?.doubleValue else { return nil }
        let zoneURL = ((rec["shards"] as? [[String: Any]])?.first?["zone"] as? String) ?? ""
        let zone = zoneURL.split(separator: "/").last.map(String.init) ?? ""
        let uptime = Double(((scores["estimatedUptime"] as? String) ?? "0s").replacingOccurrences(of: "s", with: "")) ?? 0
        return (score, zone, uptime)
    }

    /// The first project's answer to `argv(project)`: advice is GCP-wide, so a project that may not ask
    /// (403) borrows the next one's. nil when none answers. Tauri's provisioning::first_answer.
    private static func firstAnswer(_ projects: [String], _ argv: (String) -> [String]) async -> String? {
        for p in projects where !p.isEmpty {
            let r = await run(argv(p), timeout: adviceTimeout)
            if r.ok { return r.message }
        }
        return nil
    }

    private static func object(_ json: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    }

    /// Whether a price hit is obtainable, from its `obtainability` score. With no score the price alone
    /// decides where the advice API can't answer (an n1 host's GPUs, any on-demand box); a spot box it
    /// gave no answer for is not taken. Tauri's provisioning::obtainable.
    static func obtainable(_ score: Double?, mt: String, spot: Bool) -> Bool {
        score.map { $0 > 0 } ?? (Config.gpusAttached(mt) || !spot)
    }

    /// Mean of the last 30 daily spot preemption rates (0..1) for a machine type in a zone. Tries
    /// each candidate project (preemption is GCP-wide) and uses the first that answers. nil if none.
    static func preemptionRate30d(machineType mt: String, zone: String, projects: [String]) async -> Double? {
        guard !zone.isEmpty, !Config.gpusAttached(mt) else { return nil }   // as in `obtainability`
        return await firstAnswer(projects) {
            ["beta", "compute", "advice", "capacity-history", "--provisioning-model=SPOT", "--machine-type=\(mt)",
             "--types=PREEMPTION", "--zone=\(zone)", "--project=\($0)", "--format=json"]
        }.flatMap(parsePreemption)
    }

    /// `advice capacity-history --format=json` → the mean of its last 30 daily preemption rates.
    static func parsePreemption(_ json: String) -> Double? {
        guard let hist = object(json)?["preemptionHistory"] as? [[String: Any]] else { return nil }
        let rates = hist.suffix(30).compactMap { ($0["preemptionRate"] as? NSNumber)?.doubleValue }
        guard !rates.isEmpty else { return nil }
        return rates.reduce(0, +) / Double(rates.count)
    }

    /// GCP's quota metric name for an accelerator, e.g. "nvidia-a100-80gb" -> "NVIDIA_A100_80GB_GPUS",
    /// "nvidia-tesla-a100" -> "NVIDIA_A100_GPUS" (the legacy "tesla-" families drop that segment).
    /// Spot/preemptible boxes draw from a separate "PREEMPTIBLE_"-prefixed quota. Best-effort: newer
    /// GPU families (H100/H100-MEGA/H200/B200/GB200) may not expose a per-region metric this way at
    /// all (GCP tracks some of them under a global/Cloud-Quotas-API mechanism instead) - callers
    /// treat "metric not found in the region's quota list" as "unknown", not "zero".
    static func quotaMetric(accelerator: String, spot: Bool) -> String? {
        guard !accelerator.isEmpty else { return nil }
        var body = accelerator
        if body.hasPrefix("nvidia-") { body.removeFirst("nvidia-".count) }
        if body.hasPrefix("tesla-") { body.removeFirst("tesla-".count) }
        let metric = "NVIDIA_\(body.uppercased().replacingOccurrences(of: "-", with: "_"))_GPUS"
        return spot ? "PREEMPTIBLE_\(metric)" : metric
    }

    /// Classic per-region GPU quota (limit + live usage) via `compute.regions.describe`. Covers
    /// the older families (A100, A100-80, T4, L4, V100, P4, K80, P100, ...). nil if the metric isn't in
    /// this region's classic quota list at all, or the project doesn't answer - NOT the same as a real
    /// zero-limit quota.
    private static func classicQuota(accelerator: String, spot: Bool, region: String, project: String) async -> (limit: Double, usage: Double)? {
        guard let metric = quotaMetric(accelerator: accelerator, spot: spot) else { return nil }
        let r = await run(["compute", "regions", "describe", region, "--project=\(project)", "--format=json(quotas)"],
                          timeout: adviceTimeout)
        return r.ok ? parseClassicQuota(r.message, metric: metric) : nil
    }

    /// `regions describe --format=json(quotas)` → `metric`'s (limit, usage); nil when it isn't listed, either
    /// number won't read, or the output won't parse. Tauri's quota_entry.
    static func parseClassicQuota(_ json: String, metric: String) -> (limit: Double, usage: Double)? {
        guard let q = (object(json)?["quotas"] as? [[String: Any]])?.first(where: { $0["metric"] as? String == metric }),
              let limit = (q["limit"] as? NSNumber)?.doubleValue,
              let usage = (q["usage"] as? NSNumber)?.doubleValue else { return nil }
        return (limit, usage)
    }

    /// GPU-family segment used in Cloud Quotas API quotaIds (e.g. "PREEMPTIBLE-NVIDIA-H100-GPUS-
    /// per-project-region") for the post-H100 generation, which classic per-region quotas don't
    /// track at all. Hand-verified quotaIds - GCP's naming here doesn't mechanically derive from the
    /// accelerator string (e.g. H100's accelerator is "nvidia-h100-80gb" but its quota family is
    /// just "H100", no "80GB"). GB200 has no per-region entry - nil here correctly surfaces as "—",
    /// not a guess.
    static func cloudQuotasFamily(accelerator: String) -> String? {
        switch accelerator {
        case "nvidia-h100-80gb": return "H100"
        case "nvidia-h100-mega-80gb": return "H100-MEGA"
        case "nvidia-h200-141gb": return "H200"
        case "nvidia-b200": return "B200"
        default: return nil
        }
    }

    /// Spot/preemptible limit for one region from the newer Cloud Quotas API (`gcloud beta
    /// quotas`), for GPU families classic per-region quotas don't expose. Usage isn't part of this
    /// API's response - the caller (`regionAvailability`) leaves `quotaUsage` nil and the view
    /// layer fills it in from GCPilot's own live fleet inventory.
    ///
    /// On-demand is deliberately NOT covered here: these families' on-demand quota is a single
    /// project-wide "GPUS-ALL-REGIONS" pool shared across every GPU type, not a per-region,
    /// per-model number - showing that value per region would just repeat the same huge, largely
    /// meaningless figure everywhere rather than telling the user anything about this specific box.
    private static func cloudQuotasSpotLimit(accelerator: String, region: String, project: String) async -> Double? {
        guard let family = cloudQuotasFamily(accelerator: accelerator) else { return nil }
        let r = await run(["beta", "quotas", "info", "describe", "PREEMPTIBLE-NVIDIA-\(family)-GPUS-per-project-region",
                           "--service=compute.googleapis.com", "--project=\(project)", "--format=json"],
                          timeout: adviceTimeout)
        guard r.ok, let infos = object(r.message)?["dimensionsInfos"] as? [[String: Any]] else { return nil }
        return parseSpotLimit(infos, region: region)
    }

    /// A `quotas info describe` answer's dimensionsInfos → the limit of the entry covering `region`.
    static func parseSpotLimit(_ infos: [[String: Any]], region: String) -> Double? {
        guard let hit = infos.first(where: { ($0["applicableLocations"] as? [String])?.contains(region) == true }),
              let value = (hit["details"] as? [String: Any])?["value"] as? String else { return nil }
        return Double(value)
    }

    /// Current limit/usage for one region's GPU quota in `project` - classic system first, then (spot
    /// only) the newer Cloud Quotas API for families the classic system doesn't track. A quota is the
    /// project's own, so no other project stands in for it (as advice's may). `usage` is nil when it
    /// came from the Cloud Quotas path; the caller fills it in from live fleet data.
    static func quota(accelerator: String, spot: Bool, region: String, project: String) async -> (limit: Double, usage: Double?)? {
        guard !project.isEmpty, !region.isEmpty else { return nil }
        if let c = await classicQuota(accelerator: accelerator, spot: spot, region: region, project: project) {
            return (c.limit, c.usage)
        }
        guard spot, let limit = await cloudQuotasSpotLimit(accelerator: accelerator, region: region, project: project) else { return nil }
        return (limit, nil)
    }

    // ponytail: availability for the first 8 regions only (several gcloud calls each); raise if the table needs more
    static let availMax = 8

    /// Obtainability + 30-day preemption (asked in Settings.adviceProjects) + the provisioning project's
    /// GPU quota per region, fanned out concurrently. `onEach` is called AS EACH LANDS (completion order),
    /// so the caller can fill the table one row at a time instead of waiting for the slowest. Every gcloud
    /// call in it is killed at `adviceTimeout`, so one hung call can't stall (or block) the rest: it reads as "—".
    static func regionAvailability(machineType mt: String, accelerator: String,
                                   provisioning: Provisioning, regions: [String],
                                   onEach: @MainActor (Availability) -> Void) async {
        let spot = provisioning == .spot, projects = Settings.adviceProjects, project = Settings.provisionProject
        await withTaskGroup(of: Availability.self) { group in
            for region in regions {
                group.addTask {
                    let ob = await obtainability(machineType: mt, region: region, projects: projects, spot: spot)
                    let preempt: Double? = (spot && !(ob?.zone.isEmpty ?? true))
                        ? await preemptionRate30d(machineType: mt, zone: ob!.zone, projects: projects) : nil
                    let q = await quota(accelerator: accelerator, spot: spot, region: region, project: project)
                    return Availability(region: region, obtainability: ob?.score,
                                        estUptimeHrs: ob.map { $0.uptimeSecs / 3600 }, preemptionRate: preempt,
                                        quotaLimit: q?.limit, quotaUsage: q?.usage)
                }
            }
            for await a in group { await onEach(a) }
        }
    }

    /// The price table's order, which a create walks when no region is ticked: best availability
    /// (obtainability − preemption) first, then cheaper. A region with no availability yet scores −∞,
    /// so those fall back to price order.
    static func rank(_ prices: [(region: String, hr: Double?)], avail: [String: Availability]) -> [(region: String, hr: Double?)] {
        func score(_ r: String) -> Double {
            guard let o = avail[r]?.obtainability else { return -.infinity }
            return o - (avail[r]?.preemptionRate ?? 0)
        }
        return prices.sorted { a, b in
            let (sa, sb) = (score(a.region), score(b.region))
            return sa != sb ? sa > sb : (a.hr ?? .infinity) < (b.hr ?? .infinity)
        }
    }

    /// Longest one advice / quota gcloud call may take before it is killed (advice, capacity-history
    /// and regions describe measured 1.3–2.7 s). A task group waits for its children, so racing them
    /// against a sleep never bounded them; killing the call does.
    private static let adviceTimeout: TimeInterval = 12

    // MARK: gcloud runner

    /// One background gcloud call: (true, stdout) or (false, stderr). Tauri's run_gcloud.
    static func run(_ args: [String], timeout: TimeInterval? = nil) async -> (ok: Bool, message: String) {
        guard let g = Tool.find(["gcloud"]) else { return (false, "gcloud not found") }
        let r = await Exec.run(g, args, env: Exec.toolEnv, timeout: timeout)
        return (r.status == 0, r.status == 0 ? r.out : r.err)
    }
}
