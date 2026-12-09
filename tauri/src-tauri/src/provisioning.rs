//! Creates and deletes GPU boxes via the gcloud CLI. Ports Provisioner.swift.
//! MONEY-CRITICAL: the gcloud flags emitted here MUST match the Swift byte-for-byte —
//! these are the destructive/cost operations (always gated on a user confirmation
//! upstream). Cross-platform: every command runs through crate::auth::run_gcloud.

use crate::auth::run_gcloud;
use serde_json::Value;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

/// Settings the provisioner needs, threaded in explicitly (the Swift reads these from
/// the `Settings` store). Strings: empty means "unset / skip".
pub struct ProvCfg {
    pub project: String,
    pub image: String,
    pub sa: String,
    pub startup: String,
    pub extra: String,
    pub network: String,
    pub subnet: String,
    pub subnet_project: String, // shared-VPC host project of `subnet`; "" = `project`
    pub external_ip: bool,
    pub os_login: bool,
    pub gpu_driver: bool, // install-nvidia-driver on GPU boxes
    pub labels: String,   // "k=v,k2=v2"
    pub tags: String,     // network tags "a,b"
    pub spot_term: String, // "DELETE" | "STOP": preempted spot box / run-time cap
    pub disk_type: String, // boot disk outside the Hyperdisk families; "" = pd-ssd
    pub create_flags: String, // extra create flags, whitespace-separated (an org policy, a reservation)
    pub max_run_hours: i64, // this request's "Run for" cap; 0 = none
    pub nebius_projects: Vec<(String, String)>, // (region, project): where a "nebius:<region>" zone creates
}

/// Longest one advice / quota call may take before it is killed (Provisioner.adviceTimeout).
const ADVICE_TIMEOUT: u64 = 12;

/// The first non-empty project whose `argv(project)` call succeeds: its stdout. The advice signals
/// are GCP-wide, so a profile whose project can't call the API borrows one that can.
async fn first_answer(projects: &[String], argv: impl Fn(&str) -> Vec<String>) -> Option<String> {
    for p in projects.iter().filter(|p| !p.is_empty()) {
        let (ok, out) = run_gcloud(&argv(p), ADVICE_TIMEOUT).await;
        if ok {
            return Some(out);
        }
    }
    None
}

// ---------------------------------------------------------------------------
// Shared builders (factored out so the tests can assert them exactly)
// ---------------------------------------------------------------------------

/// The comma-joined `--metadata` value. EXACT ORDER: base (driver on GPU boxes unless
/// turned off, oslogin TRUE/FALSE), then startup-script-url / extra when set. `is_cpu` skips the
/// nvidia driver bit.
fn build_meta(cfg: &ProvCfg, is_cpu: bool) -> String {
    let mut meta = if cfg.gpu_driver && !is_cpu { "install-nvidia-driver=True,".to_string() } else { String::new() };
    meta.push_str(if cfg.os_login { "enable-oslogin=TRUE" } else { "enable-oslogin=FALSE" });
    if !cfg.startup.is_empty() {
        meta.push_str(&format!(",startup-script-url={}", cfg.startup));
    }
    if !cfg.extra.is_empty() {
        meta.push_str(&format!(",{}", cfg.extra));
    }
    meta
}

/// The boot-disk type: Hyperdisk where GCP requires it — A3 Ultra (H200), A4 (B200), A4X (GB200) and
/// G4 (RTX PRO 6000) reject pd-ssd — else the bootDiskType setting, else pd-ssd. Provisioner.diskType.
// ponytail: extend the prefix list if GCP rejects pd-ssd for another family.
fn build_disk_type(cfg: &ProvCfg, mt: &str) -> String {
    if ["a3-ultragpu", "a4-", "a4x-", "g4-"].iter().any(|p| mt.starts_with(p)) {
        "hyperdisk-balanced".into()
    } else if cfg.disk_type.is_empty() {
        "pd-ssd".into()
    } else {
        cfg.disk_type.clone()
    }
}

/// Network flags for a create in `zone`. A subnet carries its own network, so it goes alone: with
/// `--network` too, gcloud requires the subnet to be in that network, and a blank Network reads as
/// "default". `{region}` in the subnet name is the zone's region (gpu-{region} → gpu-us-east4), for a
/// VPC whose subnets are named per region. A shared-VPC host project's subnet goes by its full path
/// (region from the zone). Labels / tags are comma lists.
fn build_net(cfg: &ProvCfg, zone: &str) -> Vec<String> {
    let region = crate::model::region_from_zone(zone);
    let subnet = cfg.subnet.replace("{region}", &region);
    let mut v = match (subnet.is_empty(), cfg.subnet_project.is_empty()) {
        (true, _) => vec![format!("--network={}", cfg.network)],
        (false, true) => vec![format!("--subnet={subnet}")],
        (false, false) => vec![format!("--subnet=projects/{}/regions/{region}/subnetworks/{subnet}", cfg.subnet_project)],
    };
    if !cfg.external_ip {
        v.push("--no-address".into());
    }
    for (flag, list) in [("--labels", &cfg.labels), ("--tags", &cfg.tags)] {
        let items: Vec<&str> = list.split(',').map(str::trim).filter(|x| !x.is_empty()).collect();
        if !items.is_empty() {
            v.push(format!("{flag}={}", items.join(",")));
        }
    }
    v
}

/// What one zone's failed create means for the rest of the walk.
#[derive(Debug, PartialEq)]
enum Fail {
    Stockout, // no capacity right now: next zone, and this one again next round
    Transient, // a dropped connection or a server-side 5xx: the box may exist anyway, so walk_zones looks first
    Skip,     // quota, org policy, not offered here: next zone, not retried
    Fatal,    // no other zone can fix it (bad argument, image missing, no permission): stop
}

