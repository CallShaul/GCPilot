//! Paid data transfer in the billing month: first estimated, then validated. The estimate is
//! Google's live byte counters (Cloud Monitoring) times Google's list prices (the Cloud Storage
//! price list). The Cloud Billing export (BigQuery) then validates it: its bill lines replace the
//! estimate up to each service's newest line. Ports Transfer.swift.

use crate::billing::TransferLine;
use crate::settings::Settings;
use serde::Serialize;
use serde_json::Value;
use std::collections::HashMap;
use std::future::Future;
use std::sync::Arc;

/// Cloud Storage's billing service: its price list holds the internet and region transfer prices.
const STORAGE_SERVICE: &str = "95FF-2EF5-5EA1";
/// The list price of data Cloud Storage sends to the internet (a Nebius box, a laptop, another cloud).
const INTERNET_SKU: &str = "Download Worldwide Destinations (excluding Asia & Australia)";

/// One kind of transfer ("internet", "regions", "zones" or "other"): GiB and dollars.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Part {
    pub kind: String,
    pub gib: f64,
    pub usd: f64,
}

/// The billing month's paid transfer, for the scanned projects (every user's, not only your boxes).
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Transfer {
    /// The billing month's short name ("Dec"): Google bills by the month in Pacific time.
    pub month: String,
    /// From the billing export: the month's bill lines.
    pub validated: Vec<Part>,
    /// From the live counters, after each service's newest bill line (the whole month without one).
    pub estimated: Vec<Part>,
    /// The newest bill line all estimated services have reached, epoch seconds; None = none read.
    pub validated_to: Option<i64>,
    /// Why nothing is validated: "off" (no billing export set) or "failed" (its query failed); "" = read.
    pub billing: String,
    /// Projects whose counters could not be read.
    pub unread: Vec<String>,
    /// Some counted bytes have no list price (the price list was not read, or it has no such route).
    pub unpriced: bool,
}

/// Tiered prices as the price list gives them: (from GiB in the month, $ per GiB).
pub type Tiers = Vec<(f64, f64)>;

/// The transfer prices of Cloud Storage's price list.
#[derive(Clone, Debug, Default)]
pub struct Prices {
    pub internet: Tiers,
    /// (from continent, to continent) → tiers; both orders of a pair.
    pub regions: HashMap<(String, String), Tiers>,
}

/// Cloud Storage's price list, every page; None when the first page fails.
pub async fn prices(token: &str) -> Option<Prices> {
    let url = format!("https://cloudbilling.googleapis.com/v1/services/{STORAGE_SERVICE}/skus");
    let (mut p, mut page, mut got) = (Prices::default(), None::<String>, false);
    for _ in 0..5 {
        let mut q: Vec<(&str, &str)> = vec![("pageSize", "5000"), ("currencyCode", "USD")];
        if let Some(t) = page.as_deref() {
            q.push(("pageToken", t));
        }
        let resp = crate::gcp::http().get(&url).query(&q).bearer_auth(token).send().await.ok();
        let obj: Value = match resp {
            Some(r) if r.status().as_u16() == 200 => match r.json().await {
                Ok(v) => v,
                Err(_) => break,
            },
            _ => break,
        };
        got = true;
        for sku in obj.get("skus").and_then(Value::as_array).into_iter().flatten() {
            absorb(&mut p, sku);
        }
        match obj.get("nextPageToken").and_then(Value::as_str) {
            Some(t) if !t.is_empty() => page = Some(t.to_string()),
            _ => break,
        }
    }
    got.then_some(p)
}

/// Fold one price-list SKU into `p`, when it is the internet price or a region-to-region one.
pub fn absorb(p: &mut Prices, sku: &Value) {
    let Some(desc) = sku.get("description").and_then(Value::as_str) else { return };
    let Some(t) = tiers(sku) else { return };
    let name = |c: &str| if c == "Northern America" { "North America".to_string() } else { c.to_string() };
    if desc == INTERNET_SKU {
        p.internet = t;
    } else if let Some(c) = desc.strip_prefix("Network Data Transfer GCP Inter Region within ") {
        p.regions.insert((name(c), name(c)), t);
    } else if let Some((a, b)) = desc.strip_prefix("GCP Storage Data Transfer between ").and_then(|r| r.split_once(" and ")) {
        p.regions.insert((name(a), name(b)), t.clone());
        p.regions.insert((name(b), name(a)), t);
    }
}

