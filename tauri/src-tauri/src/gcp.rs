//! REST list/collect against GCP — ports GCPClient.list/collect, Monitoring.gpuStats,
//! and Audit.events (money-adjacent: GPU counts + spot flags drive every price()).
//! Best-effort where the Swift is best-effort; error strings preserved verbatim so the
//! one-shot auth retry can string-match "HTTP 401"/"HTTP 403".

use crate::model::{AppError, AuditEvent, GceBox, GpuStat};
use chrono::{DateTime, SecondsFormat, Utc};
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap, HashSet};

/// Shared HTTP client (was URLSession.shared): rustls with the OS trust store and the OS proxy settings,
/// as URLSession has them, so a company proxy or TLS inspection works as in the Mac app. The 60s cap
/// stands in for URLSession's request timeout: without one a stalled Compute or Monitoring call
/// held the whole poll pass.
pub(crate) fn http() -> &'static reqwest::Client {
    static CLIENT: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
    CLIENT.get_or_init(|| {
        reqwest::Client::builder().timeout(std::time::Duration::from_secs(60)).build().unwrap_or_default()
    })
}

/// ISO8601 like Swift's default ISO8601DateFormatter: second precision, trailing "Z".
fn iso8601(dt: DateTime<Utc>) -> String {
    dt.to_rfc3339_opts(SecondsFormat::Secs, true)
}

pub(crate) fn iso8601_from_epoch(secs: i64) -> String {
    DateTime::<Utc>::from_timestamp(secs, 0)
        .map(iso8601)
        .unwrap_or_default()
}

/// Last non-empty '/'-separated component (Swift `split(separator:"/").last`, which
/// drops empty subsequences — so a trailing slash is ignored).
fn basename(s: &str) -> String {
    s.rsplit('/').find(|p| !p.is_empty()).unwrap_or("").to_string()
}

/// RFC3339, with or without fractional seconds.
fn parse_rfc3339(s: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(s).ok().map(|d| d.with_timezone(&Utc))
}

// ---------- list / collect ----------

/// GET the aggregated running-instance list for one project, every page.
pub async fn list_instances(token: &str, project: &str) -> crate::model::Result<Vec<GceBox>> {
    let url = format!("https://compute.googleapis.com/compute/v1/projects/{project}/aggregated/instances");
    let query = [("filter", "status=RUNNING"), ("maxResults", "500")];
    let pages = all_pages(|page| compute_page(token, &url, &query, page)).await?;
    Ok(pages.iter().flat_map(|root| collect(project, root)).collect())
}

/// The zones GCP offers a machine type in (an n1 host: the GPU it carries, which its type doesn't
/// name), sorted; [] on any failure. One aggregated list filtered server-side — gcloud's
/// `machine-types list --filter` pages every type in every zone and filters locally (~37 s).
pub async fn offered_zones(token: &str, project: &str, mt: &str, accelerator: &str) -> Vec<String> {
    let (collection, name) = if crate::config::gpus_attached(mt) { ("acceleratorTypes", accelerator) } else { ("machineTypes", mt) };
    let url = format!("https://compute.googleapis.com/compute/v1/projects/{project}/aggregated/{collection}");
    let (filter, fields) = (format!("name={name}"), format!("items/*/{collection}/zone,nextPageToken"));
    let query = [("filter", filter.as_str()), ("fields", fields.as_str())];
    match all_pages(|page| compute_page(token, &url, &query, page)).await {
        Ok(pages) => zones_listed(&pages, collection),
        Err(_) => vec![],
    }
}

/// The zones whose `items` entry lists any of `collection`: by key ("zones/us-central1-a"), since an
/// acceleratorType's own `zone` field is a full URL.
fn zones_listed(pages: &[Value], collection: &str) -> Vec<String> {
    let zones: BTreeSet<String> = pages
        .iter()
        .filter_map(|p| p.get("items")?.as_object())
        .flatten()
        .filter(|(_, v)| v.get(collection).and_then(Value::as_array).is_some_and(|a| !a.is_empty()))
        .map(|(k, _)| k.trim_start_matches("zones/").to_string())
        .collect();
    zones.into_iter().collect()
}

/// `fetch(pageToken)` from the first page until one has no nextPageToken (or repeats the last).
async fn all_pages<F, Fut>(mut fetch: F) -> crate::model::Result<Vec<Value>>
where
    F: FnMut(Option<String>) -> Fut,
    Fut: std::future::Future<Output = crate::model::Result<Value>>,
{
    let (mut pages, mut page) = (Vec::new(), None::<String>);
    loop {
        let root = fetch(page.clone()).await?;
        let next = root.get("nextPageToken").and_then(|v| v.as_str()).filter(|t| !t.is_empty()).map(str::to_string);
        pages.push(root);
        if next.is_none() || next == page {
            return Ok(pages);
        }
        page = next;
    }
}

/// One page of a Compute list. Non-200 → AppError "HTTP <code>: <GCP's error message>"
/// (client.live()'s auth retry matches the code; the caller names the project). A body that won't
/// read or parse (cut off by the 60 s cap, a dropped connection) is an error too, never an empty list.
async fn compute_page(token: &str, url: &str, query: &[(&str, &str)], page: Option<String>) -> crate::model::Result<Value> {
    let mut req = http().get(url).bearer_auth(token).query(query);
    if let Some(p) = &page {
        req = req.query(&[("pageToken", p)]);
    }
    let resp = req.send().await.map_err(|e| AppError(e.to_string()))?;

    let code = resp.status().as_u16();
    if code != 200 {
        let body = resp.text().await.unwrap_or_default();
        // GCP's own sentence ("…API has not been used in project…") over the raw JSON body.
        let msg = serde_json::from_str::<Value>(&body)
            .ok()
            .and_then(|v| v["error"]["message"].as_str().map(str::to_string))
            .unwrap_or(body);
        return Err(AppError(format!("HTTP {}: {}", code, msg.chars().take(120).collect::<String>())));
    }
    resp.json::<Value>().await.map_err(|_| AppError("unreadable instance list".into())) // GCPClient.get's words
}