// ponytail: substring match on gcloud's English error text; add a pattern when a new one shows up.
fn classify(err: &str) -> Fail {
    let low = err.to_lowercase();
    let has = |pats: &[&str]| pats.iter().any(|p| low.contains(p));
    // "enough resources" is Nebius's "Not enough resources" too.
    if has(&["zone_resource_pool_exhausted", "enough resources", "resource availability", "currently unavailable", "stockout"]) {
        return Fail::Stockout;
    }
    // The create may have gone through all the same: walk_zones looks the box up before it moves on.
    if has(&["connectionerror", "max retries exceeded", "failed to establish a new connection", "timed out",
             "service unavailable", "backend error", "internal error"])
    {
        return Fail::Transient;
    }
    // A zonal / regional resource missing (machine or GPU type not offered in this zone, a subnet
    // that exists in other regions) — checked first, as these also read "invalid" / "not found".
    let missing = has(&["not found", "cannot be found", "does not exist", "not available"]);
    // A project-wide quota, or a box of this name left in some zone (a stopped one): no zone fixes
    // those. A leftover boot disk of the name ('…/disks/x' already exists) is zonal, so it skips.
    if (has(&["quota"]) && has(&["globally", "all_regions"])) || (has(&["already exists"]) && has(&["/instances/"])) {
        return Fail::Fatal;
    }
    // Of the org-policy constraints only the location one, and the shared-VPC subnet one (a subnet's path
    // names its region), depend on the zone: any other (external IPs, trusted images…) no zone fixes.
    if has(&["quota", "constraints/gcp.resourcelocations", "constraints/compute.restrictsharedvpcsubnetworks", "org policy",
             "organization policy", "locations/"])
        || (missing && has(&["zones/", "regions/", " in zone", " in region"]))
    {
        return Fail::Skip;
    }
    if missing
        || has(&["invalid", "permission", "forbidden", "does not have access", "has not been used", "is disabled",
                 "unrecognized arguments", "argument --", "reauth", "active account", "constraints/"])
    {
        return Fail::Fatal;
    }
    Fail::Skip
}

/// "zone, zone: why; zone: why" — zones that failed the same way share one entry.
fn zone_report(fails: &[(String, String)]) -> String {
    let mut groups: Vec<(&str, Vec<&str>)> = Vec::new();
    for (z, why) in fails {
        match groups.iter_mut().find(|(w, _)| w == why) {
            Some((_, zs)) => zs.push(z),
            None => groups.push((why, vec![z])),
        }
    }
    groups.iter().map(|(why, zs)| format!("{}: {why}", zs.join(", "))).collect::<Vec<_>>().join("; ")
}

/// The provisioning-model + maintenance flags. Spot: preemptible, `term` (DELETE / STOP) on
/// preemption, no live-migrate. On-demand: STANDARD; GPUs can't live-migrate (TERMINATE), CPU
/// boxes can (MIGRATE). A run-time cap (`run_hours` > 0) ends the box the same `term` way; STOP at
/// a cap on a type with local SSDs is rejected unless they are discarded (gcloud's own help says so).
fn build_mode(spot: bool, is_cpu: bool, term: &str, run_hours: i64, local_ssd: bool) -> Vec<String> {
    let mut v = vec![format!("--provisioning-model={}", if spot { "SPOT" } else { "STANDARD" })];
    if spot || run_hours > 0 {
        v.push(format!("--instance-termination-action={term}"));
    }
    if run_hours > 0 {
        v.push(format!("--max-run-duration={run_hours}h"));
    }
    if run_hours > 0 && term == "STOP" && local_ssd {
        v.push("--discard-local-ssds-at-termination-timestamp=true".into());
    }
    v.push(format!("--maintenance-policy={}", if is_cpu && !spot { "MIGRATE" } else { "TERMINATE" }));
    v
}

/// `projects/P/global/images/family/F` → the family's newest image in P; anything else is an image.
fn build_image(image: &str) -> Vec<String> {
    match image.strip_prefix("projects/").and_then(|r| r.split_once("/global/images/family/")) {
        Some((project, family)) => vec![format!("--image-family={family}"), format!("--image-project={project}")],
        None => vec!["--image".into(), image.into()],
    }
}

/// The `gcloud compute instances create` argv for one zone, all of it from `cfg`, the request's snapshot,
/// so an hours-long walk never mixes two profiles' flags. Provisioner.createArgs.
fn create_args(name: &str, gpu: &crate::config::Gpu, count: i64, spot: bool, zone: &str, boot_gb: i64, cfg: &ProvCfg) -> Vec<String> {
    let mt = gpu.machine_type(count).unwrap_or("");
    // Machine types that bundle local SSDs (gcloud compute machine-types describe → bundledLocalSsds).
    // ponytail: extend the prefix list when another bundled-SSD family is added to the catalog.
    let local_ssd = ["a3-", "a2-ultragpu", "a4-", "a4x-"].iter().any(|p| mt.starts_with(p));
    let mut args: Vec<String> = ["compute", "instances", "create", name, "--zone", zone, "--project", &cfg.project, "--machine-type", mt]
        .iter()
        .map(|a| a.to_string())
        .collect();
    args.extend(build_mode(spot, gpu.is_cpu(), &cfg.spot_term, cfg.max_run_hours, local_ssd));
    args.extend(build_image(&cfg.image));
    args.extend([
        format!("--boot-disk-size={}", boot_gb.max(1)),
        format!("--boot-disk-type={}", build_disk_type(cfg, mt)),
        "--scopes=cloud-platform".into(),
    ]);
    args.extend(build_net(cfg, zone));
    args.extend(["--metadata".into(), build_meta(cfg, gpu.is_cpu())]);
    args.extend(create_flags(&cfg.create_flags).unwrap_or_default()); // create has failed on a refused one
    if !gpu.is_cpu() {
        args.push("--accelerator".into());
        args.push(format!("type={},count={}", gpu.accelerator, count));
    }
    if !cfg.sa.is_empty() {
        args.push("--service-account".into());
        args.push(cfg.sa.clone());
    }
    args
}

/// The createFlags setting's tokens, each `--flag` or `--flag=value` (a value goes after "="). One that
/// reads a local file (every gcloud flag that does ends in -file: --metadata-from-file, --flags-file,
/// --csek-key-file, --node-affinity-file…) or moves the create to another identity, project or zone is
/// an error instead, as a teammate's settings file (Load…, the team template) sets the key unseen: create
/// fails on it, and create_args then passes none. Provisioner.createFlags.
fn create_flags(flags: &str) -> Result<Vec<String>, String> {
    const MOVES: [&str; 6] = ["--impersonate-service-account", "--account", "--configuration", "--project", "--billing-project", "--zone"];
    flags
        .split_whitespace()
        .map(|t| {
            let flag = t.split_once('=').map_or(t, |(f, _)| f);
            let named = flag.strip_prefix("--").is_some_and(|n| {
                n.starts_with(|c: char| c.is_ascii_lowercase()) && n.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
            });
            if named && !flag.ends_with("-file") && !MOVES.contains(&flag) {
                Ok(t.to_string())
            } else {
                Err(format!("✗ createFlags: {flag} is not allowed"))
            }
        })
        .collect()
}

