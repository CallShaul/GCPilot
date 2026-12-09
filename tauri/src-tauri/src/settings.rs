//! User-editable settings — ports the Swift `Settings` accessors. Every setting lives in ONE
//! JSON file both apps share (shared_path); app state (widget width, notes, dismissed update)
//! stays in this app's own store (state_path); the Slack webhook lives in the OS keychain.
//! Exact key strings match the Swift app.

use crate::config;
use serde_json::{Map, Value};
use std::collections::BTreeSet;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

pub const SHAREABLE_KEYS: [&str; 30] = [
    "orgName",
    "useBillingCatalog",
    "projectIDs",
    "nebiusProjects",
    "provisionProfile",
    "provisionProfiles",
    "provisionProject",
    "provisionServiceAccount",
    "provisionImage",
    "provisionStartupScript",
    "provisionExtraMetadata",
    "provisionNetwork",
    "provisionSubnet",
    "provisionSubnetProject",
    "provisionExternalIP",
    "provisionSSHVia",
    "provisionOSLogin",
    "provisionInstallGPUDriver",
    "provisionLabels",
    "provisionNetworkTags",
    "provisionZones",
    "provisionSpotTermination",
    "provisionBootDiskGB",
    "provisionBootDiskType",
    "provisionCreateFlags",
    "billingEnabled",
    "billingTable",
    "billingProject",
    "priceOverridesSpot",
    "priceOverridesOnDemand",
];

/// The rest of the settings file: every other key the Settings window, the tray menu or the
/// name/watch fields edit. SHAREABLE_KEYS + these = the file; anything else is app state.
pub const PERSONAL_KEYS: [&str; 23] = [
    "nameFilter",
    "watchList",
    "saKeyPath",
    "repoPath",
    "refresh",
    "keepOnTop",
    "trayMode",
    "widgetOpacity",
    "utilStat",
    "utilSources",
    "alertCountsNet",
    "alertThreshold",
    "alertDurationMin",
    "autoCloseEnabled",
    "autoCloseThreshold",
    "autoCloseDurationMin",
    "notifyOn",
    "accruedSpendOn",
    "leaderboardOn",
    "leaderboardN",
    "leaderPeriod",
    "sshProbe",
    "gpuOnly",
];

/// The Settings window's provisioning keys → the active profile's field names (profile_field).
const PROFILE_FIELDS: [(&str, &str); 16] = [
    ("provisionProject", "project"),
    ("provisionServiceAccount", "serviceAccount"),
    ("provisionImage", "image"),
    ("provisionStartupScript", "startupScript"),
    ("provisionExtraMetadata", "extraMetadata"),
    ("provisionNetwork", "network"),
    ("provisionSubnet", "subnet"),
    ("provisionSubnetProject", "subnetProject"),
    ("provisionExternalIP", "externalIP"),
    ("provisionSSHVia", "sshVia"),
    ("provisionOSLogin", "osLogin"),
    ("provisionInstallGPUDriver", "installGPUDriver"),
    ("provisionLabels", "labels"),
    ("provisionNetworkTags", "networkTags"),
    ("provisionZones", "zones"),
    ("provisionSpotTermination", "spotTermination"),
];

/// Keychain account of the Slack webhook (service "GCPilot") — a secret, so never in a file.
pub const SLACK_WEBHOOK: &str = "slackWebhook";
/// App-state flag: the old store's settings have been copied into the shared file (Swift's
/// UserDefaults key of the same name).
const MIGRATED: &str = "settingsMigrated";

/// A whole number: 30.0 reads as 30, as Swift's `as? Int` does.
fn whole(v: &Value) -> Option<i64> {
    v.as_i64().or_else(|| v.as_f64().filter(|f| f.fract() == 0.0).map(|f| f as i64))
}
/// A bool: true/false, or 1/0 as Swift's `as? Bool` reads them.
fn truth(v: &Value) -> Option<bool> {
    v.as_bool().or_else(|| match whole(v)? {
        0 => Some(false),
        1 => Some(true),
        _ => None,
    })
}

/// `s` in GCE name characters: lowercase ASCII letters and digits, runs of anything else as one
/// '-', none at either end. The identifier is kept this way, so it matches the names Add machine
/// builds from it ("Alice.Smith" → "alice-smith"). Model.swift's gceChars.
pub fn gce_chars(s: &str) -> String {
    let mapped: String = s.to_lowercase().chars().map(|c| if c.is_ascii_lowercase() || c.is_ascii_digit() { c } else { '-' }).collect();
    mapped.split('-').filter(|p| !p.is_empty()).collect::<Vec<_>>().join("-")
}

/// A setting's value that holds a service-account key (its JSON or its PEM, pasted in): its text, or a
/// list's (a profile's) as JSON, says "private_key" or "PRIVATE KEY"; a saKeyPath also when it is no path
/// at all: it starts with '{', or is longer than a path can be (PATH_MAX is 1024 bytes), as the key's JSON
/// base64-encoded is. Those two are saKeyPath's only: a subnet may start with "{region}", and projectIDs
/// can pass 1 KB. Save, Load…, the migration and the team template drop such a value, so a key never
/// lands in the plain settings file. Settings.holdsKey.
pub fn holds_key(key: &str, v: &Value) -> bool {
    let text = match v {
        Value::String(s) => s.clone(),
        _ => v.to_string(),
    };
    text.contains("private_key")
        || text.contains("PRIVATE KEY")
        || (key == "saKeyPath" && (text.trim_start().starts_with('{') || text.len() > 1024))
}

fn is_setting(key: &str) -> bool {
    SHAREABLE_KEYS.contains(&key) || PERSONAL_KEYS.contains(&key)
}

/// `<data dir>/GCPilot` — macOS `~/Library/Application Support/GCPilot`, Windows `%APPDATA%\GCPilot`.
pub fn app_dir() -> PathBuf {
    let base = dirs::data_dir().unwrap_or_else(|| dirs::home_dir().unwrap_or_default());
    base.join("GCPilot")
}
/// This app's own store — app state only now (the pre-shared-file settings.json).
fn state_path() -> PathBuf {
    app_dir().join("settings.json")
}
/// The settings file both apps share — macOS `~/.config/gcpilot/gcpilot-settings.json`,
/// Windows `%APPDATA%\GCPilot\gcpilot-settings.json`. $GCPILOT_SETTINGS overrides it, as in Swift.
/// A symlink (a dotfiles repo) resolves to its target, so a save writes there instead of replacing
/// the link; a file that doesn't exist yet keeps the path as is.
pub fn shared_path() -> PathBuf {
    let p = match std::env::var_os("GCPILOT_SETTINGS") {
        Some(p) => PathBuf::from(p),
        None => (if cfg!(windows) { app_dir() } else { home().join(".config").join("gcpilot") }).join("gcpilot-settings.json"),
    };
    std::fs::canonicalize(&p).unwrap_or(p)
}