/// A SKU's tiers, when it is priced per GiB.
fn tiers(sku: &Value) -> Option<Tiers> {
    let pe = sku.get("pricingInfo")?.get(0)?.get("pricingExpression")?;
    if pe.get("usageUnit")?.as_str()? != "GiBy" {
        return None;
    }
    let mut t: Tiers = pe
        .get("tieredRates")?
        .as_array()?
        .iter()
        .map(|r| {
            let up = r.get("unitPrice");
            let units = up.and_then(|u| u.get("units")).and_then(Value::as_str).and_then(|s| s.parse::<f64>().ok());
            let nanos = up.and_then(|u| u.get("nanos")).and_then(Value::as_f64);
            let from = r.get("startUsageAmount").and_then(Value::as_f64).unwrap_or(0.0); // 0 is left out
            (from, units.unwrap_or(0.0) + nanos.unwrap_or(0.0) / 1e9)
        })
        .collect();
    t.sort_by(|a, b| a.0.total_cmp(&b.0));
    (!t.is_empty()).then_some(t)
}

/// The cost of `gib` more GiB after `used` GiB this month.
pub fn tiered(used: f64, gib: f64, t: &Tiers) -> f64 {
    let cost = |x: f64| {
        t.iter().enumerate().fold(0.0, |sum, (i, &(from, price))| {
            let to = t.get(i + 1).map_or(f64::INFINITY, |n| n.0);
            sum + if x > from { (x.min(to) - from) * price } else { 0.0 }
        })
    };
    cost(used + gib) - cost(used)
}

/// The continent a GCP region is in, as the price list names them.
pub fn continent(region: &str) -> Option<&'static str> {
    let r = region;
    Some(if r.starts_with("us-") || r.starts_with("northamerica-") {
        "North America"
    } else if r.starts_with("southamerica-") {
        "Latin America"
    } else if r.starts_with("europe-") {
        "Europe"
    } else if r == "asia-southeast2" {
        "Indonesia"
    } else if r.starts_with("asia-") {
        "Asia"
    } else if r.starts_with("australia-") {
        "Oceania"
    } else if r.starts_with("me-") {
        "Middle East"
    } else if r.starts_with("africa-") {
        "Africa"
    } else {
        return None;
    })
}

/// "europe-west4-c" → "europe-west4"; None for a value that is not a zone ("global").
fn region_of(zone: &str) -> Option<&str> {
    let (r, z) = zone.rsplit_once('-')?;
    (z.len() == 1 && r.contains('-')).then_some(r)
}

/// The billing month holding `now` (epoch seconds): its first second and its short name. Google bills
/// by the month in Pacific time. A month starts in PST (UTC-8) from December to March and in PDT
/// (UTC-7) from April to November: US daylight time starts in the second week of March and ends on
/// the first Sunday of November at 02:00, after midnight of the 1st.
pub fn billing_month(now: i64) -> (i64, String) {
    use chrono::{Datelike, TimeZone, Utc};
    let start = |y: i32, m: u32| {
        let h = if (4..=11).contains(&m) { 7 } else { 8 };
        Utc.with_ymd_and_hms(y, m, 1, h, 0, 0).single().map_or(0, |t| t.timestamp())
    };
    let t = Utc.timestamp_opt(now, 0).single().unwrap_or_default();
    let (mut y, mut m) = (t.year(), t.month());
    if now < start(y, m) {
        (y, m) = if m == 1 { (y - 1, 12) } else { (y, m - 1) };
    }
    const NAMES: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    (start(y, m), NAMES[m as usize - 1].to_string())
}

