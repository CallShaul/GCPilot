//! Orchestration — ports GCPClient.live/liveOnce/rate/windows + the poll caches.
//! Holds the auth + price caches; produces a Snapshot each poll. Every price goes through
//! `price()`: a manual override, else the SkyPilot catalog (with the billing catalog's per-GPU
//! price when it has one), else unpriced.

use crate::auth::Auth;
use crate::model::*;
use crate::settings::Settings;
use crate::{billing, billing_catalog, config, gcp, pricing, transfer, windows};
use billing_catalog::GpuPrices;
use pricing::SkyCatalog;
use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const SIX_HOURS: Duration = Duration::from_secs(6 * 3600);
const TEN_MIN: Duration = Duration::from_secs(600);
const YEAR_SECS: i64 = 365 * 24 * 3600;

pub struct Client {
    auth: Auth,
    catalog: Mutex<Option<(Option<Arc<SkyCatalog>>, Instant)>>, // None = the last fetch failed
    billing: Mutex<Option<(Arc<GpuPrices>, Instant, bool)>>, // (prices, at, complete)
    transfer_prices: Mutex<Option<(Option<Arc<transfer::Prices>>, Instant)>>, // None = the last fetch failed
    windows_cache: Mutex<Option<(WindowsData, Instant)>>,
    /// Bumped (under windows_cache's lock) by every invalidate: a recompute begun before is dropped.
    windows_gen: AtomicU64,
    /// Idle disks + when they were listed. Disks change on the scale of days, so a poll-rate
    /// sweep would be one gcloud call per 30s for nothing.
    idle_disks: Mutex<HashMap<String, (Vec<IdleDisk>, Instant)>>, // per project, before the name filter
    /// The advisor's audit history for (projects, lookback days), kept TEN_MIN: a risk-slider change
    /// then only recomputes the percentile.
    advisor_events: Mutex<Option<AdvisorEvents>>,
}

type AdvisorEvents = ((Vec<String>, i64), Arc<Vec<AuditEvent>>, Instant);

const DISK_TTL: Duration = Duration::from_secs(600);

/// What a live pass is doing right now ("listing instances — p…"), for the connecting screen.
pub type Progress<'a> = dyn Fn(&str) + Send + Sync + 'a;

const NO_PROJECTS: &str = "no projects set — Settings › Connection";

/// Per-project listings → the boxes of those that answered, their names, and "project X: reason"
/// for the rest, so one denied / deleted / API-disabled project no longer blanks the others. Err
/// only when every project failed (the first reason — auth errors keep their "HTTP 401/403" for
/// the retry). One instance, one box, for every consumer (rows, windows, advisor): a project
/// entered under both its id and its number lists its boxes twice. GCPClient.dedupe.
fn merge_projects(results: Vec<(String, Result<Vec<GceBox>>)>) -> Result<(Vec<GceBox>, Vec<String>, Vec<String>)> {
    let (mut all, mut answered, mut errs) = (Vec::new(), Vec::new(), Vec::new());
    let mut seen = HashSet::new();
    for (p, r) in results {
        match r {
            Ok(boxes) => {
                answered.push(p);
                all.extend(boxes.into_iter().filter(|b| seen.insert(b.id.clone())));
            }
            Err(e) => errs.push(format!("project {p}: {e}")),
        }
    }
    match (answered.is_empty(), errs.first()) {
        (true, Some(e)) => Err(AppError(e.clone())),
        _ => Ok((all, answered, errs)),
    }
}

impl Client {
    pub fn new() -> Client {
        Client {
            auth: Auth::new(),
            catalog: Mutex::new(None),
            billing: Mutex::new(None),
            transfer_prices: Mutex::new(None),
            windows_cache: Mutex::new(None),
            windows_gen: AtomicU64::new(0),
            idle_disks: Mutex::new(HashMap::new()),
            advisor_events: Mutex::new(None),
        }
    }