/// guestAccelerators[0] as (catalog accelerator name, count): count is an Int or a numeric string;
/// the name is the type basename in catalog spelling ("nvidia-tesla-t4" -> "T4", "nvidia-l4" ->
/// "L4"). Only an n1 host is priced by the name (its type names no GPU); a bundled type's GPUs come
/// from its machine type (`pricing::accelerator`).
fn guest_accel(inst: &Value) -> (String, i64) {
    let Some(a) = inst
        .get("guestAccelerators")
        .and_then(|v| v.as_array())
        .and_then(|arr| arr.first())
    else {
        return (String::new(), 0);
    };
    let c = a.get("acceleratorCount");
    let count = c
        .and_then(|v| v.as_i64())
        .or_else(|| c.and_then(|v| v.as_str()).and_then(|s| s.parse().ok()))
        .unwrap_or(0);
    let name = a
        .get("acceleratorType")
        .and_then(|v| v.as_str())
        .map(basename)
        .unwrap_or_default();
    (crate::pricing::accel_name(&name), count)
}

/// Disks in one project that no RUNNING instance is using — still billing per GB-month. A spot
/// preemption with terminationAction=STOP leaves the box TERMINATED and the boot disk ATTACHED,
/// so it is invisible to an "unattached disks" sweep and can bill that way for weeks. `running`
/// holds "zone/name" (a name is unique per zone only). None when the listing failed (no gcloud,
/// expired login, denied) — not the same answer as an empty project.
pub async fn idle_disks(project: &str, running: &HashSet<String>) -> Option<Vec<crate::model::IdleDisk>> {
    let argv = ["compute", "disks", "list", &format!("--project={project}"), "--format=json(name,zone,sizeGb,type,users,creationTimestamp)"];
    let (true, out) = crate::auth::run_gcloud(&argv, 25).await else { return None };
    let arr = serde_json::from_str::<Value>(&out).ok()?;
    Some(idle_from_json(&arr, running, Utc::now()))
}

/// A user URL's ".../zones/<z>/instances/<n>" as "<z>/<n>", the key `running` is built with.
fn zone_and_name(url: &str) -> String {
    let parts: Vec<&str> = url.split('/').filter(|p| !p.is_empty()).collect();
    match parts.as_slice() {
        [.., "zones", z, "instances", n] => format!("{z}/{n}"),
        _ => basename(url),
    }
}

/// The rule, split out so it is checkable without gcloud: a disk is idle unless one of its users
/// is RUNNING. Detached disks (no users at all) are idle too.
fn idle_from_json(
    arr: &Value,
    running: &HashSet<String>,
    now: DateTime<Utc>,
) -> Vec<crate::model::IdleDisk> {
    let mut disks = Vec::new();
    for d in arr.as_array().unwrap_or(&Vec::new()) {
        let users: Vec<&str> = d.get("users").and_then(|v| v.as_array()).map(|a| a.iter().filter_map(|u| u.as_str()).collect()).unwrap_or_default();
        if users.iter().any(|u| running.contains(&zone_and_name(u))) {
            continue; // in use — its cost is the box's cost
        }
        let size_gb = d
            .get("sizeGb")
            .and_then(|v| v.as_str().and_then(|s| s.parse().ok()).or_else(|| v.as_i64()))
            .unwrap_or(0);
        let age_days = d
            .get("creationTimestamp")
            .and_then(|v| v.as_str())
            .and_then(parse_rfc3339)
            .map(|c| (now - c).num_seconds() as f64 / 86_400.0)
            .unwrap_or(0.0);
        disks.push(crate::model::IdleDisk {
            name: d.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            zone: basename(d.get("zone").and_then(|v| v.as_str()).unwrap_or("")),
            size_gb,
            disk_type: basename(d.get("type").and_then(|v| v.as_str()).unwrap_or("")),
            attached_to: users.iter().map(|u| basename(u)).collect::<Vec<_>>().join(", "),
            age_days,
        });
    }
    disks
}

/// Priced as spot: SPOT, FLEX_START (DWS: no rate of its own here) and a legacy preemptible VM
/// (`scheduling.preemptible`, e.g. a GKE --preemptible pool), which GCP bills at spot prices. Also
/// reads an audit insert request's scheduling. GCPClient.isSpot.
// shortcut: a DWS (FLEX_START) row shows no price (Client::make_row) and its past spend counts at
// spot; price it from the "DWS Defined Duration" SKUs if DWS boxes need $/hr.
fn is_spot(sched: Option<&Value>) -> bool {
    let pm = sched.and_then(|s| s.get("provisioningModel")).and_then(|v| v.as_str()).unwrap_or("");
    pm == "SPOT" || pm == "FLEX_START" || sched.and_then(|s| s.get("preemptible")).and_then(|v| v.as_bool()) == Some(true)
}