/// The JSON object in `path`: empty when there's no file (or a blank one, e.g. a `touch`), None
/// when it exists but won't read or parse — so a save never replaces a hand-broken file with just
/// its own keys. A leading UTF-8 BOM (Notepad's "UTF-8 with BOM", PowerShell 5.1's
/// `Set-Content -Encoding UTF8`) is skipped, as JSONSerialization does in the Mac app.
fn read_obj(path: &Path) -> Option<Map<String, Value>> {
    match std::fs::read_to_string(path) {
        Ok(t) => {
            let t = t.strip_prefix('\u{feff}').unwrap_or(&t);
            if t.trim().is_empty() {
                return Some(Map::new());
            }
            match serde_json::from_str(t) {
                Ok(Value::Object(m)) => Some(m),
                _ => None,
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Some(Map::new()),
        Err(_) => None,
    }
}

/// Re-read `path`, let `f` change it, and write it back only if something changed: pretty JSON,
/// sorted keys (serde_json's Map is a BTreeMap here), atomically via a temp file + rename, a new
/// dir 0700 / file 0600. An existing dir is tightened only when it is the app's own: a symlinked or
/// $GCPILOT_SETTINGS file may sit in a dotfiles repo or $HOME. The re-read is what keeps the other
/// app's keys — each save carries only its own changes. True when the file now holds the result
/// (nothing to change counts); failures are otherwise silent, as before.
// ponytail: no file lock — two saves in the same instant can still drop one side's keys; add
// an flock if that ever shows up.
fn edit_json(path: &Path, f: impl FnOnce(&mut Map<String, Value>)) -> bool {
    let (Some(mut m), Some(dir), Some(name)) = (read_obj(path), path.parent(), path.file_name()) else {
        return false;
    };
    let before = m.clone();
    f(&mut m);
    if m == before {
        return true;
    }
    let Ok(text) = serde_json::to_string_pretty(&m) else { return false };
    let mut db = std::fs::DirBuilder::new();
    db.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut db, 0o700);
    let _ = db.create(dir);
    #[cfg(unix)]
    if dir == home().join(".config").join("gcpilot") || dir == app_dir() {
        let _ = std::fs::set_permissions(dir, std::os::unix::fs::PermissionsExt::from_mode(0o700));
    }
    let tmp = dir.join(format!(".{}.{}.tmp", name.to_string_lossy(), std::process::id()));
    let mut o = std::fs::OpenOptions::new();
    o.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut o, 0o600);
    let written = o.open(&tmp).and_then(|mut fh| fh.write_all(text.as_bytes()));
    let ok = written.and_then(|_| std::fs::rename(&tmp, path)).is_ok();
    if !ok {
        let _ = std::fs::remove_file(&tmp);
    }
    ok
}

fn mtime(path: &Path) -> Option<SystemTime> {
    std::fs::metadata(path).and_then(|m| m.modified()).ok()
}

/// Add the keys of `from` that `keep` accepts and `path` lacks; those `over` accepts too replace its own.
fn fill_missing(path: &Path, from: &Map<String, Value>, keep: impl Fn(&str) -> bool, over: impl Fn(&str) -> bool) -> bool {
    edit_json(path, |m| {
        for (k, v) in from {
            if keep(k) && (over(k) || !m.contains_key(k)) {
                m.insert(k.clone(), v.clone());
            }
        }
    })
}

/// Fill the shared file from this app's old store — only keys it lacks, never overwriting (the
/// other app may have made the file first), and only once (MIGRATED, set once the file holds them),
/// so a key later removed from the file stays removed. A file with no personal key but repoPath is
/// an old build's team seed (those builds read this path as one, under this store), so there the
/// store's shareable keys win, as they did then. A value holding a pasted key (holds_key) stays out, as
/// Save drops it; a saKeyPath one leaves the old store too. An old-store Slack webhook goes to `stash`
/// (the keychain), dropped from the old store once stashed. Then the team template
/// (<repoPath>/gcpilot-settings.json) fills shareable keys still missing, its keys checked the same
/// way, every launch, as Settings.migrate does in the macOS app. Nothing else in the old store changes.
fn migrate(old: &Path, shared: &Path, stash: impl FnOnce(&str) -> bool) {
    if let Some(prev) = read_obj(old) {
        let pasted = |k: &str| prev.get(k).is_some_and(|v| holds_key(k, v));
        let seed = read_obj(shared).is_some_and(|m| !m.keys().any(|k| k != "repoPath" && PERSONAL_KEYS.contains(&k.as_str())));
        if prev.get(MIGRATED) != Some(&Value::Bool(true))
            && fill_missing(shared, &prev, |k| is_setting(k) && !pasted(k), |k| seed && SHAREABLE_KEYS.contains(&k))
        {
            edit_json(old, |m| {
                m.insert(MIGRATED.into(), Value::Bool(true));
            });
        }
        if pasted("saKeyPath") {
            edit_json(old, |m| {
                m.remove("saKeyPath");
            });
        }
        if let Some(w) = prev.get(SLACK_WEBHOOK).and_then(|v| v.as_str()) {
            if w.trim().is_empty() || stash(w.trim()) {
                edit_json(old, |m| {
                    m.remove(SLACK_WEBHOOK);
                });
            }
        }
    }
    let repo = read_obj(shared).and_then(|m| Some(m.get("repoPath")?.as_str()?.trim().to_string())).unwrap_or_default();
    if !repo.is_empty() {
        if let Some(team) = read_obj(&Path::new(&repo).join("gcpilot-settings.json")) {
            let keep = |k: &str| SHAREABLE_KEYS.contains(&k) && !team.get(k).is_some_and(|v| holds_key(k, v));
            fill_missing(shared, &team, keep, |_| false);
        }
    }
}