/// Human reason from a gcloud stderr: the header line + any "- …" detail bullets (quota
/// exceeded / resource not found / permission), so the user sees WHY — not just gcloud's
/// "Could not fetch resource:" header. Capped so the status row stays readable.
fn gcloud_reason(err: &str) -> String {
    let lines: Vec<&str> = err.lines().map(|l| l.trim()).filter(|l| !l.is_empty()).collect();
    let Some(first) = lines.first() else {
        return "create failed".to_string();
    };
    let mut msg = first.to_string();
    for d in lines.iter().skip(1).filter(|l| l.starts_with('-')) {
        msg.push(' ');
        msg.push_str(d);
    }
    msg.chars().take(240).collect()
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Delete (close) a VM. Returns (ok, message).
pub async fn close(project: &str, zone: &str, name: &str) -> (bool, String) {
    run_gcloud(&["compute", "instances", "delete", name, "--zone", zone, "--project", project, "--quiet"], 0).await
}

/// Spot obtainability advice for one region: `(obtainability 0..1, best_zone,
/// estimated_uptime_secs)`, from `gcloud beta compute advice capacity` in the first project that
/// answers (first_answer). None if none answer, and for on-demand: the API takes only SPOT or FLEX_START.
pub async fn obtainability(mt: &str, region: &str, projects: &[String], spot: bool) -> Option<(f64, String, f64)> {
    // The advice API takes only a machine type: for an n1 host it would answer about the bare
    // VM, not the GPUs attached to it.
    if !spot || region.is_empty() || crate::config::gpus_attached(mt) {
        return None;
    }
    let out = first_answer(projects, |p| {
        ["beta", "compute", "advice", "capacity", "--provisioning-model=SPOT", &format!("--instance-selection-machine-types={mt}"),
         "--target-distribution-shape=ANY", "--size=1", &format!("--region={region}"), &format!("--project={p}"), "--format=json"]
            .map(String::from).to_vec()
    })
    .await?;
    obtainability_from(&out)
}

/// The advice's first recommendation: its obtainability, the zone of its first shard (a URL's last
/// part) and its estimatedUptime ("600s").
fn obtainability_from(out: &str) -> Option<(f64, String, f64)> {
    let v: Value = serde_json::from_str(out).ok()?;
    let rec = v.get("recommendations")?.as_array()?.first()?;
    let scores = rec.get("scores")?;
    let obtain = scores.get("obtainability")?.as_f64()?;
    let zone = rec
        .get("shards")
        .and_then(|s| s.as_array())
        .and_then(|a| a.first())
        .and_then(|s| s.get("zone"))
        .and_then(|z| z.as_str())
        .and_then(|url| url.rsplit('/').next())
        .unwrap_or("")
        .to_string();
    let uptime = scores
        .get("estimatedUptime")
        .and_then(|u| u.as_str())
        .map(|s| s.trim_end_matches('s').parse::<f64>().unwrap_or(0.0))
        .unwrap_or(0.0);
    Some((obtain, zone, uptime))
}

/// Whether a price hit is obtainable, from its `obtainability` score. With no score the price alone
/// decides where the advice API can't answer (an n1 host's GPUs, any on-demand box); a spot box it
/// gave no answer for is not taken. Model.obtainable.
pub fn obtainable(score: Option<f64>, mt: &str, spot: bool) -> bool {
    score.map_or(crate::config::gpus_attached(mt) || !spot, |s| s > 0.0)
}

/// Mean of the last 30 daily preemption rates (0..1) for a machine type in a zone, from
/// `gcloud beta compute advice capacity-history --types=PREEMPTION` in the first project that
/// answers. None if none do.
pub async fn preemption_rate_30d(mt: &str, zone: &str, projects: &[String]) -> Option<f64> {
    if zone.is_empty() || crate::config::gpus_attached(mt) {
        return None; // as in `obtainability`
    }
    let out = first_answer(projects, |p| {
        ["beta", "compute", "advice", "capacity-history", "--provisioning-model=SPOT", &format!("--machine-type={mt}"),
         "--types=PREEMPTION", &format!("--zone={zone}"), &format!("--project={p}"), "--format=json"]
            .map(String::from).to_vec()
    })
    .await?;
    preemption_from(&out)
}

/// The mean of the history's last 30 preemptionRate values.
fn preemption_from(out: &str) -> Option<f64> {
    let v: Value = serde_json::from_str(out).ok()?;
    let rates: Vec<f64> = v.get("preemptionHistory")?.as_array()?.iter().rev().take(30)
        .filter_map(|h| h.get("preemptionRate").and_then(|r| r.as_f64()))
        .collect();
    (!rates.is_empty()).then(|| rates.iter().sum::<f64>() / rates.len() as f64)
}

/// GCP's classic per-region quota metric for an accelerator, e.g. "nvidia-a100-80gb" ->
/// "NVIDIA_A100_80GB_GPUS" (the legacy "tesla-" families drop that segment). Spot draws from a
/// separate "PREEMPTIBLE_"-prefixed quota. Newer families (H100/H200/…) aren't exposed this way —
/// callers treat "metric absent from the region's list" as unknown, not zero.
fn quota_metric(accelerator: &str, spot: bool) -> Option<String> {
    if accelerator.is_empty() {
        return None;
    }
    let body = accelerator.strip_prefix("nvidia-").unwrap_or(accelerator);
    let body = body.strip_prefix("tesla-").unwrap_or(body);
    let metric = format!("NVIDIA_{}_GPUS", body.to_uppercase().replace('-', "_"));
    Some(if spot { format!("PREEMPTIBLE_{metric}") } else { metric })
}

/// Classic per-region GPU quota (limit + live usage) via `compute regions describe`. Covers the
/// older families (A100, A100-80, T4, L4, V100, …). None if the metric isn't in this region's
/// classic quota list at all, or the project doesn't answer — NOT a real zero-limit.
async fn classic_quota(accelerator: &str, spot: bool, region: &str, project: &str) -> Option<(f64, f64)> {
    let metric = quota_metric(accelerator, spot)?;
    let args = ["compute", "regions", "describe", region, &format!("--project={project}"), "--format=json(quotas)"];
    let (ok, out) = run_gcloud(&args, ADVICE_TIMEOUT).await;
    ok.then(|| quota_entry(&out, &metric)).flatten()
}

/// `compute regions describe`'s quota entry for `metric`: its (limit, usage); None when absent,
/// either won't read, or the output won't parse.
fn quota_entry(out: &str, metric: &str) -> Option<(f64, f64)> {
    let v: Value = serde_json::from_str(out).ok()?;
    let q = v.get("quotas")?.as_array()?.iter().find(|q| q.get("metric").and_then(|m| m.as_str()) == Some(metric))?;
    q.get("limit").and_then(Value::as_f64).zip(q.get("usage").and_then(Value::as_f64))
}

/// Cloud Quotas API family segment for the post-H100 generation (classic per-region quotas don't
/// track these at all). Hand-verified quotaIds — GCP's naming here isn't derivable from the
/// accelerator string. GB200 has no per-region entry → None → surfaces as "—", not a guess.
fn cloud_quotas_family(accelerator: &str) -> Option<&'static str> {
    match accelerator {
        "nvidia-h100-80gb" => Some("H100"),
        "nvidia-h100-mega-80gb" => Some("H100-MEGA"),
        "nvidia-h200-141gb" => Some("H200"),
        "nvidia-b200" => Some("B200"),
        _ => None,
    }
}