fn collect(project: &str, root: &Value) -> Vec<GceBox> {
    let mut out: Vec<GceBox> = Vec::new();
    let now = Utc::now();

    let items = match root.get("items").and_then(|v| v.as_object()) {
        Some(m) => m,
        None => return out,
    };

    for (_scope, scope_val) in items {
        let insts = match scope_val.get("instances").and_then(|v| v.as_array()) {
            Some(a) => a,
            None => continue,
        };
        for inst in insts {
            if inst.get("status").and_then(|v| v.as_str()) != Some("RUNNING") {
                continue;
            }
            let name = inst
                .get("name")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let mt = basename(inst.get("machineType").and_then(|v| v.as_str()).unwrap_or(""));
            let (accel, accel_count) = guest_accel(inst);
            let gpus = crate::config::display(&mt).map(|(_, g)| g).unwrap_or(accel_count);

            let zone = basename(inst.get("zone").and_then(|v| v.as_str()).unwrap_or(""));
            let spot = is_spot(inst.get("scheduling"));
            let dws = inst.get("scheduling").and_then(|s| s.get("provisioningModel")).and_then(|v| v.as_str()) == Some("FLEX_START");
            let capped = inst.get("scheduling").is_some_and(|s| s.get("maxRunDuration").is_some() || s.get("terminationTime").is_some());
            let id = inst
                .get("id")
                .and_then(|v| v.as_str())
                .map(|s| s.to_string())
                .unwrap_or_else(|| name.clone());
            // The external IP, else the internal one: a box made without one (shared VPC, IAP) still
            // has an address to watch, copy and SSH by.
            let nic = inst.get("networkInterfaces").and_then(|v| v.as_array()).and_then(|a| a.first());
            let ip = nic
                .and_then(|ni| ni.get("accessConfigs"))
                .and_then(|v| v.as_array())
                .and_then(|a| a.first())
                .and_then(|ac| ac.get("natIP"))
                .or_else(|| nic?.get("networkIP"))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            // Uptime = time since the box last STARTED, not since it was created. A spot box
            // created with terminationAction=STOP keeps its disk across a preemption and is
            // restarted, so creationTimestamp reports the original create (days ago) while the
            // box has only been running since its last start. Fall back to creation if never stopped.
            let age = inst
                .get("lastStartTimestamp")
                .or_else(|| inst.get("creationTimestamp"))
                .and_then(|v| v.as_str())
                .and_then(parse_rfc3339)
                .map(|d| (now - d).num_milliseconds() as f64 / 1000.0)
                .unwrap_or(0.0);
            let region = crate::model::region_from_zone(&zone);

            out.push(GceBox {
                id,
                name,
                mt,
                region,
                zone,
                project: project.to_string(),
                ip,
                spot,
                gpus,
                age,
                accel,
                dws,
                capped,
            });
        }
    }
    out
}

// ---------- GPU telemetry (Cloud Monitoring) ----------

const GPU_METRIC_BASE: &str = "compute.googleapis.com/instance/gpu/";
pub(crate) const GPU_METRICS: [&str; 3] = ["sm_utilization", "power_consumption", "temperature"];

/// A Monitoring reading is shown only if its newest sample is at most this old. GCP publishes
/// sm_utilization with a multi-minute lag/gap (idle GPUs especially — measured ~8 min), so an
/// older "newest" point is STALE: showing it makes a box that just went idle read as still-busy.
/// A stale reading is dropped, so the SSH-probe fallback supplies a live value — or the row shows
/// "·" when the box isn't reachable — instead of a false number.
const FRESHNESS_SECS: i64 = 300; // 5 min

/// Per-box network rate in bytes/s, (in, out) keyed by instance id (a name repeats across zones and
/// projects): the newest 1-min rate of
/// compute.googleapis.com/instance/network/{received,sent}_bytes_count. GCP records it for every VM
/// with no agent, 2-3 min behind (measured 2026-10-28). Best-effort: empty on failure. Same as swift
/// Monitoring.netStats.
pub async fn net_stats(token: &str, projects: &[String]) -> HashMap<String, (f64, f64)> {
    let now = Utc::now();
    let (start, end) = (iso8601(now - chrono::Duration::seconds(600)), iso8601(now));
    let mut out: HashMap<String, (f64, f64)> = HashMap::new();
    for p in projects {
        for m in ["received", "sent"] {
            let filter = format!("metric.type=\"compute.googleapis.com/instance/network/{m}_bytes_count\"");
            let req = http()
                .get(format!("https://monitoring.googleapis.com/v3/projects/{p}/timeSeries"))
                .bearer_auth(token)
                .query(&[
                    ("filter", filter.as_str()),
                    ("interval.startTime", start.as_str()),
                    ("interval.endTime", end.as_str()),
                    ("aggregation.alignmentPeriod", "60s"),
                    ("aggregation.perSeriesAligner", "ALIGN_RATE"),
                    ("aggregation.crossSeriesReducer", "REDUCE_SUM"),
                    ("aggregation.groupByFields", "resource.label.instance_id"),
                ]);
            let Ok(resp) = req.send().await else { continue };
            if resp.status().as_u16() != 200 {
                continue;
            }
            let Ok(body) = resp.text().await else { continue };
            for (id, v) in net_rates(&body, now) {
                let e = out.entry(id).or_insert((0.0, 0.0));
                if m == "received" { e.0 = v } else { e.1 = v }
            }
        }
    }
    out
}

/// Pure, so it is tested: instance id → its newest rate, if within FRESHNESS_SECS.
fn net_rates(body: &str, now: DateTime<Utc>) -> Vec<(String, f64)> {
    let root: Value = serde_json::from_str(body).unwrap_or(Value::Null);
    root["timeSeries"].as_array().into_iter().flatten().filter_map(|s| {
        let newest = s["points"].get(0)?; // the API returns newest first
        let t = parse_rfc3339(newest["interval"]["endTime"].as_str()?)?;
        if (now - t).num_seconds() > FRESHNESS_SECS {
            return None;
        }
        Some((s["resource"]["labels"]["instance_id"].as_str()?.to_string(), newest["value"]["doubleValue"].as_f64()?))
    }).collect()
}

