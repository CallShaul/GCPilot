import Foundation

/// A compute instance create/delete event from Cloud Audit Logs — used to
/// reconstruct the lifespans of boxes that no longer exist, so DAY/WEEK/MONTH
/// can include torn-down boxes.
struct AuditEvent {
    let name: String
    let insert: Bool      // true = instances.insert or .start, false = an end (delete, preemption, stop, a failed insert…)
    var time: Date
    let mt: String        // machine type basename (insert events only)
    let region: String
    let spot: Bool
    var accel = ""        // attached GPU in catalog spelling ("T4"), from the insert request
    var gpus = 0          // Config.display count, else the request's attached GPUs; 0 = CPU-only
    var zone = ""         // with project and name, what tells two same-named boxes apart (names are per zone)
    var project = ""      // the project id, from the resource name (also for a project listed by number)
}

enum Audit {
    /// Fetch instance insert and end events since `since`, across projects. Best-effort: never
    /// throws. `deniedProjects` holds each project whose Logging API returned 401/403, failed a page
    /// any other way, or whose history ran past the page cap — the caller must surface that (an
    /// empty or cut-off result would otherwise read as less spend). GCP's own ends (preemption, a
    /// guest shutdown, a Run-for cap, a failed-host repair, a host-maintenance stop or host error, which
    /// a TERMINATE-policy GPU box gets) and its automatic restart after one are system_event entries
    /// under their own method names; a user's delete, stop or start is in the activity log. Tauri's
    /// gcp::audit_events uses the same filter.
    static func events(projects: [String], since: Date, token: String)
        async -> (events: [AuditEvent], deniedProjects: Set<String>) {
        let filter = "(logName:\"cloudaudit.googleapis.com%2Factivity\" OR logName:\"cloudaudit.googleapis.com%2Fsystem_event\") "
            + "AND resource.type=\"gce_instance\" AND protoPayload.resourceName:\"/instances/\" "
            + "AND (protoPayload.methodName:\"instances.insert\" OR protoPayload.methodName:\"instances.delete\" "
            + "OR protoPayload.methodName:\"instances.preempted\" OR protoPayload.methodName:\"instances.guestTerminate\" "
            + "OR protoPayload.methodName:\"instances.deferredDelete\" OR protoPayload.methodName:\"repair.deleteInstance\" "
            + "OR protoPayload.methodName:\"instances.stop\" OR protoPayload.methodName:\"instances.start\" "
            + "OR protoPayload.methodName:\"instances.terminateOnHostMaintenance\" OR protoPayload.methodName:\"instances.hostError\" "
            + "OR protoPayload.methodName:\"instances.automaticRestart\") "
            + "AND timestamp>=\"\(iso8601.string(from: since))\""

        var out: [AuditEvent] = []
        var denied: Set<String> = []
        for project in projects {
            var pageToken: String? = nil
            for n in 1...10 {   // page cap (safety): pages are newest first, so a cut-off loses the oldest
                var body: [String: Any] = [
                    "resourceNames": ["projects/\(project)"],
                    "filter": filter,
                    // MUST be desc: the Logging API returns 0 for an ascending scan over a
                    // wide (1-year) time range. Events are re-sorted per box downstream.
                    "orderBy": "timestamp desc",
                    "pageSize": 1000,
                ]
                if let t = pageToken { body["pageToken"] = t }
                guard let r = await page(body, token) else { denied.insert(project); break }   // history missing too
                out.append(contentsOf: r.entries.compactMap(parse))
                guard let next = r.next, !next.isEmpty else { break }
                if n == 10 { denied.insert(project) }   // capped: older inserts are missing → COST PARTIAL
                pageToken = next
            }
        }
        return (out, denied)
    }

    /// One page of entries, nil when it was denied (401/403) or failed: this project's history is missing.
    private static func page(_ body: [String: Any], _ token: String) async -> (entries: [[String: Any]], next: String?)? {
        guard let data = try? JSONSerialization.data(withJSONObject: body),
              let url = URL(string: "https://logging.googleapis.com/v2/entries:list") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (respData, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else { return nil }
        return (root["entries"] as? [[String: Any]] ?? [], root["nextPageToken"] as? String)
    }

    static func parse(_ e: [String: Any]) -> AuditEvent? {
        guard let ts = e["timestamp"] as? String, let time = parseRFC3339(ts),
              let pp = e["protoPayload"] as? [String: Any],
              let method = pp["methodName"] as? String,
              let resource = pp["resourceName"] as? String else { return nil }
        // The filter's `:` is a substring match, so instances.delete also brings in deleteAccessConfig and
        // deleteNetworkInterface: a NIC change, not an end. Tauri's gcp::parse_audit.
        guard !["AccessConfig", "NetworkInterface"].contains(where: method.hasSuffix) else { return nil }
        let parts = resource.split(separator: "/").map(String.init)
        guard let name = parts.last else { return nil }
        func after(_ key: String) -> String { parts.firstIndex(of: key).flatMap { $0 + 1 < parts.count ? parts[$0 + 1] : nil } ?? "" }
        let zone = after("zones")
        // A create that failed (a zone out of capacity, a quota) logs its first entry with the
        // request and its last with a status: that last one ends what the first opened, seconds long.
        // A start (a stopped box restarted) opens like an insert, with no machine type: the run
        // reconstruction resumes the box's last run's shape for it.
        let failed = ((pp["status"] as? [String: Any])?["code"] as? Int ?? 0) != 0
        let insert = (method.contains("insert") || method.contains("start")) && !failed

        // Default on-demand (GCP's default when provisioningModel is absent); each
        // box is priced spot vs on-demand from its own insert request. automaticRestart reads as a
        // start (it contains "start"), terminateOnHostMaintenance and hostError as ends.
        var mt = "", spot = false, accel = ("", 0)
        if insert, let request = pp["request"] as? [String: Any] {
            mt = String((request["machineType"] as? String ?? "").split(separator: "/").last ?? "")
            accel = GCPClient.guestAccel(request)
            spot = GCPClient.isSpot(request["scheduling"] as? [String: Any])
        }
        return AuditEvent(name: name, insert: insert, time: time, mt: mt, region: region(fromZone: zone),
                          spot: spot, accel: accel.0, gpus: Config.display[mt]?.gpus ?? accel.1, zone: zone,
                          project: after("projects"))
    }
}