    /// SkyPilot catalog with a 6h TTL. A miss (no cache, no download: an offline first run) is
    /// cached for 10 min, as Swift's priceCatalog, so a pass doesn't retry every download.
    async fn refresh_catalog(&self) -> Option<Arc<SkyCatalog>> {
        if let Some((c, at)) = self.catalog.lock().unwrap().as_ref() {
            if at.elapsed() < if c.is_some() { SIX_HOURS } else { TEN_MIN } {
                return c.clone();
            }
        }
        let cat = SkyCatalog::load_or_fetch().await.map(Arc::new);
        *self.catalog.lock().unwrap() = Some((cat.clone(), Instant::now()));
        cat
    }

    /// Billing catalog (opt-in): 6h TTL if complete, 10min if partial or failed (then the SkyPilot
    /// GPU rows price everything); none when disabled.
    async fn refresh_billing(&self, s: &Settings, token: &str) -> Option<Arc<GpuPrices>> {
        if !s.use_billing_catalog() {
            *self.billing.lock().unwrap() = None; // region_prices / price_context read it directly
            return None;
        }
        if let Some((p, at, complete)) = self.billing.lock().unwrap().as_ref() {
            let ttl = if *complete { SIX_HOURS } else { TEN_MIN };
            if at.elapsed() < ttl {
                return Some(p.clone());
            }
        }
        let mut fetched = billing_catalog::fetch(token).await;
        // A viewer SA key usually can't read the billing SKU catalog (GLOBAL public pricing, not
        // project data); when the SA path yields nothing, refetch with the user's gcloud login —
        // WITHOUT caching that token, so SA auth still drives every other request.
        let empty = fetched.as_ref().map_or(true, |(p, _)| p.is_empty());
        if empty && crate::auth::has_sa_key(&s.sa_key_path()).await {
            if let Ok(g) = self.auth.gcloud_token_raw().await {
                fetched = billing_catalog::fetch(&g).await;
            }
        }
        let (prices, complete) = fetched.unwrap_or_default();
        let arc = Arc::new(prices);
        *self.billing.lock().unwrap() = Some((arc.clone(), Instant::now(), complete));
        Some(arc)
    }

    /// Cloud Storage's transfer prices, 6h TTL (10min after a failure). A viewer SA key may not read
    /// the price list, so a failed SA read tries the gcloud login, as refresh_billing does.
    async fn refresh_transfer_prices(&self, s: &Settings, token: &str) -> Option<Arc<transfer::Prices>> {
        if let Some((p, at)) = self.transfer_prices.lock().unwrap().as_ref() {
            if at.elapsed() < if p.is_some() { SIX_HOURS } else { TEN_MIN } {
                return p.clone();
            }
        }
        let mut fetched = transfer::prices(token).await;
        if fetched.is_none() && crate::auth::has_sa_key(&s.sa_key_path()).await {
            if let Ok(g) = self.auth.gcloud_token_raw().await {
                fetched = transfer::prices(&g).await;
            }
        }
        let p = fetched.map(Arc::new);
        *self.transfer_prices.lock().unwrap() = Some((p.clone(), Instant::now()));
        p
    }

    /// Disks nothing running is using, for the name-filtered set, in `projects` (those whose
    /// listing answered: elsewhere every running box's disk would read as idle). Each project's answer
    /// is cached for `DISK_TTL` as it comes, so a poll that its deadline cuts short still keeps the
    /// projects it reached, and the next poll asks only the rest. A failed or absent gcloud keeps a
    /// project's last answer rather than claiming there are none.
    async fn idle_disks(&self, s: &Settings, running: &[GceBox], projects: &[String]) -> Vec<IdleDisk> {
        let names: HashSet<String> = running.iter().map(|b| format!("{}/{}", b.zone, b.name)).collect();
        for p in projects {
            let fresh = self.idle_disks.lock().unwrap().get(p).is_some_and(|(_, at)| at.elapsed() < DISK_TTL);
            if fresh {
                continue;
            }
            if let Some(disks) = gcp::idle_disks(p, &names).await {
                self.idle_disks.lock().unwrap().insert(p.clone(), (disks, Instant::now()));
            }
        }
        shown_disks(&self.idle_disks.lock().unwrap(), projects, &s.name_filter())
    }

