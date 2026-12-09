//! Cloud Billing export to BigQuery — the billing-exact spend (vs. the audit-log reconstruction).
//! Ports Billing.swift: one aggregate query returns each resource's net USD cost in every window,
//! folded into your own totals and the per-user leaderboard. Needs the *detailed usage cost*
//! export (it has `resource.name`, so a cost can be put on a box and its user).

use crate::model::{UserSpend, WindowsData};
use serde_json::Value;
use std::collections::HashMap;

/// Billing-exact windows, or None if unconfigured or the query fails (the caller then shows
/// GPU-hours and BILLING FAILED).
pub async fn windows(table: &str, project: &str, projects: &[String], prefix: &str, token: &str) -> Option<WindowsData> {
    let ids = project_list(projects)?;
    if !is_safe_table(table) || project.is_empty() {
        return None;
    }
    // net = cost + credits (discounts/refunds) so the figure matches the invoice, over the
    // account's currency_conversion_rate (USD → its currency), so it adds up with the USD catalog
    // rates. Only Compute Engine rows of the scanned projects: a shared billing account holds other
    // teams' projects and services. Buckets: 24h, 168h(week), 730h(month), 4380h(6mo), 8760h(year).
    // The `_PARTITIONTIME` predicate prunes old partitions (billing export is ingestion-time
    // partitioned) so a cache-miss doesn't rescan a year of a TB-scale table; `IS NULL` keeps the
    // recent streaming buffer so today's cost isn't dropped. Slack (8808h) covers late-arriving rows.
    let sql = format!(
        "WITH line AS (
  SELECT resource.name AS name, usage_start_time AS t,
         (cost + IFNULL((SELECT SUM(c.amount) FROM UNNEST(credits) c), 0)) / currency_conversion_rate AS net
  FROM `{table}`
  WHERE usage_start_time >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 8760 HOUR)
    AND (_PARTITIONTIME IS NULL
         OR _PARTITIONTIME >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 8808 HOUR))
    AND service.description = 'Compute Engine' AND (project.id IN ({ids}) OR project.number IN ({ids}))
)
SELECT name,
  SUM(IF(t >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 24 HOUR),   net, 0)) AS d,
  SUM(IF(t >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 168 HOUR),  net, 0)) AS w,
  SUM(IF(t >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 730 HOUR),  net, 0)) AS m,
  SUM(IF(t >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL 4380 HOUR), net, 0)) AS h6,
  SUM(net) AS y
FROM line
GROUP BY name"
    );
    let rows = query(&sql, project, token).await?;
    Some(bucket(&rows, &prefix.to_lowercase()))
}

/// One row per resource: its net cost in each window.
struct BoxCost {
    name: String,
    d: f64,
    w: f64,
    m: f64,
    h6: f64,
    y: f64,
}

/// Fold per-box costs into your own window totals + the per-user leaderboards (org-wide).
fn bucket(rows: &[BoxCost], prefix: &str) -> WindowsData {
    let mut w = WindowsData::default();
    let mut board: HashMap<&str, HashMap<String, f64>> = HashMap::new();
    for r in rows {
        if prefix.is_empty() || r.name.to_lowercase().contains(prefix) {
            w.day += r.d;
            w.week += r.w;
            w.month += r.m;
            w.half += r.h6;
            w.year += r.y;
        }
        let u = crate::windows::user_of(&r.name);
        for (period, v) in [("Weekly", r.w), ("Monthly", r.m), ("6-month", r.h6), ("Yearly", r.y)] {
            *board.entry(period).or_default().entry(u.clone()).or_insert(0.0) += v;
        }
    }
    for (period, by_user) in board {
        let mut v: Vec<UserSpend> =
            by_user.into_iter().filter(|(_, s)| *s > 0.0).map(|(user, spend)| UserSpend { user, spend }).collect();
        v.sort_by(|a, b| b.spend.total_cmp(&a.spend));
        w.spend_board.insert(period.to_string(), v);
    }
    w
}