/// One window's Monitoring query: every series summed over [from, to] into one point.
async fn summed(token: &str, project: &str, filter: &str, group: &[&str], from: i64, to: i64) -> Option<Vec<Value>> {
    let (start, end) = (crate::gcp::iso8601_from_epoch(from), crate::gcp::iso8601_from_epoch(to));
    let period = format!("{}s", (to - from).max(60));
    let mut q: Vec<(&str, &str)> = vec![
        ("filter", filter),
        ("interval.startTime", start.as_str()),
        ("interval.endTime", end.as_str()),
        ("aggregation.alignmentPeriod", period.as_str()),
        ("aggregation.perSeriesAligner", "ALIGN_SUM"),
        ("aggregation.crossSeriesReducer", "REDUCE_SUM"),
    ];
    q.extend(group.iter().map(|g| ("aggregation.groupByFields", *g)));
    crate::gcp::read_series(token, project, &q).await
}

/// A series' summed value (int64 comes as a string).
fn value(s: &Value) -> f64 {
    let v = s.get("points").and_then(|p| p.get(0)).and_then(|p| p.get("value"));
    v.and_then(|v| v.get("int64Value")).and_then(Value::as_str).and_then(|s| s.parse().ok())
        .or_else(|| v.and_then(|v| v.get("doubleValue")).and_then(Value::as_f64))
        .unwrap_or(0.0)
}

/// Bytes Cloud Storage sent to the internet from `project`'s buckets in [from, to]: its egress quota
/// counters, which count bits, for regional, multi-region and dual-region buckets.
async fn storage_internet(token: &str, project: &str, from: i64, to: i64) -> Option<f64> {
    let quota = "metric.type=\"serviceruntime.googleapis.com/quota/rate/net_usage\" AND resource.type=\"consumer_quota\" \
        AND metric.label.quota_metric=one_of(\"storage.googleapis.com/internet_egress_bandwidth\",\
        \"storage.googleapis.com/multiregion_internet_egress_bandwidth\")";
    let dual = "metric.type=\"storage.googleapis.com/quota/dualregion_internet_egress_bandwidth/usage\"";
    let a = summed(token, project, quota, &[], from, to).await?;
    let b = summed(token, project, dual, &[], from, to).await?;
    Some(a.iter().chain(&b).map(value).sum::<f64>() / 8.0)
}

/// VM traffic by route: bytes to the internet, and bytes to a VM in another region by the two
/// continents. Traffic inside a region, and to a remote zone Google does not know ("global"), is not
/// counted. `unknown` = bytes between regions with no continent for one of them.
#[derive(Debug, Default, PartialEq)]
pub struct Routes {
    pub internet: f64,
    pub regions: HashMap<(String, String), f64>,
    pub unknown: f64,
}

/// Google's VM flow counter, summed by remote type, remote zone and the VM's zone → Routes.
pub fn routes(series: &[Value]) -> Routes {
    let mut r = Routes::default();
    for s in series {
        let label = |k: &str, of: &str| s.get(of).and_then(|m| m.get("labels")).and_then(|l| l.get(k)).and_then(Value::as_str).unwrap_or("");
        let v = value(s);
        match label("remote_location_type", "metric") {
            "EXTERNAL" => r.internet += v,
            "CLOUD" => {
                let (Some(from), Some(to)) = (region_of(label("zone", "resource")), region_of(label("remote_zone", "metric"))) else { continue };
                if from == to {
                    continue;
                }
                match (continent(from), continent(to)) {
                    (Some(a), Some(b)) => *r.regions.entry((a.to_string(), b.to_string())).or_default() += v,
                    _ => r.unknown += v,
                }
            }
            _ => {}
        }
    }
    r
}

async fn vm_routes(token: &str, project: &str, from: i64, to: i64) -> Option<Routes> {
    let filter = "metric.type=\"networking.googleapis.com/vm_flow/egress_bytes_count\" \
        AND metric.label.remote_location_type=one_of(\"EXTERNAL\",\"CLOUD\")";
    let group = ["metric.label.remote_location_type", "metric.label.remote_zone", "resource.label.zone"];
    Some(routes(&summed(token, project, filter, &group, from, to).await?))
}

const GIB: f64 = 1024.0 * 1024.0 * 1024.0;

/// How far a service's bill reaches: the end of its newest line this month.
fn reach(bill: Option<&[TransferLine]>, service: &str) -> Option<i64> {
    bill?.iter().filter(|l| l.service == service).map(|l| l.last).max()
}

