//! Nebius AI Cloud beside GCP, for the regions of the nebiusProjects setting (a Nebius project lives in
//! one region): spot prices from Nebius's public price API, and the boxes listed, created and deleted
//! through the `nebius` CLI, as the GCP side runs gcloud. A Nebius region reads "nebius:<region>"
//! wherever a GCP region or zone would (price tables, rows, a request's walk): both clouds have a
//! us-central1. Ports Nebius.swift.
// shortcut: sign-in and list ran against a Nebius account (2026-12-09); create, delete and SSH follow
// docs.nebius.com and github.com/nebius/api and have not run on a real box yet; check each on the first one.

use crate::model::{AppError, GceBox};
use serde_json::{json, Value};
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub const PREFIX: &str = "nebius:";

/// (GPU type, Nebius platform, preset per GPU count), from docs.nebius.com/compute/virtual-machines/types
/// (2026-12-03). A platform also covers its regional variant (gpu-b200-sxm-a, gpu-rtx6000-a).
const PLATFORMS: &[(&str, &str, &[(i64, &str)])] = &[
    ("H100", "gpu-h100-sxm", &[(1, "1gpu-16vcpu-200gb"), (8, "8gpu-128vcpu-1600gb")]),
    ("H200", "gpu-h200-sxm", &[(1, "1gpu-16vcpu-200gb"), (8, "8gpu-128vcpu-1600gb")]),
    ("B200", "gpu-b200-sxm", &[(1, "1gpu-20vcpu-224gb"), (8, "8gpu-160vcpu-1792gb")]),
    ("B300", "gpu-b300-sxm", &[(1, "1gpu-24vcpu-346gb"), (8, "8gpu-192vcpu-2768gb")]),
    ("RTX-PRO-6000", "gpu-rtx6000", &[(1, "1gpu-24vcpu-218gb"), (8, "8gpu-192vcpu-1744gb")]),
];

/// The Nebius GPU image every GPU platform takes (docs.nebius.com/compute/storage/boot-disk-images).
const IMAGE_FAMILY: &str = "ubuntu24.04-cuda13.0";

/// The region of a "nebius:<region>" name; None for a GCP region or zone.
pub fn region(r: &str) -> Option<&str> {
    r.strip_prefix(PREFIX)
}

/// The GPU counts Nebius offers `gpu` in (the Add-machine Count picker adds them to GCP's).
pub fn counts(gpu: &str) -> Vec<i64> {
    PLATFORMS.iter().filter(|p| p.0 == gpu).flat_map(|p| p.2.iter().map(|c| c.0)).collect()
}

/// One Nebius SKU's spot price in $ per GPU-hour: now, and the mean of the last 7 days' hourly points.
#[derive(Clone, Debug, PartialEq)]
pub struct Spot {
    pub platform: String,
    pub region: String,
    pub now: f64,
    pub avg: f64,
}

static PRICES: Mutex<Option<(Vec<Spot>, Instant)>> = Mutex::new(None);

/// A list-series reply → one Spot per SKU. Its last hourly point is the current price (the running
/// hour's bucket: it equalled /spot-price for all 13 SKUs on 2026-12-03), so one call gives both.
fn parse_series(v: &Value) -> Vec<Spot> {
    let items = v["items"].as_array().into_iter().flatten();
    items
        .filter_map(|it| {
            let pts: Vec<f64> = it["points"].as_array()?.iter().filter_map(|p| p["value"].as_str()?.parse().ok()).collect();
            Some(Spot {
                platform: it["computeInstance"]["platform"].as_str()?.to_string(),
                region: it["region"].as_str()?.to_string(),
                now: *pts.last()?,
                avg: pts.iter().sum::<f64>() / pts.len() as f64,
            })
        })
        .collect()
}