/// Spot/preemptible per-region limit from the newer Cloud Quotas API (`gcloud beta quotas`), for
/// families classic quotas don't expose. Usage isn't in this API's response — the caller fills
/// `quotaUsage` from GCPilot's own live fleet. On-demand deliberately NOT covered: these families'
/// on-demand quota is a single project-wide GPUS-ALL-REGIONS pool, meaningless per region.
async fn cloud_quotas_spot_limit(accelerator: &str, region: &str, project: &str) -> Option<f64> {
    let family = cloud_quotas_family(accelerator)?;
    let quota_id = format!("PREEMPTIBLE-NVIDIA-{family}-GPUS-per-project-region");
    let args = ["beta", "quotas", "info", "describe", &quota_id, "--service=compute.googleapis.com",
                &format!("--project={project}"), "--format=json"];
    let (ok, out) = run_gcloud(&args, ADVICE_TIMEOUT).await;
    ok.then(|| cloud_quota_limit(&out, region)).flatten()
}

/// The `quotas info describe` limit for `region`: None when the output won't parse, no dimension
/// covers the region, or its value won't read.
fn cloud_quota_limit(out: &str, region: &str) -> Option<f64> {
    let v: Value = serde_json::from_str(out).ok()?;
    let infos = v.get("dimensionsInfos")?.as_array()?;
    let covers = |i: &&Value| i.get("applicableLocations").and_then(|l| l.as_array()).is_some_and(|a| a.iter().any(|x| x.as_str() == Some(region)));
    infos.iter().find(covers)?.get("details")?.get("value")?.as_str()?.parse().ok()
}

/// Current limit + (optional) usage for one region's GPU quota in `project` (the provisioning one: a
/// quota belongs to the project a create uses, unlike the GCP-wide advice) — classic system first,
/// then (spot only) the Cloud Quotas API for families classic doesn't track. `usage` is None on the
/// Cloud-Quotas path; the caller fills it from live fleet data. None = unresolvable (shown "—").
pub async fn quota(accelerator: &str, spot: bool, region: &str, project: &str) -> Option<(f64, Option<f64>)> {
    if region.is_empty() || project.is_empty() {
        return None;
    }
    if let Some((limit, usage)) = classic_quota(accelerator, spot, region, project).await {
        return Some((limit, Some(usage)));
    }
    if !spot {
        return None;
    }
    let limit = cloud_quotas_spot_limit(accelerator, region, project).await?;
    Some((limit, None))
}

/// Try to create a box, walking `zones` (walk_zones). Reports progress; returns true once one lands.
/// Honors `cancel`.
#[allow(clippy::too_many_arguments)]
pub async fn create(
    name: &str,
    gpu: &crate::config::Gpu,
    count: i64,
    spot: bool,
    zones: &[String],
    boot_gb: i64,
    rounds: i64,
    cfg: &ProvCfg,
    resumed: bool,
    cancel: &AtomicBool,
    progress: &(dyn Fn(String) + Send + Sync),
) -> bool {
    // A walk of Nebius regions only (pinned ones) needs none of the GCP settings.
    let gcp = zones.is_empty() || zones.iter().any(|z| crate::nebius::region(z).is_none());
    if gcp && gpu.machine_type(count).is_none() {
        progress("✗ bad GPU count".to_string());
        return false;
    }
    if gcp && cfg.project.is_empty() {
        progress("✗ set a provisioning project in Settings".to_string());
        return false;
    }
    if gcp && cfg.image.is_empty() {
        progress("✗ set a boot image in Settings → Provisioning".to_string());
        return false;
    }
    if zones.is_empty() {
        progress("✗ no zone offers this machine in the chosen regions".to_string());
        return false;
    }
    if let (true, Err(e)) = (gcp, create_flags(&cfg.create_flags)) {
        progress(e);
        return false;
    }
    let try_zone = |z: &str| {
        let (zone, args) = (z.to_string(), create_args(name, gpu, count, spot, z, boot_gb, cfg));
        async move {
            match crate::nebius::region(&zone) {
                // Nebius has no Run-for cap: a capped request must not make a box that runs on.
                Some(_) if cfg.max_run_hours > 0 => (false, NEBIUS_NO_CAP.to_string()),
                Some(_) => crate::nebius::create(name, gpu.name, count, spot, &zone, boot_gb, &cfg.nebius_projects).await,
                None => run_gcloud(&args, 0).await,
            }
        }
    };
    // A listing that fails is asked again twice, 10 s apart, before the walk gives up with its error.
    let find = |zs: Vec<String>| async move {
        let mut last = String::new();
        for i in 0..3 {
            if i > 0 {
                tokio::time::sleep(Duration::from_secs(10)).await;
            }
            match find_box(name, &zs, cfg).await {
                Ok(found) => return Ok(found),
                Err(e) => last = e,
            }
        }
        Err(last)
    };
    walk_zones(name, spot, zones, rounds, resumed, cancel, progress, Duration::from_secs(30), try_zone, find).await
}

const NEBIUS_NO_CAP: &str = "Nebius boxes take no Run-for cap";

/// Where a box named `name` already is, among the places `zones` cover: Ok(Some(zone)) found,
/// Ok(None) not there, Err(why) when a listing failed. GCP: one list of the whole project in any
/// status (a name is unique only per zone); Nebius: each region's project.
async fn find_box(name: &str, zones: &[String], cfg: &ProvCfg) -> Result<Option<String>, String> {
    if zones.iter().any(|z| crate::nebius::region(z).is_none()) {
        let filter = format!("name={name}");
        let args = ["compute", "instances", "list", "--project", &cfg.project, "--filter", &filter, "--format", "value(name,zone.basename())"];
        let (ok, out) = run_gcloud(&args, 60).await;
        if !ok {
            return Err(gcloud_reason(&out));
        }
        // The filter is gcloud's pattern match: only an exact name counts.
        if let Some(z) = out.lines().find_map(|l| l.split_once('\t').filter(|(n, _)| *n == name).map(|(_, z)| z.trim().to_string())) {
            return Ok(Some(z));
        }
    }
    for z in zones.iter().filter(|z| crate::nebius::region(z).is_some()) {
        let r = crate::nebius::region(z).unwrap_or_default();
        let Some((_, project)) = cfg.nebius_projects.iter().find(|p| p.0 == r) else { continue }; // nothing made there
        if crate::nebius::exists(project, name).await? {
            return Ok(Some(z.clone()));
        }
    }
    Ok(None)
}