/// The month's Transfer: the bill (None = not read) and the counters read after it, priced.
/// `storage` = Cloud Storage bytes to the internet, `vms` = VM routes, summed over the projects read.
pub fn assemble(month: &str, bill: Option<&[TransferLine]>, billing: &str, storage: f64, vms: &Routes,
                prices: Option<&Prices>, unread: Vec<String>) -> Transfer {
    let mut validated: Vec<Part> = Vec::new();
    for l in bill.unwrap_or_default().iter().filter(|l| l.kind != "none") {
        match validated.iter_mut().find(|p| p.kind == l.kind) {
            Some(p) => {
                p.gib += l.gib;
                p.usd += l.usd;
            }
            None => validated.push(Part { kind: l.kind.clone(), gib: l.gib, usd: l.usd }),
        }
    }
    let used = |k: &str| validated.iter().find(|p| p.kind == k).map_or(0.0, |p| p.gib);
    let mut unpriced = vms.unknown > 0.0;
    let internet_gib = (storage + vms.internet) / GIB;
    let internet_usd = match prices.filter(|p| !p.internet.is_empty()) {
        Some(p) => tiered(used("internet"), internet_gib, &p.internet),
        None => {
            unpriced |= internet_gib > 0.0;
            0.0
        }
    };
    let (mut region_gib, mut region_usd) = (0.0, 0.0);
    for (pair, bytes) in &vms.regions {
        let gib = bytes / GIB;
        region_gib += gib;
        match prices.and_then(|p| p.regions.get(pair)) {
            Some(t) => region_usd += tiered(used("regions"), gib, t),
            None => unpriced = true,
        }
    }
    let estimated = vec![
        Part { kind: "internet".into(), gib: internet_gib, usd: internet_usd },
        Part { kind: "regions".into(), gib: region_gib, usd: region_usd },
    ];
    // Validated through the older of the two reaches: before it, both services' lines are in the bill.
    let validated_to = [reach(bill, "Cloud Storage"), reach(bill, "Compute Engine")].into_iter().flatten().min();
    Transfer { month: month.to_string(), validated, estimated, validated_to, billing: billing.to_string(), unread, unpriced }
}