/// Nebius's spot prices (public, no login), fetched again after 15 min; a failed fetch keeps the last.
pub async fn spot_prices() -> Vec<Spot> {
    if let Some((v, at)) = PRICES.lock().unwrap().as_ref() {
        if at.elapsed() < Duration::from_secs(900) {
            return v.clone();
        }
    }
    let start = (chrono::Utc::now() - chrono::TimeDelta::days(7)).format("%Y-%m-%dT%H:00:00Z");
    let url = format!(
        "https://api.nebius.cloud/billing/v1alpha1/spot-price/list-series?filters.startTime={start}\
         &aggregation.granularity=GRANULARITY_HOUR_1&aggregation.method=METHOD_LAST_PRICE"
    );
    // The API answers 403 to some default User-Agents (Python's); it takes this one.
    let req = crate::gcp::http().get(url).header("User-Agent", format!("GCPilot/{}", crate::config::VERSION));
    let got = match req.send().await {
        Ok(r) if r.status().is_success() => r.json::<Value>().await.ok().map(|v| parse_series(&v)),
        _ => None,
    };
    let mut p = PRICES.lock().unwrap();
    if let Some(s) = got.filter(|s| !s.is_empty()) {
        *p = Some((s, Instant::now()));
    }
    p.as_ref().map(|x| x.0.clone()).unwrap_or_default()
}

fn cached() -> Vec<Spot> {
    PRICES.lock().unwrap().as_ref().map(|x| x.0.clone()).unwrap_or_default()
}

/// $/hr of a spot box of `gpus` GPUs on `platform` in "nebius:<region>", at the last fetched price
/// (client::price, which is synchronous). None on-demand: Nebius publishes no on-demand price API.
// shortcut: Nebius prices spot per GPU-hour; whether that covers the box's vCPUs and RAM is unchecked.
pub fn hourly(platform: &str, region: &str, spot: bool, gpus: i64) -> Option<f64> {
    let r = self::region(region).filter(|_| spot)?;
    cached().into_iter().find(|s| s.platform == platform && s.region == r).map(|s| s.now * gpus as f64)
}

/// The spot price of `count` of `gpu` in each region of `projects` (region, project) in Area `scope`:
/// ("nebius:<region>", $/hr now, $/hr 7-day average). Empty for a GPU or count Nebius doesn't offer.
pub async fn quote(gpu: &str, count: i64, scope: &str, projects: &[(String, String)]) -> Vec<(String, f64, f64)> {
    let Some(p) = PLATFORMS.iter().find(|p| p.0 == gpu && p.2.iter().any(|c| c.0 == count)) else { return vec![] };
    if projects.is_empty() {
        return vec![]; // no Nebius set up: no call to Nebius either
    }
    // Nebius's eu- and uk- regions are the Europe area, as GCP's europe- ones.
    let area = |r: &str| if r.starts_with("eu-") || r.starts_with("uk-") { format!("europe-{r}") } else { r.to_string() };
    let n = count as f64;
    spot_prices()
        .await
        .into_iter()
        .filter(|s| s.platform.starts_with(p.1) && projects.iter().any(|x| x.0 == s.region))
        .filter(|s| crate::config::in_scope(scope, &area(&s.region)))
        .map(|s| (format!("{PREFIX}{}", s.region), s.now * n, s.avg * n))
        .collect()
}

/// A create or delete still running after an hour is waiting on something (a login), not on Nebius.
const WEDGED: u64 = 3600;

/// What the CLI prints when it needs a new sign-in (none was made, or the last one expired). It then
/// waits for that sign-in up to --auth-timeout, 15 min by default.
const SIGN_IN_PROMPT: &str = "To complete the authentication process";
/// What the CLI prints when it has no profile yet (exit 4): "To configure nebius, run: $ nebius profile create".
const NO_PROFILE: &str = "nebius profile create";
/// How long the token check waits for a sign-in: signed out, it fails after exactly this.
const TOKEN_WAIT: &str = "3s";
/// The error a signed-out (or never set up) CLI reads as; app.js offers the sign-in on it.
pub const SIGN_IN_NEEDED: &str = "Nebius sign-in needed — click the status pill to sign in";

/// The program that runs the nebius CLI, and the words before the CLI's own. Nebius publishes no
/// Windows build (its install.sh knows linux and darwin), so on Windows the Linux CLI runs in WSL.
async fn program() -> Result<(String, Vec<String>), String> {
    #[cfg(not(windows))]
    {
        crate::auth::tool_find(&["nebius"]).map(|exe| (exe, vec![])).ok_or_else(|| "nebius CLI not installed".to_string())
    }
    #[cfg(windows)]
    {
        in_wsl().await
    }
}