    fn make_row(s: &Settings, catalog: Option<&SkyCatalog>, billing: Option<&GpuPrices>, b: &GceBox, stats: Vec<GpuStat>) -> Row {
        // DWS has no rate here, and the catalog would read it as spot list, which is not what DWS
        // bills: a DWS box shows no price. GCPClient.priced.
        let p = if b.dws { None } else { price(s, catalog, billing, &b.mt, &b.region, b.spot, Some((&b.accel, b.gpus))) };
        Row {
            id: b.id.clone(),
            name: b.name.clone(),
            label: config::row_label(&b.mt, b.spot, &b.accel, b.gpus),
            machine_type: b.mt.clone(),
            region: b.region.clone(),
            spot: b.spot,
            dws: b.dws,
            capped: b.capped,
            hr: p.unwrap_or(0.0),
            gpus: b.gpus,
            accel: b.accel.clone(),
            estimated: p.is_none(),
            project: b.project.clone(),
            ip: b.ip.clone(),
            zone: b.zone.clone(),
            age_seconds: b.age,
            gpu_stats: stats,
            cpu_pct: None, // filled in later by the SSH probe (overlay_fresh_stats)
            net_in: None,  // filled in by live_once from gcp::net_stats
            net_out: None,
            user: windows::user_of(&b.name),
        }
    }

    /// One live pass. Returns (snapshot, every running box) — the windows pass needs them all, gpuOnly
    /// or not. Reports each phase via `progress` (the connecting screen shows it, as MeterModel.status).
    /// `gcp` false reads Nebius alone (live(): GCP is down).
    async fn live_once(&self, s: &Settings, gcp: bool, progress: &Progress<'_>) -> Result<(Snapshot, Vec<GceBox>)> {
        let projects = if gcp { s.project_ids() } else { Vec::new() };
        let nebius = s.nebius_projects();
        if projects.is_empty() && nebius.is_empty() {
            return Err(AppError(NO_PROJECTS.into())); // else a silent $0 "LIVE"
        }
        // Nebius alone needs no GCP sign-in: with no GCP project, no GCP read below asks anything.
        let token = if projects.is_empty() {
            String::new()
        } else {
            progress("authenticating…");
            self.auth.access_token(&s.sa_key_path()).await?
        };
        let billing = if projects.is_empty() { None } else { self.refresh_billing(s, &token).await };
        let catalog = self.refresh_catalog().await;
        let cat = catalog.as_deref();
        let bill = billing.as_deref();

        let prefix = s.name_filter();

        let mut listed = Vec::new();
        for p in &projects {
            progress(&format!("listing instances — {p}…"));
            listed.push((p.clone(), gcp::list_instances(&token, p).await));
        }
        let (mut all, answered, mut project_errors) = merge_projects(listed)?;
        let mut nebius_answered = false;
        for (region, p) in &nebius {
            progress(&format!("listing instances — Nebius {p}…"));
            match crate::nebius::list(p, region).await {
                Ok(b) => {
                    nebius_answered = true;
                    all.extend(b);
                }
                Err(e) => project_errors.push(format!("Nebius project {p}: {e}")),
            }
        }
        // No project of either cloud answered: offline, as merge_projects is for GCP's, never a $0 LIVE.
        if let (true, false, Some(e)) = (answered.is_empty(), nebius_answered, project_errors.first()) {
            return Err(AppError(e.clone()));
        }
        if !nebius.is_empty() {
            crate::nebius::spot_prices().await; // price() reads them for the Nebius rows
        }
        // Every running box, before gpuOnly: a CPU box missing here would read as stopped, its disk
        // as idle and its audit history as billing until now.
        let running = all.clone();
        if s.flag("gpuOnly", false) {
            all.retain(|b| b.gpus > 0); // only boxes that carry GPUs, as Settings.gpuOnly
        }

        progress("reading GPU utilization…");
        let ids: HashSet<String> = all.iter().map(|b| b.id.clone()).collect();
        // Only the projects holding one of those boxes: no other (a failed one, an idle one) has a series.
        let held: Vec<String> = answered.iter().filter(|p| all.iter().any(|b| &b.project == *p)).cloned().collect();
        let stats: HashMap<String, Vec<GpuStat>> = gcp::gpu_stats(&token, &held, &ids).await;
        let net = gcp::net_stats(&token, &held).await;

        // "Mine" = name-filter match, PLUS any watch-list box (an IP/name the user follows even
        // though it isn't theirs). Empty filter already shows everything, so watch is moot there.
        let mine: Vec<&GceBox> = if prefix.is_empty() {
            all.iter().collect()
        } else {
            let watch = s.watch_list();
            all.iter()
                .filter(|b| {
                    b.name.to_lowercase().contains(&prefix)
                        || !crate::settings::watch_matches(&watch, &b.name, &b.ip).is_empty()
                })
                .collect()
        };

        let mut rows: Vec<Row> =
            mine.iter().map(|b| Self::make_row(s, cat, bill, b, stats.get(&b.id).cloned().unwrap_or_default())).collect();
        rows.sort_by(|a, b| b.hr.total_cmp(&a.hr));

        let mut all_rows: Vec<Row> =
            all.iter().map(|b| Self::make_row(s, cat, bill, b, stats.get(&b.id).cloned().unwrap_or_default())).collect();

        // Network in/out per box, so GPUs idling on a download or upload read as such.
        for r in rows.iter_mut().chain(all_rows.iter_mut()) {
            if let Some(&(i, o)) = net.get(&r.id) {
                (r.net_in, r.net_out) = (Some(i), Some(o));
            }
        }

        // Disks keep billing per GB-month with nothing running on them — a stopped box keeps its
        // boot disk, and autoDelete only fires on DELETE. Name-filtered like the rows, so the
        // widget stays about YOUR spend.
        let idle_disks = self.idle_disks(s, &running, &answered).await;

        let gpus = rows.iter().map(|r| r.gpus).sum();
        let hr = rows.iter().map(|r| r.hr).sum();

        let snap = Snapshot {
            gpus,
            hr,
            rows,
            all_rows,
            idle_disks,
            project_errors,
            ..Default::default()
        };
        Ok((snap, running))
    }