/// Per-box GPU stats keyed by instance_id, for the boxes in `only`, best-effort (never errors). One
/// box (the detail window) is filtered server-side, so its project's other series stay there.
/// Ports Monitoring.gpuStats.
pub async fn gpu_stats(token: &str, projects: &[String], only: &HashSet<String>) -> HashMap<String, Vec<GpuStat>> {
    if only.is_empty() {
        return HashMap::new(); // no box to read: no Monitoring call
    }
    let now = Utc::now();
    let start = iso8601(now - chrono::Duration::seconds(600));
    let end = iso8601(now);
    let one = match only.iter().collect::<Vec<_>>().as_slice() {
        [id] => format!(" AND resource.label.instance_id=\"{id}\""),
        _ => String::new(),
    };

    // instance_id -> gpu_uuid -> partial stat; index assigned after sorting.
    let mut acc: HashMap<String, HashMap<String, GpuStat>> = HashMap::new();

    // The Monitoring API can't OR multiple metric.type clauses, so query each.
    for project in projects {
        for m in GPU_METRICS {
            let filter = format!("metric.type=\"{GPU_METRIC_BASE}{m}\"{one}");
            let query = [("filter", filter.as_str()), ("interval.startTime", start.as_str()), ("interval.endTime", end.as_str())];
            for (inst, uuid, val) in series_values(&time_series(token, project, &query).await, now) {
                if !only.contains(&inst) {
                    continue;
                }
                let g = acc.entry(inst).or_default().entry(uuid).or_default();
                match m {
                    "sm_utilization" => g.util = Some(val),
                    "power_consumption" => g.power_w = Some(val),
                    "temperature" => g.temp_c = Some(val),
                    _ => {}
                }
            }
        }
    }

    let mut out: HashMap<String, Vec<GpuStat>> = HashMap::new();
    for (inst, by_uuid) in acc {
        let mut items: Vec<(String, GpuStat)> = by_uuid.into_iter().collect();
        items.sort_by(|a, b| a.0.cmp(&b.0)); // ascending gpu_uuid
        let vec = items
            .into_iter()
            .enumerate()
            .map(|(i, (_uuid, g))| GpuStat { id: i as i64, ..g })
            .collect();
        out.insert(inst, vec);
    }
    out
}

/// points[0].value → doubleValue, else int64Value (a numeric string).
fn point_value(v: &Value) -> Option<f64> {
    if let Some(d) = v.get("doubleValue").and_then(|x| x.as_f64()) {
        return Some(d);
    }
    if let Some(s) = v.get("int64Value").and_then(|x| x.as_str()) {
        return s.parse::<f64>().ok();
    }
    None
}

/// The timeSeries a Monitoring query returns; empty on any failure (best-effort).
async fn time_series(token: &str, project: &str, query: &[(&str, &str)]) -> Vec<Value> {
    read_series(token, project, query).await.unwrap_or_default()
}

/// The timeSeries a Monitoring query returns, None when the read failed (a query that matches
/// nothing answers 200 with no `timeSeries`: an empty list).
pub(crate) async fn read_series(token: &str, project: &str, query: &[(&str, &str)]) -> Option<Vec<Value>> {
    let url = format!("https://monitoring.googleapis.com/v3/projects/{project}/timeSeries");
    let resp = http().get(&url).bearer_auth(token).query(query).send().await.ok()?;
    if resp.status().as_u16() != 200 {
        return None;
    }
    match resp.json::<Value>().await.ok()? {
        Value::Object(mut root) => match root.remove("timeSeries") {
            Some(Value::Array(ts)) => Some(ts),
            _ => Some(vec![]),
        },
        _ => None,
    }
}

/// A series' gpu_uuid label.
fn gpu_uuid(s: &Value) -> Option<&str> {
    s.get("metric")?.get("labels")?.get("gpu_uuid")?.as_str()
}

/// (instance_id, gpu_uuid, newest value) per series. A reading whose newest point is older than
/// FRESHNESS_SECS (or has no parseable time) is dropped: a stale point must not show as live.
fn series_values(series: &[Value], now: DateTime<Utc>) -> Vec<(String, String, f64)> {
    series
        .iter()
        .filter_map(|s| {
            let inst = s.get("resource")?.get("labels")?.get("instance_id")?.as_str()?;
            // points[0] is the newest (the API returns them by time, descending).
            let newest = s.get("points")?.as_array()?.first()?;
            let t = parse_rfc3339(newest.get("interval")?.get("endTime")?.as_str()?)?;
            let val = point_value(newest.get("value")?).filter(|_| (now - t).num_seconds() <= FRESHNESS_SECS)?;
            Some((inst.to_string(), gpu_uuid(s)?.to_string(), val))
        })
        .collect()
}

/// Per-GPU history for the detail-popover plot: gpu index (0-based by sorted uuid) → [(epoch, value)].
/// Aggregated (ALIGN_MEAN, ~200 points). Ports Monitoring.history. Best-effort (empty on failure).
pub async fn gpu_history(
    token: &str,
    project: &str,
    instance_id: &str,
    metric: &str,
    seconds: f64,
) -> HashMap<i64, Vec<(i64, f64)>> {
    let now = Utc::now();
    let bucket = ((seconds / 200.0) as i64).max(60);
    let filter = format!("metric.type=\"{GPU_METRIC_BASE}{metric}\" AND resource.label.instance_id=\"{instance_id}\"");
    let start = iso8601(now - chrono::Duration::seconds(seconds as i64));
    let end = iso8601(now);
    let align = format!("{}s", bucket);
    let query = [
        ("filter", filter.as_str()),
        ("interval.startTime", start.as_str()),
        ("interval.endTime", end.as_str()),
        ("aggregation.alignmentPeriod", align.as_str()),
        ("aggregation.perSeriesAligner", "ALIGN_MEAN"),
    ];
    // group by gpu_uuid (BTreeMap → ascending), then index 0-based by sorted uuid
    let mut by_uuid: std::collections::BTreeMap<String, Vec<(i64, f64)>> = std::collections::BTreeMap::new();
    for s in time_series(token, project, &query).await {
        let Some(uuid) = gpu_uuid(&s) else { continue };
        let mut seq: Vec<(i64, f64)> = Vec::new();
        for p in s.get("points").and_then(|v| v.as_array()).into_iter().flatten() {
            let t = p
                .get("interval")
                .and_then(|i| i.get("endTime"))
                .and_then(|v| v.as_str())
                .and_then(parse_rfc3339);
            let v = p.get("value").and_then(point_value);
            if let (Some(t), Some(v)) = (t, v) {
                seq.push((t.timestamp(), v));
            }
        }
        seq.sort_by_key(|(t, _)| *t);
        if !seq.is_empty() {
            by_uuid.insert(uuid.to_string(), seq);
        }
    }
    by_uuid
        .into_values()
        .enumerate()
        .map(|(i, seq)| (i as i64, seq))
        .collect()
}