/// Where the Nebius installer (~/.nebius/bin) and packages put the CLI. `wsl -e` runs a program with no
/// shell, so no profile has put it on PATH. No double quote in it: wsl.exe gets it as one argument.
#[cfg(any(windows, test))] // test: type-checked on every machine, run only on Windows
const FIND_IN_WSL: &str = "for p in $HOME/.nebius/bin/nebius /usr/local/bin/nebius /usr/bin/nebius; do [ -x $p ] && echo $p && exit 0; done; echo none";

/// `wsl.exe -e <the CLI's path in WSL>`. The path is kept once found; a CLI not found yet is looked for
/// again on the next call, so one installed meanwhile is picked up.
#[cfg(any(windows, test))]
#[cfg_attr(not(windows), allow(dead_code))]
async fn in_wsl() -> Result<(String, Vec<String>), String> {
    static PATH: Mutex<Option<String>> = Mutex::new(None);
    const NO_WSL: &str = "Nebius on Windows runs in WSL: run wsl --install in PowerShell, then install the nebius CLI in WSL";
    let wsl = crate::auth::tool_find(&["wsl.exe"]).ok_or_else(|| NO_WSL.to_string())?;
    let known = PATH.lock().unwrap().clone();
    let path = match known {
        Some(p) => p,
        None => match crate::auth::run(&wsl, &["-e", "sh", "-c", FIND_IN_WSL], Some(60)).await {
            (0, out, _) if out.trim() == "none" => {
                // The page, not the installer's URL: a banner breaks that long URL inside a word.
                return Err("nebius CLI not installed in WSL: in WSL, run the installer from docs.nebius.com/cli/install".into())
            }
            (0, out, _) if out.trim().starts_with('/') => {
                *PATH.lock().unwrap() = Some(out.trim().to_string());
                out.trim().to_string()
            }
            (_, out, err) => return Err(format!("{NO_WSL} ({})", cli_error(&(err + &out)))),
        },
    };
    Ok((wsl, vec!["-e".into(), path]))
}

/// Run the nebius CLI (never opening a browser to log in), killed after `secs`: its stdout, or its
/// error. As run_gcloud. A token check comes first: signed out, every call would wait for the sign-in
/// until killed, the list holding up each refresh by its 60 s.
async fn cli(args: &[&str], secs: u64) -> Result<String, String> {
    let (exe, pre) = program().await?;
    run(&exe, &pre, &["iam", "get-access-token", "--auth-timeout", TOKEN_WAIT], 30).await?; // the token itself is dropped
    run(&exe, &pre, args, secs).await
}