    /// live() = live_once + one-shot auth retry on HTTP 401/403. GCP down never hides the Nebius boxes,
    /// as a Nebius project that fails never hides GCP's: they show, with "GCP: <reason>" as a project error.
    async fn live(&self, s: &Settings, progress: &Progress<'_>) -> Result<(Snapshot, Vec<GceBox>)> {
        let mut r = self.live_once(s, true, progress).await;
        if matches!(&r, Err(e) if is_auth_error(&e.0)) {
            self.auth.clear();
            r = self.live_once(s, true, progress).await;
        }
        match r {
            Err(e) if !s.project_ids().is_empty() && !s.nebius_projects().is_empty() => {
                let Ok((mut snap, running)) = self.live_once(s, false, progress).await else { return Err(e) };
                snap.project_errors.insert(0, format!("GCP: {}", e.0));
                Ok((snap, running))
            }
            r => r,
        }
    }

    /// Slow pass: accrued windows reconstructed from audit logs over the running set, or
    /// billing-exact from the BigQuery billing export when billingEnabled (GCPClient.windows).
    async fn windows(&self, s: &Settings, all: &[GceBox]) -> Result<WindowsData> {
        let projects = s.project_ids();
        // Nebius alone: no GCP sign-in, and no audit, transfer or billing read (each lists no project).
        let token = if projects.is_empty() { String::new() } else { self.auth.access_token(&s.sa_key_path()).await? };
        let billing = if projects.is_empty() { None } else { self.refresh_billing(s, &token).await };
        let catalog = self.refresh_catalog().await;
        let cat = catalog.as_deref();
        let bill = billing.as_deref();

        let since = chrono::Utc::now().timestamp() - YEAR_SECS;
        let (events, denied) = gcp::audit_events(&token, &projects, since).await;

        let prefix = s.name_filter();
        let rate = |mt: &str, region: &str, spot: bool, accel: &str, gpus: i64| {
            price(s, cat, bill, mt, region, spot, Some((accel, gpus))).unwrap_or(0.0)
        };
        let gpu_only = s.flag("gpuOnly", false);
        let moved = transfer::month(s, &token, self.refresh_transfer_prices(s, &token)).await;
        let mut audit = windows::windowed_cost(&events, all, &prefix, true, gpu_only, &denied, &rate);
        if !s.billing_enabled() || projects.is_empty() {
            audit.transfer = moved;
            return Ok(audit);
        }
        // Billing-exact money over the grid and the board; the audit intervals stay for the plot.
        let bq = billing::windows(&s.billing_table(), &s.billing_project(), &s.project_ids(), &prefix, &token).await;
        if let Some(mut w) = bq {
            w.cost_intervals = audit.cost_intervals;
            w.cost_incomplete = audit.cost_incomplete;
            w.transfer = moved;
            return Ok(w);
        }
        // Billing was asked for and failed: GPU-hours, never estimated dollars passed off as exact.
        let mut w = windows::windowed_cost(&events, all, &prefix, false, gpu_only, &denied, &rate);
        w.billing_failed = true;
        w.transfer = moved;
        Ok(w)
    }