/// Only a plain `project.dataset.table` identifier — it is interpolated into SQL, so anything with
/// quotes/spaces/backticks is refused.
fn is_safe_table(t: &str) -> bool {
    t.split('.').count() == 3 && t.chars().all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c))
}

/// The scanned projects as a SQL list ('a','b'), each id allow-listed (lowercase, digits, '-', and
/// '.'/':' of a domain-scoped id) since it goes into SQL; None when none is left.
fn project_list(ids: &[String]) -> Option<String> {
    let ok: Vec<String> = ids
        .iter()
        .filter(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || "-.:".contains(c)))
        .map(|p| format!("'{p}'"))
        .collect();
    (!ok.is_empty()).then(|| ok.join(","))
}

async fn query(sql: &str, project: &str, token: &str) -> Option<Vec<BoxCost>> {
    let url = format!("https://bigquery.googleapis.com/bigquery/v2/projects/{project}/queries");
    let body = serde_json::json!({ "query": sql, "useLegacySql": false, "timeoutMs": 55_000, "maxResults": 100_000 });
    let resp = crate::gcp::http().post(&url).bearer_auth(token).json(&body).send().await.ok()?;
    if resp.status().as_u16() != 200 {
        return None;
    }
    let obj: Value = resp.json().await.ok()?;
    if obj.get("jobComplete") != Some(&Value::Bool(true)) {
        return None;
    }
    let rows = parse(&obj);
    // jobs.query returns one inline page; if BigQuery truncated it the totals would silently
    // undercount — fall back rather than report a low number.
    let total = obj.get("totalRows").and_then(|v| v.as_str()).and_then(|s| s.parse::<usize>().ok());
    if total.is_some_and(|t| rows.len() < t) {
        return None;
    }
    Some(rows)
}

/// A BigQuery `jobs.query` response → BoxCost rows (every value is a string).
fn parse(obj: &Value) -> Vec<BoxCost> {
    let Some(rows) = obj.get("rows").and_then(|v| v.as_array()) else { return Vec::new() };
    rows.iter()
        .filter_map(|row| {
            let f = row.get("f")?.as_array().filter(|f| f.len() >= 6)?;
            let s = |i: usize| f[i].get("v").and_then(|v| v.as_str()).unwrap_or("");
            let n = |i: usize| s(i).parse().unwrap_or(0.0);
            Some(BoxCost { name: s(0).to_string(), d: n(1), w: n(2), m: n(3), h6: n(4), y: n(5) })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The SQL guards and the money fold. Same fixture as Swift's billingDemo.
    #[test]
    fn table_guard_project_list_and_fold() {
        assert!(is_safe_table("proj-1.billing_export.gcp_billing_export_resource_v1_ABC"));
        assert!(!is_safe_table("proj.ds")); // too few parts
        assert!(!is_safe_table("proj.ds.t`; DROP")); // injection chars
        assert!(!is_safe_table("proj.ds.t x")); // space
        let ids = |a: &[&str]| a.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(project_list(&ids(&["a-1", "x'y", "example.com:p"])).as_deref(), Some("'a-1','example.com:p'"));
        assert_eq!(project_list(&ids(&["DROP TABLE"])), None);

        let obj = serde_json::json!({"rows": [
            {"f": [{"v": "alice-h100-8g"}, {"v": "10"}, {"v": "70"}, {"v": "300"}, {"v": "1800"}, {"v": "3600"}]},
            {"f": [{"v": "sky-3f9a-bob-a100-8g"}, {"v": "5"}, {"v": "35"}, {"v": "150"}, {"v": "900"}, {"v": "1800"}]}
        ]});
        let rows = parse(&obj);
        let mine = bucket(&rows, "alice");
        assert!(mine.week == 70.0 && mine.year == 3600.0); // only alice's box counts as mine
        let all = bucket(&rows, "");
        assert_eq!(all.month, 450.0); // both boxes
        let board = &all.spend_board["Yearly"];
        assert!(board[0].user == "alice" && board[0].spend == 3600.0); // ranked desc
        assert!(board.iter().any(|u| u.user == "bob" && u.spend == 1800.0)); // user_of skips sky/3f9a
    }
}
