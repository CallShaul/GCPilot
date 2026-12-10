import Foundation

/// Nebius AI Cloud beside GCP, for the regions of the nebiusProjects setting (a Nebius project lives in
/// one region): spot prices from Nebius's public price API, and the boxes listed, created and deleted
/// through the `nebius` CLI, as the GCP side runs gcloud. A Nebius region reads "nebius:<region>"
/// wherever a GCP region or zone would (price tables, rows, a request's walk): both clouds have a
/// us-central1. Tauri's nebius.rs.
// shortcut: sign-in and list ran against a Nebius account (2026-12-09); create, delete and SSH follow
// docs.nebius.com and github.com/nebius/api and have not run on a real box yet; check each on the first one.
enum Nebius {
    static let prefix = "nebius:"

    /// (GPU type, Nebius platform, preset per GPU count), from docs.nebius.com/compute/virtual-machines/types
    /// (2026-12-03). A platform also covers its regional variant (gpu-b200-sxm-a, gpu-rtx6000-a).
    // shortcut: a region selling two variants of one platform would quote both; each sells one (2026-12-03).
    static let platforms: [(gpu: String, platform: String, presets: [Int: String])] = [
        ("H100", "gpu-h100-sxm", [1: "1gpu-16vcpu-200gb", 8: "8gpu-128vcpu-1600gb"]),
        ("H200", "gpu-h200-sxm", [1: "1gpu-16vcpu-200gb", 8: "8gpu-128vcpu-1600gb"]),
        ("B200", "gpu-b200-sxm", [1: "1gpu-20vcpu-224gb", 8: "8gpu-160vcpu-1792gb"]),
        ("B300", "gpu-b300-sxm", [1: "1gpu-24vcpu-346gb", 8: "8gpu-192vcpu-2768gb"]),
        ("RTX-PRO-6000", "gpu-rtx6000", [1: "1gpu-24vcpu-218gb", 8: "8gpu-192vcpu-1744gb"]),
    ]

    /// The Nebius GPU image every GPU platform takes (docs.nebius.com/compute/storage/boot-disk-images).
    static let imageFamily = "ubuntu24.04-cuda13.0"

    /// A create or delete still running after an hour is waiting on something (a login), not on Nebius.
    static let wedged: TimeInterval = 3600

    /// The region of a "nebius:<region>" name; nil for a GCP region or zone.
    static func region(_ r: String) -> String? { r.hasPrefix(prefix) ? String(r.dropFirst(prefix.count)) : nil }

    /// The GPU counts Nebius offers `gpu` in (the Add-machine Count picker adds them to GCP's).
    static func counts(_ gpu: String) -> [Int] { platforms.filter { $0.gpu == gpu }.flatMap { $0.presets.keys } }

    /// One Nebius SKU's spot price in $ per GPU-hour: now, and the mean of the last 7 days' hourly points.
    struct Spot: Equatable { let platform: String, region: String, now: Double, avg: Double }

    private static let lock = NSLock()
    static var prices: (spots: [Spot], at: Date)?   // the last fetch (the self-check seeds it)