    /// Fast pass: live inventory with the last-known windows carried forward (never zeroed), so
    /// DAY/WEEK/… don't blink to $0 while the slow audit pass reruns. Returns the running boxes
    /// for the windows recompute. Mirrors the Mac fix (applyWindows on the fast-pass snapshot).
    pub async fn live_pass(&self, s: &Settings, progress: &Progress<'_>) -> (Snapshot, Vec<GceBox>) {
        match self.live(s, progress).await {
            Ok((mut snap, all)) => {
                self.apply_cached_windows(&mut snap);
                (snap, all)
            }
            Err(e) => (Snapshot::failure(e.0.chars().take(120).collect::<String>()), Vec::new()),
        }
    }

    /// True when the audit/billing windows are older than 10 min (or never computed).
    pub fn windows_stale(&self) -> bool {
        match self.windows_cache.lock().unwrap().as_ref() {
            Some((_, at)) => at.elapsed() > TEN_MIN,
            None => true,
        }
    }

    /// Recompute the accrued windows into the cache (the slow ~1-min audit pass), beside the live
    /// passes. Some(true) = cached; Some(false) = a settings change it depended on (invalidate) came
    /// meanwhile, so it was dropped; None = it failed. MeterModel.recomputeWindows.
    pub async fn refresh_windows(&self, s: &Settings, all: &[GceBox]) -> Option<bool> {
        let gen = self.windows_gen.load(Ordering::SeqCst);
        let w = self.windows(s, all).await.ok()?;
        let mut cache = self.windows_cache.lock().unwrap();
        let current = self.windows_gen.load(Ordering::SeqCst) == gen;
        if current {
            *cache = Some((w, Instant::now()));
        }
        Some(current)
    }

    /// Fold the cached windows onto a snapshot (no-op until the first audit pass lands).
    pub fn apply_cached_windows(&self, snap: &mut Snapshot) {
        if let Some((w, _)) = self.windows_cache.lock().unwrap().as_ref() {
            snap.apply_windows(w);
        }
    }

    /// Per-region $/hr for one machine type (override → SkyPilot catalog + memoized billing),
    /// cheapest first (unpriced regions last). Powers the Add-machine price picker. Uses the
    /// already-memoized billing (no forced network fetch) + the cached catalog. `attached` = the
    /// (catalog name, count) of GPUs an n1 host carries.
    pub async fn region_prices(
        &self,
        s: &Settings,
        mt: &str,
        spot: bool,
        regions: &[String],
        attached: Option<(&str, i64)>,
    ) -> Vec<(String, Option<f64>)> {
        let billing = self.billing.lock().unwrap().as_ref().map(|(p, _, _)| p.clone());
        let catalog = self.refresh_catalog().await;
        let cat = catalog.as_deref();
        let bill = billing.as_deref();
        let mut out: Vec<(String, Option<f64>)> =
            regions.iter().map(|r| (r.clone(), price(s, cat, bill, mt, r, spot, attached))).collect();
        out.sort_by(by_price);
        out
    }

    /// Auth token (for the detail popover's Cloud Monitoring history query).
    pub async fn token(&self, s: &Settings) -> Result<String> {
        self.auth.access_token(&s.sa_key_path()).await
    }