/// Read the month: the bill when the export is set, then the counters after each service's newest
/// line, in every scanned project. None with no project: there are no counters to read, and a $0
/// line would read as measured. `prices` is awaited only after that check, so no project means no call.
pub async fn month(s: &Settings, token: &str, prices: impl Future<Output = Option<Arc<Prices>>>) -> Option<Transfer> {
    let projects = s.project_ids();
    if projects.is_empty() {
        return None;
    }
    let prices = prices.await;
    let now = chrono::Utc::now().timestamp();
    let (start, name) = billing_month(now);
    let (bill, billing) = if !s.billing_enabled() {
        (None, "off")
    } else {
        match crate::billing::transfer(&s.billing_table(), &s.billing_project(), &projects, token).await {
            Some(b) => (Some(b), ""),
            None => (None, "failed"),
        }
    };
    // The counters of each service are read from where its bill ends.
    let from = |svc: &str| reach(bill.as_deref(), svc).unwrap_or(start).max(start);
    let (gcs_from, gce_from) = (from("Cloud Storage"), from("Compute Engine"));
    let (mut storage, mut vms, mut unread) = (0.0, Routes::default(), Vec::new());
    for p in &projects {
        let a = if now - gcs_from >= 60 { storage_internet(token, p, gcs_from, now).await } else { Some(0.0) };
        let b = if now - gce_from >= 60 { vm_routes(token, p, gce_from, now).await } else { Some(Routes::default()) };
        if a.is_none() || b.is_none() {
            unread.push(p.clone());
        }
        storage += a.unwrap_or(0.0);
        if let Some(b) = b {
            vms.internet += b.internet;
            vms.unknown += b.unknown;
            for (k, v) in b.regions {
                *vms.regions.entry(k).or_default() += v;
            }
        }
    }
    Some(assemble(&name, bill.as_deref(), billing, storage, &vms, prices.as_deref(), unread))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Same cases as Swift's transferDemo.
    #[test]
    fn billing_month_starts_at_pacific_midnight() {
        use chrono::{TimeZone, Utc};
        let at = |y, m, d, h, mi| Utc.with_ymd_and_hms(y, m, d, h, mi, 0).unwrap().timestamp();
        assert_eq!(billing_month(at(2026, 12, 1, 7, 59)), (at(2026, 11, 1, 7, 0), "Nov".to_string())); // Nov 30 23:59 PST
        assert_eq!(billing_month(at(2026, 12, 1, 8, 0)), (at(2026, 12, 1, 8, 0), "Dec".to_string()));
        assert_eq!(billing_month(at(2026, 12, 10, 12, 0)).1, "Dec");
        assert_eq!(billing_month(at(2027, 1, 1, 7, 0)), (at(2026, 12, 1, 8, 0), "Dec".to_string())); // Dec 31 23:00 PST
        assert_eq!(billing_month(at(2026, 7, 1, 7, 0)), (at(2026, 7, 1, 7, 0), "Jul".to_string())); // PDT
        assert_eq!(billing_month(at(2026, 3, 1, 8, 0)).1, "Mar"); // still PST on the 1st
    }

    /// No project: no line, since a $0 would read as measured, and no price read either. Swift's
    /// selfcheck checks the same.
    #[tokio::test]
    async fn no_project_gives_no_line_and_reads_no_prices() {
        use std::sync::atomic::{AtomicBool, Ordering};
        let read = AtomicBool::new(false);
        let prices = async {
            read.store(true, Ordering::SeqCst);
            None::<Arc<Prices>>
        };
        assert!(month(&Settings::default(), "", prices).await.is_none());
        assert!(!read.load(Ordering::SeqCst), "the price list was read with no project");
    }

    fn sku(desc: &str, unit: &str, rates: &[(f64, &str, i64)]) -> Value {
        let r: Vec<Value> = rates.iter().map(|(from, units, nanos)| {
            let mut t = json!({"unitPrice": {"units": units, "nanos": nanos}});
            if *from > 0.0 { t["startUsageAmount"] = json!(from) } // the API leaves 0 out
            t
        }).collect();
        json!({"description": desc, "pricingInfo": [{"pricingExpression": {"usageUnit": unit, "tieredRates": r}}]})
    }

    /// The real SKUs and tiers of 2026-12-10 (Cloud Storage price list).
    fn real_prices() -> Prices {
        let mut p = Prices::default();
        absorb(&mut p, &sku(INTERNET_SKU, "GiBy", &[(0.0, "0", 0), (100.0, "0", 120_000_000), (1024.0, "0", 110_000_000), (10240.0, "0", 80_000_000)]));
        absorb(&mut p, &sku("Network Data Transfer GCP Inter Region within Northern America", "GiBy", &[(0.0, "0", 0), (100.0, "0", 20_000_000)]));
        absorb(&mut p, &sku("GCP Storage Data Transfer between Northern America and Europe", "GiBy", &[(0.0, "0", 0), (100.0, "0", 50_000_000)]));
        absorb(&mut p, &sku("Download China", "GiBy", &[(0.0, "0", 230_000_000)])); // another destination: not the internet price
        absorb(&mut p, &sku("Standard Storage US Multi-region", "GiBy.mo", &[(0.0, "0", 26_000_000)])); // not per GiB
        p
    }

    #[test]
    fn prices_and_tiers_match_the_price_list() {
        let p = real_prices();
        assert_eq!(p.internet, vec![(0.0, 0.0), (100.0, 0.12), (1024.0, 0.11), (10240.0, 0.08)]);
        assert_eq!(p.regions.len(), 3); // within North America, and both orders of North America–Europe
        assert!(p.regions.contains_key(&("Europe".to_string(), "North America".to_string())));
        // The pasted examples: 1 TiB costs (1,024 − 100) × $0.12; 10 TiB adds 9,216 × $0.11.
        assert!((tiered(0.0, 1024.0, &p.internet) - 110.88).abs() < 1e-9);
        assert!((tiered(0.0, 10240.0, &p.internet) - 1124.64).abs() < 1e-9);
        // An estimate after validated GiB continues the tier: 50 GiB after 1,000 straddles 1,024.
        assert!((tiered(1000.0, 50.0, &p.internet) - (24.0 * 0.12 + 26.0 * 0.11)).abs() < 1e-9);
        assert_eq!(continent("us-central1"), Some("North America"));
        assert_eq!(continent("asia-southeast2"), Some("Indonesia"));
        assert_eq!(continent("mars-1"), None);
        assert_eq!(region_of("europe-west4-c"), Some("europe-west4"));
        assert_eq!(region_of("global"), None);
    }

    fn flow(t: &str, rz: &str, z: &str, v: &str) -> Value {
        json!({"metric": {"labels": {"remote_location_type": t, "remote_zone": rz}}, "resource": {"labels": {"zone": z}},
               "points": [{"value": {"int64Value": v}}]})
    }

    /// The VM flow counter's routes, from series shaped as the API answered on 2026-12-10.
    #[test]
    fn vm_flow_series_become_routes() {
        let r = routes(&[
            flow("EXTERNAL", "REMOTE_IS_EXTERNAL", "europe-west4-c", "1000"),
            flow("CLOUD", "global", "us-central1-a", "50"),             // remote zone unknown: not counted
            flow("CLOUD", "us-central1-b", "us-central1-a", "70"),      // another zone, same region: not counted
            flow("CLOUD", "europe-west4-a", "us-east4-c", "300"),       // between continents
            flow("CLOUD", "us-west1-a", "us-east4-c", "200"),           // within North America
            flow("CLOUD", "mars-1-a", "us-east4-c", "9"),               // a region with no continent
        ]);
        assert_eq!(r.internet, 1000.0);
        assert_eq!(r.regions[&("North America".to_string(), "Europe".to_string())], 300.0);
        assert_eq!(r.regions[&("North America".to_string(), "North America".to_string())], 200.0);
        assert_eq!(r.unknown, 9.0);
    }

    /// Validated lines first, the estimate priced after them; no price list = unpriced, never $0 passed off.
    #[test]
    fn the_estimate_continues_the_validated_bill() {
        let line = |svc: &str, kind: &str, gib: f64, usd: f64| TransferLine { service: svc.into(), kind: kind.into(), gib, usd, last: 100 };
        let bill = [line("Cloud Storage", "internet", 1000.0, 108.0), line("Compute Engine", "internet", 24.0, 2.88),
                    line("Compute Engine", "regions", 99.0, 0.0), line("Compute Engine", "none", 0.0, 9999.0)];
        let mut vms = Routes { internet: 26.0 * GIB, ..Default::default() };
        vms.regions.insert(("North America".into(), "Europe".into()), 2.0 * GIB);
        let t = assemble("Dec", Some(&bill), "", 24.0 * GIB, &vms, Some(&real_prices()), vec![]);
        let kinds: Vec<(&str, f64)> = t.validated.iter().map(|p| (p.kind.as_str(), p.gib)).collect();
        assert_eq!(kinds, [("internet", 1024.0), ("regions", 99.0)]); // a "none" line is no transfer
        assert!((t.validated[0].usd - 110.88).abs() < 1e-9);
        assert_eq!(t.estimated[0].gib, 50.0); // 24 GiB from buckets + 26 GiB from VMs
        assert!((t.estimated[0].usd - 50.0 * 0.11).abs() < 1e-9); // past 1,024 validated GiB: the $0.11 tier
        assert!((t.estimated[1].usd - 0.05).abs() < 1e-9); // 1 of the 2 GiB is past the free 100 GiB
        assert!(!t.unpriced);
        assert_eq!(t.validated_to, Some(100));
        let none = assemble("Dec", None, "off", 5.0 * GIB, &Routes::default(), None, vec!["p".into()]);
        assert!(none.validated_to.is_none() && none.unpriced && none.estimated[0].usd == 0.0 && none.validated.is_empty() && none.unread == ["p"]);
        let json = serde_json::to_value(&t).unwrap();
        assert!(json.get("validatedTo").is_some() && json["estimated"][0]["kind"] == "internet"); // camelCase for app.js
    }
}