    /// A JSON object reply; [:] when it isn't one.
    static func object(_ data: Data) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
    }

    /// A list-series reply → one Spot per SKU. Its last hourly point is the current price (the running
    /// hour's bucket: it equalled /spot-price for all 13 SKUs on 2026-12-03), so one call gives both.
    static func parseSeries(_ data: Data) -> [Spot] {
        (object(data)["items"] as? [[String: Any]] ?? []).compactMap { it in
            let pts = (it["points"] as? [[String: Any]] ?? []).compactMap { ($0["value"] as? String).flatMap(Double.init) }
            guard let platform = (it["computeInstance"] as? [String: Any])?["platform"] as? String,
                  let region = it["region"] as? String, let now = pts.last else { return nil }
            return Spot(platform: platform, region: region, now: now, avg: pts.reduce(0, +) / Double(pts.count))
        }
    }

    /// Nebius's spot prices (public, no login), fetched again after 15 min; a failed fetch keeps the last.
    static func spotPrices() async -> [Spot] {
        if let p = locked({ prices }), Date().timeIntervalSince(p.at) < 900 { return p.spots }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH':00:00Z'"
        let start = f.string(from: Date().addingTimeInterval(-7 * 86400))
        var req = URLRequest(url: URL(string: "https://api.nebius.cloud/billing/v1alpha1/spot-price/list-series?"
            + "filters.startTime=\(start)&aggregation.granularity=GRANULARITY_HOUR_1&aggregation.method=METHOD_LAST_PRICE")!)
        // The API answers 403 to some default User-Agents (Python's); it takes this one.
        req.setValue("GCPilot/\(Config.version)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        if let (d, r) = try? await URLSession.shared.data(for: req), (r as? HTTPURLResponse)?.statusCode == 200 {
            let s = parseSeries(d)
            if !s.isEmpty { locked { prices = (s, Date()) } }
        }
        return cached()
    }

    static func cached() -> [Spot] { locked { prices?.spots } ?? [] }

    private static func locked<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    /// $/hr of a spot box of `gpus` GPUs on `platform` in "nebius:<region>", at the last fetched price
    /// (GCPClient.rate, which is synchronous). nil on-demand: Nebius publishes no on-demand price API.
    // shortcut: Nebius prices spot per GPU-hour; whether that covers the box's vCPUs and RAM is unchecked.
    static func hourly(platform: String, region: String, spot: Bool, gpus: Int) -> Double? {
        guard spot, let r = self.region(region) else { return nil }
        return cached().first { $0.platform == platform && $0.region == r }.map { $0.now * Double(gpus) }
    }

    /// The spot price of `count` of `gpu` in each region of `projects` in Area `scope`: ("nebius:<region>",
    /// $/hr now, $/hr 7-day average). Empty for a GPU or count Nebius doesn't offer.
    static func quote(gpu: String, count: Int, scope: Provision.Scope,
                      projects: [(region: String, project: String)]) async -> [(region: String, now: Double, avg: Double)] {
        guard let p = platforms.first(where: { $0.gpu == gpu && $0.presets[count] != nil }) else { return [] }
        guard !projects.isEmpty else { return [] }   // no Nebius set up: no call to Nebius either
        // Nebius's eu- and uk- regions are the Europe area, as GCP's europe- ones.
        func area(_ r: String) -> String { r.hasPrefix("eu-") || r.hasPrefix("uk-") ? "europe-\(r)" : r }
        let n = Double(count)
        return await spotPrices()
            .filter { s in s.platform.hasPrefix(p.platform) && projects.contains { $0.region == s.region } && scope.contains(area(s.region)) }
            .map { (prefix + $0.region, $0.now * n, $0.avg * n) }
    }

    /// What the CLI prints when it needs a new sign-in (none was made, or the last one expired). It then
    /// waits for that sign-in up to --auth-timeout, 15 min by default.
    static let signInPrompt = "To complete the authentication process"
    /// What the CLI prints when it has no profile yet: "To configure nebius, run: $ nebius profile create".
    static let noProfile = "nebius profile create"
    /// The error a signed-out (or never set up) CLI reads as: the status pill then signs in. Tauri's
    /// SIGN_IN_NEEDED, word for word.
    static let signInNeeded = "Nebius sign-in needed — click the status pill to sign in"
    /// How long the token check waits for a sign-in: signed out, it fails after exactly this.
    static let tokenWait = "3s"

    /// Run the nebius CLI (never opening a browser to log in), killed after `timeout`: (true, stdout) or
    /// (false, its error). Provisioner.run's twin. A token check comes first: signed out, every call
    /// would wait for the sign-in until killed, the list holding up each refresh by its 60 s.
    static func cli(_ args: [String], timeout: TimeInterval) async -> (ok: Bool, message: String) {
        guard let exe = Tool.find(["nebius"]) else { return (false, "nebius CLI not installed") }
        let token = await run(exe, ["iam", "get-access-token", "--auth-timeout", tokenWait], timeout: 30)
        guard token.ok else { return token }   // the token itself is dropped
        return await run(exe, args, timeout: timeout)
    }

    private static func run(_ exe: String, _ args: [String], timeout: TimeInterval) async -> (ok: Bool, message: String) {
        let r = await Exec.run(exe, args + ["--no-browser"], env: Exec.toolEnv, timeout: timeout)
        return (r.status == 0, r.status == 0 ? r.out : cliError(r.err))
    }

    /// The CLI's error as GCPilot shows it: its first 240 characters, or that a sign-in is needed.
    static func cliError(_ err: String) -> String {
        err.contains(signInPrompt) || err.contains(noProfile) ? signInNeeded
            : String(err.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
    }

    /// What the status pill runs in Terminal, where the CLI opens its sign-in page in the browser itself:
    /// `nebius iam whoami`. A machine with no profile gets Tauri's nebius::sign_in profile first, made
    /// without a sign-in: a `profile create` that signs in waits past its --auth-timeout. No command,
    /// and what to say instead, when there is nothing to run.
    static func signInCommand() async -> (argv: [String]?, say: String) {
        guard let exe = Tool.find(["nebius"]) else { return (nil, "nebius CLI not installed: see docs.nebius.com/cli/install") }
        let r = await Exec.run(exe, ["iam", "get-access-token", "--auth-timeout", tokenWait, "--no-browser"],
                               env: Exec.toolEnv, timeout: 30)
        if r.status == 0 { return (nil, "Nebius: signed in") }
        if r.err.contains(noProfile) {
            let made = await run(exe, ["profile", "create", "default", "--endpoint", "api.nebius.cloud",
                                       "--federation-endpoint", "auth.nebius.com", "--skip-auth"], timeout: 60)
            guard made.ok else { return (nil, "no Nebius profile, and making one failed: " + made.message) }
        }
        return ([exe, "iam", "whoami"], "")
    }

    /// The running boxes of Nebius project `project`, which is in `region`.
    static func list(project: String, region: String) async throws -> [GCPClient.Box] {
        let r = await cli(["compute", "instance", "list", "--parent-id", project, "--all", "--format", "json"], timeout: 60)
        guard r.ok else { throw AppError(r.message) }
        return boxes(Data(r.message.utf8), project: project, region: region, now: Date())
    }

    /// `nebius compute instance list --format json` (snake_case, as the docs' jq paths) → its RUNNING
    /// instances. A preempted spot box stops, so it leaves the rows as a preempted GCP box does.
    static func boxes(_ data: Data, project: String, region: String, now: Date) -> [GCPClient.Box] {
        (object(data)["items"] as? [[String: Any]] ?? []).compactMap { i in
            let meta = i["metadata"] as? [String: Any] ?? [:], spec = i["spec"] as? [String: Any] ?? [:]
            let status = i["status"] as? [String: Any] ?? [:], res = spec["resources"] as? [String: Any] ?? [:]
            guard status["state"] as? String == "RUNNING", let id = meta["id"] as? String,
                  let name = meta["name"] as? String, let platform = res["platform"] as? String else { return nil }
            let preset = res["preset"] as? String ?? ""
            let nic = (status["network_interfaces"] as? [[String: Any]])?.first?["public_ip_address"] as? [String: Any]
            let ip = (nic?["address"] as? String ?? "").split(separator: "/").first.map(String.init) ?? ""   // "203.0.113.7/32"
            let created = (meta["created_at"] as? String).flatMap(parseRFC3339)
            return GCPClient.Box(id: id, name: name, mt: platform, region: prefix + region, zone: prefix + region,
                                 spot: spec["preemptible"] is [String: Any],
                                 gpus: preset.range(of: "gpu-").flatMap { Int(preset[..<$0.lowerBound]) } ?? 0,
                                 project: project, ip: ip, age: created.map { max(0, now.timeIntervalSince($0)) } ?? 0,
                                 accel: platforms.first { platform.hasPrefix($0.platform) }?.gpu ?? platform)
        }
    }

    /// Delete Nebius box `id`, with the boot disk create made for it: (ok, message), as Provisioner.close.
    static func close(id: String) async -> (ok: Bool, message: String) {
        await cli(["compute", "instance", "delete", "--id", id], timeout: wedged)
    }

    /// The user a box gets and ssh logs in as: the local login name as Ubuntu takes it, else gcpilot
    /// (Nebius refuses root and admin).
    static var user: String {
        let env = ProcessInfo.processInfo.environment
        let u = gceChars(env["USER"] ?? env["USERNAME"] ?? "")
        return u.first.map { $0.isASCII && $0.isLowercase } == true && !["root", "admin"].contains(u) ? u : "gcpilot"
    }

    /// ssh argv to box `id` at `ip`. Nebius hands public IPs on to other boxes, so the host key is kept
    /// under the box's id. nil unless `ip` is an IPv4 address and `id` letters, digits and dashes: both
    /// come from the listing, and reach a terminal line.
    static func sshArgv(id: String, ip: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String]? {
        var a = in_addr()
        guard inet_pton(AF_INET, ip, &a) == 1, !id.isEmpty,
              id.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }) else { return nil }
        // ssh tries the id_* keys on its own; gcloud's key it must be told.
        let key = sshKey(home: home)?.path ?? ""
        return ["ssh", "-o", "HostKeyAlias=nebius-\(id)", "-o", "StrictHostKeyChecking=accept-new", "-l", user]
            + (key.hasSuffix("/google_compute_engine") ? ["-i", key] : []) + [ip]
    }

    /// `s` as a JSON string, which is a YAML string: no name or key text can break out of its place.
    static func quoted(_ s: String) -> String {
        let e = JSONEncoder(); e.outputFormatting = .withoutEscapingSlashes
        return (try? e.encode(s)).flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    /// The CreateInstanceRequest for a spot box (the CLI takes it whole, as JSON): a boot disk made with
    /// the box and deleted with it, a public IP, and `key` for `user` (cloud-init). Spot boxes take
    /// recovery FAIL and stop on preemption (docs.nebius.com/compute/virtual-machines/preemptible). No
    /// subnet: Nebius takes the region's default one and makes it when missing (docs.nebius.com/vpc/overview),
    /// and a new account has none.
    static func createRequest(project: String, name: String, platform: String, preset: String, bootGB: Int,
                              user: String, key: String) -> [String: Any] {
        let userData = "#cloud-config\nusers:\n  - name: \(quoted(user))\n    sudo: ALL=(ALL) NOPASSWD:ALL\n"
            + "    shell: /bin/bash\n    ssh_authorized_keys: [\(quoted(key))]\n"
        let none: [String: Any] = [:]
        return [
            "metadata": ["parent_id": project, "name": name],
            "spec": [
                "resources": ["platform": platform, "preset": preset],
                "boot_disk": ["attach_mode": "READ_WRITE",
                              "managed_disk": ["name": "\(name)-boot",
                                               "spec": ["type": "NETWORK_SSD", "size_gibibytes": bootGB,
                                                        "source_image_family": ["image_family": imageFamily]]]],
                "network_interfaces": [["name": "eth0", "ip_address": none, "public_ip_address": none]],
                "cloud_init_user_data": userData,
                "recovery_policy": "FAIL",
                "preemptible": ["on_preemption": "STOP"],
                "follows_spot_price": none,
            ] as [String: Any],
        ]
    }

    /// Your SSH key, the one create puts on the box: the first in ~/.ssh with a one-line .pub of
    /// id_ed25519, id_ecdsa and id_rsa, which ssh tries on its own, else gcloud's google_compute_engine (a
    /// gcloud user often has no other), which sshArgv names with -i. Its private key's path and the public
    /// key. Tauri's key_in.
    static func sshKey(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> (path: String, pub: String)? {
        let dir = home.appendingPathComponent(".ssh")
        for f in ["id_ed25519", "id_ecdsa", "id_rsa", "google_compute_engine"] {
            guard let k = try? String(contentsOf: dir.appendingPathComponent(f + ".pub"), encoding: .utf8) else { continue }
            let pub = k.trimmingCharacters(in: .whitespacesAndNewlines)
            if !pub.isEmpty, !pub.contains("\n") { return (dir.appendingPathComponent(f).path, pub) }
        }
        return nil
    }

    /// Create spot box `name` (`count` of GPU type `gpu`, a `bootGB` GB boot disk) in "nebius:<region>", in
    /// that region's project of `projects`: (ok, error), as one zone of Provisioner.create's walk.
    static func create(name: String, gpu: String, count: Int, spot: Bool, region: String, bootGB: Int,
                       projects: [(region: String, project: String)]) async -> (ok: Bool, message: String) {
        let r = self.region(region) ?? region
        guard let project = projects.first(where: { $0.region == r })?.project else {
            return (false, "Nebius project not found in region \(r): add \(r)=<project id> to nebiusProjects")
        }
        guard spot else { return (false, "GCPilot creates Nebius boxes as spot only") }   // no on-demand prices to show
        // The platform the region sells this GPU on (gpu-b200-sxm-a in me-west1), and its preset for `count`.
        guard let p = platforms.first(where: { $0.gpu == gpu }), let preset = p.presets[count],
              let platform = cached().first(where: { $0.region == r && $0.platform.hasPrefix(p.platform) })?.platform
        else { return (false, "\(count)×\(gpu) not available in region \(r)") }
        guard let key = sshKey()?.pub else {
            return (false, "no SSH public key in ~/.ssh (id_ed25519.pub, id_ecdsa.pub, id_rsa.pub or google_compute_engine.pub)")
        }
        let req = createRequest(project: project, name: name, platform: platform, preset: preset, bootGB: bootGB,
                                user: user, key: key)
        guard let body = try? JSONSerialization.data(withJSONObject: req, options: .withoutEscapingSlashes) else {
            return (false, "invalid create request")
        }
        let c = await cli(["compute", "instance", "create", String(decoding: body, as: UTF8.self)], timeout: wedged)
        return (c.ok, c.ok ? "" : c.message)
    }
}