fn keychain(account: &str) -> Option<keyring::Entry> {
    keyring::Entry::new("GCPilot", account).ok()
}
/// A secret from the OS keychain (service "GCPilot"); "" when absent.
pub fn secret(account: &str) -> String {
    keychain(account).and_then(|e| e.get_password().ok()).unwrap_or_default()
}
/// Store a secret in the keychain, or remove it when `value` is empty. True on success. Only macOS and
/// Windows have a keychain here (Cargo.toml's keyring features): elsewhere keyring falls back to its
/// mock store, which keeps nothing past the call, so a write there must not read as stored.
pub fn set_secret(account: &str, value: &str) -> bool {
    if !cfg!(any(target_os = "macos", target_os = "windows")) {
        return false;
    }
    let Some(e) = keychain(account) else { return false };
    if value.is_empty() {
        matches!(e.delete_credential(), Ok(()) | Err(keyring::Error::NoEntry))
    } else {
        e.set_password(value).is_ok()
    }
}
/// A JSON list persisted in app_dir (pending, alerts). Missing or unreadable = empty.
/// One that does not parse is kept beside it as `<file>.bad` before reading as empty: the next save
/// would otherwise overwrite the only copy of every cancel watch or pending request, unseen.
pub fn load_list<T: serde::de::DeserializeOwned>(file: &str) -> Vec<T> {
    let path = app_dir().join(file);
    let Ok(text) = std::fs::read_to_string(&path) else { return Vec::new() };
    serde_json::from_str(&text).unwrap_or_else(|e| {
        eprintln!("[gcpilot] {file} does not parse ({e}); kept as {file}.bad");
        let _ = std::fs::copy(&path, app_dir().join(format!("{file}.bad")));
        Vec::new()
    })
}
/// Written beside, then renamed over (as the settings file is): a crash or power loss mid-write leaves
/// the old list whole, where `fs::write` (truncate, then write) left a cut-off one.
pub fn save_list<T: serde::Serialize>(file: &str, list: &[T]) {
    let _ = std::fs::create_dir_all(app_dir());
    if let Ok(t) = serde_json::to_string_pretty(list) {
        let (path, tmp) = (app_dir().join(file), app_dir().join(format!(".{file}.{}.tmp", std::process::id())));
        if std::fs::write(&tmp, t).and_then(|_| std::fs::rename(&tmp, &path)).is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
    }
}
pub fn catalog_cache_path() -> PathBuf {
    app_dir().join("gcp_vms.csv")
}
pub fn home() -> PathBuf {
    dirs::home_dir().unwrap_or_default()
}

/// Watch-list entries that match a box (by name or IP, case-insensitive substring). Empty = the
/// box isn't on the watch list. One definition, shared by the widget filter and the remove command.
pub fn watch_matches(list: &[String], name: &str, ip: &str) -> Vec<String> {
    let n = name.to_lowercase();
    let ip = ip.to_lowercase();
    list.iter()
        .filter(|e| {
            let el = e.to_lowercase();
            !el.is_empty() && (n.contains(&el) || (!ip.is_empty() && ip.contains(&el)))
        })
        .cloned()
        .collect()
}

#[derive(Debug, Default, Clone)]
pub struct Settings {
    map: Map<String, Value>,
    dirty: BTreeSet<String>,   // keys set since the last save — the only ones a save writes
    path: PathBuf,             // the shared settings file
    state_path: PathBuf,       // this app's own store (app state)
    stamp: Option<SystemTime>, // the shared file's mtime at the last read
}

impl Settings {
    pub fn load() -> Self {
        let mut s = Settings { path: shared_path(), state_path: state_path(), ..Default::default() };
        // A webhook already in the keychain (the other app moved its own) wins over ours. Not with
        // $GCPILOT_SETTINGS: the old store and the keychain are the real ones, and the once-only
        // stamp would land in the real store while the settings went to the override.
        if std::env::var_os("GCPILOT_SETTINGS").is_none() {
            migrate(&s.state_path, &s.path, |w| !secret(SLACK_WEBHOOK).is_empty() || set_secret(SLACK_WEBHOOK, w));
        }
        s.reload();
        s
    }

    /// Settings from the shared file over app state from this app's store. The app state loads
    /// either way: a save builds on it (notes, the dismissed update), and an empty one would
    /// overwrite the store.
    fn reload(&mut self) {
        let stamp = mtime(&self.path);
        let mut map = read_obj(&self.state_path).unwrap_or_default();
        map.retain(|k, _| !is_setting(k)); // the old store's copies of settings are stale
        match read_obj(&self.path) {
            Some(shared) => {
                self.stamp = stamp;
                // Settings only: app state a copied-in file holds (widgetWidth, boxNotes…) lives in
                // this app's store, and the Mac app ignores it too.
                map.extend(shared.into_iter().filter(|(k, _)| is_setting(k)));
            }
            // Unreadable just now (hand-broken, or a Windows rename in flight): keep the cached
            // settings; the stamp stays old, so the next read retries.
            None => map.extend(self.map.iter().filter(|(k, _)| is_setting(k)).map(|(k, v)| (k.clone(), v.clone()))),
        }
        self.map = map;
    }

    /// Re-read when the shared file changed on disk — the other app may have written it.
    pub fn reload_if_changed(&mut self) {
        if mtime(&self.path) != self.stamp {
            self.reload();
        }
    }

    /// Whether every setting (every key of the shared file) matches `other`'s — the poll loop's
    /// test for a change the other app made.
    pub fn same_settings(&self, other: &Settings) -> bool {
        SHAREABLE_KEYS.iter().chain(&PERSONAL_KEYS).all(|k| self.map.get(*k) == other.map.get(*k))
    }

    /// Write the keys set since the last save: settings into the shared file, the rest into
    /// this app's store — each re-read first, so nobody else's keys are overwritten. False when the
    /// shared file could not take them (it won't parse, or can't be written): the keys stay dirty
    /// for the next save, and the caller tells the user. A save with no setting among them leaves the
    /// shared file alone, so a broken one doesn't fail it.
    pub fn save(&mut self) -> bool {
        let dirty = std::mem::take(&mut self.dirty);
        let write = |path: &Path, shared: bool| {
            edit_json(path, |m| {
                for k in dirty.iter().filter(|k| is_setting(k) == shared) {
                    if let Some(v) = self.map.get(k) {
                        m.insert(k.clone(), v.clone());
                    }
                }
            })
        };
        let ok = !dirty.iter().any(|k| is_setting(k)) || write(&self.path, true);
        write(&self.state_path, false);
        if !ok {
            self.dirty = dirty;
        }
        ok
    }

