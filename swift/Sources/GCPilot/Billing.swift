import Foundation

/// Cloud Billing export to BigQuery — the billing-exact cost source (vs. the audit-log
/// reconstruction). Needs the *detailed usage cost* export (has `resource.name`, so we
/// can attribute per box/user). One aggregate query returns each instance's net cost in
/// every window; we bucket to "mine" totals + the per-user leaderboard in Swift.
enum Billing {
    /// Returns billing-exact Windows, or nil if unconfigured / the query fails (caller
    /// then falls back to audit reconstruction).
    static func windows(table: String, project: String, projects: [String], prefix: String, token: String) async -> Windows? {
        guard isSafeTable(table), !project.isEmpty, let ids = projectList(projects) else { return nil }
        // net = cost + credits (discounts/refunds) so the figure matches the invoice, over the
        // account's currency_conversion_rate (USD → its currency), so it adds up with the USD catalog
        // rates. Only Compute Engine rows of the scanned projects, each entered by id or by number: a shared
        // billing account holds other teams' projects and services. Buckets: 24h, 168h(week), 730h(month), 4380h(6mo), 8760h(year).
        // The `_PARTITIONTIME` predicate prunes old partitions (billing export is
        // ingestion-time partitioned) so a cache-miss doesn't rescan a year of a
        // TB-scale table; `IS NULL` keeps the recent streaming buffer so today's cost
        // isn't dropped. Slack (8808h) covers late-arriving rows.
        let sql = """
        WITH line AS (
          SELECT resource.name AS name, usage_start_time AS t,
                 (cost + IFNULL((SELECT SUM(c.amount) FROM UNNEST(credits) c), 0)) / currency_conversion_rate AS net
          FROM `\(table)`
          WHERE usage_start_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 8760 HOUR)
            AND (_PARTITIONTIME IS NULL
                 OR _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 8808 HOUR))
            AND service.description = 'Compute Engine' AND (project.id IN (\(ids)) OR project.number IN (\(ids)))
        )
        SELECT name,
          SUM(IF(t >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 24 HOUR),   net, 0)) AS d,
          SUM(IF(t >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 168 HOUR),  net, 0)) AS w,
          SUM(IF(t >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 730 HOUR),  net, 0)) AS m,
          SUM(IF(t >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 4380 HOUR), net, 0)) AS h6,
          SUM(net) AS y
        FROM line
        GROUP BY name
        """
        guard let rows = await query(sql, project: project, token: token) else { return nil }
        return bucket(boxCosts(rows), prefix: prefix.lowercased())
    }

    /// One row per instance: its net cost in each window. Public for the self-check.
    struct BoxCost { let name: String; let d, w, m, h6, y: Double }

    /// Fold per-box costs into the user's own window totals + the per-user leaderboards.
    static func bucket(_ rows: [BoxCost], prefix: String) -> Windows {
        var w = Windows()
        var board: [LeaderPeriod: [String: Double]] = [:]
        for r in rows {
            if prefix.isEmpty || r.name.lowercased().contains(prefix) {
                w.day += r.d; w.week += r.w; w.month += r.m; w.half += r.h6; w.year += r.y
            }
            let u = userOf(r.name)                       // per-user board is org-wide
            board[.week,  default: [:]][u, default: 0] += r.w
            board[.month, default: [:]][u, default: 0] += r.m
            board[.half,  default: [:]][u, default: 0] += r.h6
            board[.year,  default: [:]][u, default: 0] += r.y
        }
        for (p, m) in board {
            w.spendBoard[p] = m.map { UserSpend(user: $0.key, spend: $0.value) }
                .filter { $0.spend > 0 }.sorted { $0.spend > $1.spend }
        }
        return w
    }

    /// Only allow a plain `project.dataset.table` identifier — this is interpolated into
    /// SQL, so reject anything with quotes/spaces/backticks to prevent injection.
    static func isSafeTable(_ t: String) -> Bool {
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        return t.split(separator: ".").count == 3 && t.unicodeScalars.allSatisfy { ok.contains($0) }
    }