/// `pre`, then `args`, then --no-browser: the CLI prints its sign-in link instead of opening a browser.
fn argv<'a>(pre: &'a [String], args: &[&'a str]) -> Vec<&'a str> {
    pre.iter().map(String::as_str).chain(args.iter().copied()).chain(["--no-browser"]).collect()
}

async fn run(exe: &str, pre: &[String], args: &[&str], secs: u64) -> Result<String, String> {
    match crate::auth::run(exe, &argv(pre, args), Some(secs)).await {
        (0, out, _) => Ok(out),
        (_, _, err) => Err(cli_error(&err)),
    }
}

/// The CLI's error as GCPilot shows it: its first 240 characters, or that a sign-in is needed.
fn cli_error(err: &str) -> String {
    let err = err.replace('\0', ""); // wsl.exe writes its own messages in UTF-16
    if err.contains(SIGN_IN_PROMPT) || err.contains(NO_PROFILE) {
        return SIGN_IN_NEEDED.into();
    }
    err.trim().chars().take(240).collect()
}

/// The sign-in page's link on a line of the CLI's output. Only a Nebius sign-in page is ever opened.
fn sign_in_link(line: &str) -> Option<&str> {
    let i = line.find("https://auth.nebius.com/")?;
    line[i..].split_whitespace().next()
}

/// Sign in to Nebius: the CLI's own browser sign-in, its link handed to `open`. A machine with no
/// Nebius profile gets one first, signing in through auth.nebius.com as `nebius profile create`
/// offers. The CLI then waits for the browser's answer on 127.0.0.1 (in WSL, reached through WSL's
/// localhost forwarding), up to 10 min. Ok once it holds a token.
pub async fn sign_in(open: impl Fn(&str)) -> Result<(), String> {
    use std::process::Stdio;
    use tokio::io::AsyncBufReadExt;
    let (exe, pre) = program().await?;
    let (rc, _, err) = crate::auth::run(&exe, &argv(&pre, &["iam", "get-access-token", "--auth-timeout", TOKEN_WAIT]), Some(30)).await;
    if rc == 0 {
        return Ok(()); // signed in already
    }
    if err.contains(NO_PROFILE) {
        let new = ["profile", "create", "default", "--endpoint", "api.nebius.cloud", "--federation-endpoint", "auth.nebius.com", "--skip-auth"];
        let (rc, _, err) = crate::auth::run(&exe, &argv(&pre, &new), Some(60)).await;
        if rc != 0 {
            return Err(format!("no Nebius profile, and making one failed: {}", cli_error(&err)));
        }
    }
    let mut cmd = tokio::process::Command::new(&exe);
    // stdout (the token) is never read; stderr carries the link.
    cmd.args(argv(&pre, &["iam", "get-access-token", "--auth-timeout", "10m"]))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    crate::auth::apply_tool_env(&mut cmd);
    let mut child = cmd.spawn().map_err(|e| e.to_string())?;
    let mut lines = tokio::io::BufReader::new(child.stderr.take().ok_or("no stderr")?).lines();
    let watch = async {
        let (mut opened, mut rest) = (false, String::new());
        while let Ok(Some(line)) = lines.next_line().await {
            match sign_in_link(&line) {
                Some(url) if !opened => {
                    open(url);
                    opened = true;
                }
                _ => rest.push_str(&format!("{line}\n")),
            }
        }
        (child.wait().await.ok().is_some_and(|s| s.success()), opened, rest)
    };
    match tokio::time::timeout(Duration::from_secs(660), watch).await {
        Ok((true, _, _)) => Ok(()),
        Ok((false, false, rest)) => Err(cli_error(&rest)),
        Ok((false, true, rest)) => Err(format!("not finished in the browser: {}", cli_error(&rest))),
        Err(_) => Err("not finished in the browser within 10 min".into()),
    }
}

/// The running boxes of Nebius project `project`, which is in `region`.
pub async fn list(project: &str, region: &str) -> crate::model::Result<Vec<GceBox>> {
    let out = cli(&["compute", "instance", "list", "--parent-id", project, "--all", "--format", "json"], 60).await.map_err(AppError)?;
    let v: Value = serde_json::from_str(&out).map_err(|_| AppError("unreadable nebius instance list".into()))?;
    Ok(boxes(&v, project, region, chrono::Utc::now().timestamp()))
}

/// `nebius compute instance list --format json` (snake_case, as the docs' jq paths) → its RUNNING
/// instances. A preempted spot box stops, so it leaves the rows as a preempted GCP box does.
fn boxes(v: &Value, project: &str, region: &str, now: i64) -> Vec<GceBox> {
    let items = v["items"].as_array().into_iter().flatten();
    items
        .filter(|i| i["status"]["state"] == "RUNNING")
        .filter_map(|i| {
            let platform = i["spec"]["resources"]["platform"].as_str()?;
            let preset = i["spec"]["resources"]["preset"].as_str().unwrap_or_default();
            let created = i["metadata"]["created_at"].as_str().and_then(|t| chrono::DateTime::parse_from_rfc3339(t).ok());
            let ip = i["status"]["network_interfaces"][0]["public_ip_address"]["address"].as_str().unwrap_or_default();
            Some(GceBox {
                id: i["metadata"]["id"].as_str()?.to_string(),
                name: i["metadata"]["name"].as_str()?.to_string(),
                mt: platform.to_string(),
                region: format!("{PREFIX}{region}"),
                zone: format!("{PREFIX}{region}"),
                project: project.to_string(),
                ip: ip.split('/').next().unwrap_or_default().to_string(), // "203.0.113.7/32"
                spot: i["spec"]["preemptible"].is_object(),
                gpus: preset.split_once("gpu-").and_then(|(n, _)| n.parse().ok()).unwrap_or(0),
                accel: PLATFORMS.iter().find(|p| platform.starts_with(p.1)).map_or(platform, |p| p.0).to_string(),
                age: created.map_or(0.0, |c| (now - c.timestamp()).max(0) as f64),
                dws: false,
                capped: false,
            })
        })
        .collect()
}

/// Whether project `project` holds a box named `name`, in any state: Err(why) when the list failed.
pub async fn exists(project: &str, name: &str) -> Result<bool, String> {
    let out = cli(&["compute", "instance", "list", "--parent-id", project, "--all", "--format", "json"], 60).await?;
    let v: Value = serde_json::from_str(&out).map_err(|_| "unreadable nebius instance list".to_string())?;
    Ok(v["items"].as_array().into_iter().flatten().any(|i| i["metadata"]["name"] == name))
}

/// Delete Nebius box `id`, with the boot disk create made for it: (ok, message), as provisioning::close.
pub async fn close(id: &str) -> (bool, String) {
    match cli(&["compute", "instance", "delete", "--id", id], WEDGED).await {
        Ok(out) => (true, out),
        Err(e) => (false, e),
    }
}

/// The user a box gets and ssh logs in as: the local login name as Ubuntu takes it, else gcpilot
/// (Nebius refuses root and admin).
pub fn user() -> String {
    let u = crate::settings::gce_chars(&std::env::var("USER").or_else(|_| std::env::var("USERNAME")).unwrap_or_default());
    if u.starts_with(|c: char| c.is_ascii_lowercase()) && u != "root" && u != "admin" { u } else { "gcpilot".into() }
}

/// ssh argv to box `id` at `ip`. Nebius hands public IPs on to other boxes, so the host key is kept
/// under the box's id. None unless `ip` is an IPv4 address and `id` letters, digits and dashes: both
/// come from the listing, and reach a terminal line.
pub fn ssh_argv(id: &str, ip: &str) -> Option<Vec<String>> {
    ip.parse::<std::net::Ipv4Addr>().ok()?;
    (!id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')).then_some(())?;
    let mut words: Vec<String> =
        ["ssh", "-o", &format!("HostKeyAlias=nebius-{id}"), "-o", "StrictHostKeyChecking=accept-new", "-l", &user()].map(String::from).to_vec();
    // ssh tries the id_* keys on its own; gcloud's key it must be told.
    if let Some((path, _)) = ssh_key().filter(|k| k.0.ends_with("google_compute_engine")) {
        words.extend(["-i".to_string(), path.to_string_lossy().into_owned()]);
    }
    words.push(ip.to_string());
    Some(words)
}

/// The CreateInstanceRequest for a spot box (the CLI takes it whole, as JSON): a boot disk made with
/// the box and deleted with it, a public IP, and `key` for `user` (cloud-init). Spot boxes take
/// recovery FAIL and stop on preemption (docs.nebius.com/compute/virtual-machines/preemptible). No
/// subnet: Nebius takes the region's default one and makes it when missing (docs.nebius.com/vpc/overview),
/// and a new account has none.
fn create_request(project: &str, name: &str, platform: &str, preset: &str, boot_gb: i64, user: &str, key: &str) -> Value {
    // JSON strings are YAML strings: no name or key text can break out of its place.
    let user_data = format!(
        "#cloud-config\nusers:\n  - name: {}\n    sudo: ALL=(ALL) NOPASSWD:ALL\n    shell: /bin/bash\n    ssh_authorized_keys: [{}]\n",
        json!(user),
        json!(key)
    );
    json!({
        "metadata": { "parent_id": project, "name": name },
        "spec": {
            "resources": { "platform": platform, "preset": preset },
            "boot_disk": {
                "attach_mode": "READ_WRITE",
                "managed_disk": {
                    "name": format!("{name}-boot"),
                    "spec": { "type": "NETWORK_SSD", "size_gibibytes": boot_gb, "source_image_family": { "image_family": IMAGE_FAMILY } },
                },
            },
            "network_interfaces": [{ "name": "eth0", "ip_address": {}, "public_ip_address": {} }],
            "cloud_init_user_data": user_data,
            "recovery_policy": "FAIL",
            "preemptible": { "on_preemption": "STOP" },
            "follows_spot_price": {},
        },
    })
}

/// Your SSH key, the one create puts on the box: (its private key's file, its public key as one line).
fn ssh_key() -> Option<(std::path::PathBuf, String)> {
    key_in(&crate::settings::home().join(".ssh"))
}

/// The first key in `dir` with a one-line .pub: id_ed25519, id_ecdsa and id_rsa, which ssh tries on
/// its own, else gcloud's google_compute_engine (a gcloud user often has no other), which ssh_argv
/// names with -i.
fn key_in(dir: &std::path::Path) -> Option<(std::path::PathBuf, String)> {
    ["id_ed25519", "id_ecdsa", "id_rsa", "google_compute_engine"].iter().find_map(|f| {
        let k = std::fs::read_to_string(dir.join(format!("{f}.pub"))).ok()?.trim().to_string();
        (!k.is_empty() && !k.contains('\n')).then(|| (dir.join(f), k))
    })
}

pub const NO_KEY: &str = "no SSH public key in ~/.ssh (id_ed25519.pub, id_ecdsa.pub, id_rsa.pub or google_compute_engine.pub)";

/// Create spot box `name` (`count` of GPU type `gpu`, a `boot_gb` GB boot disk) in "nebius:<region>",
/// in that region's project of `projects`: (ok, error), as one zone of provisioning's walk.
pub async fn create(name: &str, gpu: &str, count: i64, spot: bool, region: &str, boot_gb: i64, projects: &[(String, String)]) -> (bool, String) {
    let r = self::region(region).unwrap_or(region);
    let Some(project) = projects.iter().find(|p| p.0 == r).map(|p| p.1.clone()) else {
        return (false, format!("Nebius project not found in region {r}: add {r}=<project id> to nebiusProjects"));
    };
    if !spot {
        return (false, "GCPilot creates Nebius boxes as spot only".into()); // no on-demand prices to show
    }
    // The platform the region sells this GPU on (gpu-b200-sxm-a in me-west1), and its preset for `count`.
    let platform = PLATFORMS.iter().filter(|p| p.0 == gpu).find_map(|p| {
        let s = cached().into_iter().find(|s| s.region == r && s.platform.starts_with(p.1))?;
        Some((s.platform, p.2.iter().find(|c| c.0 == count)?.1))
    });
    let Some((platform, preset)) = platform else { return (false, format!("{count}×{gpu} not available in region {r}")) };
    let Some((_, key)) = ssh_key() else { return (false, NO_KEY.into()) };
    let req = create_request(&project, name, &platform, preset, boot_gb, &user(), &key);
    match cli(&["compute", "instance", "create", &req.to_string()], WEDGED).await {
        Ok(_) => (true, String::new()),
        Err(e) => (false, e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A list-series reply's shape (api.nebius.cloud, 2026-12-03), two SKUs cut to three points each.
    fn series() -> Value {
        let sku = |plat: &str, region: &str, vals: [&str; 3]| {
            json!({ "skuId": "sku-x", "region": region, "computeInstance": { "platform": plat }, "currency": "usd",
                    "unitTitle": "GPU hour", "points": vals.map(|v| json!({ "timestamp": "2026-12-03T09:00:00Z", "value": v })) })
        };
        json!({ "items": [sku("gpu-b300-sxm", "uk-south1", ["2.4", "3", "0.99"]), sku("gpu-b200-sxm-a", "me-west1", ["1", "2", "3"])] })
    }

    #[test]
    fn an_expired_sign_in_reads_as_sign_in_needed() {
        // The CLI's stderr when signed out (0.12.316, 2026-12-09), the link cut.
        let err = "To complete the authentication process, open the following link in your browser: https://auth.nebius.com/oauth2/authorize?client_id=nebius-cli\nError: get auth data on the client: get from wrapped tokener: authorize: get code: context deadline exceeded\n";
        assert_eq!(cli_error(err), SIGN_IN_NEEDED);
        // With no profile yet (0.12.318, 2026-12-10, exit 4): the same sign-in makes one.
        let none = "Error: missing configuration: open /root/.nebius/config.yaml: no such file or directory\nTo configure nebius, run:\n\t$ nebius profile create\n";
        assert_eq!(cli_error(none), SIGN_IN_NEEDED);
        // app.js offers the sign-in on this text.
        assert!(include_str!("../../src/app.js").contains(&format!("e.includes(\"{}\")", SIGN_IN_NEEDED.split(" —").next().unwrap())));
        assert_eq!(cli_error("  Error: not found\n"), "Error: not found");
        assert_eq!(cli_error(&"x".repeat(300)).len(), 240);
        // wsl.exe's own messages come in UTF-16: read as UTF-8, a NUL follows every letter.
        assert_eq!(cli_error("W\0S\0L\0 \0o\0f\0f\0"), "WSL off");
    }

    /// The sign-in line as the CLI prints it (0.12.318, 2026-12-10, state and challenge cut): the link
    /// alone, and nothing from a line without a Nebius sign-in page.
    #[test]
    fn the_sign_in_link_is_read_from_the_cli_line() {
        let line = "To complete the authentication process, open the following link in your browser: https://auth.nebius.com/oauth2/authorize?client_id=nebius-cli&code_challenge=X&code_challenge_method=S256&redirect_uri=http%3A%2F%2F127.0.0.1%3A53118&response_type=code&scope=openid&state=X";
        assert_eq!(sign_in_link(line), Some("https://auth.nebius.com/oauth2/authorize?client_id=nebius-cli&code_challenge=X&code_challenge_method=S256&redirect_uri=http%3A%2F%2F127.0.0.1%3A53118&response_type=code&scope=openid&state=X"));
        assert_eq!(sign_in_link("open https://evil.example/login now"), None);
        let pre = vec!["-e".to_string(), "/root/.nebius/bin/nebius".to_string()];
        assert_eq!(argv(&pre, &["iam", "whoami"]), ["-e", "/root/.nebius/bin/nebius", "iam", "whoami", "--no-browser"]);
        assert_eq!(argv(&[], &["iam", "whoami"]), ["iam", "whoami", "--no-browser"]);
    }

    #[test]
    fn the_series_gives_now_and_the_average() {
        let s = parse_series(&series());
        assert_eq!(s.len(), 2);
        assert_eq!((s[0].platform.as_str(), s[0].region.as_str(), s[0].now), ("gpu-b300-sxm", "uk-south1", 0.99));
        assert!((s[0].avg - 6.39 / 3.0).abs() < 1e-9);
        assert_eq!((s[1].now, s[1].avg), (3.0, 2.0));
        assert!(parse_series(&json!({ "items": [{ "points": [] }] })).is_empty());
    }

    #[tokio::test]
    async fn quotes_price_the_box_in_your_regions_only() {
        *PRICES.lock().unwrap() = Some((parse_series(&series()), Instant::now()));
        let p = |r: &str| (r.to_string(), "project-x".to_string());
        // A regional variant counts; a count Nebius doesn't sell, a region without a project and an Area don't.
        assert_eq!(quote("B200", 8, "All areas", &[p("me-west1")]).await, vec![("nebius:me-west1".into(), 24.0, 16.0)]);
        assert!(quote("B200", 4, "All areas", &[p("me-west1")]).await.is_empty());
        assert!(quote("B300", 8, "All areas", &[p("me-west1")]).await.is_empty());
        assert!(quote("B300", 8, "US only", &[p("uk-south1")]).await.is_empty());
        assert_eq!(quote("B300", 1, "Europe", &[p("uk-south1")]).await.len(), 1);
        assert!(quote("B300", 1, "All areas", &[]).await.is_empty());
        assert_eq!(hourly("gpu-b300-sxm", "nebius:uk-south1", true, 8), Some(7.92));
        assert_eq!(hourly("gpu-b300-sxm", "nebius:uk-south1", false, 8), None);
        assert_eq!(hourly("gpu-b300-sxm", "uk-south1", true, 8), None); // a GCP region
    }

    /// The listing's shape from the docs (jq paths .metadata.id, .status.state,
    /// .status.network_interfaces[0].public_ip_address.address) and the Instance proto.
    #[test]
    fn running_instances_become_boxes() {
        let inst = |state: &str, preemptible: Value| {
            json!({ "metadata": { "id": "computeinstance-e00abc", "name": "alice-h200-8g-a", "created_at": "2026-12-03T08:00:00Z" },
                    "spec": { "resources": { "platform": "gpu-h200-sxm", "preset": "8gpu-128vcpu-1600gb" }, "preemptible": preemptible },
                    "status": { "state": state, "network_interfaces": [{ "public_ip_address": { "address": "203.0.113.7/32" } }] } })
        };
        let v = json!({ "items": [inst("RUNNING", json!({ "on_preemption": "STOP" })), inst("STOPPED", Value::Null), inst("RUNNING", Value::Null)] });
        let now = chrono::DateTime::parse_from_rfc3339("2026-12-03T09:00:00Z").unwrap().timestamp();
        let b = boxes(&v, "project-e00x", "eu-north1", now);
        assert_eq!(b.len(), 2);
        assert_eq!((b[0].region.as_str(), b[0].zone.as_str(), b[0].ip.as_str()), ("nebius:eu-north1", "nebius:eu-north1", "203.0.113.7"));
        assert_eq!((b[0].gpus, b[0].accel.as_str(), b[0].mt.as_str(), b[0].age), (8, "H200", "gpu-h200-sxm", 3600.0));
        assert!(b[0].spot && !b[1].spot);
        assert_eq!(crate::config::row_label(&b[0].mt, b[0].spot, &b[0].accel, b[0].gpus), "8×H200");
    }

    #[test]
    fn create_builds_a_spot_box_with_its_own_boot_disk() {
        let r = create_request("project-x", "alice-h200-8g-a", "gpu-h200-sxm", "8gpu-128vcpu-1600gb", 100, "alice", "ssh-ed25519 AAAA a\"b");
        let s = &r["spec"];
        assert_eq!(r["metadata"], json!({ "parent_id": "project-x", "name": "alice-h200-8g-a" }));
        assert_eq!(s["boot_disk"]["managed_disk"]["spec"]["size_gibibytes"], 100);
        assert_eq!(s["boot_disk"]["managed_disk"]["spec"]["source_image_family"]["image_family"], IMAGE_FAMILY);
        assert_eq!((s["recovery_policy"].as_str(), s["preemptible"]["on_preemption"].as_str()), (Some("FAIL"), Some("STOP")));
        assert!(s["follows_spot_price"].is_object() && s["network_interfaces"][0]["public_ip_address"].is_object());
        assert!(s["network_interfaces"][0].get("subnet_id").is_none()); // the region's default subnet
        // The key's quote stays inside its JSON (YAML) string.
        assert!(s["cloud_init_user_data"].as_str().unwrap().contains(r#"ssh_authorized_keys: ["ssh-ed25519 AAAA a\"b"]"#));
    }

    #[test]
    fn ssh_goes_only_to_a_listed_ip() {
        let a = ssh_argv("computeinstance-e00abc", "203.0.113.7").unwrap();
        assert_eq!(a[..5], ["ssh", "-o", "HostKeyAlias=nebius-computeinstance-e00abc", "-o", "StrictHostKeyChecking=accept-new"]);
        assert_eq!(a.last().unwrap(), "203.0.113.7");
        assert!(ssh_argv("x", "203.0.113.7; rm").is_none() && ssh_argv("x;y", "203.0.113.7").is_none() && ssh_argv("", "1.2.3.4").is_none());
    }

    /// The key create uses: an id_* key first, gcloud's only when there is no other, never a key
    /// with another name (a signing key) or a .pub of several lines.
    #[test]
    fn the_key_is_an_id_key_else_gclouds() {
        let dir = std::env::temp_dir().join(format!("gcpilot-keys-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let put = |f: &str, k: &str| std::fs::write(dir.join(f), k).unwrap();
        put("signing_ed25519.pub", "ssh-ed25519 SIGN");
        assert!(key_in(&dir).is_none());
        put("google_compute_engine.pub", "ssh-rsa GCE me\n");
        assert_eq!(key_in(&dir), Some((dir.join("google_compute_engine"), "ssh-rsa GCE me".into())));
        put("id_rsa.pub", "ssh-rsa A\nssh-rsa B");
        assert_eq!(key_in(&dir).unwrap().0, dir.join("google_compute_engine")); // two lines: not a key
        put("id_ecdsa.pub", "ecdsa-sha2-nistp256 E");
        assert_eq!(key_in(&dir).unwrap().1, "ecdsa-sha2-nistp256 E");
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