    /// gcloud's active account, for the zone checks, which run as it (offered zones).
    pub async fn gcloud_token(&self) -> Result<String> {
        self.auth.gcloud_token_raw().await
    }

    /// The audit history of the last year, as windows() reads it: a run that began before the lookback
    /// window needs its insert entry, and advise clips every run to the window. Cached TEN_MIN per
    /// (projects, lookback) when every project answered. Err when none of it could be read: no history is not "nothing to commit".
    pub async fn advisor_events(&self, s: &Settings, lookback_days: i64) -> Result<Arc<Vec<AuditEvent>>> {
        let key = (s.project_ids(), lookback_days);
        if let Some((k, events, at)) = self.advisor_events.lock().unwrap().as_ref() {
            if *k == key && at.elapsed() < TEN_MIN {
                return Ok(events.clone());
            }
        }
        let token = self.token(s).await?;
        let since = chrono::Utc::now().timestamp() - YEAR_SECS;
        let (events, denied) = gcp::audit_events(&token, &key.0, since).await;
        if events.is_empty() && !denied.is_empty() {
            return Err(AppError("audit history unreadable".into()));
        }
        let events = Arc::new(events);
        if denied.is_empty() {
            *self.advisor_events.lock().unwrap() = Some((key, events.clone(), Instant::now()));
        }
        Ok(events)
    }

    /// Memoized catalog + billing so a caller can build a synchronous rate lookup (advisor).
    pub async fn price_context(&self) -> (Option<Arc<SkyCatalog>>, Option<Arc<GpuPrices>>) {
        let catalog = self.refresh_catalog().await;
        let billing = self.billing.lock().unwrap().as_ref().map(|(p, _, _)| p.clone());
        (catalog, billing)
    }

    /// Drop the cached windows (and any recompute in flight) and the idle disks after a settings
    /// change they depend on (the name filter, projects, prices): as winCache's reset and winGen.
    pub fn invalidate(&self) {
        let mut cache = self.windows_cache.lock().unwrap();
        *cache = None;
        self.windows_gen.fetch_add(1, Ordering::SeqCst);
        drop(cache);
        self.idle_disks.lock().unwrap().clear();
    }
}

/// The cached idle disks of `projects` whose name holds `prefix` (all when empty), largest first.
fn shown_disks(cache: &HashMap<String, (Vec<IdleDisk>, Instant)>, projects: &[String], prefix: &str) -> Vec<IdleDisk> {
    let mut out: Vec<IdleDisk> = projects
        .iter()
        .filter_map(|p| cache.get(p))
        .flat_map(|(d, _)| d.iter().cloned())
        .filter(|d| prefix.is_empty() || d.name.to_lowercase().contains(prefix))
        .collect();
    out.sort_by_key(|d| std::cmp::Reverse(d.size_gb));
    out
}

/// $/hr for one machine type in one region: a manual override, else the SkyPilot catalog (with the
/// billing catalog's per-GPU price when it has one); None = unpriced. `attached` = the (catalog
/// name, count) of GPUs an n1 host carries. Rows, windows, quotes and the advisor all price here.
pub fn price(
    s: &Settings,
    catalog: Option<&SkyCatalog>,
    billing: Option<&GpuPrices>,
    mt: &str,
    region: &str,
    spot: bool,
    attached: Option<(&str, i64)>,
) -> Option<f64> {
    s.price_override(mt, region, spot)
        .or_else(|| catalog?.hourly(mt, region, spot, billing, attached))
        .or_else(|| crate::nebius::hourly(mt, region, spot, attached?.1))
}

/// Every price table's order: cheapest first, unpriced last, then by name.
pub fn by_price(a: &(String, Option<f64>), b: &(String, Option<f64>)) -> std::cmp::Ordering {
    match (a.1, b.1) {
        (Some(x), Some(y)) => x.total_cmp(&y),
        (Some(_), None) => std::cmp::Ordering::Less,
        (None, Some(_)) => std::cmp::Ordering::Greater,
        (None, None) => a.0.cmp(&b.0),
    }
}