    /// The scanned projects as a SQL list ('a','b'), each id allow-listed (lowercase, digits, '-',
    /// and '.'/':' of a domain-scoped id) since it goes into SQL; nil when none is left.
    static func projectList(_ ids: [String]) -> String? {
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-.:")
        let safe = ids.filter { !$0.isEmpty && $0.unicodeScalars.allSatisfy { ok.contains($0) } }
        return safe.isEmpty ? nil : safe.map { "'\($0)'" }.joined(separator: ",")
    }

    /// A jobs.query answer's rows; nil when the query failed or came back truncated.
    static func query(_ sql: String, project: String, token: String) async -> [[String]]? {
        guard let url = URL(string: "https://bigquery.googleapis.com/bigquery/v2/projects/\(project)/queries"),
              let body = try? JSONSerialization.data(withJSONObject:
                ["query": sql, "useLegacySql": false, "timeoutMs": 55_000, "maxResults": 100_000]) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = 60
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["jobComplete"] as? Bool) == true else { return nil }
        let rows = cells(obj)
        // jobs.query returns one inline page; if BigQuery truncated (more rows than
        // returned), the totals would silently undercount — bail to the audit fallback
        // rather than report a low number.
        if let total = Int((obj["totalRows"] as? String) ?? ""), rows.count < total { return nil }
        return rows
    }

    /// A BigQuery `jobs.query` response → its rows' cells (every value is a string; a null reads as "").
    static func cells(_ obj: [String: Any]) -> [[String]] {
        guard let rows = obj["rows"] as? [[String: Any]] else { return [] }
        return rows.compactMap { ($0["f"] as? [[String: Any]])?.map { ($0["v"] as? String) ?? "" } }
    }

    /// Rows (name, d, w, m, h6, y) → BoxCost; a row with fewer cells is skipped.
    static func boxCosts(_ rows: [[String]]) -> [BoxCost] {
        rows.compactMap { f in
            guard f.count >= 6 else { return nil }
            func num(_ i: Int) -> Double { Double(f[i]) ?? 0 }
            return BoxCost(name: f[0], d: num(1), w: num(2), m: num(3), h6: num(4), y: num(5))
        }
    }
}

// MARK: - self-check

/// Guards table validation + the bucket/leaderboard fold (money path).
func billingDemo() {
    assert(Billing.isSafeTable("proj-1.billing_export.gcp_billing_export_resource_v1_ABC"))
    assert(!Billing.isSafeTable("proj.ds"))                 // too few parts
    assert(!Billing.isSafeTable("proj.ds.t`; DROP"))        // injection chars
    assert(!Billing.isSafeTable("proj.ds.t x"))             // space
    assert(Billing.projectList(["a-1", "x'y", "example.com:p"]) == "'a-1','example.com:p'")   // quotes refused
    assert(Billing.projectList(["DROP TABLE"]) == nil)

    // A jobs.query answer: every cell a string, in the SELECT's column order (name, d, w, m, h6, y).
    func row(_ cells: [String]) -> [String: Any] { ["f": cells.map { ["v": $0] }] }
    let rows = Billing.boxCosts(Billing.cells(["rows": [row(["alice-h100-8g", "10", "70", "300", "1800", "3600"]),
                                       row(["sky-3f9a-bob-a100-8g", "5", "35", "150", "900", "1800"]),
                                       row(["short"])]]))   // too few cells: skipped
    assert(rows.count == 2 && rows[0].h6 == 1800 && rows[1].d == 5)
    let mine = Billing.bucket(rows, prefix: "alice")
    assert(mine.week == 70 && mine.year == 3600)            // only alice's box counts as mine
    let all = Billing.bucket(rows, prefix: "")
    assert(all.month == 450)                                // both boxes
    let board = all.spendBoard[.year] ?? []
    assert(board.first?.user == "alice" && board.first?.spend == 3600)   // ranked desc
    assert(board.contains { $0.user == "bob" && $0.spend == 1800 })     // userOf skips sky/3f9a
    print("billingDemo OK (BigQuery table guard + per-user cost fold)")
}