// ---------- audit logs (Cloud Logging) ----------

struct AuditPage {
    entries: Vec<Value>,
    next: Option<String>,
}

/// Instance insert and end events since `since_epoch`, across projects. Best-effort: never
/// errors. Returned set holds projects that answered 401/403, failed a page any other way, or whose
/// history ran past the page cap (an empty or cut-off result would otherwise read as less spend).
/// GCP's own ends (preemption, a guest shutdown, a Run-for cap, a failed-host repair, a
/// host-maintenance stop or host error, which a TERMINATE-policy GPU box gets) and its automatic
/// restart after one are system_event entries under their own method names; a user's delete, stop or
/// start is in the activity log. Ports Audit.events (same filter).
pub async fn audit_events(
    token: &str,
    projects: &[String],
    since_epoch: i64,
) -> (Vec<AuditEvent>, HashSet<String>) {
    let filter = format!(
        "(logName:\"cloudaudit.googleapis.com%2Factivity\" OR logName:\"cloudaudit.googleapis.com%2Fsystem_event\") AND resource.type=\"gce_instance\" AND protoPayload.resourceName:\"/instances/\" AND (protoPayload.methodName:\"instances.insert\" OR protoPayload.methodName:\"instances.delete\" OR protoPayload.methodName:\"instances.preempted\" OR protoPayload.methodName:\"instances.guestTerminate\" OR protoPayload.methodName:\"instances.deferredDelete\" OR protoPayload.methodName:\"repair.deleteInstance\" OR protoPayload.methodName:\"instances.stop\" OR protoPayload.methodName:\"instances.start\" OR protoPayload.methodName:\"instances.terminateOnHostMaintenance\" OR protoPayload.methodName:\"instances.hostError\" OR protoPayload.methodName:\"instances.automaticRestart\") AND timestamp>=\"{}\"",
        iso8601_from_epoch(since_epoch)
    );

    let mut out: Vec<AuditEvent> = Vec::new();
    let mut denied: HashSet<String> = HashSet::new();

    for project in projects {
        let mut page_token: Option<String> = None;
        for n in 1..=10 {
            // page cap (safety): pages are newest first, so a cut-off loses the oldest
            // MUST be desc: an ascending scan over a 1-year range returns 0 rows.
            let mut body = json!({"resourceNames": [format!("projects/{project}")], "filter": filter,
                                  "orderBy": "timestamp desc", "pageSize": 1000});
            if let Some(t) = &page_token {
                body["pageToken"] = json!(t);
            }
            let Some(page) = audit_page(token, &body).await else {
                denied.insert(project.clone()); // denied or failed: history is missing → COST PARTIAL
                break;
            };
            for e in &page.entries {
                if let Some(ev) = parse_audit(e) {
                    out.push(ev);
                }
            }
            match &page.next {
                Some(next) if !next.is_empty() => page_token = Some(next.clone()),
                _ => break,
            }
            if n == 10 {
                denied.insert(project.clone()); // capped: older inserts are missing → COST PARTIAL
            }
        }
    }
    (out, denied)
}

async fn audit_page(token: &str, body: &Value) -> Option<AuditPage> {
    let resp = http()
        .post("https://logging.googleapis.com/v2/entries:list")
        .bearer_auth(token)
        .json(body)
        .send()
        .await
        .ok()?;
    if resp.status().as_u16() != 200 {
        return None; // denied or failed: this project's history is missing
    }
    let root: Value = resp.json().await.ok()?;
    let entries = root
        .get("entries")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();
    let next = root
        .get("nextPageToken")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    Some(AuditPage { entries, next })
}

fn parse_audit(e: &Value) -> Option<AuditEvent> {
    let ts = e.get("timestamp").and_then(|v| v.as_str())?;
    let time = parse_rfc3339(ts)?.timestamp();
    let pp = e.get("protoPayload")?;
    let method = pp.get("methodName").and_then(|v| v.as_str())?;
    // The filter's `:` is a substring match, so instances.delete also brings in deleteAccessConfig and
    // deleteNetworkInterface: a NIC change, not an end. Audit.parse.
    if method.ends_with("AccessConfig") || method.ends_with("NetworkInterface") {
        return None;
    }
    let resource = pp.get("resourceName").and_then(|v| v.as_str())?;

    let parts: Vec<&str> = resource.split('/').filter(|p| !p.is_empty()).collect();
    let name = (*parts.last()?).to_string();
    let after = |key: &str| parts.iter().position(|p| *p == key).and_then(|i| parts.get(i + 1)).map_or(String::new(), |s| s.to_string());
    let (project, zone) = (after("projects"), after("zones"));
    // A create that failed (a zone out of capacity, a quota) logs its first entry with the request
    // and its last with a status: that last one ends what the first opened, seconds long. A start
    // (a stopped box restarted) opens like an insert, with no machine type: windows.rs reuses the
    // box's last rate for it.
    let failed = pp.get("status").and_then(|s| s.get("code")).and_then(|c| c.as_i64()).unwrap_or(0) != 0;
    let insert = (method.contains("insert") || method.contains("start")) && !failed;

    // Default on-demand (GCP's default when provisioningModel is absent); each box is
    // priced spot vs on-demand from its own insert request. automaticRestart reads as a start (it
    // contains "start"), terminateOnHostMaintenance and hostError as ends.
    let mut mt = String::new();
    let mut spot = false;
    let (mut accel, mut gpus) = (String::new(), 0);
    if insert {
        if let Some(request) = pp.get("request") {
            mt = basename(
                request
                    .get("machineType")
                    .and_then(|v| v.as_str())
                    .unwrap_or(""),
            );
            (accel, gpus) = guest_accel(request);
            gpus = crate::config::display(&mt).map_or(gpus, |(_, g)| g);
            spot = is_spot(request.get("scheduling"));
        }
    }
    let region = crate::model::region_from_zone(&zone);
    Some(AuditEvent {
        name,
        insert,
        time,
        mt,
        region,
        spot,
        gpus,
        accel,
        project,
        zone,
    })
}