#[cfg(test)]
mod tests {
    /// Idle disks come from each project's own cache entry, the name filter applied on read, and a
    /// project that is not asked for (its listing failed) adds none.
    #[test]
    fn idle_disks_are_kept_per_project() {
        let disk = |name: &str, gb: i64| IdleDisk { name: name.into(), size_gb: gb, ..Default::default() };
        let mut cache = HashMap::new();
        cache.insert("p1".to_string(), (vec![disk("alice-a", 100), disk("bob-b", 900)], Instant::now()));
        cache.insert("p2".to_string(), (vec![disk("alice-c", 500)], Instant::now()));
        let names = |v: Vec<IdleDisk>| v.into_iter().map(|d| d.name).collect::<Vec<_>>();
        assert_eq!(names(shown_disks(&cache, &["p1".into(), "p2".into()], "alice")), ["alice-c", "alice-a"]);
        assert_eq!(names(shown_disks(&cache, &["p1".into()], "")), ["bob-b", "alice-a"]);
        assert!(shown_disks(&cache, &["p3".into()], "").is_empty());
    }
    use super::*;

    /// A box listed twice killed the Swift widget (a duplicate key in detectEvents' dictionary is
    /// fatal); here it doubled the rate, and the windows billed it twice. Same fixture as the selfcheck.
    #[test]
    fn a_box_listed_twice_counts_once() {
        let b = |id: &str| GceBox { id: id.into(), ..Default::default() };
        let (all, _, _) = merge_projects(vec![("p".into(), Ok(vec![b("b1"), b("b2")])), ("123".into(), Ok(vec![b("b1")]))]).unwrap();
        assert_eq!(all.iter().map(|b| b.id.clone()).collect::<Vec<_>>(), ["b1", "b2"]);
    }

    /// A FLEX_START box read spot list from the catalog, which is not what DWS bills. With no DWS
    /// rate it shows no price; a spot box of the same shape keeps the catalog's.
    #[test]
    fn a_dws_box_has_no_price() {
        let cat = SkyCatalog::parse(
            "InstanceType,vCPUs,MemoryGiB,AcceleratorName,AcceleratorCount,GpuInfo,Region,AvailabilityZone,Price,SpotPrice\n\
             a3-highgpu-8g,208,1872,,,,us-central1,us-central1-a,9.46006,5.15632\n\
             ,,,H100,8,,us-central1,us-central1-a,33.60609,42.7096\n",
        );
        let spot = GceBox { mt: "a3-highgpu-8g".into(), region: "us-central1".into(), spot: true, gpus: 8, ..Default::default() };
        let row = |b: &GceBox| Client::make_row(&Settings::default(), Some(&cat), None, b, vec![]);
        let r = row(&spot);
        assert!(!r.estimated && Some(r.hr) == cat.hourly("a3-highgpu-8g", "us-central1", true, None, None), "{}", r.hr);
        let r = row(&GceBox { dws: true, ..spot.clone() });
        assert!(r.estimated && r.hr == 0.0, "never spot list: {}", r.hr);
    }

    #[test]
    fn a_failing_project_keeps_the_others() {
        let b = |id: &str| GceBox { id: id.into(), ..Default::default() };
        let (all, answered, errs) = merge_projects(vec![
            ("good".into(), Ok(vec![b("b1"), b("b2")])),
            ("gone".into(), Err(AppError("HTTP 404: The resource 'projects/gone' was not found".into()))),
        ])
        .unwrap();
        assert_eq!(all.len(), 2);
        assert_eq!(answered, ["good"]); // the idle-disk sweep skips "gone": its boxes are unknown
        assert_eq!(errs, ["project gone: HTTP 404: The resource 'projects/gone' was not found"]);
        // All failed → an error that still carries the code for the auth retry.
        let e = merge_projects(vec![("p".into(), Err(AppError("HTTP 403: denied".into())))]).unwrap_err();
        assert!(is_auth_error(&e.0) && e.0.starts_with("project p:"));
        assert!(merge_projects(vec![("empty".into(), Ok(vec![]))]).unwrap().2.is_empty());
        assert!(NO_PROJECTS.starts_with("no projects set")); // app.js noProjects() keys on this
    }
}