    // ---- raw accessors ----
    pub fn set(&mut self, key: &str, value: Value) {
        self.map.insert(key.to_string(), value);
        self.dirty.insert(key.to_string());
    }
    pub fn raw_str(&self, key: &str) -> String {
        self.map.get(key).and_then(|v| v.as_str()).unwrap_or("").to_string()
    }
    fn trimmed(&self, key: &str) -> String {
        self.raw_str(key).trim().to_string()
    }
    pub fn flag(&self, key: &str, default: bool) -> bool {
        self.map.get(key).and_then(truth).unwrap_or(default)
    }
    fn int(&self, key: &str, default: i64) -> i64 {
        self.map.get(key).and_then(whole).unwrap_or(default)
    }

    // ---- typed Settings (faithful to Config.swift) ----
    /// Each project once: one entered twice used to list (and bill) its boxes twice. Split on
    /// , ; and any whitespace (a CRLF hand-edit, a pasted no-break space), as Settings.projectIDs.
    pub fn project_ids(&self) -> Vec<String> {
        let mut seen = std::collections::HashSet::new();
        self.raw_str("projectIDs")
            .split(|c: char| ",;".contains(c) || c.is_whitespace())
            .filter(|t| !t.is_empty() && seen.insert(t.to_string()))
            .map(str::to_string)
            .collect()
    }
    /// Nebius projects as (region, project id), from "eu-north1=project-e00…" entries split as projectIDs: a
    /// Nebius project lives in one region. Empty = Nebius off (no prices, boxes or calls). Settings.nebiusProjects.
    pub fn nebius_projects(&self) -> Vec<(String, String)> {
        let raw = self.raw_str("nebiusProjects");
        let pairs = raw.split(|c: char| ",;".contains(c) || c.is_whitespace()).filter_map(|t| t.split_once('='));
        pairs.filter(|(r, p)| !r.is_empty() && !p.is_empty()).map(|(r, p)| (r.to_string(), p.to_string())).collect()
    }
    /// The projects the capacity-advice calls may borrow (advice is GCP-wide): the provisioning one
    /// first, then the scanned ones, each once. A quota is asked in the first only.
    pub fn advice_projects(&self) -> Vec<String> {
        let mut v = vec![self.provision_project()];
        for p in self.project_ids() {
            if !v.contains(&p) {
                v.push(p);
            }
        }
        v
    }
    pub fn sa_key_path(&self) -> String {
        self.trimmed("saKeyPath")
    }
    pub fn repo_path(&self) -> String {
        self.trimmed("repoPath")
    }
    /// Version the user chose "Later" on in the auto-update popup — don't nag again for it.
    pub fn dismissed_update_version(&self) -> String {
        self.trimmed("dismissedUpdateVersion")
    }
    pub fn org_name(&self) -> String {
        self.trimmed("orgName")
    }
    pub fn use_billing_catalog(&self) -> bool {
        self.flag("useBillingCatalog", false)
    }
    /// The identifier in GCE name characters (gce_chars), as every box filter and Add machine use it.
    pub fn name_filter(&self) -> String {
        gce_chars(&self.raw_str(config::NAME_FILTER_KEY))
    }
    /// Extra boxes to always show on the widget even when they don't match the name filter — each
    /// an IP or a name substring (case-insensitive), followed regardless of ownership.
    pub fn watch_list(&self) -> Vec<String> {
        self.map
            .get("watchList")
            .and_then(|v| v.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default()
    }
    /// Poll interval in seconds; a hand-edited value under 5 reads as 5 (both apps).
    pub fn refresh(&self) -> i64 {
        self.int("refresh", config::DEFAULT_REFRESH).max(5)
    }
    pub fn keep_on_top(&self) -> bool {
        self.flag("keepOnTop", true)
    }
    /// Widget window opacity (0.3–1.0). Remembered across launches.
    pub fn widget_opacity(&self) -> f64 {
        self.num("widgetOpacity", 1.0).clamp(0.3, 1.0)
    }
    /// Widget width in logical px (drives the uniform scale). Remembered; corner-drag updates it.
    pub fn widget_width(&self) -> f64 {
        self.num("widgetWidth", 300.0).clamp(180.0, 900.0)
    }
    /// Which hardware readings the alert judges on: "gpu", "cpu" or "both" (the default —
    /// a busy CPU keeps an idle GPU quiet).
    pub fn util_sources(&self) -> String {
        match self.raw_str("utilSources").as_str() {
            "gpu" => "gpu".into(),
            "cpu" => "cpu".into(),
            _ => "both".into(),
        }
    }
    /// How a box's GPUs reduce to one %: an unknown value reads as "average", as Swift's UtilStat.
    pub fn util_stat(&self) -> String {
        match self.raw_str("utilStat").as_str() {
            v @ ("median" | "min" | "max") => v.into(),
            _ => "average".into(),
        }
    }
    pub fn accrued_spend_on(&self) -> bool {
        self.flag("accruedSpendOn", false)
    }
    pub fn leaderboard_on(&self) -> bool {
        self.flag("leaderboardOn", false)
    }
    pub fn leaderboard_n(&self) -> i64 {
        self.int("leaderboardN", 5).clamp(1, 10)
    }
    // The alert rules, clamped as MeterModel.loadFileSettings does: a % in 0…100, minutes ≥ 1.
    pub fn alert_threshold(&self) -> f64 {
        self.num("alertThreshold", 50.0).clamp(0.0, 100.0)
    }
    pub fn alert_duration_min(&self) -> i64 {
        self.int("alertDurationMin", 5).max(1)
    }
    pub fn auto_close_threshold(&self) -> f64 {
        self.num("autoCloseThreshold", 10.0).clamp(0.0, 100.0)
    }
    pub fn auto_close_duration_min(&self) -> i64 {
        self.int("autoCloseDurationMin", 30).max(1)
    }
    /// BigQuery billing export (billing-exact spend): the switch, the `project.dataset.table`, and
    /// the project that runs the query (empty = the table's).
    pub fn billing_enabled(&self) -> bool {
        self.flag("billingEnabled", false)
    }
    pub fn billing_table(&self) -> String {
        self.trimmed("billingTable")
    }
    pub fn billing_project(&self) -> String {
        let p = self.trimmed("billingProject");
        if p.is_empty() { self.billing_table().split('.').next().unwrap_or("").to_string() } else { p }
    }
    /// The leaderboard window: an unknown value reads as "Monthly", as Swift's LeaderPeriod.
    pub fn leader_period(&self) -> String {
        match self.raw_str("leaderPeriod").as_str() {
            v @ ("Weekly" | "6-month" | "Yearly") => v.into(),
            _ => "Monthly".into(),
        }
    }
    // provisioning — a named profile (provisionProfiles[] + active provisionProfile) bundles all
    // of these so users toggle between environments (e.g. prod vs dev). When no
    // profiles are defined we fall back to the flat legacy provision* keys (backward compatible).
    /// The active profile's position in `arr`: the entry named provisionProfile, else the first.
    fn active_profile_index(&self, arr: &[Value]) -> usize {
        let want = self.trimmed("provisionProfile");
        let named = |p: &Value| p.get("name").and_then(|v| v.as_str()).map(str::trim) == Some(want.as_str());
        arr.iter().position(|p| !want.is_empty() && named(p)).unwrap_or(0)
    }
    /// The active profile object, or None when no usable profiles are configured.
    fn active_profile_obj(&self) -> Option<&Map<String, Value>> {
        let arr = self.map.get("provisionProfiles")?.as_array()?;
        arr.get(self.active_profile_index(arr))?.as_object()
    }
    /// Read `field` from the active profile, falling back to the flat legacy key.
    fn profile_field(&self, field: &str, legacy_key: &str) -> String {
        if let Some(p) = self.active_profile_obj() {
            if let Some(v) = p.get(field).and_then(|v| v.as_str()) {
                let t = v.trim();
                if !t.is_empty() {
                    return t.to_string();
                }
            }
        }
        self.trimmed(legacy_key)
    }
    /// A bool `field` of the active profile, else the flat legacy key, else `default`.
    fn profile_flag(&self, field: &str, legacy_key: &str, default: bool) -> bool {
        let p = self.active_profile_obj().and_then(|p| p.get(field)).and_then(truth);
        p.unwrap_or_else(|| self.flag(legacy_key, default))
    }
    /// Names of the configured profiles (in file order), for the picker.
    pub fn provision_profile_names(&self) -> Vec<String> {
        self.map
            .get("provisionProfiles")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|p| p.as_object()?.get("name")?.as_str().map(|s| s.trim().to_string()))
                    .filter(|s| !s.is_empty())
                    .collect()
            })
            .unwrap_or_default()
    }
    /// The resolved active profile name (falls back to the first defined profile).
    pub fn active_provision_profile(&self) -> String {
        let names = self.provision_profile_names();
        let want = self.trimmed("provisionProfile");
        if names.iter().any(|n| n == &want) {
            return want;
        }
        names.into_iter().next().unwrap_or_default()
    }
    /// The project as set (profile, else flat key) — what Settings shows and edits.
    pub fn provision_project_setting(&self) -> String {
        self.profile_field("project", "provisionProject")
    }
    pub fn provision_project(&self) -> String {
        let p = self.provision_project_setting();
        if !p.is_empty() {
            return p;
        }
        self.project_ids().into_iter().next().unwrap_or_default()
    }
    pub fn provision_service_account(&self) -> String {
        self.profile_field("serviceAccount", "provisionServiceAccount")
    }
    pub fn provision_image(&self) -> String {
        self.profile_field("image", "provisionImage")
    }
    pub fn provision_startup_script(&self) -> String {
        self.profile_field("startupScript", "provisionStartupScript")
    }
    pub fn provision_extra_metadata(&self) -> String {
        self.profile_field("extraMetadata", "provisionExtraMetadata")
    }
    pub fn provision_network(&self) -> String {
        let n = self.profile_field("network", "provisionNetwork");
        if n.is_empty() { "default".into() } else { n }
    }
    pub fn provision_subnet(&self) -> String {
        self.profile_field("subnet", "provisionSubnet")
    }
    /// Shared-VPC host project of the subnet; "" = the subnet is in the create project.
    pub fn provision_subnet_project(&self) -> String {
        self.profile_field("subnetProject", "provisionSubnetProject")
    }
    pub fn provision_external_ip(&self) -> bool {
        self.profile_flag("externalIP", "provisionExternalIP", true)
    }
    /// How `gcloud compute ssh` reaches a box: "auto" (gcloud decides), "iap" or "internal".
    pub fn provision_ssh_via(&self) -> String {
        match self.profile_field("sshVia", "provisionSSHVia").as_str() {
            v @ ("iap" | "internal") => v.into(),
            _ => "auto".into(),
        }
    }
    pub fn provision_os_login(&self) -> bool {
        self.profile_flag("osLogin", "provisionOSLogin", true)
    }
    pub fn provision_install_gpu_driver(&self) -> bool {
        self.profile_flag("installGPUDriver", "provisionInstallGPUDriver", true)
    }
    pub fn provision_labels(&self) -> String {
        self.profile_field("labels", "provisionLabels")
    }
    pub fn provision_network_tags(&self) -> String {
        self.profile_field("networkTags", "provisionNetworkTags")
    }
    /// The only zones a create tries ("us-central1-a, europe-west4-b"); empty = the GPU's own list.
    pub fn provision_zones(&self) -> Vec<String> {
        let raw = self.profile_field("zones", "provisionZones");
        raw.split(|c: char| c == ',' || c.is_whitespace()).filter(|z| !z.is_empty()).map(str::to_string).collect()
    }
    /// What GCP does to a preempted spot box, or one at its run-time cap: "DELETE" or "STOP".
    pub fn provision_spot_termination(&self) -> String {
        let v = self.profile_field("spotTermination", "provisionSpotTermination").to_uppercase();
        if v == "STOP" { v } else { "DELETE".into() }
    }
    /// Boot-disk type outside the Hyperdisk families (pd-balanced…); "" = pd-ssd (build_disk_type).
    pub fn provision_boot_disk_type(&self) -> String {
        self.profile_field("bootDiskType", "provisionBootDiskType")
    }
    /// Extra `gcloud compute instances create` flags, whitespace-separated, for what an org policy or a
    /// reservation needs (e.g. --shielded-secure-boot); provisioning::create_flags says which pass.
    /// Settings shows it read-only. Settings.provisionCreateFlags.
    pub fn provision_create_flags(&self) -> String {
        self.profile_field("createFlags", "provisionCreateFlags")
    }
    /// Boot-disk size (GB) Add machine and price alerts start from: 100 unless set, 20…4000.
    pub fn provision_boot_disk_gb(&self) -> i64 {
        let p = self.active_profile_obj().and_then(|p| p.get("bootDiskGB")).and_then(whole);
        p.unwrap_or_else(|| self.int("provisionBootDiskGB", 100)).clamp(20, 4000)
    }

    /// Move a Save's provisioning keys into the active profile when profiles are in use: it
    /// shadows the flat keys, so an edit written there would never apply. Settings.routeToProfile.
    pub fn route_to_profile(&self, patch: &mut Map<String, Value>) {
        let Some(mut arr) = self.map.get("provisionProfiles").and_then(|v| v.as_array()).cloned() else { return };
        let i = self.active_profile_index(&arr);
        let Some(profile) = arr.get_mut(i).and_then(|p| p.as_object_mut()) else { return };
        let mut moved = false;
        for (key, field) in PROFILE_FIELDS {
            if let Some(v) = patch.remove(key) {
                profile.insert(field.into(), v);
                moved = true;
            }
        }
        if moved {
            patch.insert("provisionProfiles".into(), Value::Array(arr));
        }
    }

    // ---- generic accessors for the Settings window (get_settings / apply_settings) ----
    fn num(&self, key: &str, default: f64) -> f64 {
        self.map.get(key).and_then(|v| v.as_f64()).unwrap_or(default)
    }
    pub fn raw(&self, key: &str) -> Value {
        self.map.get(key).cloned().unwrap_or(Value::Null)
    }

    // ---- manual price overrides (MONEY-CRITICAL) ----
    /// priceOverride(mt, region, spot): table[region][mt] as f64, else None.
    pub fn price_override(&self, mt: &str, region: &str, spot: bool) -> Option<f64> {
        let key = if spot { "priceOverridesSpot" } else { "priceOverridesOnDemand" };
        self.map
            .get(key)?
            .as_object()?
            .get(region)?
            .as_object()?
            .get(mt)?
            .as_f64() // serde_json coerces int/float → f64
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn store(m: Value) -> Settings {
        Settings {
            map: m.as_object().unwrap().clone(),
            ..Default::default()
        }
    }

    #[test]
    fn project_ids_split() {
        let s = store(json!({"projectIDs":"a, b;c\n d\te"}));
        assert_eq!(s.project_ids(), vec!["a", "b", "c", "d", "e"]);
        assert_eq!(store(json!({"projectIDs":"a, b a"})).project_ids(), vec!["a", "b"]); // each once
        assert_eq!(store(json!({"projectIDs":"a,\u{a0}b\r\nc"})).project_ids(), vec!["a", "b", "c"]); // as the selfcheck
        assert!(store(json!({})).project_ids().is_empty());
    }

    #[test]
    fn watch_matches_by_name_or_ip() {
        let list = vec!["203.0.113.7".to_string(), "alice".to_string()];
        assert_eq!(super::watch_matches(&list, "bob-h100-4g", "203.0.113.7"), vec!["203.0.113.7"]);         // IP
        assert_eq!(super::watch_matches(&list, "alice-h100-8g", ""), vec!["alice"]);                         // name substring
        assert!(super::watch_matches(&list, "bob-h100", "10.0.0.1").is_empty());                             // no match
        assert!(super::watch_matches(&[], "anything", "198.51.100.4").is_empty());                           // empty list
    }

    #[test]
    fn price_override_lookup() {
        let s = store(json!({
            "priceOverridesSpot": {"us-central1": {"a3-highgpu-8g": 12.5}},
            "priceOverridesOnDemand": {"us-central1": {"a3-highgpu-8g": 40}}
        }));
        assert_eq!(s.price_override("a3-highgpu-8g", "us-central1", true), Some(12.5));
        assert_eq!(s.price_override("a3-highgpu-8g", "us-central1", false), Some(40.0)); // int coerced
        assert_eq!(s.price_override("a3-highgpu-8g", "europe-west4", true), None);
    }

    #[test]
    fn provision_profiles_resolve_and_fall_back() {
        // Legacy flat keys still work when no profiles are defined.
        let legacy = store(json!({"provisionProject":"p-old","provisionServiceAccount":"sa-old"}));
        assert_eq!(legacy.provision_project(), "p-old");
        assert_eq!(legacy.provision_service_account(), "sa-old");
        assert!(legacy.provision_profile_names().is_empty());

        // Profiles: active one wins; unmatched active falls back to the first.
        let m = json!({
            "provisionProfile": "dev",
            "provisionProfiles": [
                {"name":"prod","project":"prod-proj","serviceAccount":"vm-sa@prod-proj"},
                {"name":"dev","project":"dev-proj","serviceAccount":"vm-sa@dev-proj","subnet":""}
            ]
        });
        let s = store(m);
        assert_eq!(s.active_provision_profile(), "dev");
        assert_eq!(s.provision_project(), "dev-proj");
        assert_eq!(s.provision_service_account(), "vm-sa@dev-proj");
        assert_eq!(s.provision_profile_names(), vec!["prod", "dev"]);

        let s2 = store(json!({"provisionProfile":"nope","provisionProfiles":[{"name":"prod","project":"prod-proj"}]}));
        assert_eq!(s2.provision_project(), "prod-proj"); // unmatched → first profile
        assert_eq!(s2.active_provision_profile(), "prod");

        // Bool fields: profile bool → flat key → default; network/sshVia normalize their blanks.
        let b = store(json!({"provisionOSLogin":false,"provisionSSHVia":"bogus",
                             "provisionProfiles":[{"name":"p","externalIP":false,"osLogin":"no"}]}));
        assert!(!b.provision_external_ip());     // profile bool wins over the default
        assert!(!b.provision_os_login());        // non-bool profile value → the flat key
        assert!(b.provision_install_gpu_driver()); // neither → default true
        assert_eq!(b.provision_network(), "default");
        assert_eq!(b.provision_ssh_via(), "auto");
        assert!(b.provision_zones().is_empty());
        assert_eq!(b.provision_spot_termination(), "DELETE");
        let z = store(json!({"provisionSpotTermination":"stop",
                             "provisionProfiles":[{"name":"p","zones":" us-central1-a, europe-west4-b "}]}));
        assert_eq!(z.provision_zones(), ["us-central1-a", "europe-west4-b"]);
        assert_eq!(z.provision_spot_termination(), "STOP");
        assert_eq!((z.provision_boot_disk_gb(), store(json!({"provisionBootDiskGB": 5})).provision_boot_disk_gb()), (100, 20));

        // A Save with a profile active writes into that profile, which the accessors read first.
        // Same fixture as the Swift selfcheck.
        let mut s = store(json!({"provisionImage": "flat", "provisionProfile": "dev",
                                 "provisionProfiles": [{"name": "prod"}, {"name": "dev", "image": "img-a"}]}));
        let mut patch = json!({"provisionImage": "img-b", "refresh": 5}).as_object().unwrap().clone();
        s.route_to_profile(&mut patch);
        assert!(!patch.contains_key("provisionImage") && patch.contains_key("refresh"));
        for (k, v) in patch {
            s.set(&k, v);
        }
        assert_eq!(s.provision_image(), "img-b");
        assert_eq!(s.raw_str("provisionImage"), "flat"); // the flat key is left alone
    }

    fn temp_dir(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("gcpilot-test-{}-{}", std::process::id(), name));
        let _ = std::fs::remove_dir_all(&d);
        d
    }
    fn at(dir: &Path) -> Settings {
        let mut s = Settings { path: dir.join("shared.json"), state_path: dir.join("state.json"), ..Default::default() };
        s.reload();
        s
    }

    /// The example file lists every setting but nameFilter and repoPath, and nothing else. The loader
    /// drops a key the lists lack, so a new setting that misses them reads as unset (nebiusProjects did).
    #[test]
    fn the_example_lists_every_setting() {
        let example = concat!(env!("CARGO_MANIFEST_DIR"), "/../../gcpilot-settings.example.json");
        let ex = read_obj(Path::new(example)).unwrap();
        let mut keys: Vec<&str> = ex.keys().map(String::as_str).filter(|k| !k.starts_with('_')).collect();
        let mut all: Vec<&str> = SHAREABLE_KEYS.iter().chain(&PERSONAL_KEYS).copied().filter(|k| !["nameFilter", "repoPath"].contains(k)).collect();
        keys.sort_unstable();
        all.sort_unstable();
        assert_eq!(keys, all);
    }

    #[test]
    fn nebius_projects_come_from_the_file() {
        let dir = temp_dir("nebius");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("shared.json"), r#"{"nebiusProjects": " eu-north1=project-e00a, us-central1=project-e00b;bad =x"}"#).unwrap();
        let pair = |r: &str, p: &str| (r.to_string(), p.to_string());
        assert_eq!(at(&dir).nebius_projects(), [pair("eu-north1", "project-e00a"), pair("us-central1", "project-e00b")]);
    }

    #[test]
    fn save_merges_only_changed_keys() {
        let dir = temp_dir("merge");
        let (mut a, mut b) = (at(&dir), at(&dir)); // the two apps, each with its own cache
        a.set("refresh", json!(60));
        a.set("widgetWidth", json!(420.0)); // app state → this app's store, not the shared file
        a.save();
        b.set("orgName", json!("Acme")); // b's cache predates a's save
        b.save();
        let shared = read_obj(&dir.join("shared.json")).unwrap();
        assert_eq!(shared.get("refresh"), Some(&json!(60)));  // a's change survived b's save
        assert_eq!(shared.get("orgName"), Some(&json!("Acme")));
        assert!(!shared.contains_key("widgetWidth"));
        assert_eq!(read_obj(&dir.join("state.json")).unwrap().get("widgetWidth"), Some(&json!(420.0)));
        let text = std::fs::read_to_string(dir.join("shared.json")).unwrap();
        assert!(text.find("orgName").unwrap() < text.find("refresh").unwrap()); // sorted keys
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(std::fs::metadata(dir.join("shared.json")).unwrap().permissions().mode() & 0o777, 0o600);
            assert_eq!(std::fs::metadata(&dir).unwrap().permissions().mode() & 0o777, 0o700);
        }
        let before = a.clone();
        a.reload_if_changed(); // mtime moved → a sees b's key
        assert_eq!(a.org_name(), "Acme");
        assert!(!a.same_settings(&before)); // …which the poll loop applies
        let mut w = a.clone();
        w.set("widgetWidth", json!(1.0));
        assert!(w.same_settings(&a)); // app state isn't a setting
        std::fs::write(dir.join("shared.json"), "{ broken").unwrap();
        a.reload_if_changed();
        assert_eq!(a.org_name(), "Acme"); // an unreadable file keeps the cache
        a.set("refresh", json!(5));
        assert!(!a.save()); // a hand-broken file is left alone, not replaced by one key — and said so
        assert_eq!(std::fs::read_to_string(dir.join("shared.json")).unwrap(), "{ broken");
        // Launched while it is broken: the app state still loads (set_note builds on the notes in it,
        // and an empty map would have saved over them).
        assert_eq!(at(&dir).raw("widgetWidth"), json!(420.0));
        let mut state_only = at(&dir);
        state_only.set("widgetWidth", json!(420.0));
        assert!(state_only.save()); // nothing for the shared file: its being broken doesn't fail the save
        // A blank file (a `touch`) is an empty one, not a broken one: saves write to it.
        std::fs::write(dir.join("shared.json"), " \n").unwrap();
        a.reload_if_changed();
        a.set("refresh", json!(5));
        a.save();
        assert_eq!(read_obj(&dir.join("shared.json")).unwrap().get("refresh"), Some(&json!(5)));
        // A BOM (Notepad, PowerShell 5.1) is not a broken file; app state in it is not a setting.
        std::fs::write(dir.join("shared.json"), "\u{feff}{\"refresh\": 7, \"widgetWidth\": 1}").unwrap();
        assert_eq!(read_obj(&dir.join("shared.json")).unwrap().get("refresh"), Some(&json!(7)));
        a.reload_if_changed();
        assert_eq!(a.raw("widgetWidth"), json!(420.0)); // this app's store, not the file's copy
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn migrate_fills_missing_and_moves_webhook() {
        let dir = temp_dir("migrate");
        let (old, shared) = (dir.join("state.json"), dir.join("shared.json"));
        std::fs::create_dir_all(&dir).unwrap();
        let prev = json!({"refresh": 60, "orgName": "Acme", "widgetWidth": 400, "slackWebhook": "https://hooks.example.com/x",
                          "repoPath": dir.to_string_lossy(), "saKeyPath": "{\"private_key\": \"x\"}"});
        std::fs::write(&old, prev.to_string()).unwrap();
        std::fs::write(&shared, r#"{"refresh": 10}"#).unwrap(); // the other app made the file first
        // The team template: only shareable keys the file still lacks, never a pasted key.
        std::fs::write(dir.join("gcpilot-settings.json"),
                       r#"{"orgName": "Team", "provisionImage": "img", "refresh": 99, "provisionServiceAccount": "{\"private_key\": \"x\"}"}"#).unwrap();
        let stashed = std::cell::RefCell::new(String::new());
        migrate(&old, &shared, |w| {
            *stashed.borrow_mut() = w.to_string();
            true
        });
        let m = read_obj(&shared).unwrap();
        assert_eq!(m.get("refresh"), Some(&json!(10)));      // never overwritten
        assert_eq!(m.get("orgName"), Some(&json!("Acme")));  // missing → filled from the old store first
        assert_eq!(m.get("provisionImage"), Some(&json!("img"))); // then the team template
        assert!(!m.contains_key("widgetWidth") && !m.contains_key("slackWebhook")); // state / secret stay out
        assert!(!m.contains_key("saKeyPath") && !m.contains_key("provisionServiceAccount")); // a pasted key too, as Save drops it
        assert_eq!(*stashed.borrow(), "https://hooks.example.com/x");
        let o = read_obj(&old).unwrap();
        assert!(!o.contains_key("slackWebhook"));             // moved out of the old store…
        assert!(!o.contains_key("saKeyPath"));                // …the pasted key dropped from it too…
        assert_eq!(o.get("refresh"), Some(&json!(60)));      // …which is otherwise untouched
        assert_eq!(o.get("widgetWidth"), Some(&json!(400)));
        // Once only: a key the user then removes from the file is not brought back by a relaunch.
        edit_json(&shared, |m| {
            m.remove("refresh");
        });
        migrate(&old, &shared, |_| true);
        assert!(!read_obj(&shared).unwrap().contains_key("refresh"));
        // No shared file yet → created from the old store; a failed stash keeps the webhook.
        std::fs::remove_file(&shared).unwrap();
        std::fs::write(&old, prev.to_string()).unwrap();
        migrate(&old, &shared, |_| false);
        assert_eq!(read_obj(&shared).unwrap().get("refresh"), Some(&json!(60)));
        assert!(read_obj(&old).unwrap().contains_key("slackWebhook"));
        // An old build's team seed (no personal key but repoPath): the old store's shareable keys win,
        // as they did when that build read it. Same fixture as the Swift selfcheck.
        std::fs::write(&shared, json!({"provisionImage": "team", "repoPath": dir.to_string_lossy()}).to_string()).unwrap();
        std::fs::write(&old, r#"{"provisionImage": "mine"}"#).unwrap();
        migrate(&old, &shared, |_| true);
        assert_eq!(read_obj(&shared).unwrap().get("provisionImage"), Some(&json!("mine")));
        // A file that can't be written (its dir can't be made) leaves the migration for next launch.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let ro = dir.join("ro");
            std::fs::create_dir(&ro).unwrap();
            std::fs::set_permissions(&ro, std::fs::Permissions::from_mode(0o500)).unwrap();
            let fresh = dir.join("fresh.json");
            std::fs::write(&fresh, r#"{"refresh": 60}"#).unwrap();
            migrate(&fresh, &ro.join("x").join("shared.json"), |_| true);
            assert!(!read_obj(&fresh).unwrap().contains_key(MIGRATED));
            std::fs::set_permissions(&ro, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn defaults() {
        let s = store(json!({}));
        assert_eq!(s.refresh(), config::DEFAULT_REFRESH);
        // Unknown enum values read as the default, as Swift's UtilStat / LeaderPeriod do.
        let odd = store(json!({"utilStat": "Median ", "leaderPeriod": "month"}));
        assert_eq!((odd.util_stat(), odd.leader_period()), ("average".into(), "Monthly".into()));
        assert_eq!(store(json!({"nameFilter": " alice "})).name_filter(), "alice");
        assert_eq!(store(json!({"nameFilter": " Alice.Smith "})).name_filter(), "alice-smith"); // as Add machine names it
        // 1/0 are bools, as Swift's `as? Bool` reads them; another number is not.
        assert!(!store(json!({"keepOnTop": 0})).keep_on_top() && store(json!({"keepOnTop": 2})).keep_on_top());
        assert!(!store(json!({"provisionProfiles": [{"name": "p", "externalIP": 0}]})).provision_external_ip());
        // A pasted key is dropped from any field (Save, Load…); a '{' start and >1 KB only from saKeyPath.
        // Same fixture as the Swift selfcheck.
        let key = |k: &str, v: Value| holds_key(k, &v);
        let pem = concat!("-----BEGIN ", "PRIVATE KEY-----"); // split, so secret scanners don't flag the fixture
        assert!(key("saKeyPath", json!(r#" {"type": "service_account""#)) && key("saKeyPath", json!("x \"private_key\": y")));
        assert!(key("saKeyPath", json!(format!("{pem}MIIE"))) && key("saKeyPath", json!("ewog".repeat(300)))); // PEM, base64 JSON
        assert!(!key("saKeyPath", json!("/opt/keys/sa.json")) && !key("saKeyPath", json!(r"C:\keys\sa.json")));
        assert!(key("provisionServiceAccount", json!("{\"private_key\": \"x\"}")));
        assert!(key("provisionProfiles", json!([{"name": "p", "serviceAccount": format!("{pem}\nMIIE")}])));
        assert!(!key("provisionSubnet", json!("{region}-gpu")) && !key("projectIDs", json!("my-project,".repeat(120))));
        assert!(s.keep_on_top());
        assert!(!s.use_billing_catalog());
        assert!(!s.leaderboard_on());   // spend panels are opt-in now
        assert!(!s.accrued_spend_on());
        // Hand-edits read as Swift's loadFileSettings reads them: clamped, and 30.0 is 30.
        let odd = store(json!({"alertThreshold": 150, "autoCloseDurationMin": 0, "leaderboardN": -1,
                               "alertDurationMin": 30.0, "refresh": 1}));
        assert_eq!((odd.alert_threshold(), odd.auto_close_duration_min(), odd.leaderboard_n()), (100.0, 1, 1));
        assert_eq!((odd.alert_duration_min(), odd.refresh()), (30, 5));
    }
}