// ---------- utilization reduction ----------

/// Reduce a box's per-GPU utilization to one number (UtilStat.reduce). Non-None utils
/// only; empty → None. "max"/"min"/"median"/default("average").
pub fn reduce_util(stats: &[GpuStat], mode: &str) -> Option<f64> {
    let mut v: Vec<f64> = stats.iter().filter_map(|s| s.util).collect();
    if v.is_empty() {
        return None;
    }
    v.sort_by(f64::total_cmp);
    match mode {
        "max" => v.last().copied(),
        "min" => v.first().copied(),
        "median" => Some(v[v.len() / 2]),
        _ => Some(v.iter().sum::<f64>() / v.len() as f64), // average
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Network: the newest fresh 1-min rate per instance name; a stale series is dropped.
    #[test]
    fn net_rates_keep_fresh_drop_stale() {
        let now = Utc::now();
        let at = |ago: i64| iso8601(now - chrono::Duration::seconds(ago));
        let body = format!(
            r#"{{"timeSeries":[
              {{"resource":{{"labels":{{"instance_id":"111"}}}},"points":[{{"interval":{{"endTime":"{}"}},"value":{{"doubleValue":85200000}}}}]}},
              {{"resource":{{"labels":{{"instance_id":"222"}}}},"points":[{{"interval":{{"endTime":"{}"}},"value":{{"doubleValue":7}}}}]}},
              {{"resource":{{"labels":{{"instance_id":"333"}}}},"points":[{{"interval":{{"endTime":"{}"}},"value":{{"doubleValue":5}}}}]}}]}}"#,
            at(150),
            at(150),
            at(900)
        );
        // Two same-named boxes in two zones are two series, each under its own id.
        assert_eq!(net_rates(&body, now), vec![("111".to_string(), 85_200_000.0), ("222".to_string(), 7.0)]);
        assert!(net_rates("not json", now).is_empty());
    }
    use serde_json::json;

    fn util(u: f64) -> GpuStat {
        GpuStat {
            id: 0,
            util: Some(u),
            power_w: None,
            temp_c: None,
            mem_gb: None,
            mem_total_gb: None,
        }
    }

    #[test]
    fn reduce_average_and_max() {
        let stats = vec![util(10.0), util(20.0), util(60.0)];
        assert_eq!(reduce_util(&stats, "average"), Some(30.0));
        assert_eq!(reduce_util(&stats, "max"), Some(60.0));
        assert_eq!(reduce_util(&stats, "min"), Some(10.0));
        assert_eq!(reduce_util(&stats, "median"), Some(20.0));
        assert_eq!(reduce_util(&[], "average"), None);
    }

    /// The stopped-box case: a preempted box is TERMINATED, not deleted, so its boot disk stays
    /// ATTACHED and bills per GB-month. Attachment alone must not count as "in use".
    #[test]
    fn a_stopped_boxs_disk_is_idle_but_a_running_ones_is_not() {
        let arr = json!([
            { "name": "alice-h100-8g-train", "sizeGb": "700",
              "zone": "https://www.googleapis.com/compute/v1/projects/p/zones/us-east4-a",
              "type": "https://www.googleapis.com/compute/v1/projects/p/zones/us-east4-a/diskTypes/pd-ssd",
              "users": ["https://www.googleapis.com/compute/v1/projects/p/zones/us-east4-a/instances/alice-h100-8g-train"],
              "creationTimestamp": "2026-07-20T06:02:00.000-07:00" },
            { "name": "alice-live", "sizeGb": "100",
              "zone": "https://www.googleapis.com/compute/v1/projects/p/zones/us-central1-a",
              "type": "https://www.googleapis.com/compute/v1/projects/p/zones/us-central1-a/diskTypes/pd-balanced",
              "users": ["https://www.googleapis.com/compute/v1/projects/p/zones/us-central1-a/instances/alice-live"],
              "creationTimestamp": "2026-09-01T00:00:00.000-07:00" },
            { "name": "orphan", "sizeGb": "10",
              "zone": "https://www.googleapis.com/compute/v1/projects/p/zones/us-central1-a",
              "type": "https://www.googleapis.com/compute/v1/projects/p/zones/us-central1-a/diskTypes/pd-standard",
              "creationTimestamp": "2026-09-01T00:00:00.000-07:00" },
            // a stopped box whose name a running box in another zone reuses: still idle
            { "name": "bob-box", "sizeGb": "50",
              "zone": "https://www.googleapis.com/compute/v1/projects/p/zones/us-east4-a",
              "type": "https://www.googleapis.com/compute/v1/projects/p/zones/us-east4-a/diskTypes/pd-ssd",
              "users": ["https://www.googleapis.com/compute/v1/projects/p/zones/us-east4-a/instances/bob-box"],
              "creationTimestamp": "2026-09-01T00:00:00.000-07:00" }
        ]);
        let running: HashSet<String> = ["us-central1-a/alice-live", "us-west1-b/bob-box"].map(String::from).into();
        let now = chrono::DateTime::parse_from_rfc3339("2026-09-14T06:02:00.000-07:00")
            .unwrap()
            .with_timezone(&Utc);
        let idle = idle_from_json(&arr, &running, now);
        let names: Vec<&str> = idle.iter().map(|d| d.name.as_str()).collect();
        assert_eq!(names, vec!["alice-h100-8g-train", "orphan", "bob-box"]);
        assert_eq!(idle[0].size_gb, 700);
        assert_eq!(idle[0].disk_type, "pd-ssd");
        assert_eq!(idle[0].zone, "us-east4-a");
        assert_eq!(
            idle[0].attached_to, "alice-h100-8g-train",
            "still attached to the stopped box — that is why a stray-disk sweep misses it"
        );
        assert_eq!(idle[0].age_days.round(), 56.0);
    }

    #[test]
    fn collect_running_a3_spot() {
        let root = json!({
            "items": {
                "zones/us-central1-b": {
                    "instances": [{
                        "name": "trainbox",
                        "status": "RUNNING",
                        "machineType": "https://www.googleapis.com/compute/v1/projects/p/zones/us-central1-b/machineTypes/a3-highgpu-8g",
                        "zone": "https://www.googleapis.com/compute/v1/projects/p/zones/us-central1-b",
                        "id": "1234567890123456789",
                        "scheduling": {"provisioningModel": "SPOT"},
                        "creationTimestamp": "2020-01-01T00:00:00.000-08:00",
                        "networkInterfaces": [{"accessConfigs": [{"natIP": "198.51.100.4"}]}]
                    }]
                },
                "zones/us-west1-a": {
                    "instances": [{
                        "name": "cpubox",
                        "status": "RUNNING",
                        "machineType": ".../machineTypes/n2-standard-8",
                        "zone": ".../zones/us-west1-a",
                        "id": "42",
                        "scheduling": {"preemptible": true},
                        "networkInterfaces": [{"networkIP": "10.0.0.5"}]
                    }]
                }
            }
        });
        let boxes = collect("myproj", &root);
        // Both survive: GPU_ONLY is false, because a CPU box bills too and the widget shows it.
        assert_eq!(boxes.len(), 2);
        let b = boxes.iter().find(|b| b.name == "trainbox").expect("the a3 row");
        assert_eq!(b.gpus, 8);
        assert!(b.spot);
        assert_eq!(b.region, "us-central1");
        assert_eq!(b.zone, "us-central1-b");
        assert_eq!(b.mt, "a3-highgpu-8g");
        assert_eq!(b.id, "1234567890123456789");
        assert_eq!(b.ip, "198.51.100.4");
        assert_eq!(b.project, "myproj");
        // A legacy preemptible VM is spot-priced; a box without an external IP shows its internal one.
        let c = boxes.iter().find(|b| b.name == "cpubox").unwrap();
        assert!(c.spot);
        assert_eq!(c.ip, "10.0.0.5");
    }

    /// A failed create (a zone out of capacity) logs its request first and a status last: the last
    /// ends what the first opened, instead of billing the box until now. Same fixture as the Swift
    /// selfcheck.
    #[test]
    fn a_failed_insert_closes_its_own_interval() {
        let entry = |status: Option<Value>| {
            let mut pp = json!({"methodName": "v1.compute.instances.insert",
                                "resourceName": "projects/p/zones/us-central1-a/instances/bob-a3",
                                "request": {"machineType": "zones/us-central1-a/machineTypes/a3-highgpu-8g"}});
            if let Some(s) = status {
                pp["status"] = s;
            }
            json!({"timestamp": "2026-09-30T10:00:00Z", "protoPayload": pp})
        };
        assert!(parse_audit(&entry(None)).unwrap().insert);
        assert!(!parse_audit(&entry(Some(json!({"code": 8, "message": "ZONE_RESOURCE_POOL_EXHAUSTED"})))).unwrap().insert);
        let start = json!({"timestamp": "2026-09-30T10:00:00Z", "protoPayload": {"methodName": "v1.compute.instances.start",
                           "resourceName": "projects/p/zones/us-central1-a/instances/bob-a3"}});
        let e = parse_audit(&start).unwrap();
        assert!(e.insert && e.mt.is_empty()); // a restart reopens, at the box's last rate
        assert_eq!((e.project.as_str(), e.zone.as_str(), e.name.as_str()), ("p", "us-central1-a", "bob-a3"));
        // Removing a box's external IP is no end, though the substring filter brings it in.
        let nic = json!({"timestamp": "2026-09-30T10:00:00Z", "protoPayload": {"methodName": "v1.compute.instances.deleteAccessConfig",
                         "resourceName": "projects/p/zones/us-central1-a/instances/bob-a3"}});
        assert!(parse_audit(&nic).is_none());
    }

    /// A TERMINATE-policy GPU box stopped for host maintenance, then restarted by GCP, then deleted:
    /// only its two running hours bill, not the stop. Same fixture as the Swift selfcheck.
    #[test]
    fn host_maintenance_stop_and_restart() {
        let now = Utc::now().timestamp();
        let entry = |method: &str, h: i64| {
            let mut pp = json!({"methodName": format!("v1.compute.instances.{method}"),
                                "resourceName": "projects/p/zones/us-central1-a/instances/bob-a3"});
            if method == "insert" {
                pp["request"] = json!({"machineType": "zones/us-central1-a/machineTypes/a3-highgpu-8g",
                                       "scheduling": {"preemptible": true}});
            }
            json!({"timestamp": iso8601_from_epoch(now - h * 3600), "protoPayload": pp})
        };
        let events: Vec<AuditEvent> = [("insert", 5), ("terminateOnHostMaintenance", 4), ("automaticRestart", 3), ("delete", 2)]
            .iter()
            .map(|(m, h)| parse_audit(&entry(m, *h)).unwrap())
            .collect();
        assert!(events[0].spot); // a preemptible insert request is spot too
        let w = crate::windows::windowed_cost(&events, &[], "", true, false, &HashSet::new(), &|_, _, _, _, _| 10.0);
        assert!((w.day - 20.0).abs() < 1e-6, "day = {}", w.day);
    }

    #[test]
    fn collect_guest_accelerator_count() {
        // An n1 host names no GPUs: count + type come from guestAccelerators.
        let root = json!({
            "items": {
                "z": {
                    "instances": [{
                        "name": "custombox",
                        "status": "RUNNING",
                        "machineType": ".../machineTypes/n1-standard-16",
                        "zone": ".../zones/europe-west4-a",
                        "guestAccelerators": [{"acceleratorCount": 2,
                            "acceleratorType": ".../zones/europe-west4-a/acceleratorTypes/nvidia-tesla-v100"}]
                    }]
                }
            }
        });
        let boxes = collect("p", &root);
        assert_eq!(boxes.len(), 1);
        assert_eq!((boxes[0].gpus, boxes[0].accel.as_str()), (2, "V100"));
        assert!(!boxes[0].spot);
        assert_eq!(boxes[0].region, "europe-west4");
    }

    /// A FLEX_START box prices as spot but is DWS, which a cheaper-price swap must never recreate
    /// as a preemptible spot box (check_cheaper skips it).
    #[test]
    fn flex_start_is_dws() {
        let inst = |pm: &str| json!({"items": {"z": {"instances": [{"name": "b", "status": "RUNNING",
            "machineType": ".../machineTypes/a3-highgpu-8g", "zone": ".../zones/us-central1-a",
            "scheduling": {"provisioningModel": pm}}]}}});
        let dws = collect("p", &inst("FLEX_START"));
        assert!(dws[0].spot && dws[0].dws);
        let spot = collect("p", &inst("SPOT"));
        assert!(spot[0].spot && !spot[0].dws && !spot[0].capped);
        // Run for (--max-run-duration or --termination-time): a swap would drop the cap, so it never swaps.
        let capped = |key: &str| json!({"items": {"z": {"instances": [{"name": "b", "status": "RUNNING",
            "machineType": ".../machineTypes/a3-highgpu-8g", "zone": ".../zones/us-central1-a",
            "scheduling": {"provisioningModel": "SPOT", key: {"seconds": "3600"}}}]}}});
        assert!(collect("p", &capped("maxRunDuration"))[0].capped && collect("p", &capped("terminationTime"))[0].capped);
    }

    /// Monitoring's freshness guard: a box that just went idle must not keep its minutes-old busy
    /// reading. A fresh point is kept (int64Value too), a 6-minute-old one dropped.
    #[test]
    fn stale_monitoring_points_are_dropped() {
        let now = Utc::now();
        let series = |inst: &str, age: i64, value: Value| json!({
            "resource": {"labels": {"instance_id": inst}}, "metric": {"labels": {"gpu_uuid": "GPU-1"}},
            "points": [{"interval": {"endTime": iso8601(now - chrono::Duration::seconds(age))}, "value": value}]
        });
        let ts = [series("fresh", 60, json!({"doubleValue": 42.0})), series("stale", 360, json!({"doubleValue": 90.0})),
                  series("int", 0, json!({"int64Value": "7"}))];
        assert_eq!(series_values(&ts, now), [("fresh".into(), "GPU-1".into(), 42.0), ("int".into(), "GPU-1".into(), 7.0)]);
    }

    /// The offered zones are the items keys that list the type; an acceleratorType's own zone field is
    /// a full URL. Shapes as the aggregated list returns them with the fields mask.
    #[test]
    fn offered_zones_come_from_the_listing_keys() {
        let pages = [
            json!({"items": {"zones/us-central1-a": {"machineTypes": [{"zone": "us-central1-a"}]}, "zones/us-central1-f": {}},
                   "nextPageToken": "t2"}),
            json!({"items": {"zones/europe-west4-b": {"machineTypes": [{"zone": "europe-west4-b"}]}}}),
        ];
        assert_eq!(zones_listed(&pages, "machineTypes"), ["europe-west4-b", "us-central1-a"]);
        let accel = [json!({"items": {"zones/us-east1-c": {"acceleratorTypes": [{"zone": "https://www.googleapis.com/compute/v1/projects/p/zones/us-east1-c"}]}}})];
        assert_eq!(zones_listed(&accel, "acceleratorTypes"), ["us-east1-c"]);
    }

    /// The listing stopped at the first 500 instances: nextPageToken was never followed.
    #[tokio::test]
    async fn listing_follows_every_page() {
        let page = |name: &str, next: Option<&str>| {
            json!({"items": {"zones/z-a": {"instances": [{"name": name, "status": "RUNNING"}]}},
                   "nextPageToken": next})
        };
        let served = std::cell::RefCell::new(Vec::new());
        let pages = all_pages(|tok: Option<String>| {
            served.borrow_mut().push(tok.clone());
            let v = match tok.as_deref() {
                None => page("b1", Some("t2")),
                Some("t2") => page("b2", Some("t3")),
                _ => page("b3", None),
            };
            async move { Ok(v) }
        })
        .await
        .unwrap();
        let names: Vec<String> = pages.iter().flat_map(|p| collect("p", p)).map(|b| b.name).collect();
        assert_eq!(names, ["b1", "b2", "b3"]);
        assert_eq!(*served.borrow(), [None, Some("t2".into()), Some("t3".into())]);
        // A server that repeats its token ends the walk instead of looping forever.
        let n = std::cell::Cell::new(0);
        let pages = all_pages(|_| {
            n.set(n.get() + 1);
            async { Ok(page("x", Some("same"))) }
        })
        .await
        .unwrap();
        assert_eq!((pages.len(), n.get()), (2, 2));
        // An error on a later page fails the listing rather than returning a partial fleet.
        assert!(all_pages(|t: Option<String>| async move {
            if t.is_none() { Ok(page("b1", Some("t2"))) } else { Err(AppError("HTTP 500: boom".into())) }
        })
        .await
        .is_err());
    }
}