/// The zone walk: a failure another zone can't fix stops it, any other moves on to the next zone,
/// and zones that were only out of capacity are walked again (up to `rounds`, `pause` apart). The
/// final message names each zone's reason. `try_zone(zone)` is gcloud's (ok, stderr). `find(zones)` is
/// find_box: the walk looks the name up after a lost connection, and first of all when `resumed` (the
/// app quit mid-walk, maybe after the box was made), so it never makes a second same-named box.
#[allow(clippy::too_many_arguments)]
async fn walk_zones<F, Fut, G, GFut>(
    name: &str,
    spot: bool,
    zones: &[String],
    rounds: i64,
    resumed: bool,
    cancel: &AtomicBool,
    progress: &(dyn Fn(String) + Send + Sync),
    pause: Duration,
    try_zone: F,
    find: G,
) -> bool
where
    F: Fn(&str) -> Fut,
    Fut: std::future::Future<Output = (bool, String)>,
    G: Fn(Vec<String>) -> GFut,
    GFut: std::future::Future<Output = Result<Option<String>, String>>,
{
    if resumed {
        match find(zones.to_vec()).await {
            Ok(Some(at)) => {
                progress(format!("✓ {} created in {}", name, at));
                return true;
            }
            Ok(None) => {}
            Err(e) => {
                progress(format!("✗ {}: could not check whether it was already created — {}", name, e));
                return false;
            }
        }
    }
    let max_rounds = rounds.max(1);
    let mut walk: Vec<String> = zones.to_vec();
    let mut fails: Vec<(String, String)> = Vec::new(); // (zone, reason) of zones no retry can fix
    for round in 1..=max_rounds {
        if cancel.load(Ordering::Relaxed) {
            return false; // request was cancelled by the user
        }
        let mut stocked = Vec::new();
        for z in &walk {
            if cancel.load(Ordering::Relaxed) {
                return false;
            }
            let try_suffix = if max_rounds > 1 {
                format!(" (try {})", round)
            } else {
                String::new()
            };
            progress(format!("creating {} in {}…{}", name, z, try_suffix));

            let (ok, err) = try_zone(z).await;
            if ok {
                progress(format!("✓ {} created in {}", name, z));
                return true;
            }
            match classify(&err) {
                Fail::Stockout => stocked.push(z.clone()),
                Fail::Transient => match find(vec![z.clone()]).await {
                    Ok(Some(at)) => {
                        progress(format!("✓ {} created in {}", name, at));
                        return true;
                    }
                    Ok(None) => stocked.push(z.clone()), // nothing was made: this zone again next round
                    Err(_) => {
                        progress(format!("✗ {}: lost contact while creating it in {} — check whether it exists before you try again", name, z));
                        return false;
                    }
                },
                Fail::Skip => fails.push((z.clone(), gcloud_reason(&err))),
                Fail::Fatal => {
                    progress(format!("✗ {}: {}", name, gcloud_reason(&err)));
                    return false;
                }
            }
        }
        walk = stocked;
        if walk.is_empty() {
            break; // every zone failed for a reason waiting won't fix
        }
        // Waited a full pass with no capacity — pause before retrying, checking for a cancel 5×/s.
        if round < max_rounds {
            progress(format!(
                "no {}capacity yet — retrying (try {})…",
                if spot { "spot " } else { "" },
                round + 1
            ));
            for _ in 0..pause.as_millis() / 200 {
                if cancel.load(Ordering::Relaxed) {
                    return false;
                }
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
        }
    }
    let no_cap = format!("no {}capacity after {} tries", if spot { "spot " } else { "" }, max_rounds);
    if fails.is_empty() {
        progress(format!("✗ {}: {}", name, no_cap));
    } else {
        fails.extend(walk.into_iter().map(|z| (z, no_cap.clone())));
        progress(format!("✗ {}: no zone worked — {}", name, zone_report(&fails)));
    }
    false
}

// ---------------------------------------------------------------------------
// Tests (offline; assert the money-critical flag shapes)
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_cfg() -> ProvCfg {
        ProvCfg {
            project: "demo-project".to_string(),
            image: "boot-img".to_string(),
            sa: "svc@demo-project.iam.gserviceaccount.com".to_string(),
            startup: "gs://bucket/start.sh".to_string(),
            extra: "team=ml,role=train".to_string(),
            network: "default".to_string(),
            subnet: String::new(),
            subnet_project: String::new(),
            external_ip: true,
            os_login: true,
            gpu_driver: true,
            labels: String::new(),
            tags: String::new(),
            spot_term: "DELETE".to_string(),
            disk_type: String::new(),
            create_flags: String::new(),
            max_run_hours: 0,
            nebius_projects: vec![],
        }
    }

    #[test]
    fn spot_gpu_mode_and_meta() {
        let cfg = sample_cfg();
        // Spot GPU box.
        assert_eq!(
            build_mode(true, false, "DELETE", 0, false),
            vec![
                "--provisioning-model=SPOT".to_string(),
                "--instance-termination-action=DELETE".to_string(),
                "--maintenance-policy=TERMINATE".to_string(),
            ]
        );
        assert_eq!(
            build_meta(&cfg, false),
            "install-nvidia-driver=True,enable-oslogin=TRUE,\
             startup-script-url=gs://bucket/start.sh,team=ml,role=train"
        );
    }

    #[test]
    fn ondemand_cpu_mode_and_meta() {
        let cfg = sample_cfg();
        // On-demand CPU box: STANDARD + MIGRATE, no nvidia driver in meta.
        assert_eq!(
            build_mode(false, true, "DELETE", 0, false),
            vec![
                "--provisioning-model=STANDARD".to_string(),
                "--maintenance-policy=MIGRATE".to_string(),
            ]
        );
        assert_eq!(
            build_meta(&cfg, true),
            "enable-oslogin=TRUE,\
             startup-script-url=gs://bucket/start.sh,team=ml,role=train"
        );
    }

    #[test]
    fn ondemand_gpu_maintenance_is_terminate() {
        assert_eq!(
            build_mode(false, false, "DELETE", 0, true),
            vec![
                "--provisioning-model=STANDARD".to_string(),
                "--maintenance-policy=TERMINATE".to_string(),
            ]
        );
    }

    #[test]
    fn run_cap_termination_and_image_family() {
        // Spot that STOPs, capped at 24h; on-demand CPU with a cap gets the action too.
        assert_eq!(
            build_mode(true, false, "STOP", 24, false),
            ["--provisioning-model=SPOT", "--instance-termination-action=STOP", "--max-run-duration=24h", "--maintenance-policy=TERMINATE"]
        );
        assert_eq!(
            build_mode(false, true, "DELETE", 8, false),
            ["--provisioning-model=STANDARD", "--instance-termination-action=DELETE", "--max-run-duration=8h", "--maintenance-policy=MIGRATE"]
        );
        // GCP rejects STOP at a cap on a type with local SSDs (a3, a2-ultragpu, a4, a4x) unless they
        // are discarded; nothing else needs the flag. Same fixture as the Swift selfcheck.
        assert_eq!(
            build_mode(true, false, "STOP", 24, true),
            ["--provisioning-model=SPOT", "--instance-termination-action=STOP", "--max-run-duration=24h",
             "--discard-local-ssds-at-termination-timestamp=true", "--maintenance-policy=TERMINATE"]
        );
        for m in [build_mode(true, false, "DELETE", 24, true), build_mode(true, false, "STOP", 0, true)] {
            assert!(!m.iter().any(|a| a.starts_with("--discard")), "only STOP at a cap needs it: {m:?}");
        }
        assert_eq!(
            build_image("projects/deeplearning-platform-release/global/images/family/common-cu124"),
            ["--image-family=common-cu124", "--image-project=deeplearning-platform-release"]
        );
        assert_eq!(build_image("projects/my-project/global/images/my-image"), ["--image", "projects/my-project/global/images/my-image"]);
        assert_eq!(build_image("my-image"), ["--image", "my-image"]);
    }

    /// The advice API answers only spot: on-demand goes by price, as an n1 host's GPUs always did.
    #[test]
    fn on_demand_is_obtainable_by_price() {
        assert!(obtainable(None, "a3-highgpu-8g", false));      // on-demand: no advice → price decides
        assert!(!obtainable(None, "a3-highgpu-8g", true));      // spot with no answer → not taken
        assert!(obtainable(None, "n1-standard-8", true));       // attached GPUs: the API can't see them
        assert!(!obtainable(Some(0.0), "a3-highgpu-8g", true) && obtainable(Some(0.4), "a3-highgpu-8g", true));
    }

    /// The advice and quota JSON as gcloud prints it (shapes checked live): a renamed field would read
    /// as "—" in every column.
    #[test]
    fn advice_and_quota_outputs_parse() {
        let obtain = r#"{"recommendations":[{"scores":{"estimatedUptime":"600s","obtainability":0.9},"shards":[{"zone":"https://www.googleapis.com/compute/v1/projects/p/zones/us-central1-a"}]}]}"#;
        assert_eq!(obtainability_from(obtain), Some((0.9, "us-central1-a".into(), 600.0)));
        assert!((preemption_from(r#"{"preemptionHistory":[{"preemptionRate":0.07},{"preemptionRate":0.06}]}"#).unwrap() - 0.065).abs() < 1e-9);
        let classic = r#"{"quotas":[{"metric":"NVIDIA_T4_GPUS","limit":8.0,"usage":2.0}]}"#;
        assert_eq!((quota_entry(classic, "NVIDIA_T4_GPUS"), quota_entry(classic, "NVIDIA_L4_GPUS")), (Some((8.0, 2.0)), None));
        // Listed but unreadable is unknown ("—"), never a zero limit ("no quota").
        assert_eq!(quota_entry(r#"{"quotas":[{"metric":"NVIDIA_T4_GPUS"}]}"#, "NVIDIA_T4_GPUS"), None);
        let cloud = r#"{"dimensionsInfos":[{"applicableLocations":["us-central1"],"details":{"value":"128"}}]}"#;
        assert_eq!((cloud_quota_limit(cloud, "us-central1"), cloud_quota_limit(cloud, "us-east4")), (Some(128.0), None));
    }

    /// walk_zones over z1, z2 where each zone gives its scripted answers in turn (the last repeats):
    /// (returned, zones tried, last progress line). No box of the name exists anywhere.
    async fn walk_scripted(answers: &[(&str, bool, &str)]) -> (bool, Vec<String>, String) {
        walk_found(answers, false, &[Some(None)]).await
    }

    /// walk_scripted for a request `resumed` or not, with find's answers in turn (the last repeats):
    /// None = the listing failed ("no network").
    async fn walk_found(answers: &[(&str, bool, &str)], resumed: bool, found: &[Option<Option<&str>>]) -> (bool, Vec<String>, String) {
        let zones = ["z1".to_string(), "z2".to_string()];
        let (tried, last) = (std::sync::Mutex::new(Vec::<String>::new()), std::sync::Mutex::new(String::new()));
        let finds = std::sync::Mutex::new(0usize);
        let progress = |m: String| *last.lock().unwrap() = m;
        let try_zone = |z: &str| {
            let mut t = tried.lock().unwrap();
            t.push(z.to_string());
            let n = t.iter().filter(|x| *x == z).count();
            let mine: Vec<_> = answers.iter().filter(|a| a.0 == z).collect();
            let a = mine[(n - 1).min(mine.len() - 1)];
            std::future::ready((a.1, a.2.to_string()))
        };
        let find = |_: Vec<String>| {
            let mut n = finds.lock().unwrap();
            *n += 1;
            std::future::ready(found[(*n - 1).min(found.len() - 1)].map(|f| f.map(str::to_string)).ok_or_else(|| "no network".to_string()))
        };
        let ok = walk_zones("box", true, &zones, 3, resumed, &AtomicBool::new(false), &progress, Duration::ZERO, try_zone, find).await;
        (ok, tried.into_inner().unwrap(), last.into_inner().unwrap())
    }

    /// A lost connection never makes a second same-named box: the walk looks the name up after the
    /// error, and first of all for a resumed request, and stops when it cannot look.
    #[tokio::test]
    async fn the_zone_walk_looks_before_it_makes_a_twin() {
        const LOST: &str = "ERROR: gcloud crashed (ConnectionError): Max retries exceeded";
        // A resumed request whose box is already there: no create at all.
        let (ok, tried, last) = walk_found(&[("z1", true, ""), ("z2", true, "")], true, &[Some(Some("z2"))]).await;
        assert!(ok && tried.is_empty() && last == "✓ box created in z2");
        // Its look fails: nothing is tried, and the line says why.
        let (ok, tried, last) = walk_found(&[("z1", true, ""), ("z2", true, "")], true, &[None]).await;
        assert!(!ok && tried.is_empty() && last == "✗ box: could not check whether it was already created — no network");
        // A fresh request does not look first: its first look is the one after the lost connection.
        let (ok, tried, last) = walk_found(&[("z1", false, LOST), ("z2", true, "")], false, &[Some(Some("z1"))]).await;
        assert!(ok && tried == ["z1"] && last == "✓ box created in z1");
        // Lost in z1, nothing made: on to z2 as after a stockout.
        let (ok, tried, _) = walk_found(&[("z1", false, LOST), ("z2", true, "")], false, &[Some(None)]).await;
        assert!(ok && tried == ["z1", "z2"]);
        // Lost in z1 and the look fails: stop, z2 never tried.
        let (ok, tried, last) = walk_found(&[("z1", false, LOST), ("z2", true, "")], false, &[None]).await;
        assert!(!ok && tried == ["z1"] && last.starts_with("✗ box: lost contact while creating it in z1"));
    }

    /// The zone walk that buys boxes: a stockout is retried next round, a quota is skipped for good, a
    /// fatal error stops at once, and every reason lands in the last line.
    #[tokio::test]
    async fn the_zone_walk_retries_skips_and_stops() {
        const STOCKOUT: &str = "ZONE_RESOURCE_POOL_EXHAUSTED";
        const QUOTA: &str = "Quota 'PREEMPTIBLE_NVIDIA_H100_GPUS' exceeded. Limit: 0.0 in region r.";
        // z1 stocks out, then lands in round 2; z2's quota is not tried again.
        let (ok, tried, last) = walk_scripted(&[("z1", false, STOCKOUT), ("z1", true, ""), ("z2", false, QUOTA)]).await;
        assert!(ok);
        assert_eq!(tried, ["z1", "z2", "z1"]);
        assert_eq!(last, "✓ box created in z1");
        // A fatal error stops before the next zone.
        let (ok, tried, last) = walk_scripted(&[("z1", false, "Required 'compute.instances.create' permission for 'projects/p'"), ("z2", true, "")]).await;
        assert!(!ok && tried == ["z1"] && last.starts_with("✗ box: Required"));
        // Every zone skipped: one pass, each reason in the last line.
        let (ok, tried, last) = walk_scripted(&[("z1", false, QUOTA), ("z2", false, QUOTA)]).await;
        assert!(!ok && tried == ["z1", "z2"]);
        assert_eq!(last, format!("✗ box: no zone worked — z1, z2: {QUOTA}"));
    }

    #[test]
    fn quota_metric_and_family() {
        assert_eq!(quota_metric("nvidia-a100-80gb", false).unwrap(), "NVIDIA_A100_80GB_GPUS");
        assert_eq!(quota_metric("nvidia-a100-80gb", true).unwrap(), "PREEMPTIBLE_NVIDIA_A100_80GB_GPUS");
        assert_eq!(quota_metric("nvidia-tesla-a100", false).unwrap(), "NVIDIA_A100_GPUS"); // "tesla-" dropped
        assert_eq!(quota_metric("", false), None);
        // newer families route through the Cloud Quotas map, not the classic metric
        assert_eq!(cloud_quotas_family("nvidia-h100-mega-80gb"), Some("H100-MEGA"));
        assert_eq!(cloud_quotas_family("nvidia-gb200"), None); // no per-region entry → "—"
    }

    #[test]
    fn gcloud_reason_keeps_detail_bullet() {
        // The real cause lives on the "- …" line, not gcloud's header — keep both.
        let err = "ERROR: (gcloud.compute.instances.create) Could not fetch resource:\n \
                   - Quota 'PREEMPTIBLE_NVIDIA_H100_MEGA_GPUS' exceeded. Limit: 0.0 in region us-central1.";
        let r = gcloud_reason(err);
        assert!(r.contains("Could not fetch resource"));
        assert!(r.contains("Quota") && r.contains("exceeded"), "detail line dropped: {r}");
        // empty stderr → generic
        assert_eq!(gcloud_reason(""), "create failed");
    }

    #[test]
    fn meta_omits_unset_deployment_bits() {
        let mut cfg = ProvCfg {
            startup: String::new(),
            extra: String::new(),
            ..sample_cfg()
        };
        assert_eq!(build_meta(&cfg, false), "install-nvidia-driver=True,enable-oslogin=TRUE");
        assert_eq!(build_meta(&cfg, true), "enable-oslogin=TRUE");
        (cfg.gpu_driver, cfg.os_login) = (false, false);
        assert_eq!(build_meta(&cfg, false), "enable-oslogin=FALSE");
    }

    #[test]
    fn net_flags() {
        let mut cfg = sample_cfg();
        assert_eq!(build_net(&cfg, "us-east4-b"), ["--network=default"]); // unset = what was hardcoded
        cfg.subnet = "gpu-sub".into();
        cfg.labels = "team=ml,\n env=dev".into(); // a hand-edit's newline, as the selfcheck
        cfg.tags = " allow-ssh ,".into();
        cfg.external_ip = false;
        assert_eq!(
            build_net(&cfg, "us-east4-b"),
            ["--subnet=gpu-sub", "--no-address", "--labels=team=ml,env=dev", "--tags=allow-ssh"]
        );
        cfg.subnet_project = "host-proj".into(); // shared VPC: full path, the subnet names its network
        assert_eq!(build_net(&cfg, "us-east4-b")[0], "--subnet=projects/host-proj/regions/us-east4/subnetworks/gpu-sub");
        assert!(!build_net(&cfg, "us-east4-b").iter().any(|a| a.starts_with("--network")));
        (cfg.subnet, cfg.subnet_project) = ("gpu-{region}".into(), String::new()); // a subnet per region
        assert_eq!(build_net(&cfg, "us-east4-b")[0], "--subnet=gpu-us-east4");
        // The boot-disk type setting replaces pd-ssd only; Hyperdisk families keep Hyperdisk. As the selfcheck.
        assert_eq!(build_disk_type(&cfg, "a3-highgpu-8g"), "pd-ssd");
        cfg.disk_type = "pd-balanced".into();
        assert_eq!((build_disk_type(&cfg, "a3-highgpu-8g"), build_disk_type(&cfg, "g4-standard-48")),
                   ("pd-balanced".into(), "hyperdisk-balanced".into()));
    }

    /// The extra create flags (an org policy's --shielded-secure-boot) reach the command, right after the
    /// metadata. Same fixture as the Swift selfcheck.
    #[test]
    fn create_flags_reach_the_command() {
        let cfg = ProvCfg { create_flags: " --shielded-secure-boot ".into(), ..sample_cfg() };
        let a = create_args("x", crate::config::provision_gpu("H100").unwrap(), 8, true, "us-east4-b", 100, &cfg);
        let m = a.iter().position(|x| x == "--metadata").unwrap();
        assert_eq!(a[m + 2], "--shielded-secure-boot");
        // …but none that reads a local file or moves the create to another identity, project or zone: a
        // teammate's file can set the key unseen. Same fixture as the Swift selfcheck.
        assert_eq!(create_flags(" --shielded-secure-boot --reservation-affinity=any "),
                   Ok(vec!["--shielded-secure-boot".to_string(), "--reservation-affinity=any".to_string()]));
        assert_eq!(create_flags("--metadata-from-file=k=/x"), Err("✗ createFlags: --metadata-from-file is not allowed".to_string()));
        for f in ["--flags-file=f.yaml", "--node-affinity-file=n.json", "--account=bob@example.com", "--project=p", "--zone",
                  "--impersonate-service-account=sa@example.com", "-q", "--Zone=x", "k=/x"] {
            assert!(create_flags(f).is_err(), "{f}");
        }
    }

    #[test]
    fn classify_create_errors() {
        let hdr = "ERROR: (gcloud.compute.instances.create) Could not fetch resource:\n - ";
        let c = |m: &str| classify(&format!("{hdr}{m}"));
        // out of capacity → retried
        assert_eq!(c("The zone 'projects/p/zones/us-central1-a' does not have enough resources available to fulfill the request."), Fail::Stockout);
        // nebius::create's own errors end only the Nebius regions' part of a walk; its capacity one is retried.
        assert_eq!(c("rpc error: code = ResourceExhausted desc = Not enough resources"), Fail::Stockout);
        assert_eq!(c("Nebius project not found in region eu-west1: add eu-west1=<project id> to nebiusProjects"), Fail::Skip);
        assert_eq!(c("8×B300 not available in region eu-north1"), Fail::Skip);
        assert_eq!(c(crate::nebius::NO_KEY), Fail::Skip);
        assert_eq!(c("nebius CLI not installed"), Fail::Skip);
        assert_eq!(c("GCPilot creates Nebius boxes as spot only"), Fail::Skip);
        assert_eq!(c("ZONE_RESOURCE_POOL_EXHAUSTED"), Fail::Stockout);
        // a dropped connection (the Mac slept, the Wi-Fi went) is retried too, never a dead zone
        assert_eq!(classify("ERROR: gcloud crashed (ConnectionError): HTTPSConnectionPool(host='compute.googleapis.com', port=443): Max retries exceeded"), Fail::Transient);
        assert_eq!(c("operation timed out"), Fail::Transient);
        // The three patterns a comment once hid.
        assert_eq!(c("A g2-standard-4 VM instance with 1 nvidia-l4 accelerator(s) is currently unavailable in the us-central1-a zone."), Fail::Stockout);
        assert_eq!(c("There is no resource availability in this zone right now."), Fail::Stockout);
        assert_eq!(c("STOCKOUT"), Fail::Stockout);
        assert_eq!(c(NEBIUS_NO_CAP), Fail::Skip);
        // another zone may work → next zone
        assert_eq!(c("Quota 'PREEMPTIBLE_NVIDIA_H100_GPUS' exceeded. Limit: 0.0 in region us-central1."), Fail::Skip);
        assert_eq!(c("The resource 'projects/p/zones/us-central1-a/disks/x' already exists"), Fail::Skip);
        assert_eq!(c("Location ZONE:asia-east1-a violates constraint constraints/gcp.resourceLocations on the resource projects/p/zones/asia-east1-a/instances/x."), Fail::Skip);
        assert_eq!(c("Constraint constraints/compute.restrictSharedVpcSubnetworks violated for project p."), Fail::Skip);
        assert_eq!(c("Invalid value for field 'resource.machineType': 'zones/us-west1-a/machineTypes/a3-highgpu-8g'. Machine type with name 'a3-highgpu-8g' does not exist in zone 'us-west1-a'."), Fail::Skip);
        assert_eq!(c("The resource 'projects/p/zones/us-west1-a/acceleratorTypes/nvidia-h100-80gb' was not found"), Fail::Skip);
        assert_eq!(c("The resource 'projects/host/regions/europe-west4/subnetworks/gpu-sub' was not found"), Fail::Skip);
        assert_eq!(c("Permission denied on 'locations/us-east5-a' (or it may not exist)."), Fail::Skip);
        assert_eq!(c("something new and unrecognized"), Fail::Skip);
        // no zone can fix it → stop
        assert_eq!(c("The resource 'projects/p/global/images/family/my-image' was not found"), Fail::Fatal);
        assert_eq!(c("The resource 'projects/p/global/images/x' is not available"), Fail::Fatal);
        assert_eq!(c("Invalid value for field 'resource.labels': ''. Label value 'Team' violates format constraints."), Fail::Fatal);
        assert_eq!(c("Required 'compute.instances.create' permission for 'projects/p/zones/us-central1-a/instances/x'"), Fail::Fatal);
        assert_eq!(c("Compute Engine API has not been used in project 123 before or it is disabled."), Fail::Fatal);
        assert_eq!(c("The resource 'projects/p/zones/us-central1-a/instances/x' already exists"), Fail::Fatal);
        assert_eq!(c("Quota 'GPUS_ALL_REGIONS' exceeded. Limit: 0.0 globally."), Fail::Fatal);
        assert_eq!(c("Constraint constraints/compute.vmExternalIpAccess violated for project p. Add instance projects/p/zones/us-central1-a/instances/x to the constraint to use external IP with it."), Fail::Fatal);
        assert_eq!(classify("ERROR: (gcloud.compute.instances.create) argument --labels: Bad syntax for dict arg"), Fail::Fatal);
        assert_eq!(classify("gcloud not found"), Fail::Fatal);
        let r = zone_report(&[("a-1".into(), "quota".into()), ("b-1".into(), "policy".into()), ("a-2".into(), "quota".into())]);
        assert_eq!(r, "a-1, a-2: quota; b-1: policy");
    }
}
