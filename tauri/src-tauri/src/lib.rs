//! Tauri v2 app shell: transparent always-on-top widget window, tray menu, the
//! background poll loop, and the command/event surface the frontend talks to.
//! Ports AppDelegate.swift (window/tray/menu) + MeterModel.poll (loop).

#![recursion_limit = "256"] // get_settings' json! literal outgrew the default 128

mod advisor;
mod alerts;
mod auth;
mod billing;
mod billing_catalog;
mod client;
mod config;
mod gcp;
mod gpuprobe;
mod model;
mod nebius;
mod pending;
mod pricing;
mod provisioning;
mod settings;
mod transfer;
mod tray;
mod updater;
mod windows;

use client::Client;
use pending::PendingBox;
use settings::Settings;

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::json;
use tauri::menu::{CheckMenuItemBuilder, MenuBuilder, MenuItemBuilder, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, Manager, State, WebviewUrl, WebviewWindowBuilder};
use tokio::sync::Notify;

pub struct AppState {
    settings: Mutex<Settings>,
    client: Arc<Client>,
    wake: Arc<Notify>,
    pending: Mutex<Vec<PendingBox>>,
    cancels: Mutex<HashMap<String, Arc<AtomicBool>>>,
    detail_box: Mutex<Option<serde_json::Value>>,
    /// Real-time SSH GPU+CPU stats per box id (short-lived) → overlaid onto the main-window rows.
    /// By id, as the Swift app: same-named boxes in two zones and a recreated box are different boxes.
    fresh_stats: Mutex<HashMap<String, (Vec<model::GpuStat>, Option<gpuprobe::SysStat>, Instant)>>,
    /// Box id -> its last failed SSH probe (see probe_due).
    probe_failed: Mutex<HashMap<String, Instant>>,
    /// Box ids with an SSH probe in flight: a probe can take PROBE_TIMEOUT_SECS, longer than a poll.
    probing: Mutex<HashSet<String>>,
    /// Boxes absent from the last poll(s): id -> (name, consecutive misses). See detect_events.
    missing_boxes: Mutex<HashMap<String, (String, u32)>>,
    /// Rolling SSH-probe history per box id (epoch-secs, gpus) → detail-chart fallback for boxes
    /// GCP publishes no Monitoring GPU series for (partial A3, A100, …).
    probe_history: Mutex<HashMap<String, Vec<(i64, Vec<model::GpuStat>)>>>,
    /// Locally-sampled box CPU/RAM history — GCP publishes no series for either.
    sys_history: Mutex<HashMap<String, Vec<(i64, gpuprobe::SysStat)>>>,
    /// Last emitted snapshot, so secondary windows (usage plot, Team) can read live data.
    last_snapshot: Mutex<model::Snapshot>,
    /// Boxes the user asked to close, until they actually vanish (shown as "closing…").
    closing: Mutex<HashSet<String>>,
    // --- alert / auto-close / notify evaluation state (ports MeterModel's tracking) ---
    /// id -> name last poll (preempt/ready detection); None until a baseline exists (tally).
    known_boxes: Mutex<Option<HashMap<String, String>>>,
    /// The sign-in banner's command last poll (sign_in_need): it opens once per episode.
    sign_in_shown: Mutex<Option<&'static str>>,
    below_since: Mutex<HashMap<String, Instant>>, // id -> when util first went below the alert threshold
    fired: Mutex<HashSet<String>>,                // ids already alerted this low episode
    close_below_since: Mutex<HashMap<String, Instant>>,
    close_fired: Mutex<HashSet<String>>,
    /// Box id -> when its auto-close countdown ends and the box is deleted (countdown_step).
    close_at: Mutex<HashMap<String, Instant>>,
    /// Active price alerts (watch a config for an obtainable region ≤ a target $/hr).
    alerts: Mutex<Vec<alerts::PriceAlert>>,
    /// A price-alert check is running (beside the poll loop: it can take minutes of advice calls).
    alert_check: AtomicBool,
    /// The audit windows are recomputing (beside the poll loop too: ~1 min of Logging and BigQuery).
    windows_busy: AtomicBool,
    /// Latest version the 24h check found newer, handed to the update popup so it doesn't re-fetch
    /// (and can't contradict the check that opened it).
    pending_update: Mutex<Option<String>>,
    /// Add-machine menu caches (60s TTL): reopening the menu re-fetched prices, obtainability and
    /// 30-day preemption for every region (dozens of gcloud calls) each time. Cache so a reopen
    /// within the TTL is instant; cleared when the provision profile changes.
    add_offered_cache: Mutex<HashMap<String, (Vec<String>, Instant)>>, // machine type|accelerator
    add_prices_cache: Mutex<HashMap<String, (Quote, Instant)>>, // gpu|count|spot|scope|zones (quote)
    // Per-REGION so a mid-load window exit remembers each region that landed (reopen fetches only
    // the ones still missing). Keyed "gpu|count|spot|region".
    add_avail_cache: Mutex<HashMap<String, (serde_json::Value, Instant)>>,
    /// Tray hover text (tray::tip_text of the last snapshot), so a hover between polls shows it.
    tray_tip: Mutex<String>,
    /// The placing count the tray icon shows (tray_placing): it changes without the hover text.
    tray_placing: AtomicUsize,
    /// The hovered tray icon's rect ([x, y, w, h], physical px) while the hover tip is up; None = hidden.
    tray_hover: Mutex<Option<[f64; 4]>>,
    /// The last left-click release on the tray icon; a second one within DOUBLE_CLICK replaces it,
    /// which is what cancels the first click's pending menu (on_tray_event).
    tray_last_up: Mutex<Option<Instant>>,
}

impl AppState {
    /// The settings, re-read first if the shared file changed on disk (the other app wrote it).
    fn settings(&self) -> std::sync::MutexGuard<'_, Settings> {
        let mut s = self.settings.lock().unwrap();
        s.reload_if_changed();
        s
    }
}

const ADD_MENU_TTL: Duration = Duration::from_secs(60);

/// Per-region $/hr, cheapest first, unpriced last (quote).
type Quote = Vec<(String, Option<f64>)>;

// ---------- commands ----------

#[tauri::command]
fn boot_info(state: State<AppState>) -> serde_json::Value {
    let s = state.settings();
    json!({
        "version": config::VERSION,
        "orgName": s.org_name(),
        "refresh": s.refresh(),
        "widgetOpacity": s.widget_opacity(),
        "nameFilter": s.name_filter(),
        "accruedSpendOn": s.accrued_spend_on(),
        "leaderboardOn": s.leaderboard_on(),
        "leaderboardN": s.leaderboard_n(),
        "leaderPeriod": s.leader_period(),
        "utilStat": s.util_stat(),
        "utilSources": s.util_sources(),
        "alertCountsNet": s.flag("alertCountsNet", true),
        "alertThreshold": s.alert_threshold(),
        "boxNotes": s.raw("boxNotes"),   // the rows' ✎ and tooltip quote
    })
}

#[tauri::command]
fn refresh_now(state: State<AppState>) {
    state.wake.notify_one();
}

/// Add an IP/name to the watch list (a box to always show even when it doesn't match the name
/// filter). No-op if blank or already present. Persists + re-polls so it appears right away.
#[tauri::command]
fn add_watch(app: AppHandle, entry: String) {
    let e = entry.trim().to_string();
    if e.is_empty() {
        return;
    }
    let st = app.state::<AppState>();
    {
        let mut s = st.settings();
        let mut list = s.watch_list();
        if !list.iter().any(|x| x == &e) {
            list.push(e);
        }
        s.set("watchList", json!(list));
        s.save();
    }
    let _ = app.emit("settings_changed", ());
    st.wake.notify_one();
}

/// Remove an exact entry from the watch list. Persists + re-polls.
#[tauri::command]
fn remove_watch(app: AppHandle, entry: String) {
    let st = app.state::<AppState>();
    {
        let mut s = st.settings();
        let list: Vec<String> = s.watch_list().into_iter().filter(|x| x != &entry).collect();
        s.set("watchList", json!(list));
        s.save();
    }
    let _ = app.emit("settings_changed", ());
    st.wake.notify_one();
}

/// Watch-list entries matching a box (by name or IP). Empty = not on the watch list — the detail
/// window uses this to decide whether to show "Remove from watch list", and which entries to drop.
#[tauri::command]
fn watch_match(state: State<AppState>, name: String, ip: String) -> Vec<String> {
    let s = state.settings();
    settings::watch_matches(&s.watch_list(), &name, &ip)
}

/// Where a window of `size` at `pos` goes to be fully visible: inside the work area it overlaps most,
/// moved as little as it takes; on none (its display unplugged or moved while it was hidden), top-right
/// of `fallback`, `margin` in. Physical pixels; an area is (x, y, width, height). A window bigger than
/// its area keeps its top-left corner in it.
fn on_screen(pos: (f64, f64), size: (f64, f64), areas: &[(f64, f64, f64, f64)], fallback: (f64, f64, f64, f64), margin: f64) -> (f64, f64) {
    let overlap = |a: &(f64, f64, f64, f64)| {
        let w = (pos.0 + size.0).min(a.0 + a.2) - pos.0.max(a.0);
        let h = (pos.1 + size.1).min(a.1 + a.3) - pos.1.max(a.1);
        w.max(0.0) * h.max(0.0)
    };
    match areas.iter().filter(|a| overlap(a) > 0.0).max_by(|a, b| overlap(a).total_cmp(&overlap(b))) {
        Some(a) => (pos.0.min(a.0 + a.2 - size.0).max(a.0), pos.1.min(a.1 + a.3 - size.1).max(a.1)),
        None => ((fallback.0 + fallback.2 - size.0 - margin).max(fallback.0), fallback.1 + margin),
    }
}

/// Put `w` at `at` (its top-left corner, physical) as a `size` window, moved fully onto a screen
/// (on_screen). Every resize ends here: macOS grows a window from its bottom-left corner, so a widget
/// re-fit taller at each refresh crept up past the top of the screen.
fn place(w: &tauri::WebviewWindow, at: tauri::PhysicalPosition<i32>, size: tauri::LogicalSize<f64>) {
    let sf = w.scale_factor().unwrap_or(1.0);
    let area = |m: &tauri::Monitor| {
        let a = m.work_area();
        (a.position.x as f64, a.position.y as f64, a.size.width as f64, a.size.height as f64)
    };
    let areas: Vec<_> = w.available_monitors().unwrap_or_default().iter().map(area).collect();
    let (mut x, mut y) = (at.x as f64, at.y as f64);
    if let Some(f) = w.primary_monitor().ok().flatten().map(|m| area(&m)).or_else(|| areas.first().copied()) {
        (x, y) = on_screen((x, y), (size.width * sf, size.height * sf), &areas, f, 20.0 * sf);
    }
    let _ = w.set_position(tauri::PhysicalPosition::new(x.round() as i32, y.round() as i32));
}

/// Frontend measures its content and asks the window to fit it.
#[tauri::command]
fn resize(app: AppHandle, width: f64, height: f64) {
    if let Some(w) = app.get_webview_window("widget") {
        let (at, size) = (w.outer_position(), tauri::LogicalSize::new(width.max(160.0), height.max(90.0)));
        let _ = w.set_size(size);
        if let Ok(at) = at {
            place(&w, at, size);
        }
    }
}

/// Size the calling window to the content its webview measured, clamped to the monitor it sits on,
/// and report back what was applied (autofit.js compares against it to tell a user drag from one of
/// its own fits). Windows therefore open fully visible; the page's own overflow scrolls only when
/// the content genuinely can't fit the screen, or once the user shrinks the window.
#[tauri::command]
fn fit_window(window: tauri::WebviewWindow, width: f64, height: f64) -> (f64, f64) {
    // Floors and margins mirror MeterLayout.fitted: a page whose data hasn't landed yet must not
    // shrink the window to a sliver, and a fitted one stays clear of the menu bar, Dock and taskbar.
    let mut w = width.max(200.0);
    let mut h = height.max(200.0);
    if let Ok(Some(mon)) = window.current_monitor() {
        let (sf, wa) = (mon.scale_factor(), mon.work_area());
        w = w.min(wa.size.width as f64 / sf - 40.0);
        h = h.min(wa.size.height as f64 / sf - 60.0);
    }
    let (at, size) = (window.outer_position(), tauri::LogicalSize::new(w, h));
    let _ = window.set_size(size);
    if let Ok(at) = at {
        place(&window, at, size);
    }
    (w, h)
}

/// Widget transparency (0.3–1.0): persist + tell the widget to apply it live. The card CSS opacity
/// is the cross-platform way to fade a transparent window (no native NSWindow.alphaValue plumbing).
#[tauri::command]
fn set_widget_opacity(app: AppHandle, value: f64) {
    let v = value.clamp(0.3, 1.0);
    {
        let st = app.state::<AppState>();
        let mut s = st.settings();
        s.set("widgetOpacity", json!(v));
        s.save();
    }
    let _ = app.emit("widget_opacity", v);
}

/// Persist the widget width chosen by corner-drag so the size returns on the next launch.
#[tauri::command]
fn set_widget_width(app: AppHandle, width: f64) {
    let st = app.state::<AppState>();
    let mut s = st.settings();
    s.set("widgetWidth", json!(width.clamp(180.0, 900.0)));
    s.save();
}

/// Shown after launching `gcloud auth login`; app.js drops it on the first successful snapshot.
const SIGN_IN_HINT: &str = "complete sign-in in the terminal; the meter recovers automatically";

/// Launch `gcloud auth login` in a terminal (browser OAuth). Off the main thread: finding gcloud
/// may ask a login shell, which can take seconds.
#[tauri::command(async)]
fn sign_in(app: AppHandle) {
    let Some(gcloud) = auth::gcloud() else {
        let _ = app.emit("provision_status", "gcloud not found — install Google Cloud SDK first");
        return;
    };
    // Windows: the bare command. gcloud() proved it is there, the Cloud SDK installer puts its bin
    // on PATH, and its path ("…\Google\Cloud SDK\…", maybe "Program Files (x86)") has a space,
    // which `cmd /K` can't keep inside one word (terminal_line).
    let gcloud = if cfg!(windows) { "gcloud".to_string() } else { gcloud };
    if !open_terminal(&[gcloud.as_str(), "auth", "login"]) {
        let _ = app.emit("provision_status", format!("can't open a terminal for {gcloud} — run: gcloud auth login"));
        return;
    }
    // The widget clears this banner itself once a poll succeeds (see SIGN_IN_HINT in app.js).
    let _ = app.emit("provision_status", SIGN_IN_HINT);
}

/// Sign in to Nebius from the status pill: the CLI's browser sign-in (in WSL on Windows), its page
/// opened here, then a poll so the error clears. The CLI waits up to 10 min for the browser.
#[tauri::command]
async fn nebius_sign_in(app: AppHandle) {
    static BUSY: AtomicBool = AtomicBool::new(false);
    let say = |m: String| {
        let _ = app.emit("provision_status", m);
    };
    if BUSY.swap(true, Ordering::SeqCst) {
        return say("Nebius sign-in is already open: finish it in your browser".into()); // a second click
    }
    let opened = |url: &str| {
        open_url(url);
        say("Nebius sign-in: finish it in the browser page that opened".into());
    };
    match nebius::sign_in(opened).await {
        Ok(()) => {
            say("Nebius: signed in".into());
            app.state::<AppState>().wake.notify_one();
        }
        Err(e) => say(format!("Nebius sign-in failed: {e}")),
    }
    BUSY.store(false, Ordering::SeqCst);
}

/// `argv` as one terminal line; None, so nothing runs, unless every char is in the allowlist (as
/// Exec.terminalLine): the words are GCP-returned names and the resolved gcloud path. Each word goes to
/// the shell single-quoted, so a path with a space stays one word, and with no quote, backslash, `$` or
/// `;` allowed, none can break out of the quotes or AppleScript's `do script "…"`. Windows' cmd has no
/// single quotes, and `start cmd /K` can't keep a double-quoted word whole: there the words go bare, and
/// one with a space is refused.
fn terminal_line<S: AsRef<str>>(argv: &[S]) -> Option<String> {
    let word = |a: &str| {
        a.chars().all(|c| c.is_ascii_alphanumeric() || " ._/=-".contains(c)) && !(cfg!(windows) && a.contains(' '))
    };
    let quote = |a: &str| if cfg!(windows) { a.to_string() } else { format!("'{a}'") };
    argv.iter()
        .all(|a| word(a.as_ref()))
        .then(|| argv.iter().map(|a| quote(a.as_ref())).collect::<Vec<_>>().join(" "))
}

/// Run `argv` in a new terminal: false, and nothing runs, when terminal_line refuses it or no terminal
/// starts. Exec.openInTerminal.
fn open_terminal<S: AsRef<str>>(argv: &[S]) -> bool {
    let Some(line) = terminal_line(argv) else { return false };
    #[cfg(target_os = "macos")]
    let spawned = std::process::Command::new("/usr/bin/osascript")
        .args(["-e", &format!("tell application \"Terminal\" to do script \"{line}\""), "-e", "tell application \"Terminal\" to activate"])
        .spawn();
    #[cfg(target_os = "windows")]
    let spawned = std::process::Command::new("cmd").args(["/C", "start", "cmd", "/K", &line]).spawn();
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    let spawned = std::process::Command::new("x-terminal-emulator").args(["-e", "sh", "-c", &line]).spawn();
    spawned.is_ok()
}

// ---------- shared mutations (used by commands AND tray menu) ----------

fn apply_keep_on_top(app: &AppHandle, value: bool) {
    {
        let st = app.state::<AppState>();
        let mut s = st.settings();
        s.set("keepOnTop", json!(value));
        s.save();
    }
    // Every window follows the widget: on = floats above everything (a popup can't slip behind
    // other windows when you click away), off = normal. The tray hover tip and the toasts always float.
    for (label, w) in app.webview_windows() {
        if label != "traytip" && label != "toast" {
            let _ = w.set_always_on_top(value);
        }
    }
    #[cfg(target_os = "macos")]
    if let Some(w) = app.get_webview_window("widget") {
        let _ = w.set_visible_on_all_workspaces(value);
    }
    update_tray(app);
}

/// Tray mode: the floating widget hides and the tray icon (always there) carries the UI. The
/// tray menu is rebuilt for the flipped title; the widget's own menu is built per popup.
fn apply_tray_mode(app: &AppHandle, on: bool) {
    {
        let st = app.state::<AppState>();
        let mut s = st.settings();
        s.set("trayMode", json!(on));
        s.save();
    }
    if let Some(w) = app.get_webview_window("widget") {
        // A hidden window keeps its place when its display is unplugged or moved: back onto a screen first.
        if let (false, Ok(at), Ok(sz), Ok(sf)) = (on, w.outer_position(), w.outer_size(), w.scale_factor()) {
            place(&w, at, sz.to_logical(sf));
        }
        let _ = if on { w.hide() } else { w.show() };
    }
    // What a double-click's first press may have opened goes with the widget (swift: the popover).
    // Closed, not hidden: a hidden page keeps its 30s SSH probe and Monitoring query running.
    if let (true, Some(d)) = (on, app.get_webview_window("detail")) {
        let _ = d.close();
    }
    update_tray(app);
}

/// Double-clicking the widget (app.js) = tray mode.
#[tauri::command]
fn enter_tray_mode(app: AppHandle) {
    apply_tray_mode(&app, true);
}

// ---------- tray menu ----------

/// The one menu, for the tray icon and the widget's right-click alike.
fn build_menu(app: &AppHandle) -> tauri::Result<tauri::menu::Menu<tauri::Wry>> {
    let (tray_mode, keep) = {
        let st = app.state::<AppState>();
        let s = st.settings();
        (s.flag("trayMode", false), s.keep_on_top())
    };
    let keep_item = CheckMenuItemBuilder::with_id("keep_on_top", "Keep on top of other windows").checked(keep).build(app)?;
    let tray_item = MenuItemBuilder::with_id("tray_mode", if tray_mode { "Show Widget" } else { "Hide Widget" }).build(app)?;
    let refresh_now = MenuItemBuilder::with_id("refresh_now", "Refresh now").build(app)?;
    let add_machine = MenuItemBuilder::with_id("add_machine", "🖥️  Add machine…").accelerator("CmdOrCtrl+N").build(app)?;
    let price_alert = MenuItemBuilder::with_id("price_alert", "🔔  Create price alert…").build(app)?;
    let team_item = MenuItemBuilder::with_id("team", "Team GPU usage…").build(app)?;
    let advisor_item = MenuItemBuilder::with_id("advisor", "Commitment advisor…").build(app)?;
    let settings_item = MenuItemBuilder::with_id("settings", "Settings…").accelerator("CmdOrCtrl+,").build(app)?;
    let quit_item = MenuItemBuilder::with_id("quit", "Exit").accelerator("CmdOrCtrl+Q").build(app)?;

    let mut b = MenuBuilder::new(app).item(&tray_item); // the widget toggle always comes first
    if !tray_mode {
        b = b.item(&keep_item); // there is no floating widget to keep on top in tray mode
    }
    b.item(&PredefinedMenuItem::separator(app)?)
        .item(&add_machine)
        .item(&price_alert)
        .item(&team_item)
        .item(&advisor_item)
        .item(&refresh_now)
        .item(&settings_item)
        .item(&PredefinedMenuItem::separator(app)?)
        .item(&quit_item)
        .build()
}

fn update_tray(app: &AppHandle) {
    if let (Some(tray), Ok(menu)) = (app.tray_by_id("main"), build_menu(app)) {
        let _ = tray.set_menu(Some(menu));
    }
}

fn on_menu(app: &AppHandle, id: &str) {
    match id {
        "keep_on_top" => {
            let cur = {
                let st = app.state::<AppState>();
                let s = st.settings();
                s.keep_on_top()
            };
            apply_keep_on_top(app, !cur);
        }
        "tray_mode" => {
            let cur = app.state::<AppState>().settings().flag("trayMode", false);
            apply_tray_mode(app, !cur);
        }
        "add_machine" => open_win(app, "add-machine", "add-machine.html", "Add Machine", 480.0, 772.0),
        "price_alert" => open_win(app, "price-alert", "price-alert.html", "Create Price Alert", 480.0, 772.0),
        "team" => open_win(app, "team", "team.html", "Team GPU usage", 460.0, 560.0),
        "advisor" => open_win(app, "advisor", "advisor.html", "Commitment Advisor", 480.0, 600.0),
        "refresh_now" => app.state::<AppState>().wake.notify_one(),
        "settings" => open_settings(app.clone()),
        "quit" => app.exit(0),
        // A popup's right-click Refresh: reload that window, as WebKit's own "Reload" did.
        id if id.starts_with(REFRESH_WIN) => {
            if let Some(w) = app.get_webview_window(&id[REFRESH_WIN.len()..]) {
                let _ = w.eval("location.reload()");
            }
        }
        _ => {}
    }
}

/// Menu id prefix of a popup's right-click Refresh; the window label follows it.
const REFRESH_WIN: &str = "refresh_win:";

/// A popup's right-click menu: one item, "Refresh", in place of WebKit's default "Reload" (Shaul,
/// 2026-11-26: "rename it to refresh"). A text field keeps the default menu for Cut/Copy/Paste.
const RIGHT_CLICK_REFRESH: &str = r#"document.addEventListener("contextmenu", (e) => {
  if (e.target.closest("input, textarea, [contenteditable]")) return;
  e.preventDefault();
  window.__TAURI__.core.invoke("show_refresh_menu").catch(() => {});
});"#;

#[tauri::command]
fn show_refresh_menu(app: AppHandle, window: tauri::WebviewWindow) {
    let id = format!("{REFRESH_WIN}{}", window.label());
    if let Ok(menu) = MenuItemBuilder::with_id(id, "Refresh").build(&app)
        .and_then(|item| MenuBuilder::new(&app).item(&item).build())
    {
        let _ = window.popup_menu(&menu);
    }
}

// ---------- provisioning / add-machine ----------

#[tauri::command]
fn provision_gpus(state: State<AppState>) -> serde_json::Value {
    let nebius = !state.settings().nebius_projects().is_empty();
    let arr: Vec<serde_json::Value> = config::GPUS
        .iter()
        .filter(|g| !counts(g, nebius).is_empty()) // B300 only with Nebius set up
        .map(|g| {
            json!({
                "name": g.name, "isCpu": g.is_cpu(), "vramGb": g.vram_gb,
                "counts": counts(g, nebius),
                "machineTypes": g.machine_types.iter().map(|(c, m)| (c.to_string(), *m)).collect::<HashMap<_, _>>(),
            })
        })
        .collect();
    json!(arr)
}

/// The counts `g` comes in: its GCP machine types', and with `nebius` Nebius's, ascending.
fn counts(g: &config::Gpu, nebius: bool) -> Vec<i64> {
    let neb = if nebius { nebius::counts(g.name) } else { vec![] };
    let mut c: Vec<i64> = g.machine_types.iter().map(|m| m.0).chain(neb).collect();
    c.sort_unstable();
    c.dedup();
    c
}

/// <identifier>-<gpu>-<count>g-<suffix> (<count>c for a CPU type, whose count is vCPUs) as a name GCE
/// takes ([a-z]([-a-z0-9]{0,61}[a-z0-9])?): gce_chars, a 'g' in front unless it starts with a letter,
/// at most 63 chars (ports Model.machineName).
fn make_machine_name(name_filter: &str, gpu: &str, count: i64, suffix: &str) -> String {
    let id = if name_filter.is_empty() { "gpu" } else { name_filter };
    let unit = if config::provision_gpu(gpu).is_some_and(config::Gpu::is_cpu) { "c" } else { "g" };
    let mut n = settings::gce_chars(&format!("{id}-{gpu}-{count}{unit}-{suffix}"));
    if !n.starts_with(|c: char| c.is_ascii_lowercase()) {
        n.insert(0, 'g');
    }
    n.truncate(63);
    n.trim_end_matches('-').to_string()
}

#[tauri::command]
fn machine_name(state: State<AppState>, gpu: String, count: i64, suffix: String) -> String {
    make_machine_name(&state.settings().name_filter(), &gpu, count, &suffix)
}

/// The zones GCP offers `g`'s `count` shape in (gcp::offered_zones, as gcloud's active account, as
/// every zone check), cached 60s per machine type (and GPU, for an n1 host); [] when unknown.
/// Model.offeredZonesCached.
async fn offered_cached(state: &AppState, g: &config::Gpu, count: i64) -> Vec<String> {
    let Some(mt) = g.machine_type(count) else { return vec![] };
    let key = format!("{mt}|{}", g.accelerator);
    if let Some((v, at)) = state.add_offered_cache.lock().unwrap().get(&key) {
        if at.elapsed() < ADD_MENU_TTL {
            return v.clone();
        }
    }
    let project = state.settings().provision_project();
    if project.is_empty() {
        return vec![];
    }
    let v = match state.client.gcloud_token().await {
        Ok(token) => gcp::offered_zones(&token, &project, mt, g.accelerator).await,
        Err(_) => vec![],
    };
    state.add_offered_cache.lock().unwrap().insert(key, (v.clone(), Instant::now()));
    v
}

/// The zones in `scope` that offer this shape, for the Add-machine capacity line: the live list;
/// for a CPU type, the zones a create would try (the zones setting when set).
#[tauri::command]
async fn offered_zones(state: State<'_, AppState>, gpu: String, count: i64, scope: String) -> Result<Vec<String>, ()> {
    let Some(g) = config::provision_gpu(&gpu) else { return Ok(vec![]) };
    let live = offered_cached(&state, g, count).await;
    if g.is_cpu() {
        return Ok(config::zones_for(g, &scope, &state.settings().provision_zones(), &live));
    }
    Ok(live.into_iter().filter(|z| config::in_scope(&scope, z)).collect())
}

/// Per-region $/hr for `count` of `gpu` over the regions of `scope`, cheapest first (unpriced last),
/// cached 60s when priced: the Add-machine and price-alert tables and both alert checks quote here.
async fn quote(st: &AppState, gpu: &str, count: i64, spot: bool, scope: &str) -> Quote {
    let Some(g) = config::provision_gpu(gpu) else { return vec![] };
    let settings = st.settings().clone();
    let custom = settings.provision_zones();
    let key = format!("{gpu}|{count}|{spot}|{scope}|{}", custom.join(","));
    if let Some((v, at)) = st.add_prices_cache.lock().unwrap().get(&key) {
        if at.elapsed() < ADD_MENU_TTL {
            return v.clone();
        }
    }
    let mut priced = Vec::new();
    if let Some(mt) = g.machine_type(count) {
        let live = if g.is_cpu() { offered_cached(st, g, count).await } else { vec![] };
        let mut regions: Vec<String> = Vec::new();
        for z in config::zones_for(g, scope, &custom, &live) {
            let r = model::region_from_zone(&z);
            if !regions.contains(&r) {
                regions.push(r);
            }
        }
        // An n1 host is priced with the GPUs it will carry; bundled types ignore `attached`.
        let accel = pricing::accel_name(g.accelerator);
        priced = st.client.region_prices(&settings, mt, spot, &regions, Some((&accel, count))).await;
    }
    if spot {
        let neb = nebius::quote(gpu, count, scope, &settings.nebius_projects()).await;
        priced.extend(neb.into_iter().map(|(r, hr, _)| (r, Some(hr))));
        priced.sort_by(client::by_price);
    }
    // Cache only a priced answer: a failed one would pin an all-— table for 60 s.
    if priced.iter().any(|(_, hr)| hr.is_some()) {
        st.add_prices_cache.lock().unwrap().insert(key, (priced.clone(), Instant::now()));
    }
    priced
}

#[tauri::command]
async fn region_prices(state: State<'_, AppState>, gpu: String, count: i64, provisioning: String, scope: String) -> Result<serde_json::Value, ()> {
    let priced = quote(&state, &gpu, count, provisioning == "spot", &scope).await;
    let neb = state.settings().nebius_projects();
    let avg = nebius::quote(&gpu, count, &scope, &neb).await; // the 7-day mean beside a Nebius price (cached: no second fetch)
    let avg_of = |r: &str| avg.iter().find(|a| a.0 == r).map(|a| a.2);
    Ok(json!(priced.into_iter().map(|(region, hr)| json!({ "region": region, "hr": hr, "avg": avg_of(&region) })).collect::<Vec<_>>()))
}

/// Per-region availability for the Add-machine picker: obtainability and 30-day preemption (spot),
/// and GPU quota. Each region runs concurrently and is EMITTED as it lands (`avail_row` event, tagged
/// with `token`), so rows fill in one-by-one instead of waiting for the slowest — and every gcloud
/// call in it is killed at provisioning's ADVICE_TIMEOUT, so one hung call can't stall (or block) the
/// rest. Resolves once every row is in.
#[tauri::command]
async fn region_availability(
    app: AppHandle,
    state: State<'_, AppState>,
    gpu: String,
    count: i64,
    provisioning: String,
    regions: Vec<String>,
    token: i64,
) -> Result<(), ()> {
    let spot = provisioning == "spot";
    // ponytail: availability for the first 8 regions only (several gcloud calls each); raise if the
    // table needs more.
    const REGION_AVAIL_MAX: usize = 8;
    let Some(g) = config::provision_gpu(&gpu) else { return Ok(()) };
    let Some(mt) = g.machine_type(count) else { return Ok(()) };
    let (mt, acc) = (mt.to_string(), g.accelerator.to_string());
    let mts: Vec<String> = g.machine_types.iter().map(|(_, m)| m.to_string()).collect();
    let projects = state.settings().advice_projects();
    if projects.iter().all(|p| p.is_empty()) {
        return Ok(());
    }
    // For the Cloud-Quotas usage fill: the quota is the provisioning project's, so every box in it
    // (not just yours) and none from the other scanned projects.
    let fleet: Vec<model::Row> = {
        let snap = state.last_snapshot.lock().unwrap();
        snap.all_rows.iter().filter(|r| r.project == projects[0]).cloned().collect()
    };

    // Per-region cache: emit any fresh (<60s) region instantly, fetch only the ones still missing.
    // So exiting the menu mid-load remembers what loaded, and reopen resumes the rest.
    let mut to_fetch: Vec<String> = Vec::new();
    {
        let cache = state.add_avail_cache.lock().unwrap();
        for region in regions.into_iter().filter(|r| nebius::region(r).is_none()).take(REGION_AVAIL_MAX) {
            let rk = format!("{gpu}|{count}|{provisioning}|{region}");
            match cache.get(&rk) {
                Some((v, at)) if at.elapsed() < ADD_MENU_TTL => {
                    let _ = app.emit("avail_row", json!({ "token": token, "row": v }));
                }
                _ => to_fetch.push(region),
            }
        }
    }

    let mut set = tokio::task::JoinSet::new();
    for region in to_fetch {
        let (mt, acc, projects) = (mt.clone(), acc.clone(), projects.clone());
        set.spawn(async move {
            let obtain = provisioning::obtainability(&mt, &region, &projects, spot).await;
            let (score, zone, uptime) = match obtain {
                Some(t) => (Some(t.0), t.1, Some(t.2)),
                None => (None, String::new(), None),
            };
            let preempt = if spot && !zone.is_empty() {
                provisioning::preemption_rate_30d(&mt, &zone, &projects).await
            } else {
                None
            };
            let q = provisioning::quota(&acc, spot, &region, &projects[0]).await; // the provisioning project's
            json!({
                "region": region,
                "obtainability": score,
                "estUptimeHrs": uptime.map(|s| s / 3600.0),
                "preemptionRate": preempt,
                "quotaLimit": q.map(|x| x.0),
                "quotaUsage": q.and_then(|x| x.1),
            })
        });
    }

    while let Some(res) = set.join_next().await {
        let Ok(mut v) = res else { continue };
        // Cloud-Quotas path returns a limit but no usage — fill from our own already-polled fleet.
        if !v["quotaLimit"].is_null() && v["quotaUsage"].is_null() {
            let region = v["region"].as_str().unwrap_or("");
            let used: i64 = fleet
                .iter()
                .filter(|r| mts.iter().any(|m| m == &r.machine_type) && r.spot == spot && r.region == region)
                .map(|r| r.gpus)
                .sum();
            v["quotaUsage"] = json!(used as f64);
        }
        // Cache each result as it lands, so exiting mid-load remembers this region.
        let rk = format!("{gpu}|{count}|{provisioning}|{}", v["region"].as_str().unwrap_or(""));
        let _ = app.emit("avail_row", json!({ "token": token, "row": v }));
        state.add_avail_cache.lock().unwrap().insert(rk, (v, Instant::now()));
    }
    Ok(())
}

#[tauri::command]
fn get_pending(state: State<AppState>) -> Vec<PendingBox> {
    state.pending.lock().unwrap().clone()
}

fn emit_pending(app: &AppHandle) {
    let list = app.state::<AppState>().pending.lock().unwrap().clone();
    let _ = app.emit("pending", &list);
    refresh_tray(app);
}

fn emit_closing(app: &AppHandle) {
    let list: Vec<String> = app.state::<AppState>().closing.lock().unwrap().iter().cloned().collect();
    let _ = app.emit("closing", &list);
}

#[tauri::command]
fn cancel_pending(app: AppHandle, name: String, spot: bool) {
    let key = pending::key_of(&name, spot);
    let st = app.state::<AppState>();
    if let Some(flag) = st.cancels.lock().unwrap().remove(&key) {
        flag.store(true, Ordering::Relaxed);
    }
    {
        let mut p = st.pending.lock().unwrap();
        p.retain(|b| !(b.name == name && b.spot == spot));
        pending::save(&p);
    }
    emit_pending(&app);
}

// ---------- price alerts ----------

/// Change the alerts, save them and tell the windows: every alert edit goes through here.
fn edit_alerts(app: &AppHandle, f: impl FnOnce(&mut Vec<alerts::PriceAlert>)) {
    let list = {
        let st = app.state::<AppState>();
        let mut a = st.alerts.lock().unwrap();
        f(&mut a);
        alerts::save(&a);
        a.clone()
    };
    let _ = app.emit("alerts", &list);
}

/// Whether `name` is still a watching alert. A check spends seconds on price and obtainability calls,
/// and an alert the user cancelled meanwhile must not create (or swap) a box.
fn still_watching(app: &AppHandle, name: &str) -> bool {
    app.state::<AppState>().alerts.lock().unwrap().iter().any(|x| x.name == name && x.status == "watching")
}

/// Mark alert `name` triggered at `price` (its row reads "hit $X").
fn mark_hit(app: &AppHandle, name: &str, price: f64) {
    edit_alerts(app, |a| {
        if let Some(x) = a.iter_mut().find(|x| x.name == name) {
            x.status = "triggered".into();
            x.hit_price = Some(price);
        }
    });
}

#[tauri::command]
fn get_alerts(state: State<AppState>) -> Vec<alerts::PriceAlert> {
    state.alerts.lock().unwrap().clone()
}

/// Create a price alert: watch a config for a region that is BOTH ≤ target $/hr AND obtainable.
#[tauri::command]
fn create_alert(app: AppHandle, gpu: String, count: i64, provisioning: String, scope: String, target_price: f64, action: String, boot_gb: i64) {
    let alert = alerts::PriceAlert {
        name: format!("alert-{gpu}-{count}g-{provisioning}-{}", chrono::Utc::now().timestamp()),
        kind: "target".into(),
        gpu,
        count,
        spot: provisioning != "on-demand",
        scope,
        target_price,
        margin: 0.0,
        swap: false,
        action: if action == "create" { "create".into() } else { "notify".into() },
        boot_gb: if boot_gb > 0 { boot_gb } else { 500 },
        status: "watching".into(),
        last_checked: 0,
        hit_price: None,
    };
    edit_alerts(&app, |a| a.insert(0, alert));
    app.state::<AppState>().wake.notify_one();
}

#[tauri::command]
fn cancel_alert(app: AppHandle, name: String) {
    edit_alerts(&app, |a| a.retain(|x| x.name != name));
}

/// A built-in macOS sound: "Glass" for a price hit, "Submarine" for a low-util or auto-close
/// banner (the Swift app's Config.alertSound).
#[cfg(target_os = "macos")]
fn play_alert_sound(name: &str) {
    let _ = std::process::Command::new("afplay")
        .arg(format!("/System/Library/Sounds/{name}.aiff"))
        .spawn();
}
#[cfg(not(target_os = "macos"))]
fn play_alert_sound(_name: &str) {}

/// The first of `priced` (cheapest first, as quote returns them) that the advice API calls obtainable.
// ponytail: probes the 6 cheapest only (each up to 12 s); widen if hits are missed.
async fn first_obtainable(priced: impl IntoIterator<Item = (String, f64)>, mt: &str, projects: &[String], spot: bool) -> Option<(String, f64)> {
    for (r, p) in priced.into_iter().take(6) {
        // shortcut: a Nebius region is taken on its price alone; ask Nebius's capacity advisor (it needs a login) if hits fail to create.
        if nebius::region(&r).is_some() {
            return Some((r, p));
        }
        let score = provisioning::obtainability(mt, &r, projects, spot).await.map(|o| o.0);
        if provisioning::obtainable(score, mt, spot) {
            return Some((r, p));
        }
    }
    None
}

/// Price-alert checker, run beside the poll loop (its advice calls can take minutes), each alert at
/// most every 120s. For each watching alert, find the cheapest region at/under the target, then
/// confirm it's obtainable via the advice API; on a hit, either notify (sound + persistent popup)
/// or auto-create the box.
async fn check_alerts(app: &AppHandle) {
    let now = chrono::Utc::now().timestamp();
    let due: Vec<alerts::PriceAlert> = {
        let st = app.state::<AppState>();
        let a = st.alerts.lock().unwrap();
        a.iter().filter(|a| a.status == "watching" && now - a.last_checked >= 120).cloned().collect()
    };
    if due.is_empty() {
        return;
    }
    let settings = app.state::<AppState>().settings().clone();
    let projects = settings.advice_projects();
    for al in due {
        // Stamp last_checked first, so a slow pass doesn't re-trigger it.
        edit_alerts(app, |a| {
            if let Some(x) = a.iter_mut().find(|x| x.name == al.name) {
                x.last_checked = now;
            }
        });
        if al.kind == "cheaper" {
            check_cheaper(app, &al, &settings, &projects).await;
            continue;
        }
        // A type this build doesn't list is never quoted. "" = no GCP machine type (Nebius only).
        let Some(mt) = config::provision_gpu(&al.gpu).map(|g| g.machine_type(al.count).unwrap_or_default()) else { continue };
        let priced = quote(&app.state::<AppState>(), &al.gpu, al.count, al.spot, &al.scope).await;
        let under = priced.into_iter().filter_map(|(r, hr)| Some((r, hr.filter(|p| *p <= al.target_price)?)));
        if let Some((region, price)) = first_obtainable(under, mt, &projects, al.spot).await {
            fire_alert(app, &al, &region, price);
        }
    }
}

fn fire_alert(app: &AppHandle, al: &alerts::PriceAlert, region: &str, price: f64) {
    if !still_watching(app, &al.name) {
        return;
    }
    let text = format!("{}×{} {} available in {} at ${:.2}/hr", al.count, al.gpu, al.prov(), region, price);
    if al.action != "create" {
        toast(app, "price", &format!("Price alert: {}", text));
        play_alert_sound("Glass");
        mark_hit(app, &al.name, price);
    } else if create_machine(app.clone(), al.gpu.clone(), al.count, al.scope.clone(), al.prov().into(),
                              "alert".into(), al.boot_gb, vec![region.to_string()], 0) {
        // The request is queued (a pending box): the alert is done. A refused one (that name is
        // already requested or running) keeps watching.
        toast(app, "price", &format!("Creating {} — {}", al.gpu, text));
        play_alert_sound("Glass");
        edit_alerts(app, |a| a.retain(|x| x.name != al.name));
    }
}

/// Whether the identifier `prefix` owns box `name` — what auto-close and swaps may delete and the SSH
/// probe may reach: the identifier as whole dash-separated part(s) of the name, followed by the box's
/// shape as make_machine_name writes it (alice-h100-8g-…, alice-rtx-pro-6000-…, …-carol-h100x8-…), or
/// behind the 'g' make_machine_name puts before one that starts with a digit. So "alice" never owns
/// malice-h100-8g, and "alex" never owns alex-chen-h100-8g. Never a watch-list box (someone else's by
/// definition), and nothing while the identifier is empty (the rows are then every box in the projects).
/// MeterModel.owns.
fn owns(name: &str, prefix: &str) -> bool {
    if prefix.is_empty() {
        return false;
    }
    let n = name.to_lowercase();
    let shaped = |rest: &str| {
        windows::is_shape(rest.split('-').next().unwrap_or_default())
            || config::GPUS.iter().any(|g| rest.starts_with(&format!("{}-", settings::gce_chars(g.name))))
    };
    let (hay, pat) = (format!("-{n}-"), format!("-{prefix}-"));
    let mut from = 0;
    while let Some(i) = hay[from..].find(&pat).map(|j| from + j) {
        if shaped(&hay[i + pat.len()..]) {
            return true;
        }
        from = i + 1;
    }
    prefix.starts_with(|c: char| c.is_ascii_digit()) && n.strip_prefix(&format!("g{prefix}-")).is_some_and(|r| shaped(&format!("{r}-")))
}

/// A "cheaper" alert: for each box the identifier owns (owns) in the provisioning project — a swap builds
/// its replacement there, from the active profile — find the cheapest obtainable region for that exact
/// machine type + pricing model, and flag any box that could be at least `margin` $/hr cheaper
/// elsewhere. Notify, or (swap) recreate it there and retire the pricier.
async fn check_cheaper(app: &AppHandle, al: &alerts::PriceAlert, settings: &Settings, projects: &[String]) {
    let prefix = settings.name_filter();
    let mut rows = { app.state::<AppState>().last_snapshot.lock().unwrap().rows.clone() };
    // Never a DWS box: a swap would recreate it as a preemptible spot box. Nor a capped one (Run for): its
    // replacement would run without the cap.
    rows.retain(|r| owns(&r.name, &prefix) && r.project == settings.provision_project() && !r.dws && !r.capped);
    if rows.is_empty() {
        return;
    }
    // One cheapest-obtainable (region, price) per distinct (machine type, pricing model).
    let mut groups: HashMap<(String, bool), Option<(String, f64)>> = HashMap::new();
    for r in &rows {
        groups.entry((r.machine_type.clone(), r.spot)).or_insert(None);
    }
    for ((mt, spot), slot) in groups.iter_mut() {
        let Some((gpu_key, count)) = config::provision_from(mt) else { continue }; // n1: its type names no GPU
        let priced = quote(&app.state::<AppState>(), gpu_key, count, *spot, &al.scope).await;
        *slot = first_obtainable(priced.into_iter().filter_map(|(r, hr)| Some((r, hr?))), mt, projects, *spot).await;
    }
    // Boxes mid-swap now (a pending swap_close points at them; a Request may have landed during the
    // advice calls) are skipped, so none is swapped twice. As checkCheaper.
    let swapping: HashSet<String> = {
        let st = app.state::<AppState>();
        let p = st.pending.lock().unwrap();
        p.iter().filter_map(|b| b.swap_close.as_ref().map(|s| s.name.clone())).collect()
    };
    // Pick the box with the biggest qualifying saving (in a cheaper, different region).
    let mut best: Option<(model::Row, String, f64, f64)> = None; // (box, region, cheap_price, saving)
    for r in &rows {
        if r.hr <= 0.0 || swapping.contains(&r.name) {
            continue;
        }
        let Some(Some((region, cheap))) = groups.get(&(r.machine_type.clone(), r.spot)) else { continue };
        if region == &r.region {
            continue;
        }
        let saving = r.hr - cheap;
        if saving >= al.margin && saving > 0.0 && best.as_ref().map_or(true, |b| saving > b.3) {
            best = Some((r.clone(), region.clone(), *cheap, saving));
        }
    }
    if let Some((box_row, region, cheap, saving)) = best {
        fire_cheaper(app, al, &box_row, &region, cheap, saving);
    }
}

fn fire_cheaper(app: &AppHandle, al: &alerts::PriceAlert, box_row: &model::Row, region: &str, cheap: f64, saving: f64) {
    if !still_watching(app, &al.name) {
        return;
    }
    if al.swap {
        if swap_box(app, box_row, region, al.scope.clone(), al.boot_gb) {
            toast(app, "price", &format!("Swap: {} → {} (save ${saving:.2}/hr). Creating the cheaper box; the pricier one is deleted once it's up.", box_row.tag(), region));
            play_alert_sound("Glass");
        }
    } else {
        // Positive, actionable banner: a "Request" button that runs the swap on demand (swap_now).
        let text = format!("{} could be ${saving:.2}/hr cheaper in {region} (${cheap:.2} vs ${:.2})", box_row.tag(), box_row.hr);
        let action = config::provision_from(&box_row.machine_type).map(|_| {
            json!({
                "label": "Request", "scope": al.scope, "region": region, "bootGb": al.boot_gb,
                "oldName": box_row.name, "oldZone": box_row.zone, "oldProject": box_row.project,
            })
        });
        let _ = app.emit("toast", json!({ "kind": "price", "text": text, "action": action }));
        play_alert_sound("Glass");
        mark_hit(app, &al.name, cheap);
    }
}

/// Recreate box `old` in `region` from the active profile; the pricier box is deleted only once the
/// replacement is confirmed RUNNING (reconcile_pending → swap_close), so no box is lost. False when
/// refused, or when the box is gone or closing since the check (or the banner) that offered the swap.
/// MeterModel.swapBox.
fn swap_box(app: &AppHandle, old: &model::Row, region: &str, scope: String, boot_gb: i64) -> bool {
    let gone = {
        let st = app.state::<AppState>();
        let listed = st.last_snapshot.lock().unwrap().rows.iter().any(|r| r.id == old.id);
        !listed || st.closing.lock().unwrap().contains(&close_key(&old.project, &old.zone, &old.name))
    };
    let Some((gpu, count)) = config::provision_from(&old.machine_type).filter(|_| !gone) else { return false };
    // Named for its region: a box a swap made already holds "-swap", and its own swap must not
    // collide with it (a swap's target is never the box's own region).
    let close = pending::SwapClose { name: old.name.clone(), zone: old.zone.clone(), project: old.project.clone() };
    create_machine_inner(app.clone(), gpu.to_string(), count, scope, old.spot, format!("swap-{region}"), boot_gb,
                         vec![region.to_string()], 0, Some(close))
}

/// A cheaper-price toast's "Request" button: swap_box for the box it named.
#[tauri::command]
fn swap_now(app: AppHandle, scope: String, region: String, boot_gb: i64, old_name: String, old_zone: String, old_project: String) {
    let old = {
        let st = app.state::<AppState>();
        let snap = st.last_snapshot.lock().unwrap();
        snap.rows.iter().find(|r| r.name == old_name && r.zone == old_zone && r.project == old_project).cloned()
    };
    if let Some(old) = old {
        swap_box(&app, &old, &region, scope, boot_gb);
    }
}

/// Create a "cheaper than my boxes" watch: fires when a box the identifier owns in the provisioning
/// project (check_cheaper) could be at least `margin` $/hr cheaper elsewhere. `swap` = auto-recreate it
/// there and retire the pricier one.
#[tauri::command]
fn create_cheaper_alert(app: AppHandle, scope: String, margin: f64, swap: bool, boot_gb: i64) {
    let al = alerts::PriceAlert {
        name: format!("cheaper-{}", chrono::Utc::now().timestamp()),
        kind: "cheaper".into(),
        gpu: String::new(),
        count: 0,
        spot: true,
        scope,
        target_price: 0.0,
        margin,
        swap,
        action: if swap { "create".into() } else { "notify".into() },
        boot_gb,
        status: "watching".into(),
        last_checked: 0,
        hit_price: None,
    };
    edit_alerts(&app, |a| a.insert(0, al));
    app.state::<AppState>().wake.notify_one();
}

/// Raise + focus a just-built window. GCPilot is an accessory app, so creating a window doesn't
/// activate it — without this the first open lands behind other windows (only the second click,
/// which hits the get_webview_window → set_focus path, surfaced it). Mirrors that path on build.
fn focus_built(built: tauri::Result<tauri::WebviewWindow>) {
    if let Ok(w) = built {
        // Match the widget's on-top state so a new popup floats above other windows when enabled.
        let keep = w.app_handle().state::<AppState>().settings().keep_on_top();
        let _ = w.set_always_on_top(keep);
        let _ = w.set_focus();
    }
}

#[tauri::command]
#[allow(clippy::too_many_arguments)]
fn create_machine(
    app: AppHandle,
    gpu: String,
    count: i64,
    scope: String,
    provisioning: String,
    suffix: String,
    boot_gb: i64,
    regions: Vec<String>,
    run_hours: i64,
) -> bool {
    create_machine_inner(app, gpu, count, scope, provisioning != "on-demand", suffix, boot_gb, regions, run_hours, None)
}

/// Core create: enqueue a pending request + spawn its create loop; false when it is refused (that
/// name is already requested or running). `run_hours` > 0 caps the box's run time. `swap_close`
/// (price-swap only) names the pricier box to delete once THIS replacement is confirmed running.
#[allow(clippy::too_many_arguments)]
fn create_machine_inner(
    app: AppHandle,
    gpu: String,
    count: i64,
    scope: String,
    spot: bool,
    suffix: String,
    boot_gb: i64,
    regions: Vec<String>,
    run_hours: i64,
    swap_close: Option<pending::SwapClose>,
) -> bool {
    let st = app.state::<AppState>();
    let nf = st.settings().name_filter();
    let name = make_machine_name(&nf, &gpu, count, &suffix);
    // GCE names are unique per zone, not per project: the walk would create a second box of this
    // name elsewhere, or stop at the zone holding it ("already exists"), and reconcile_pending would
    // take the running one for it at once (for a swap: retiring that box before any replacement
    // exists). So one name is one box, of either pricing model. Model.createMachine refuses it the same way.
    let running = st.last_snapshot.lock().unwrap().rows.iter().any(|r| r.name == name);
    {
        let mut p = st.pending.lock().unwrap();
        if p.iter().any(|b| b.name == name && !b.failed) {
            let _ = app.emit("provision_status", format!("{} is already being requested", name));
            return false;
        }
        p.retain(|b| b.name != name); // a failed request of this name → resubmit
        if running {
            pending::save(&p); // a failed request dropped just above stays dropped
            drop(p);
            emit_pending(&app);
            let _ = app.emit("provision_status", format!("{name} is already running"));
            return false;
        }
        p.insert(
            0,
            PendingBox {
                name: name.clone(),
                gpu,
                count,
                spot,
                scope,
                boot_gb,
                status: "requesting…".into(),
                failed: false,
                region: None,
                regions,
                run_hours,
                swap_close,
                submitted_at: chrono::Utc::now().timestamp(),
            },
        );
        pending::save(&p);
    }
    let key = pending::key_of(&name, spot);
    st.cancels.lock().unwrap().remove(&key);
    emit_pending(&app);
    spawn_create(app.clone(), key, false);
    true
}

/// Whether request `b` stays pending once request `key`'s create succeeded: every other request, and
/// a swap, which reconcile_pending drops when it sees the replacement listed and retires the pricier
/// box (gcloud returns before a poll can list the new box).
fn pending_after_create(b: &PendingBox, key: &str) -> bool {
    b.key() != key || b.swap_close.is_some()
}

/// Drive one create request: walk zones (spot retries a long time), updating persisted status;
/// on success drop it (the box appears via polling); on hard failure mark it failed. Ports startCreate.
fn spawn_create(app: AppHandle, key: String, resumed: bool) {
    let cancel = Arc::new(AtomicBool::new(false));
    app.state::<AppState>().cancels.lock().unwrap().insert(key.clone(), cancel.clone());
    tauri::async_runtime::spawn(async move {
        let (pb, cfg, custom) = {
            let st = app.state::<AppState>();
            let p = st.pending.lock().unwrap();
            let Some(pb) = p.iter().find(|b| b.key() == key).cloned() else {
                return;
            };
            let s = st.settings();
            let cfg = provisioning::ProvCfg {
                project: s.provision_project(),
                image: s.provision_image(),
                sa: s.provision_service_account(),
                startup: s.provision_startup_script(),
                extra: s.provision_extra_metadata(),
                network: s.provision_network(),
                subnet: s.provision_subnet(),
                subnet_project: s.provision_subnet_project(),
                external_ip: s.provision_external_ip(),
                os_login: s.provision_os_login(),
                gpu_driver: s.provision_install_gpu_driver(),
                labels: s.provision_labels(),
                tags: s.provision_network_tags(),
                spot_term: s.provision_spot_termination(),
                disk_type: s.provision_boot_disk_type(),
                create_flags: s.provision_create_flags(),
                max_run_hours: pb.run_hours,
                nebius_projects: s.nebius_projects(),
            };
            (pb, cfg, s.provision_zones())
        };
        let app_p = app.clone();
        let key_p = key.clone();
        let progress = move |msg: String| {
            {
                let st = app_p.state::<AppState>();
                let mut p = st.pending.lock().unwrap();
                if let Some(b) = p.iter_mut().find(|b| b.key() == key_p) {
                    b.status = msg;
                }
            }
            emit_pending(&app_p);
        };
        let ok = match config::provision_gpu(&pb.gpu) {
            None => {
                progress(format!("✗ unknown machine type {}", pb.gpu)); // saved by a build that listed it
                false
            }
            Some(spec) => {
                let live = offered_cached(&app.state::<AppState>(), spec, pb.count).await;
                // Pinned regions walk only their zones in the request's area, in the request's order (the
                // price table's); else the whole area. The zones setting, when set, replaces the GPU's own list.
                let pinned = pb.pinned();
                let area = config::zones_for(spec, &pb.scope, &custom, &live);
                // A pinned Nebius region is a zone of its own (nebius::create).
                let base_zones: Vec<String> = match pinned.is_empty() {
                    false => pinned
                        .iter()
                        .flat_map(|r| match nebius::region(r) {
                            Some(_) => vec![r.clone()],
                            None => area.iter().filter(|z| &model::region_from_zone(z) == r).cloned().collect(),
                        })
                        .collect(),
                    true => area,
                };
                // Only zones GCP offers the machine type in: gcloud fails anywhere else with a non-capacity
                // error, which would cost a full pass before reaching a good zone.
                let zones = config::offered_only(base_zones, &live, !custom.is_empty());
                let rounds = if pb.spot { 1000 } else { 5 };
                provisioning::create(&pb.name, spec, pb.count, pb.spot, &zones, pb.boot_gb, rounds, &cfg, resumed, &cancel, &progress).await
            }
        };

        if cancel.load(Ordering::Relaxed) {
            return; // cancelled → touch nothing (a replacement task may own the entry)
        }
        let st = app.state::<AppState>();
        st.cancels.lock().unwrap().remove(&key);
        if !st.pending.lock().unwrap().iter().any(|b| b.key() == key) {
            return;
        }
        if ok {
            {
                let mut p = st.pending.lock().unwrap();
                p.retain(|b| pending_after_create(b, &key));
                pending::save(&p);
            }
            emit_pending(&app);
            st.wake.notify_one(); // pick up the new box
        } else {
            let last = {
                let mut p = st.pending.lock().unwrap();
                let status = p.iter().find(|b| b.key() == key).map(|b| b.status.clone()).unwrap_or_default();
                if let Some(b) = p.iter_mut().find(|b| b.key() == key) {
                    b.failed = true;
                    // Keep the last gcloud line (a "✗ …" error) so the user sees WHY it failed;
                    // only fall back to the generic text if there wasn't one.
                    if !b.status.starts_with('✗') {
                        b.status = "failed — tap to dismiss".into();
                    }
                }
                pending::save(&p);
                status
            };
            eprintln!("[gcpilot] create failed for {}: {}", key, last);
            emit_pending(&app);
        }
    });
}

#[tauri::command]
fn close_machine(app: AppHandle, name: String, zone: String, project: String) {
    let key = close_key(&project, &zone, &name);
    app.state::<AppState>().closing.lock().unwrap().insert(key.clone());
    emit_closing(&app);
    // Fix 9: a swap still waiting to replace this box has nothing left to replace.
    let swaps: Vec<(String, bool)> = {
        let p = app.state::<AppState>().pending.lock().unwrap().clone();
        p.into_iter()
            .filter(|b| b.swap_close.as_ref().is_some_and(|c| c.name == name && c.zone == zone && c.project == project))
            .map(|b| (b.name, b.spot))
            .collect()
    };
    for (n, spot) in swaps {
        cancel_pending(app.clone(), n, spot);
    }
    let _ = app.emit("provision_status", format!("closing {}…", name));
    tauri::async_runtime::spawn(async move {
        let (ok, msg) = match nebius::region(&zone) {
            None => provisioning::close(&project, &zone, &name).await,
            Some(_) => match listed(&app.state::<AppState>(), &name, &zone, &project) {
                Some((id, _)) => nebius::close(&id).await,
                None => (false, format!("{name} is not listed")),
            },
        };
        let st = app.state::<AppState>();
        if ok {
            let _ = app.emit("provision_status", format!("closed {}", name));
            st.wake.notify_one();
        } else {
            st.closing.lock().unwrap().remove(&key); // close failed → box stays, clear the mark
            emit_closing(&app);
            let m: String = msg.chars().take(80).collect();
            let _ = app.emit("provision_status", format!("close failed: {}", m));
        }
    });
}

/// Logical top-left to open a `win_w` × `win_h` window beside the widget on the SAME monitor (see
/// `beside`). None if the widget can't be measured.
fn beside_widget(app: &AppHandle, win_w: f64, win_h: f64) -> Option<(f64, f64)> {
    let w = app.get_webview_window("widget")?;
    let (pos, size, scale) = (w.outer_position().ok()?, w.outer_size().ok()?, w.scale_factor().ok()?);
    let widget = [pos.x as f64 / scale, pos.y as f64 / scale, size.width as f64 / scale, size.height as f64 / scale];
    let Ok(Some(mon)) = w.current_monitor() else { return Some((widget[0] - win_w - 12.0, widget[1])) };
    let (msf, wa) = (mon.scale_factor(), mon.work_area());
    let work = [wa.position.x as f64 / msf, wa.position.y as f64 / msf, wa.size.width as f64 / msf, wa.size.height as f64 / msf];
    Some(beside(widget, work, (win_w, win_h)))
}

/// AppDelegate.placeNearWidget, in top-left coordinates ([x, y, w, h] rects): the first of the widget's
/// left, right, below and above where the window fits whole (8 px inside the work area, 12 px off the
/// widget), clamped on its other axis; when none fits, the roomier horizontal side, clamped.
fn beside([wx, wy, ww, wh]: [f64; 4], [ax, ay, aw, ah]: [f64; 4], (w, h): (f64, f64)) -> (f64, f64) {
    let cx = |x: f64| x.min(ax + aw - w - 8.0).max(ax + 8.0);
    let cy = |y: f64| y.min(ay + ah - h - 8.0).max(ay + 8.0);
    let (left, right, below, above) = (wx - 12.0 - w, wx + ww + 12.0, wy + wh + 12.0, wy - 12.0 - h);
    if left >= ax + 8.0 {
        (left, cy(wy))
    } else if right + w <= ax + aw - 8.0 {
        (right, cy(wy))
    } else if below + h <= ay + ah - 8.0 {
        (cx(wx), below)
    } else if above >= ay + 8.0 {
        (cx(wx), above)
    } else {
        (cx(if wx - ax >= ax + aw - (wx + ww) { left } else { right }), cy(wy))
    }
}

/// Provisioning profiles for the Add-machine / price-alert picker: `{names:[…], active:"…"}`, and
/// the boot-disk size those windows start from.
#[tauri::command]
fn provision_profiles(state: State<AppState>) -> serde_json::Value {
    let s = state.settings();
    json!({ "names": s.provision_profile_names(), "active": s.active_provision_profile(), "bootGb": s.provision_boot_disk_gb() })
}

/// Switch the active provisioning profile (persisted). Everything downstream — create_machine,
/// offered_zones, region_prices — reads through the profile resolvers, so this is all it takes.
#[tauri::command]
fn set_provision_profile(app: AppHandle, name: String) {
    let st = app.state::<AppState>();
    {
        let mut s = st.settings();
        s.set("provisionProfile", serde_json::Value::String(name));
        s.save();
    }
    // Profile changes the project/SA/image → prices, zones and availability differ. Drop the caches.
    st.add_offered_cache.lock().unwrap().clear();
    st.add_prices_cache.lock().unwrap().clear();
    st.add_avail_cache.lock().unwrap().clear();
    st.wake.notify_one();
}

/// A double-click anywhere in a popup closes it, as Escape does. Only a field you type in keeps it
/// open, since a double-click there selects a word. It used to skip buttons, links and labels too,
/// so a popup often would not close (Shaul, 2026-11-26: "by double clicking anywhere").
const DOUBLE_CLICK_CLOSES: &str = r#"document.addEventListener("dblclick", (e) => {
  if (e.target.closest("input, select, textarea, [contenteditable]")) return;
  window.__TAURI__.core.invoke("close_window").catch(() => {});
});"#;

#[tauri::command]
fn close_window(window: tauri::WebviewWindow) {
    let _ = window.close();
}

/// Drop pending requests whose box now exists (created while away, or just finished).
fn reconcile_pending(app: &AppHandle, snap: &model::Snapshot) {
    let live: std::collections::HashSet<String> =
        snap.rows.iter().map(|r| pending::key_of(&r.name, r.spot)).collect();
    let st = app.state::<AppState>();
    let mut changed = false;
    let mut to_close: Vec<pending::SwapClose> = Vec::new();
    {
        let mut p = st.pending.lock().unwrap();
        let before = p.len();
        let mut cancels = st.cancels.lock().unwrap();
        p.retain(|b| {
            let key = b.key();
            if live.contains(&key) {
                // Stop its create loop too, as cancel_pending does: left running, it could create
                // a second same-named box in another zone with nothing left on screen to cancel it.
                if let Some(flag) = cancels.remove(&key) {
                    flag.store(true, Ordering::Relaxed);
                }
                // Swap replacement is now running → its pricier box can be safely retired.
                if let Some(sc) = &b.swap_close {
                    to_close.push(sc.clone());
                }
                false
            } else {
                true
            }
        });
        if p.len() != before {
            pending::save(&p);
            changed = true;
        }
    }
    if changed {
        emit_pending(app);
    }
    // Retire pricier boxes whose cheaper replacement just landed (only if it still exists: that very
    // box, as a same-named one may run in another zone).
    for sc in to_close {
        if let Some(old) = snap.rows.iter().find(|r| r.name == sc.name && r.zone == sc.zone && r.project == sc.project) {
            toast(app, "price", &format!("Cheaper replacement is up — retiring the pricier {}.", old.tag()));
            close_machine(app.clone(), sc.name, sc.zone, sc.project);
        }
    }
}

/// A box's "closing" mark: its project, zone and name. A name is unique only per zone and project, so
/// a same-named box elsewhere never reads as closing. JS boxKey, Row.closeKey.
fn close_key(project: &str, zone: &str, name: &str) -> String {
    format!("{project}/{zone}/{name}")
}

/// Drop the "closing" mark once the box has actually vanished from the live list.
fn reconcile_closing(app: &AppHandle, snap: &model::Snapshot) {
    let st = app.state::<AppState>();
    let changed = drop_gone(&mut st.closing.lock().unwrap(), &snap.rows);
    if changed {
        emit_closing(app);
    }
}

/// Keep the marks of boxes still listed; true when one went.
fn drop_gone(closing: &mut HashSet<String>, rows: &[model::Row]) -> bool {
    let live: HashSet<String> = rows.iter().map(|r| close_key(&r.project, &r.zone, &r.name)).collect();
    let before = closing.len();
    closing.retain(|k| live.contains(k));
    closing.len() != before
}

// ---------- alerts / auto-close / preemption notifications ----------

/// Post `text` to the Slack webhook `url`; true once Slack took it. Only an https URL is tried.
async fn slack_send(url: &str, text: &str) -> bool {
    url.starts_with("https://")
        && gcp::http().post(url).json(&json!({ "text": text })).send().await.is_ok_and(|r| r.status().is_success())
}

/// Fire-and-forget Slack post for event/alert notifications (the test button uses slack_test).
fn slack_post(text: String) {
    let webhook = settings::secret(settings::SLACK_WEBHOOK).trim().to_string();
    tauri::async_runtime::spawn(async move { slack_send(&webhook, &text).await });
}

/// Emit a toast notification. kind = "preempt" | "ready" | "alert" | "price" | "autoclose" ("signin":
/// sign_in_banner). The external toast window
/// (toast.js) listens, renders it, and positions itself over the widget's screen — like the Swift
/// app's floating panels, rather than inline on the widget.
fn toast(app: &AppHandle, kind: &str, text: &str) {
    let _ = app.emit("toast", json!({ "kind": kind, "text": text }));
}

/// Size the toast window to its content and show it centered near the top of the WIDGET's monitor
/// (the primary one when the widget is hidden in tray mode and can't say).
#[tauri::command]
fn present_toast_window(app: AppHandle, width: f64, height: f64) {
    let Some(tw) = app.get_webview_window("toast") else { return };
    let _ = tw.set_size(tauri::LogicalSize::new(width.max(240.0), height.max(24.0)));
    let mon = app.get_webview_window("widget").and_then(|w| w.current_monitor().ok().flatten());
    if let Some(mon) = mon.or_else(|| app.primary_monitor().ok().flatten()) {
        let sf = mon.scale_factor();
        let mx = mon.position().x as f64 / sf;
        let mw = mon.size().width as f64 / sf;
        let x = mx + (mw - width.max(240.0)) / 2.0;
        let y = mon.work_area().position.y as f64 / sf + 8.0; // below the menu bar
        let _ = tw.set_position(tauri::LogicalPosition::new(x, y));
    }
    let _ = tw.show();
}

// ---------- tray status: util badge icon + hover tip ----------

/// The tray badge for a snapshot: its average util and its box count (tray::tray_boxes; None = a
/// gray "?"), the count white on a dark bar and black on a light one — the bar follows the system theme.
// ponytail: the widget's theme is the apps' mode; the Windows taskbar follows the separate
// "system" mode (SystemUsesLightTheme), so read that if the two are set apart.
fn tray_image(app: &AppHandle, snap: &model::Snapshot, placing: usize) -> tauri::image::Image<'static> {
    let boxes = tray::tray_boxes(snap);
    let cost = tray::tray_cost(snap);
    let dark = app.get_webview_window("widget").and_then(|w| w.theme().ok()) == Some(tauri::Theme::Dark);
    let (w, h) = tray::icon_size(boxes, cost.as_deref(), placing);
    tauri::image::Image::new_owned(tray::badge_icon(tray::overall_util(snap), boxes, cost.as_deref(), placing, dark, w, h), w, h)
}

/// Repaint the tray badge and refresh the hover text from a fresh snapshot; an open tip re-renders.
/// Only on a changed text: it holds every rounded %, so an unchanged text is an unchanged icon (a
/// sub-1% move is at most one pixel row). The lock is dropped before set_icon, which waits on the
/// main thread, where the Enter handler takes the same lock.
/// The tray's orange bottom-left number: this app's create requests still trying to get a box (a
/// failed one waits for a dismiss, not a box). Same rule as swift MeterModel.trayPlacing.
fn tray_placing(app: &AppHandle) -> usize {
    app.state::<AppState>().pending.lock().unwrap().iter().filter(|p| !p.failed).count()
}

fn update_tray_status(app: &AppHandle, snap: &model::Snapshot) {
    // No tray yet (a pending create resumed at launch): keep the keys, so the first real call draws.
    let Some(tray) = app.tray_by_id("main") else { return };
    let text = tray::tip_text(snap);
    let placing = tray_placing(app);
    {
        let st = app.state::<AppState>();
        let mut tip = st.tray_tip.lock().unwrap();
        // The placing count moves without the text (a local create, a cancel), so it keys the redraw too.
        let same_placing = st.tray_placing.swap(placing, Ordering::Relaxed) == placing;
        if *tip == text && same_placing {
            return;
        }
        *tip = text.clone();
    }
    let _ = tray.set_icon(Some(tray_image(app, snap, placing)));
    let _ = app.emit("traytip", text);
}

/// Redraw the tray from the last snapshot, for a change it does not carry (a create, a cancel).
fn refresh_tray(app: &AppHandle) {
    let snap = app.state::<AppState>().last_snapshot.lock().unwrap().clone();
    update_tray_status(app, &snap);
}

/// The hover tip is our own window, not the native tooltip: Windows caps that at 128 chars (too
/// short for every machine), and one path on both OSes means the one tested on macOS is the one
/// Windows runs. Enter pushes the text; traytip.js measures it and calls present_traytip.
fn on_tray_event(app: &AppHandle, e: TrayIconEvent) {
    match e {
        // A Move while the tip is hidden is a hover too: once Windows' tray-icon misses a Leave (a
        // one-move pass, or a click whose menu held the capture) it reports the next hover as Moves only.
        // Not right after a click, though: that hid the tip for the menu about to open.
        TrayIconEvent::Move { .. }
            if app.state::<AppState>().tray_hover.lock().unwrap().is_some()
                || app.state::<AppState>().tray_last_up.lock().unwrap().is_some_and(|t| t.elapsed() < DOUBLE_CLICK) => {}
        TrayIconEvent::Enter { rect, .. } | TrayIconEvent::Move { rect, .. } => {
            let (p, s) = (rect.position.to_physical::<f64>(1.0), rect.size.to_physical::<f64>(1.0));
            let st = app.state::<AppState>();
            let was = st.tray_hover.lock().unwrap().replace([p.x, p.y, s.width, s.height]);
            let _ = app.emit("traytip", st.tray_tip.lock().unwrap().clone());
            if was.is_none() {
                spawn_traytip_watchdog(app.clone());
            }
        }
        // A double-click shows / hides the widget (Show Widget / Hide Widget); a single left click opens
        // the menu once the double-click interval has passed — the menu is off on left click, or it
        // would open on the first press. Right click opens it at once (tray-icon's default). One
        // timing path on both OSes: Windows' own DoubleClick event is followed by a second Up anyway.
        TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. } => {
            hide_traytip(app);
            let st = app.state::<AppState>();
            let now = Instant::now();
            let prev = st.tray_last_up.lock().unwrap().replace(now);
            if prev.is_some_and(|t| t.elapsed() < DOUBLE_CLICK) {
                *st.tray_last_up.lock().unwrap() = None; // a third click starts over
                let hidden = st.settings().flag("trayMode", false);
                apply_tray_mode(app, !hidden);
                return;
            }
            let app = app.clone();
            tauri::async_runtime::spawn(async move {
                tokio::time::sleep(DOUBLE_CLICK).await;
                // Still the last click (no second one came): open the menu. Posted, not awaited —
                // show_menu is modal, and waiting would hold this worker for as long as it is open.
                if *app.state::<AppState>().tray_last_up.lock().unwrap() == Some(now) {
                    let a = app.clone();
                    let _ = app.run_on_main_thread(move || {
                        if let Some(t) = a.tray_by_id("main") {
                            let _ = t.with_inner_tray_icon(|t| t.show_menu());
                        }
                    });
                }
            });
        }
        TrayIconEvent::Leave { .. } | TrayIconEvent::Click { .. } | TrayIconEvent::DoubleClick { .. } => hide_traytip(app),
        _ => {}
    }
}

// ponytail: the macOS and Windows default double-click time; read NSEvent.doubleClickInterval /
// GetDoubleClickTime if someone's differs enough to matter.
const DOUBLE_CLICK: Duration = Duration::from_millis(500);

fn hide_traytip(app: &AppHandle) {
    *app.state::<AppState>().tray_hover.lock().unwrap() = None;
    if let Some(w) = app.get_webview_window("traytip") {
        let _ = w.hide();
    }
}

/// The monitor under the cursor (on the tray icon whenever this runs), else the primary one. Not
/// from the icon rect: on macOS that is scaled by the ICON display's factor and each monitor's
/// bounds by its own, so a 1x display's icon can fall inside a 2x main display's range. tao scales
/// the macOS cursor by the primary's factor and monitor_from_point takes global points; Windows is
/// raw px throughout.
fn tray_monitor(app: &AppHandle) -> Option<tauri::Monitor> {
    let primary = app.primary_monitor().ok().flatten();
    #[cfg(target_os = "macos")]
    let k = primary.as_ref().map_or(1.0, |p| p.scale_factor());
    #[cfg(not(target_os = "macos"))]
    let k = 1.0;
    let c = app.cursor_position().ok();
    c.and_then(|c| app.monitor_from_point(c.x / k, c.y / k).ok().flatten()).or(primary)
}

/// Size the hover tip to its measured content and show it beside the hovered icon (tray::tip_origin).
/// Always sizes (the page re-measures on every text push, hovered or not); places and shows only
/// while the icon is hovered.
#[tauri::command]
fn present_traytip(app: AppHandle, width: f64, height: f64) {
    let Some(tw) = app.get_webview_window("traytip") else { return };
    let _ = tw.set_size(tauri::LogicalSize::new(width, height));
    let Some(r) = *app.state::<AppState>().tray_hover.lock().unwrap() else { return };
    let Some(mon) = tray_monitor(&app) else { return };
    let (sf, mp, ms) = (mon.scale_factor(), mon.position(), mon.size());
    let m = [mp.x as f64 / sf, mp.y as f64 / sf, ms.width as f64 / sf, ms.height as f64 / sf];
    let (x, y) = tray::tip_origin(r.map(|v| v / sf), m, (width, height));
    let _ = tw.set_position(tauri::LogicalPosition::new(x, y));
    let _ = tw.show();
}

/// A Leave can be missed while the tray menu is open, so while the tip is up compare the real
/// cursor with the icon rect every 300ms and hide once it is outside.
fn spawn_traytip_watchdog(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        // tao reports the macOS cursor at the PRIMARY display's scale, tray-icon the icon rect at
        // its own display's; Windows reports both in raw pixels.
        #[cfg(target_os = "macos")]
        let k = match (tray_monitor(&app), app.primary_monitor()) {
            (Some(m), Ok(Some(p))) => m.scale_factor() / p.scale_factor(),
            _ => 1.0,
        };
        #[cfg(not(target_os = "macos"))]
        let k = 1.0;
        loop {
            tokio::time::sleep(Duration::from_millis(300)).await;
            let Some([x, y, w, h]) = *app.state::<AppState>().tray_hover.lock().unwrap() else { return };
            let Ok(c) = app.cursor_position() else { continue };
            let (cx, cy) = (c.x * k, c.y * k);
            if cx < x - 1.0 || cy < y - 1.0 || cx > x + w + 1.0 || cy > y + h + 1.0 {
                // on the main thread, like the tray events and present_traytip, so they can't interleave
                let a = app.clone();
                let _ = app.run_on_main_thread(move || hide_traytip(&a));
                return;
            }
        }
    });
}

/// Hide the toast window once its stack is empty.
#[tauri::command]
fn hide_toast_window(app: AppHandle) {
    if let Some(tw) = app.get_webview_window("toast") {
        let _ = tw.hide();
    }
}

/// The readings the hardware alert judges on, in display order (ports MeterModel.readings).
/// GPU is the box's per-GPU numbers reduced by `stat`; CPU is the whole-box figure the SSH probe
/// reports. A source the box never answered is simply absent.
fn util_readings(r: &model::Row, stat: &str, sources: &str) -> Vec<(&'static str, f64)> {
    let mut out = Vec::new();
    if sources != "cpu" {
        if let Some(g) = gcp::reduce_util(&r.gpu_stats, stat) {
            out.push(("GPU", g));
        }
    }
    if sources != "gpu" {
        if let Some(c) = r.cpu_pct {
            out.push(("CPU", c));
        }
    }
    out
}

/// Is this box idle? EVERY selected source that reported must be below the threshold, so "both"
/// keeps a box that is busy on CPU quiet. A source with no reading abstains rather than vetoing
/// (CPU needs the SSH probe, which many boxes never answer); None = nothing reported at all,
/// which is not the same as busy — the caller carries its timer.
fn is_low(r: &model::Row, stat: &str, sources: &str, threshold: f64, counts_net: bool) -> Option<bool> {
    // Counting network traffic as activity, a box downloading or uploading is busy, not idle.
    if counts_net && tray::net_text(r).is_some() {
        return Some(false);
    }
    let v = util_readings(r, stat, sources);
    if v.is_empty() {
        return None;
    }
    Some(v.iter().all(|(_, u)| *u < threshold))
}

/// "GPU 0%, CPU 3%" — what the banner and the row tooltip quote.
fn util_text(r: &model::Row, stat: &str, sources: &str) -> String {
    util_readings(r, stat, sources)
        .iter()
        .map(|(n, u)| format!("{} {}%", n, u.round() as i64))
        .collect::<Vec<_>>()
        .join(", ")
}

/// One absence isn't a deletion: it must last MISSES_BEFORE_GONE polls.
const MISSES_BEFORE_GONE: u32 = 2;

/// One poll's ready/gone diff (ports boxEvents), pure so the test drives the real thing: the names
/// that are ready, the names that are gone, and the next baseline. `known` is None until a baseline
/// exists (launch, or a filter/scope change): that poll only records one, while an empty fleet
/// (Some(empty)) still announces its first box. A still-missing box stays known, so its absence keeps
/// counting instead of being forgotten after one poll; a box back inside the window never left. A
/// list that is not `complete` (a project failed to list) changes nothing: its boxes would read as
/// gone, then ready again. Swift's boxEvents.
// ponytail: while any project fails to list, every box's events wait (for good, if one never lists);
// keep the baseline per project if that bites
fn tally(
    known: Option<HashMap<String, String>>,
    current: &HashMap<String, String>,
    complete: bool,
    missing: &mut HashMap<String, (String, u32)>,
) -> (Vec<String>, Vec<String>, Option<HashMap<String, String>>) {
    if !complete {
        return (vec![], vec![], known);
    }
    let Some(prev) = known else {
        missing.clear();
        return (vec![], vec![], Some(current.clone()));
    };
    missing.retain(|id, _| !current.contains_key(id)); // back (or never left)
    for (id, name) in &prev {
        if !current.contains_key(id) {
            missing.entry(id.clone()).or_insert((name.clone(), 0)).1 += 1;
        }
    }
    let ready = current.iter().filter(|(id, _)| !prev.contains_key(*id)).map(|(_, n)| n.clone()).collect();
    let mut gone = Vec::new();
    missing.retain(|_, (name, n)| {
        let out = *n >= MISSES_BEFORE_GONE;
        if out {
            gone.push(name.clone()); // announced once
        }
        !out
    });
    let mut next = current.clone();
    for (id, (name, _)) in missing.iter() {
        next.entry(id.clone()).or_insert_with(|| name.clone());
    }
    (ready, gone, Some(next))
}

/// The sign-in a poll's failure asks for, by app.js signInFix's rule (the pill's Sign in link): the
/// command that runs it, Nebius's first. A Nebius project's error is never GCP's, whatever its words.
fn sign_in_need(snap: &model::Snapshot) -> Option<&'static str> {
    if snap.error.iter().chain(&snap.project_errors).any(|e| e.contains(nebius::SIGN_IN_NEEDED)) {
        return Some("nebius_sign_in");
    }
    let gcp = |e: &String| !e.starts_with("Nebius project") && is_auth_like(e);
    let need = match &snap.error {
        Some(e) => gcp(e),
        None => snap.project_errors.iter().any(|e| e.starts_with("GCP: ") && gcp(e)),
    };
    need.then_some("sign_in")
}

/// app.js isAuthLike: an error a sign-in may fix.
fn is_auth_like(err: &str) -> bool {
    let e = err.to_lowercase();
    ["gcloud", "sa key", "auth", "token", "401", "403", "unauthenticated", "permission"].iter().any(|k| e.contains(k))
}

/// The sign-in banner, for each snapshot the widget shows: it opens when a cloud's sign-in runs out
/// (sign_in_need) and goes when it is back. The widget keeps its Sign in link meanwhile.
fn sign_in_banner(app: &AppHandle, snap: &model::Snapshot) {
    let st = app.state::<AppState>();
    let need = sign_in_need(snap);
    let shown = std::mem::replace(&mut *st.sign_in_shown.lock().unwrap(), need);
    if need == shown {
        return;
    }
    if let Some(id) = shown {
        let _ = app.emit("toast-clear", json!({ "id": id, "kind": "signin" }));
    }
    let Some(cmd) = need.filter(|_| st.settings().flag("notifyOn", true)) else { return };
    let text = if cmd == "nebius_sign_in" {
        "Nebius sign-in needed — Nebius boxes can't be listed until you sign in"
    } else {
        "gcloud sign-in needed — GCP boxes can't be listed until you sign in"
    };
    let _ = app.emit("toast", json!({ "kind": "signin", "id": cmd, "text": text,
                                     "action": { "label": "Sign in", "cmd": cmd } }));
}

/// Preemption / box-ready banners.
fn detect_events(app: &AppHandle, snap: &model::Snapshot, notify_on: bool) {
    let st = app.state::<AppState>();
    let current: HashMap<String, String> = snap.rows.iter().map(|r| (r.id.clone(), r.tag())).collect(); // tags, so a gone box names its hardware
    let known = st.known_boxes.lock().unwrap().take();
    let complete = tray::tray_boxes(snap).is_some(); // the tray's "count unknown" rule
    let (ready, gone, next) = tally(known, &current, complete, &mut st.missing_boxes.lock().unwrap());
    *st.known_boxes.lock().unwrap() = next;
    if notify_on {
        for name in &gone {
            toast(app, "preempt", &format!("{} is gone — preempted or deleted", name));
            slack_post(format!("⚡ {} is gone — preempted or deleted", name));
        }
        for name in &ready {
            toast(app, "ready", &format!("{} is ready", name));
            slack_post(format!("✅ {} is ready", name));
        }
    }
}

/// One poll of a low-utilization episode (the alert's and auto-close's): a box reading low
/// (`Some(true)`) arms its timer and fires once it has been low for `dur`; no reading (`None`) carries
/// the timer; reading busy or vanishing ends the episode. Returns (ids that fire now, fired ids whose
/// episode just ended).
fn low_episodes(
    since: &mut HashMap<String, Instant>,
    fired: &mut HashSet<String>,
    readings: &[(String, Option<bool>)],
    dur: Duration,
    now: Instant,
) -> (Vec<String>, Vec<String>) {
    let mut fire = Vec::new();
    for (id, low) in readings {
        if *low == Some(true) {
            let t = *since.entry(id.clone()).or_insert(now);
            if now.duration_since(t) >= dur && fired.insert(id.clone()) {
                fire.push(id.clone());
            }
        }
    }
    let mut ended = Vec::new();
    since.retain(|id, _| {
        let keep = readings.iter().any(|(r, low)| r == id && *low != Some(false));
        if !keep && fired.remove(id) {
            ended.push(id.clone());
        }
        keep
    });
    (fire, ended)
}

/// Util-below-threshold alerts (ports evaluateAlerts): a banner once per low episode, dropped when
/// the box recovers.
fn evaluate_alerts(app: &AppHandle, snap: &model::Snapshot, util_stat: &str, sources: &str, threshold: f64, dur_min: i64, counts_net: bool) {
    let st = app.state::<AppState>();
    let now = Instant::now();
    let (fire, ended) = {
        let (mut since, mut fired) = (st.below_since.lock().unwrap(), st.fired.lock().unwrap());
        if threshold <= 0.0 {
            since.clear();
            fired.clear();
            return;
        }
        let readings: Vec<(String, Option<bool>)> = snap.rows.iter().map(|r| (r.id.clone(), is_low(r, util_stat, sources, threshold, counts_net))).collect();
        let (fire, ended) = low_episodes(&mut since, &mut fired, &readings, Duration::from_secs((dur_min.max(1) * 60) as u64), now);
        let low_for = |r: &model::Row| since.get(&r.id).map_or(0, |t| now.duration_since(*t).as_secs() / 60);
        let fire: Vec<(u64, &model::Row)> = snap.rows.iter().filter(|r| fire.contains(&r.id)).map(|r| (low_for(r), r)).collect();
        (fire, ended)
    };
    for (mins, r) in fire {
        let msg = format!("{}: hardware util {} (< {}%) for {} min", r.tag(), util_text(r, util_stat, sources), threshold as i64, mins);
        slack_post(format!("⚠️ {}", msg));
        play_alert_sound("Submarine");
        // Tagged with the box id so the banner goes away on recovery (toast-clear below).
        let _ = app.emit("toast", json!({ "kind": "alert", "text": msg, "id": r.id.clone() }));
    }
    for id in ended {
        let _ = app.emit("toast-clear", json!({ "id": id, "kind": "alert" })); // never the box's countdown
    }
}

/// How long an auto-close banner counts down before the delete, for a Cancel (MeterModel.autoCloseCountdown).
const AUTO_CLOSE_COUNTDOWN: Duration = Duration::from_secs(120);

/// Idle auto-close (ports evaluateAutoClose) — DELETES the box when idle below the threshold for
/// the duration, after a banner that counts down AUTO_CLOSE_COUNTDOWN and whose Cancel keeps the box.
/// Opt-in (autoCloseEnabled), and only boxes the identifier owns (owns). Idle is the
/// alert's own rule (is_low: the selected GPU/CPU sources, network traffic as activity): GPU use alone
/// deleted boxes busy downloading weights or captioning through an API. A poll with no reading ends
/// the episode — a delete needs an unbroken idle stretch, not a low reading at each end of a gap.
#[allow(clippy::too_many_arguments)]
fn evaluate_auto_close(app: &AppHandle, snap: &model::Snapshot, util_stat: &str, sources: &str, counts_net: bool,
                       enabled: bool, threshold: f64, dur_min: i64) {
    let st = app.state::<AppState>();
    let prefix = st.settings().name_filter();
    let rows: Vec<&model::Row> = snap.rows.iter().filter(|r| owns(&r.name, &prefix)).collect();
    let now = Instant::now();
    let (fire, idle) = {
        let (mut since, mut fired) = (st.close_below_since.lock().unwrap(), st.close_fired.lock().unwrap());
        if !enabled || threshold <= 0.0 {
            since.clear();
            fired.clear();
            (Vec::new(), HashSet::new())
        } else {
            let readings: Vec<(String, Option<bool>)> =
                rows.iter().map(|r| (r.id.clone(), is_low(r, util_stat, sources, threshold, counts_net).or(Some(false)))).collect();
            let idle = readings.iter().filter(|(_, low)| *low == Some(true)).map(|(id, _)| id.clone()).collect();
            (low_episodes(&mut since, &mut fired, &readings, Duration::from_secs((dur_min.max(1) * 60) as u64), now).0, idle)
        }
    };
    step_countdowns(app, Some(&idle), now);
    let due = now + AUTO_CLOSE_COUNTDOWN;
    let mut started = false;
    for r in rows.into_iter().filter(|r| fire.contains(&r.id)) {
        if let std::collections::hash_map::Entry::Vacant(e) = st.close_at.lock().unwrap().entry(r.id.clone()) {
            e.insert(due);
        } else {
            continue;
        }
        // toast.js counts {left} down from secs, and its Cancel calls cancel_auto_close.
        let text = auto_close_text(&r.tag(), threshold, dur_min, Some("{left}"));
        let _ = app.emit("toast", json!({ "kind": "autoclose", "id": r.id, "text": text, "secs": AUTO_CLOSE_COUNTDOWN.as_secs() }));
        started = true;
    }
    if started {
        play_alert_sound("Submarine"); // the banner asks for a decision now
        let a = app.clone();
        tauri::async_runtime::spawn(async move {
            // The delete at 0; a cancelled or stopped countdown is no longer there. A poll that finds the
            // box still idle after the deadline closes it as well.
            tokio::time::sleep_until(due.into()).await;
            step_countdowns(&a, None, Instant::now());
        });
    }
}

/// One step of the auto-close countdowns (box id -> when its delete is due). At a poll `idle` holds
/// the boxes still idle under the current rule; between polls it is None (nothing new is known). A
/// countdown whose box is no longer idle (recovered, gone, or auto-close off) stops; one that is due
/// closes. Returns (ids to close, ids stopped), each sorted. MeterModel.countdownStep.
fn countdown_step(due: &HashMap<String, Instant>, idle: Option<&HashSet<String>>, now: Instant) -> (Vec<String>, Vec<String>) {
    let (mut close, mut stop) = (Vec::new(), Vec::new());
    for (id, at) in due {
        if idle.is_some_and(|i| !i.contains(id)) {
            stop.push(id.clone());
        } else if now >= *at {
            close.push(id.clone());
        }
    }
    close.sort();
    stop.sort();
    (close, stop)
}

/// The countdown banner's Cancel: the box's idle time starts again from `now`, so it can be
/// auto-closed only after another full idle duration (MeterModel.restartIdle).
fn restart_idle(id: &str, since: &mut HashMap<String, Instant>, fired: &mut HashSet<String>, now: Instant) {
    since.insert(id.to_string(), now);
    fired.remove(id);
}

/// The auto-close banner: with `left` (the m:ss to the delete) its countdown, without it the delete
/// itself, worded as before the countdown existed (MeterModel.autoCloseText).
fn auto_close_text(tag: &str, threshold: f64, minutes: i64, left: Option<&str>) -> String {
    let thr = threshold as i64;
    match left {
        Some(left) => format!("AUTO-CLOSING {tag} in {left} — idle < {thr}% for {minutes} min"),
        None => format!("AUTO-CLOSING {tag}: idle < {thr}% for {minutes} min"),
    }
}

/// Stop the countdowns whose box is no longer idle and delete the boxes whose countdown ran out, by
/// the close path and with the notices an auto-close always had (MeterModel.stepCountdowns). Their
/// banners close either way.
fn step_countdowns(app: &AppHandle, idle: Option<&HashSet<String>>, now: Instant) {
    let st = app.state::<AppState>();
    let (close, stop) = {
        let mut at = st.close_at.lock().unwrap();
        let (close, stop) = countdown_step(&at, idle, now);
        at.retain(|id, _| !close.contains(id) && !stop.contains(id));
        (close, stop)
    };
    for id in close.iter().chain(&stop) {
        let _ = app.emit("toast-clear", json!({ "id": id, "kind": "autoclose" }));
    }
    if close.is_empty() {
        return;
    }
    let (prefix, threshold, dur_min) = {
        let s = st.settings();
        (s.name_filter(), s.auto_close_threshold(), s.auto_close_duration_min())
    };
    let snap = st.last_snapshot.lock().unwrap().clone();
    for id in close {
        // Not listed (the app offline): nothing is deleted, and the next poll that sees the box still
        // idle counts down again. One you closed meanwhile is left to that close.
        let Some(r) = snap.rows.iter().find(|r| r.id == id && owns(&r.name, &prefix)) else {
            st.close_fired.lock().unwrap().remove(&id);
            continue;
        };
        if st.closing.lock().unwrap().contains(&close_key(&r.project, &r.zone, &r.name)) {
            continue;
        }
        let msg = auto_close_text(&r.tag(), threshold, dur_min, None);
        toast(app, "autoclose", &msg);
        play_alert_sound("Submarine");
        slack_post(format!("🗑️ {}", msg));
        close_machine(app.clone(), r.name.clone(), r.zone.clone(), r.project.clone());
    }
}

/// The countdown banner's Cancel: no delete, and the box's idle time starts again from now
/// (restart_idle; MeterModel.cancelAutoClose). Moot once the countdown ran out or stopped.
#[tauri::command]
fn cancel_auto_close(app: AppHandle, id: String) {
    let st = app.state::<AppState>();
    let counting = st.close_at.lock().unwrap().remove(&id).is_some();
    if counting {
        let (mut since, mut fired) = (st.close_below_since.lock().unwrap(), st.close_fired.lock().unwrap());
        restart_idle(&id, &mut since, &mut fired, Instant::now());
    }
}

/// Forget per-box probe state for boxes no longer listed: a deleted box kept its samples (up to 6 h
/// of them) for the app's whole lifetime.
fn prune_box_state(app: &AppHandle, snap: &model::Snapshot) {
    let st = app.state::<AppState>();
    let live: HashSet<&str> = snap.rows.iter().chain(&snap.all_rows).map(|r| r.id.as_str()).collect();
    st.probe_history.lock().unwrap().retain(|k, _| live.contains(k.as_str()));
    st.sys_history.lock().unwrap().retain(|k, _| live.contains(k.as_str()));
    st.probe_failed.lock().unwrap().retain(|k, _| live.contains(k.as_str()));
    st.fresh_stats.lock().unwrap().retain(|k, _| live.contains(k.as_str()));
}

/// All per-poll evaluations: preemption/ready banners + util alerts + idle auto-close.
fn evaluate_events(app: &AppHandle, snap: &model::Snapshot) {
    let (notify_on, util_stat, util_sources, counts_net, alert_thr, alert_dur, ac_on, ac_thr, ac_dur) = {
        let st = app.state::<AppState>();
        let s = st.settings();
        (
            s.flag("notifyOn", true),
            s.util_stat(),
            s.util_sources(),
            s.flag("alertCountsNet", true),
            s.alert_threshold(),
            s.alert_duration_min(),
            s.flag("autoCloseEnabled", false),
            s.auto_close_threshold(),
            s.auto_close_duration_min(),
        )
    };
    sign_in_banner(app, snap);
    detect_events(app, snap, notify_on);
    evaluate_alerts(app, snap, &util_stat, &util_sources, alert_thr, alert_dur, counts_net);
    evaluate_auto_close(app, snap, &util_stat, &util_sources, counts_net, ac_on, ac_thr, ac_dur);
}

/// On launch, resume interrupted (non-failed) requests whose task died with the app, each reading
/// "resuming…" until its first zone (MeterModel.resumePending).
fn resume_pending(app: &AppHandle) {
    let keys: Vec<String> = {
        let st = app.state::<AppState>();
        let mut p = st.pending.lock().unwrap();
        let cancels = st.cancels.lock().unwrap();
        p.iter_mut()
            .filter(|b| !b.failed && !cancels.contains_key(&b.key()))
            .map(|b| {
                b.status = "resuming…".into();
                b.key()
            })
            .collect()
    };
    emit_pending(app);
    for k in keys {
        spawn_create(app.clone(), k, true);
    }
}

// ---------- settings window ----------

fn autostart_enabled(app: &AppHandle) -> bool {
    use tauri_plugin_autostart::ManagerExt;
    app.autolaunch().is_enabled().unwrap_or(false)
}

fn set_autostart(app: &AppHandle, on: bool) {
    use tauri_plugin_autostart::ManagerExt;
    let m = app.autolaunch();
    let _ = if on { m.enable() } else { m.disable() };
}

#[tauri::command]
fn get_settings(app: AppHandle, state: State<AppState>) -> serde_json::Value {
    let slack = settings::secret(settings::SLACK_WEBHOOK); // before the lock: a keychain read can prompt
    let s = state.settings();
    json!({
        "nameFilter": s.name_filter(),
        // No identifier saved yet (the first run): Save writes it even left empty, or every launch
        // would open this window again (run() keys first_run on the key being absent).
        "nameFilterSet": !s.raw(config::NAME_FILTER_KEY).is_null(),
        "refresh": s.refresh(),
        "watchList": s.watch_list(),
        "widgetOpacity": s.widget_opacity(),
        "utilStat": s.util_stat(),
        "utilSources": s.util_sources(),
        "alertCountsNet": s.flag("alertCountsNet", true),
        "alertThreshold": s.alert_threshold(),
        "alertDurationMin": s.alert_duration_min(),
        "autoCloseEnabled": s.flag("autoCloseEnabled", false),
        "autoCloseThreshold": s.auto_close_threshold(),
        "autoCloseDurationMin": s.auto_close_duration_min(),
        "accruedSpendOn": s.accrued_spend_on(),
        "leaderboardOn": s.leaderboard_on(),
        "leaderboardN": s.leaderboard_n(),
        "leaderPeriod": s.leader_period(),
        "notifyOn": s.flag("notifyOn", true),
        "sshProbe": s.flag("sshProbe", true),
        "gpuOnly": s.flag("gpuOnly", false),
        "slackWebhook": slack,
        "launchAtLogin": autostart_enabled(&app),
        "orgName": s.org_name(),
        "projectIDs": s.raw_str("projectIDs"),
        "nebiusProjects": s.raw_str("nebiusProjects"),
        "saKeyPath": s.sa_key_path(),
        "useBillingCatalog": s.use_billing_catalog(),
        "billingEnabled": s.billing_enabled(),
        "billingTable": s.billing_table(),
        "billingProject": s.raw_str("billingProject"),
        "priceOverridesSpot": s.raw("priceOverridesSpot"),
        "priceOverridesOnDemand": s.raw("priceOverridesOnDemand"),
        // With profiles in use the fields show, and Save writes, the active one (route_to_profile).
        "provisionProfile": if s.provision_profile_names().is_empty() { String::new() } else { s.active_provision_profile() },
        "provisionProject": s.provision_project_setting(),
        "provisionServiceAccount": s.provision_service_account(),
        "provisionImage": s.provision_image(),
        "provisionStartupScript": s.provision_startup_script(),
        "provisionExtraMetadata": s.provision_extra_metadata(),
        "provisionNetwork": s.provision_network(),
        "provisionSubnet": s.provision_subnet(),
        "provisionSubnetProject": s.provision_subnet_project(),
        "provisionExternalIP": s.provision_external_ip(),
        "provisionSSHVia": s.provision_ssh_via(),
        "provisionOSLogin": s.provision_os_login(),
        "provisionInstallGPUDriver": s.provision_install_gpu_driver(),
        "provisionLabels": s.provision_labels(),
        "provisionNetworkTags": s.provision_network_tags(),
        "provisionZones": s.provision_zones().join(", "),
        "provisionSpotTermination": s.provision_spot_termination(),
        "provisionCreateFlags": s.provision_create_flags(), // shown read-only: Save never sends it
        "version": config::VERSION,
    })
}

/// A Save the shared file refused (it won't read or parse, or can't be written): said once, not run
/// silently on defaults. MeterModel.notSaved.
const NOT_SAVED: &str = "not saved: the settings file can't be read as JSON or can't be written — check it";

#[tauri::command]
fn apply_settings(app: AppHandle, mut patch: serde_json::Value) {
    let was = app.state::<AppState>().settings().clone();
    if let Some(w) = patch.get(settings::SLACK_WEBHOOK).and_then(|v| v.as_str()) {
        // keychain, never the file
        if !settings::set_secret(settings::SLACK_WEBHOOK, w.trim()) {
            let _ = app.emit("provision_status", "not saved: the Slack webhook could not be stored in the keychain");
        }
    }
    {
        let st = app.state::<AppState>();
        let mut s = st.settings();
        if let Some(obj) = patch.as_object_mut() {
            // Strings trimmed, as the Mac app's Save.
            for v in obj.values_mut() {
                if let Some(t) = v.as_str().map(|t| t.trim().to_string()) {
                    *v = json!(t);
                }
            }
            drop_keys(&app, obj);
            s.route_to_profile(obj);
            for (k, v) in obj.iter() {
                if k == "version" || k == "launchAtLogin" || k == settings::SLACK_WEBHOOK {
                    continue; // not stored as settings
                }
                s.set(k, v.clone());
            }
        }
        if !s.save() {
            let _ = app.emit("provision_status", NOT_SAVED);
        }
    }
    if let Some(on) = patch.get("launchAtLogin").and_then(|v| v.as_bool()) {
        set_autostart(&app, on);
    }
    settings_changed(&app, &was);
    app.state::<AppState>().wake.notify_one();
}

/// Every Save and Load… goes through this: `obj` without the values that hold a key
/// (settings::holds_key), a secret a plain file must not keep, said once (the README has the keychain
/// way). MeterModel.withoutKeys.
fn drop_keys(app: &AppHandle, obj: &mut serde_json::Map<String, serde_json::Value>) {
    let n = obj.len();
    obj.retain(|k, v| !settings::holds_key(k, v));
    if obj.len() < n {
        let _ = app.emit("provision_status", "not saved: that is a key, not a path to one — keep keys in the OS keychain");
    }
}

/// Settings' Save to Downloads: the shareable keys the file holds (team/deployment config, never
/// the identifier, webhook or alert prefs, nor a value that holds a key, one an older build saved) as
/// pretty JSON with sorted keys, to share with a teammate. Returns where it went.
/// SettingsView.exportSettings, minus its save panel.
#[tauri::command]
fn export_settings(state: State<AppState>) -> Result<String, String> {
    let m: serde_json::Map<String, serde_json::Value> = {
        let s = state.settings();
        settings::SHAREABLE_KEYS.iter()
            .map(|k| (k.to_string(), s.raw(k)))
            .filter(|(k, v)| !v.is_null() && !settings::holds_key(k, v))
            .collect()
    };
    let path = dirs::download_dir().unwrap_or_else(settings::home).join("gcpilot-settings.json");
    let text = serde_json::to_string_pretty(&m).map_err(|e| e.to_string())?;
    std::fs::write(&path, text).map_err(|e| e.to_string())?;
    Ok(path.to_string_lossy().into_owned())
}

/// Settings' Load…: the shareable keys of a file the page read, written over this file's, then
/// applied like any other change. SettingsView.importSettings.
#[tauri::command]
fn import_settings(app: AppHandle, mut obj: serde_json::Map<String, serde_json::Value>) {
    let was = app.state::<AppState>().settings().clone();
    obj.retain(|k, _| settings::SHAREABLE_KEYS.contains(&k.as_str()));
    drop_keys(&app, &mut obj);
    {
        let st = app.state::<AppState>();
        let mut s = st.settings();
        for (k, v) in obj {
            s.set(&k, v);
        }
        if !s.save() {
            let _ = app.emit("provision_status", NOT_SAVED);
        }
    }
    settings_changed(&app, &was);
    app.state::<AppState>().wake.notify_one();
}

/// What a settings change since `was` sets off — a Save here, or the other app writing the shared
/// file (the poll loop), as Swift's loadFileSettings: the widget re-reads boot_info, and only a
/// changed rule restarts its trackers, so hiding the widget never delays an idle box's auto-close.
fn settings_changed(app: &AppHandle, was: &Settings) {
    let _ = app.emit("settings_changed", ()); // widget re-fetches boot_info (e.g. accrued/leaderboard toggles)
    let st = app.state::<AppState>();
    let now = st.settings().clone();
    let moved = |keys: &[&str]| keys.iter().any(|k| now.raw(k) != was.raw(k));
    if moved(&["utilStat", "utilSources", "alertCountsNet", "alertThreshold", "alertDurationMin"]) {
        st.below_since.lock().unwrap().clear();
        st.fired.lock().unwrap().clear();
    }
    if moved(&["autoCloseEnabled", "autoCloseThreshold", "autoCloseDurationMin"]) {
        st.close_below_since.lock().unwrap().clear();
        st.close_fired.lock().unwrap().clear();
        step_countdowns(app, Some(&HashSet::new()), Instant::now()); // a new rule (off included) stops every countdown
    }
    // A new filter, watch list or project makes boxes appear/disappear by design: re-baseline the
    // ready/gone tracker (its misses too, tally) so that churn fires no banners.
    if moved(&[config::NAME_FILTER_KEY, "watchList", "projectIDs", "nebiusProjects", "gpuOnly"]) {
        *st.known_boxes.lock().unwrap() = None;
    }
    // What the accrued history is computed from: recompute it now rather than at the 10-min mark.
    if moved(&[config::NAME_FILTER_KEY, "projectIDs", "nebiusProjects", "priceOverridesSpot", "priceOverridesOnDemand",
               "useBillingCatalog", "billingEnabled", "billingTable", "billingProject", "gpuOnly"]) {
        st.client.invalidate();
    }
    // A new name filter: drop the old filter's boxes/numbers from the widget now (empty snapshot)
    // rather than when the new filter's data loads.
    if now.name_filter() != was.name_filter() {
        let fresh = model::Snapshot::default();
        *st.last_snapshot.lock().unwrap() = fresh.clone();
        let _ = app.emit("snapshot", &fresh);
        update_tray_status(app, &fresh);
    }
}

#[tauri::command]
fn display_types() -> serde_json::Value {
    json!(config::DISPLAY.iter().map(|&(mt, label, _)| json!({ "mt": mt, "label": label })).collect::<Vec<_>>())
}

/// Settings' "Send test message": Err when Slack didn't take it (a revoked or mistyped webhook).
#[tauri::command]
async fn slack_test(webhook: String) -> Result<(), ()> {
    if slack_send(webhook.trim(), "✅ GCPilot test — Slack alerts are wired up.").await { Ok(()) } else { Err(()) }
}

#[tauri::command]
async fn check_updates(state: State<'_, AppState>) -> Result<serde_json::Value, ()> {
    let repo = { state.settings().repo_path() };
    let r = updater::check(&repo).await;
    // A found version is stashed so the popup shows the same one this check reported instead of
    // re-fetching, exactly as the 24h loop does.
    if let Some(r) = &r {
        if r.newer {
            *state.pending_update.lock().unwrap() = Some(r.latest.clone());
        }
    }
    let (status, newer) = match &r {
        Some(r) if r.newer => (format!("v{} available", r.latest), true),
        Some(_) => (format!("up to date (v{})", config::VERSION), false),
        None => ("check failed — no network? (a private fork is checked only through its local git clone, the repoPath install.sh records)".to_string(), false),
    };
    Ok(json!({ "status": status, "newer": newer }))
}

/// Open the update popup and make it usable. An Accessory (menubar) app is never active on its own,
/// so a window the 24h timer builds never becomes key and swallows every click (Later, Update). As
/// the Swift twin's NSApp.activate, the app turns Regular until the popup closes, so the Dock icon
/// doesn't outlive it.
fn open_update_popup(app: &AppHandle) {
    let keep = { app.state::<AppState>().settings().keep_on_top() };
    #[cfg(target_os = "macos")]
    let _ = app.set_activation_policy(tauri::ActivationPolicy::Regular);
    open_win(app, "update", "update.html", "GCPilot Update", 340.0, 210.0);
    if let Some(w) = app.get_webview_window("update") {
        if keep {
            // Match the widget's on-top state so the popup can't slip behind it.
            let _ = w.set_always_on_top(true);
            #[cfg(target_os = "macos")]
            let _ = w.set_visible_on_all_workspaces(true);
        }
        let _ = w.set_focus();
        #[cfg(target_os = "macos")]
        {
            let a = app.clone();
            w.on_window_event(move |e| {
                // CloseRequested as well as Destroyed: a window that is only hidden rather than
                // torn down would otherwise leave the app Regular, and the Dock icon with it.
                if matches!(e, tauri::WindowEvent::Destroyed | tauri::WindowEvent::CloseRequested { .. }) {
                    let _ = a.set_activation_policy(tauri::ActivationPolicy::Accessory);
                }
            });
        }
    }
}

/// Open the update popup from Settings. The popup owns the whole self-update flow (progress file,
/// rebuild, relaunch), so Settings hands off to it rather than duplicating any of it.
#[tauri::command]
fn open_update_window(app: AppHandle) {
    open_update_popup(&app);
}

// ---------- auto-update popup ----------

/// Shared progress file the update script writes phase names to, polled by the popup.
fn update_progress_path() -> std::path::PathBuf {
    std::env::temp_dir().join("gcpilot_tauri_update_progress")
}

/// POSIX single-quote a string for a `/bin/sh -c` command line.
fn shq(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// Latest/current versions for the update popup: the version the check that opened it stored (the 24h
/// check or Settings' check_updates), so the popup never fetches again and contradicts it.
#[tauri::command]
async fn update_info(state: State<'_, AppState>) -> Result<serde_json::Value, ()> {
    let latest = state.pending_update.lock().unwrap().clone();
    let repo = { state.settings().repo_path() };
    Ok(json!({ "latest": latest, "current": config::VERSION, "newer": latest.is_some(), "self_update": self_update_ok(&repo) }))
}

/// A macOS source install (a clone with tauri/update.sh) rebuilds itself. A downloaded app, and any
/// Windows install (update.sh is bash), gets Download instead, which opens the release page.
fn self_update_ok(repo: &str) -> bool {
    !cfg!(windows) && !repo.is_empty() && std::path::Path::new(repo).join("tauri/update.sh").exists()
}

/// Open the newest release's page, where a downloaded app's update is. A fixed URL, as open_cud_console.
#[tauri::command]
fn open_releases() {
    open_url(&format!("https://github.com/{}/releases/latest", config::REPO_SLUG));
}

/// Run the self-update: launch `tauri/update.sh` DETACHED (nohup) from the install clone so it
/// survives install.sh killing this app mid-update. It pulls origin/main, rebuilds, reinstalls,
/// and relaunches, writing phase names to the progress file for the popup to poll.
#[tauri::command]
fn perform_update(app: AppHandle) -> Result<(), String> {
    // update.sh is a macOS script (bash, /Applications); tauri/README's Windows update is by hand.
    if cfg!(windows) {
        return Err("in-app update needs macOS: git pull, then powershell -ExecutionPolicy Bypass -File .\\setup.ps1 build".into());
    }
    let repo = { app.state::<AppState>().settings().repo_path() };
    if repo.is_empty() {
        return Err("no repo clone found — reinstall from your GCPilot folder".into());
    }
    let script = format!("{}/tauri/update.sh", repo);
    if !std::path::Path::new(&script).exists() {
        return Err("update script not found in the repo clone".into());
    }
    let prog = update_progress_path();
    let _ = std::fs::write(&prog, ""); // reset before the run
    let cmd = format!(
        "nohup bash {} {} >/dev/null 2>&1 &",
        shq(&script),
        shq(&prog.to_string_lossy())
    );
    std::process::Command::new("/bin/sh")
        .arg("-c")
        .arg(cmd)
        .spawn()
        .map(|_| ())
        .map_err(|e| e.to_string())
}

/// Current phase written by the update script ("pulling"/"building"/"installing"/"done"/"ERROR: …").
#[tauri::command]
fn update_progress() -> String {
    std::fs::read_to_string(update_progress_path()).unwrap_or_default()
}

/// Remember the version the user chose "Later" on, so the 24h check won't nag again for it.
#[tauri::command]
fn set_dismissed_update(app: AppHandle, version: String) {
    let st = app.state::<AppState>();
    let mut s = st.settings();
    s.set("dismissedUpdateVersion", json!(version));
    s.save();
}

/// Background auto-update check: once ~30s after launch, then every 24h. When a newer version
/// exists (and isn't the one dismissed with "Later"), open the update popup on the main thread.
fn spawn_update_check_loop(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep(Duration::from_secs(30)).await;
        loop {
            let (repo, dismissed) = {
                let st = app.state::<AppState>();
                let s = st.settings();
                (s.repo_path(), s.dismissed_update_version())
            };
            if let Some(r) = updater::check(&repo).await {
                if r.newer && r.latest != dismissed {
                    // Hand the found version to the popup so it doesn't re-fetch.
                    *app.state::<AppState>().pending_update.lock().unwrap() = Some(r.latest.clone());
                    let a = app.clone();
                    // Window creation must happen on the main thread (macOS).
                    let _ = app.run_on_main_thread(move || open_update_popup(&a));
                }
            }
            tokio::time::sleep(Duration::from_secs(24 * 3600)).await;
        }
    });
}

#[tauri::command]
fn open_settings(app: AppHandle) {
    open_win(&app, "settings", "settings.html", "GCPilot Settings", 460.0, 660.0);
}

/// Pop the NATIVE right-click menu. A real menu floats above the small widget window, so it
/// isn't clipped like an in-page HTML menu was.
#[tauri::command]
fn show_menu(app: AppHandle) {
    if let (Some(win), Ok(menu)) = (app.get_webview_window("widget"), build_menu(&app)) {
        let _ = win.popup_menu(&menu);
    }
}

// ---------- GPU detail popover ----------

#[tauri::command]
fn open_detail(app: AppHandle, mut box_json: serde_json::Value) {
    // The last background probe's CPU/RAM (≤90s old), so they show at once, as Model.openDetail.
    let id = box_json["id"].as_str().unwrap_or_default().to_string();
    let last = app.state::<AppState>().sys_history.lock().unwrap().get(&id).and_then(|h| h.last()).map(|(_, s)| json!(s));
    if let (Some(sys), Some(o)) = (last, box_json.as_object_mut()) {
        o.insert("sys".into(), sys);
    }
    *app.state::<AppState>().detail_box.lock().unwrap() = Some(box_json);
    if let Some(w) = app.get_webview_window("detail") {
        let _ = w.eval("location.reload()"); // the page reads its box once, at load: show this one
        let _ = w.show();
        let _ = w.set_focus();
        return;
    }
    let mut b = WebviewWindowBuilder::new(&app, "detail", WebviewUrl::App("detail.html".into()))
        .title("Machine details")
        .inner_size(320.0, 540.0)
        .resizable(true)
        .accept_first_mouse(true); // its ⧉ / Copy SSH take the click that also focuses it (macOS)
    if let Some((x, y)) = beside_widget(&app, 320.0, 540.0) {
        b = b.position(x, y);
    }
    focus_built(b.build());
}

#[tauri::command]
fn get_detail_box(state: State<AppState>) -> serde_json::Value {
    state.detail_box.lock().unwrap().clone().unwrap_or(serde_json::Value::Null)
}

/// Live per-GPU stats for the detail window: nvidia-smi over SSH, else Cloud Monitoring (as
/// Model.refreshDetail), so a box SSH can't reach still shows its GPUs.
#[tauri::command]
async fn gpu_detail(app: AppHandle, project: String, zone: String, name: String, instance_id: String) -> Result<serde_json::Value, ()> {
    let (via, settings, client) = {
        let st = app.state::<AppState>();
        let s = st.settings().clone();
        (s.provision_ssh_via(), s, st.client.clone())
    };
    let probe = smi(&app, &project, &zone, &name, &via).await;
    let cpu = probe.sys.as_ref().and_then(|s| s.cpu_pct);
    if !probe.gpus.is_empty() || probe.sys.is_some() {
        // Overlay the real-time SSH util onto the main-window row now (main uses lagged Monitoring),
        // and keep it for the next polls (overlay_fresh_stats), as Model.refreshDetail.
        let st = app.state::<AppState>();
        record_probe(&st, &instance_id, &probe);
        let snap = {
            let mut last = st.last_snapshot.lock().unwrap();
            if let Some(r) = last.rows.iter_mut().find(|r| r.id == instance_id) {
                if !probe.gpus.is_empty() {
                    r.gpu_stats = probe.gpus.clone();
                }
                r.cpu_pct = cpu;
            }
            last.clone()
        };
        let _ = app.emit("snapshot", &snap);
        update_tray_status(&app, &snap);
    }
    let mut gpus = probe.gpus;
    if gpus.is_empty() && nebius::region(&zone).is_none() {
        if let Ok(token) = client.token(&settings).await {
            let only: HashSet<String> = [instance_id.clone()].into();
            gpus = gcp::gpu_stats(&token, &[project], &only).await.remove(&instance_id).unwrap_or_default();
        }
    }
    Ok(json!({ "gpus": gpus, "sys": probe.sys, "gpuError": probe.gpu_error }))
}

#[tauri::command]
async fn gpu_history(
    app: AppHandle,
    project: String,
    instance_id: String,
    metric: String,
    seconds: f64,
) -> Result<serde_json::Value, ()> {
    let (settings, client) = {
        let st = app.state::<AppState>();
        let settings = st.settings().clone();
        let client = st.client.clone();
        (settings, client)
    };
    // CPU and RAM have no Cloud Monitoring series at all: answer from the local samples.
    if LOCAL_METRICS.contains(&metric.as_str()) || settings.nebius_projects().iter().any(|p| p.1 == project) {
        return Ok(probe_history_series(&app, &instance_id, &metric, seconds));
    }
    let token = match client.token(&settings).await {
        Ok(t) => t,
        Err(_) => return Ok(json!({})),
    };
    let map = gcp::gpu_history(&token, &project, &instance_id, &metric, seconds).await;
    // Boxes GCP publishes no Monitoring series for (partial A3, A100, …): fall back to our own
    // locally-sampled probe history so the chart still populates over time.
    if map.is_empty() {
        return Ok(probe_history_series(&app, &instance_id, &metric, seconds));
    }
    let mut obj = serde_json::Map::new();
    for (idx, seq) in map {
        let arr: Vec<serde_json::Value> = seq.into_iter().map(|(t, v)| json!({ "t": t, "v": v })).collect();
        obj.insert(idx.to_string(), json!(arr));
    }
    Ok(serde_json::Value::Object(obj))
}

/// The `gcloud compute ssh` argv for a box, routed per Settings › SSH via: Open in Terminal runs it, Copy
/// SSH gets it space-joined. MeterModel.sshArgv. A Nebius box: ssh to its listed IP (nebius::ssh_argv),
/// None when it isn't listed.
fn ssh_argv(st: &AppState, name: &str, zone: &str, project: &str) -> Option<Vec<String>> {
    if nebius::region(zone).is_some() {
        let (id, ip) = listed(st, name, zone, project)?;
        return nebius::ssh_argv(&id, &ip);
    }
    let via = gpuprobe::ssh_via_flag(&st.settings().provision_ssh_via());
    Some(["gcloud", "compute", "ssh", name, "--zone", zone, "--project", project].into_iter().chain(via).map(String::from).collect())
}

/// The (id, IP) of listed box `name` in `zone` of `project`.
fn listed(st: &AppState, name: &str, zone: &str, project: &str) -> Option<(String, String)> {
    let snap = st.last_snapshot.lock().unwrap();
    let r = snap.rows.iter().chain(&snap.all_rows).find(|r| r.name == name && r.zone == zone && r.project == project)?;
    Some((r.id.clone(), r.ip.clone()))
}

#[tauri::command]
fn ssh_command(state: State<AppState>, name: String, zone: String, project: String) -> String {
    ssh_argv(&state, &name, &zone, &project).map(|a| a.join(" ")).unwrap_or_default()
}

/// A GCE resource name, as an instance's or a zone's is: [a-z]([-a-z0-9]{0,61}[a-z0-9])?.
fn gce_name(s: &str) -> bool {
    s.len() <= 63
        && s.starts_with(|c: char| c.is_ascii_lowercase())
        && !s.ends_with('-')
        && s.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

/// A project id ([a-z][-a-z0-9]{4,28}[a-z0-9]) or a project number.
fn project_ref(s: &str) -> bool {
    ((6..=30).contains(&s.len()) && gce_name(s)) || (!s.is_empty() && s.chars().all(|c| c.is_ascii_digit()))
}

/// Open in Terminal for a box. The page could send anything, so it sends only the box's name, zone and
/// project, each checked against GCE's grammar, and the line is built here (ssh_argv). False, and nothing
/// runs, for one that fails, or a line terminal_line refuses: detail.js then copies the command, as
/// MachineDetailView's Open does.
#[tauri::command]
fn open_terminal_ssh(state: State<AppState>, name: String, zone: String, project: String) -> bool {
    // A Nebius box's line holds only its listed id and IP, which nebius::ssh_argv checks.
    if nebius::region(&zone).is_none() && !(gce_name(&name) && gce_name(&zone) && project_ref(&project)) {
        return false;
    }
    ssh_argv(&state, &name, &zone, &project).is_some_and(|a| open_terminal(&a))
}

/// Open the Committed Use Discounts console page (the advisor's link). A fixed URL, so nothing the
/// page sends reaches the command line.
#[tauri::command]
fn open_cud_console() {
    open_url("https://console.cloud.google.com/compute/commitments");
}

/// Open a URL in the default browser (the webview has no opener plugin). Callers pass fixed URLs, or
/// the Nebius sign-in page (nebius::sign_in_link). Windows: url.dll hands it to the shell as one
/// argument; `cmd /C start` would cut a link at its first `&` and run the rest as commands.
fn open_url(url: &str) {
    #[cfg(target_os = "macos")]
    let _ = std::process::Command::new("/usr/bin/open").arg(url).spawn();
    #[cfg(target_os = "windows")]
    let _ = std::process::Command::new("rundll32.exe").args(["url.dll,FileProtocolHandler", url]).spawn();
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    let _ = std::process::Command::new("xdg-open").arg(url).spawn();
}

#[tauri::command]
fn copy_text(text: String) {
    use std::io::Write;
    #[cfg(target_os = "macos")]
    let mut cmd = std::process::Command::new("/usr/bin/pbcopy");
    #[cfg(target_os = "windows")]
    let mut cmd = {
        use std::os::windows::process::CommandExt;
        let mut c = std::process::Command::new("cmd");
        c.args(["/C", "clip"]).creation_flags(0x0800_0000); // CREATE_NO_WINDOW: no console flash
        c
    };
    #[cfg(all(not(target_os = "macos"), not(target_os = "windows")))]
    let mut cmd = std::process::Command::new("xclip");
    // clip.exe reads piped bytes in the console code page unless they are UTF-16LE with a BOM.
    #[cfg(target_os = "windows")]
    let bytes: Vec<u8> = std::iter::once(0xFEFFu16).chain(text.encode_utf16()).flat_map(u16::to_le_bytes).collect();
    #[cfg(not(target_os = "windows"))]
    let bytes = text.into_bytes();
    if let Ok(mut child) = cmd.stdin(std::process::Stdio::piped()).spawn() {
        if let Some(mut si) = child.stdin.take() {
            let _ = si.write_all(&bytes);
        }
        let _ = child.wait();
    }
}

#[tauri::command]
fn get_note(state: State<AppState>, name: String) -> String {
    let s = state.settings();
    s.raw("boxNotes")
        .as_object()
        .and_then(|m| m.get(&name))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string()
}

#[tauri::command]
fn set_note(app: AppHandle, name: String, text: String) {
    let st = app.state::<AppState>();
    let mut s = st.settings();
    let mut notes = s.raw("boxNotes").as_object().cloned().unwrap_or_default();
    let t = text.trim();
    if t.is_empty() {
        notes.remove(&name);
    } else {
        notes.insert(name, json!(t));
    }
    s.set("boxNotes", serde_json::Value::Object(notes));
    s.save();
    drop(s);
    let _ = app.emit("settings_changed", ()); // the widget re-reads boot_info: its ✎ and tooltip
}

/// A cached probe reading is re-probed once older than PROBE_TTL but stays on screen until
/// PROBE_KEEP, so it outlasts the re-probe (whose result lands on a later poll) instead of blinking to "·".
const PROBE_TTL: Duration = Duration::from_secs(90);    // re-probe when older than this
const PROBE_KEEP: Duration = Duration::from_secs(180);  // …but keep displaying it until this
const PROBE_RETRY: Duration = Duration::from_secs(30);  // a FAILED probe is retried after this (> the probe's 25 s timeout)

/// Whether a box is due an SSH probe: no reading newer than PROBE_TTL, and no failed try newer than
/// PROBE_RETRY. A failure (a just-booted box refuses SSH for seconds) used to be stored as "no
/// reading" for PROBE_TTL: the box sat gray for 90 s while the other app, probing seconds later, read
/// it. Same rule as swift MeterModel.probeDue.
fn probe_due(read_at: Option<Instant>, failed_at: Option<Instant>) -> bool {
    !read_at.is_some_and(|t| t.elapsed() < PROBE_TTL) && !failed_at.is_some_and(|t| t.elapsed() < PROBE_RETRY)
}

/// Overlay recent SSH stats onto rows so an inspected box shows its real util instead of the
/// minutes-lagged Monitoring value (ports the macOS overlayFreshStats fix). PROBE_KEEP TTL.
fn overlay_fresh_stats(app: &AppHandle, snap: &mut model::Snapshot) {
    let st = app.state::<AppState>();
    let mut fresh = st.fresh_stats.lock().unwrap();
    fresh.retain(|_, (_, _, at)| at.elapsed() < PROBE_KEEP);
    if fresh.is_empty() {
        return;
    }
    for row in snap.rows.iter_mut() {
        if let Some((stats, sys, _)) = fresh.get(&row.id) {
            if !stats.is_empty() { row.gpu_stats = stats.clone(); }
            row.cpu_pct = sys.as_ref().and_then(|s| s.cpu_pct);
            // The probe's own 1-s network sample is minutes fresher than Monitoring's rate: it wins.
            if let Some(s) = sys.as_ref().filter(|s| s.net_in.is_some()) {
                (row.net_in, row.net_out) = (s.net_in, s.net_out);
            }
        }
    }
}

/// SSH-probe every box for live GPU + CPU utilization. Cloud Monitoring publishes GPU
/// sm_utilization only for full 8-GPU A3 nodes (and even then ~8 min stale) and has NO CPU metric
/// at all here, so the nvidia-smi/free/loadavg probe is the only live source for both. Results land
/// in fresh_stats and are overlaid onto the rows on the next poll. Bounded per poll; PROBE_TTL throttles.
/// Off with sshProbe, and while the identifier is empty (the rows are then every box in the projects):
/// on a box or project without OS Login, gcloud adds your key to its metadata. Only boxes the identifier
/// owns (owns) or the watch list names: never a teammate's box the projects also list.
fn probe_uninstrumented(app: &AppHandle, snap: &model::Snapshot) {
    let st = app.state::<AppState>();
    let (on, via, prefix, watch) = {
        let s = st.settings();
        (s.flag("sshProbe", true) && !s.name_filter().is_empty(), s.provision_ssh_via(), s.name_filter(), s.watch_list())
    };
    if !on {
        return;
    }
    let need: Vec<(String, String, String, String)> = {
        let (fresh, failed) = (st.fresh_stats.lock().unwrap(), st.probe_failed.lock().unwrap());
        let mut probing = st.probing.lock().unwrap();
        let need: Vec<_> = snap
            .rows
            .iter()
            .filter(|r| !r.name.is_empty() && !r.zone.is_empty())
            // Your own boxes and the watch list's only: never ssh into a teammate's box the projects show.
            .filter(|r| owns(&r.name, &prefix) || !settings::watch_matches(&watch, &r.name, &r.ip).is_empty())
            // PROBE_TTL, not mere presence: readings live to PROBE_KEEP
            .filter(|r| probe_due(fresh.get(&r.id).map(|e| e.2), failed.get(&r.id).copied()))
            .filter(|r| !probing.contains(&r.id)) // nor still in flight: an unreachable box takes 25s
            .take(8) // ponytail: cap SSH fan-out per poll; raise if fleets get large
            .map(|r| (r.id.clone(), r.name.clone(), r.zone.clone(), r.project.clone()))
            .collect();
        probing.extend(need.iter().map(|n| n.0.clone()));
        need
    };
    for (id, name, zone, project) in need {
        let (app, via) = (app.clone(), via.clone());
        tauri::async_runtime::spawn(async move {
            let probe = smi(&app, &project, &zone, &name, &via).await;
            // EVERY outcome, a failed probe too: else an unreachable box is re-probed every poll.
            let st = app.state::<AppState>();
            record_probe(&st, &id, &probe);
            st.probing.lock().unwrap().remove(&id);
        });
    }
}

/// gpuprobe::smi, or for a Nebius box (gcloud can't reach one) the same probe over ssh to its listed IP.
async fn smi(app: &AppHandle, project: &str, zone: &str, name: &str, via: &str) -> gpuprobe::Probe {
    if nebius::region(zone).is_none() {
        return gpuprobe::smi(project, zone, name, via).await;
    }
    let argv = ssh_argv(&app.state::<AppState>(), name, zone, project);
    match argv {
        Some(a) => gpuprobe::smi_ssh(&a).await,
        None => gpuprobe::Probe::default(),
    }
}

/// Keep one SSH probe's reading: overlaid onto the rows until PROBE_KEEP (overlay_fresh_stats), and
/// rolled into the local GPU and CPU/RAM history the detail chart falls back to. A probe that read
/// nothing (SSH refused or timed out) keeps the last good reading on screen and only marks the box
/// for a retry after PROBE_RETRY (probe_due).
fn record_probe(st: &AppState, id: &str, p: &gpuprobe::Probe) {
    if p.gpus.is_empty() && p.sys.is_none() {
        st.probe_failed.lock().unwrap().insert(id.to_string(), Instant::now());
        return;
    }
    st.probe_failed.lock().unwrap().remove(id);
    st.fresh_stats.lock().unwrap().insert(id.to_string(), (p.gpus.clone(), p.sys.clone(), Instant::now()));
    if !p.gpus.is_empty() {
        roll(&st.probe_history, id, p.gpus.clone());
    }
    if let Some(s) = &p.sys {
        roll(&st.sys_history, id, s.clone());
    }
}

/// Append one SSH-probe sample to the per-box rolling history (kept ~6h / 400 pts). The only util
/// history for boxes GCP publishes no Monitoring series for.
fn roll<T>(hist: &Mutex<HashMap<String, Vec<(i64, T)>>>, id: &str, v: T) {
    let now = chrono::Utc::now().timestamp();
    let mut h = hist.lock().unwrap();
    let buf = h.entry(id.to_string()).or_default();
    buf.push((now, v));
    buf.retain(|(t, _)| *t >= now - 6 * 3600);
    let n = buf.len();
    if n > 400 {
        buf.drain(0..n - 400);
    }
}

/// Plottable metrics with no Cloud Monitoring series behind them: they are served from
/// sys_history and must never reach the Monitoring API as a metric type.
const LOCAL_METRICS: [&str; 2] = ["cpu", "ram"];

/// Locally-sampled history in the plot's shape: keyed by GPU index for the GPU metrics, one series
/// keyed "0" for box CPU/RAM, which have no Monitoring series at all.
fn probe_history_series(app: &AppHandle, id: &str, metric: &str, seconds: f64) -> serde_json::Value {
    let cutoff = chrono::Utc::now().timestamp() - seconds as i64;
    let st = app.state::<AppState>();
    let mut by_key: std::collections::BTreeMap<i64, Vec<serde_json::Value>> = std::collections::BTreeMap::new();
    if LOCAL_METRICS.contains(&metric) {
        let h = st.sys_history.lock().unwrap();
        for (t, s) in h.get(id).into_iter().flatten().filter(|(t, _)| *t >= cutoff) {
            let v = if metric == "cpu" {
                s.cpu_pct
            } else {
                match (s.mem_used_gb, s.mem_total_gb) {
                    (Some(u), Some(tot)) if tot > 0.0 => Some(u / tot * 100.0),
                    _ => None,
                }
            };
            if let Some(v) = v {
                by_key.entry(0).or_default().push(json!({ "t": t, "v": v }));
            }
        }
    } else {
        let h = st.probe_history.lock().unwrap();
        for (t, gpus) in h.get(id).into_iter().flatten().filter(|(t, _)| *t >= cutoff) {
            for g in gpus {
                let v = match metric {
                    "sm_utilization" => g.util,
                    "power_consumption" => g.power_w,
                    "temperature" => g.temp_c,
                    _ => None,
                };
                if let Some(v) = v {
                    by_key.entry(g.id).or_default().push(json!({ "t": t, "v": v }));
                }
            }
        }
    }
    serde_json::Value::Object(by_key.into_iter().map(|(k, seq)| (k.to_string(), json!(seq))).collect())
}

// ---------- secondary windows (usage plot / Team / advisor) ----------

#[tauri::command]
fn get_snapshot(state: State<AppState>) -> model::Snapshot {
    state.last_snapshot.lock().unwrap().clone()
}

fn open_win(app: &AppHandle, label: &str, file: &str, title: &str, w: f64, h: f64) {
    if let Some(win) = app.get_webview_window(label) {
        let _ = win.show();
        let _ = win.set_focus();
        return;
    }
    let mut b = WebviewWindowBuilder::new(app, label, WebviewUrl::App(file.into()))
        .title(title)
        .inner_size(w, h)
        .resizable(true);
    if let Some((x, y)) = beside_widget(app, w, h) {
        b = b.position(x, y); // open next to the widget, on the widget's screen
    }
    focus_built(b.build());
}

#[tauri::command]
fn open_usage_plot(app: AppHandle) {
    open_win(&app, "usage-plot", "usage-plot.html", "Usage over time", 420.0, 380.0);
}

/// Commitment advisor: reconstruct usage from audit logs + running boxes, estimate CUD savings.
#[tauri::command]
async fn advisor(app: AppHandle, lookback_days: i64, floor_pct: f64) -> Result<advisor::AdvisorReport, ()> {
    let (settings, client) = {
        let st = app.state::<AppState>();
        let s = st.settings().clone();
        let c = st.client.clone();
        (s, c)
    };
    // No access = no report (the page says so), not an empty one that reads as "nothing to commit".
    let events = client.advisor_events(&settings, lookback_days).await.map_err(|_| ())?;
    let now = chrono::Utc::now().timestamp();
    let running: Vec<model::GceBox> = {
        let st = app.state::<AppState>();
        let snap = st.last_snapshot.lock().unwrap();
        snap.all_rows
            .iter()
            .map(|r| model::GceBox {
                id: r.id.clone(),
                name: r.name.clone(),
                mt: r.machine_type.clone(),
                region: r.region.clone(),
                zone: r.zone.clone(),
                project: r.project.clone(),
                ip: r.ip.clone(),
                spot: r.spot,
                gpus: r.gpus,
                accel: r.accel.clone(),
                age: r.age_seconds,
                dws: r.dws,
                capped: r.capped,
            })
            .collect()
    };
    let (catalog, billing) = client.price_context().await;
    let (cat, bill) = (catalog.as_deref(), billing.as_deref());
    let rate_od = |mt: &str, region: &str, accel: &str, gpus: i64| client::price(&settings, cat, bill, mt, region, false, Some((accel, gpus)));
    Ok(advisor::advise(&events, &running, lookback_days, floor_pct, now, &rate_od))
}

// ---------- poll loop ----------

/// Is a run of failed passes an outage yet? Already-offline reports at once (the first poll of a
/// launch has nothing to keep), otherwise it takes a second failure. Ports MeterModel.reportOffline.
fn report_offline(fail_streak: i32, already_offline: bool) -> bool {
    already_offline || fail_streak >= 2
}

/// Longest a live pass (box list, GPU metrics, idle disks — each bounded) may take, as
/// MeterModel.pollDeadline. Past this the pass is not slow, it is wedged.
const POLL_DEADLINE: Duration = Duration::from_secs(150);

fn spawn_poll_loop(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        let mut resumed = false;
        // Consecutive failed passes: one is a blip, not an outage (report_offline).
        let mut fail_streak = 0;
        // The settings as last applied: the other app (or a hand-edit) may change the shared file.
        // Our own changes show up here too; re-applying them is a no-op.
        let mut applied = app.state::<AppState>().settings().clone();
        loop {
            let (settings, client, wake) = {
                let st = app.state::<AppState>();
                let settings = st.settings().clone(); // drop the guard before the tuple
                (settings, st.client.clone(), st.wake.clone())
            };
            if !settings.same_settings(&applied) {
                let was = std::mem::replace(&mut applied, settings.clone());
                let now = (settings.keep_on_top(), settings.flag("trayMode", false));
                let before = (was.keep_on_top(), was.flag("trayMode", false));
                let a = app.clone();
                let _ = app.run_on_main_thread(move || {
                    if now.0 != before.0 {
                        apply_keep_on_top(&a, now.0);
                    }
                    if now.1 != before.1 {
                        apply_tray_mode(&a, now.1);
                    }
                });
                settings_changed(&app, &was); // before this pass, so its snapshot wins
            }
            // Fast pass first (live rows + carried-forward windows), so the widget updates in seconds
            // and the accrued totals never blink to zero. A pass past the deadline is abandoned: the
            // last snapshot shows flagged STALE until a pass comes back.
            let status = |p: &str| {
                let _ = app.emit("status", p); // the connecting screen's phase line
            };
            let Ok((mut snap, all)) = tokio::time::timeout(POLL_DEADLINE, client.live_pass(&settings, &status)).await else {
                let last = {
                    let st = app.state::<AppState>();
                    let mut l = st.last_snapshot.lock().unwrap();
                    l.stale = true;
                    l.clone()
                };
                let _ = app.emit("snapshot", &last);
                nap(&app, &wake).await;
                continue;
            };
            // A failed pass reports (once it is an outage) and touches nothing else, as MeterModel.poll:
            // its empty box list would read as every box gone, and reset every alert timer.
            if snap.error.is_some() {
                fail_streak += 1;
                let st = app.state::<AppState>();
                let offline = report_offline(fail_streak, st.last_snapshot.lock().unwrap().offline());
                if offline {
                    *st.last_snapshot.lock().unwrap() = snap.clone();
                    let _ = app.emit("snapshot", &snap);
                    update_tray_status(&app, &snap);
                    sign_in_banner(&app, &snap); // OFFLINE with one cloud alone: its sign-in ran out?
                }
                nap(&app, &wake).await;
                continue;
            }
            fail_streak = 0;
            // If the name filter changed while this pass was in flight, its boxes/windows are for
            // the OLD one — applying them fires "box ready" for re-appearing boxes and leaves the
            // accrued totals stuck. Discard and immediately re-poll.
            let changed = app.state::<AppState>().settings().name_filter() != settings.name_filter();
            if changed {
                continue;
            }
            overlay_fresh_stats(&app, &mut snap);
            // Boxes GCP doesn't publish the GPU metric for (partial A3, A100, others) get an SSH
            // probe so they show util too; results land on a later poll via overlay_fresh_stats.
            probe_uninstrumented(&app, &snap);
            *app.state::<AppState>().last_snapshot.lock().unwrap() = snap.clone();
            let _ = app.emit("snapshot", &snap);
            update_tray_status(&app, &snap);
            reconcile_pending(&app, &snap);
            reconcile_closing(&app, &snap);
            evaluate_events(&app, &snap); // preemption/ready banners + util alerts + idle auto-close
            prune_box_state(&app, &snap);
            // Price-alert watches, beside the loop: their advice calls can take minutes.
            if !app.state::<AppState>().alert_check.swap(true, Ordering::SeqCst) {
                let a = app.clone();
                tauri::async_runtime::spawn(async move {
                    check_alerts(&a).await;
                    a.state::<AppState>().alert_check.store(false, Ordering::SeqCst);
                });
            }
            if !resumed {
                resumed = true;
                resume_pending(&app);
            }
            // …and, at most every 10 min, the slow audit windows, beside the loop too: the live rows keep
            // refreshing meanwhile (MeterModel.recomputeWindows). They land on the live snapshot.
            if client.windows_stale() && !app.state::<AppState>().windows_busy.swap(true, Ordering::SeqCst) {
                let (a, c) = (app.clone(), client.clone());
                tauri::async_runtime::spawn(async move {
                    let landed = c.refresh_windows(&settings, &all).await;
                    let st = a.state::<AppState>();
                    st.windows_busy.store(false, Ordering::SeqCst);
                    match landed {
                        Some(true) => {
                            let snap = {
                                let mut last = st.last_snapshot.lock().unwrap();
                                c.apply_cached_windows(&mut last);
                                last.clone()
                            };
                            let _ = a.emit("snapshot", &snap);
                        }
                        Some(false) => st.wake.notify_one(), // begun under settings since changed: redo it now
                        None => {}                           // failed: the next pass retries
                    }
                });
            }

            nap(&app, &wake).await;
        }
    });
}

/// Sleep one refresh interval (read now: the other app may have changed it), or until something
/// asks for a poll at once.
async fn nap(app: &AppHandle, wake: &Notify) {
    let secs = app.state::<AppState>().settings().refresh() as u64;
    tokio::select! {
        _ = tokio::time::sleep(Duration::from_secs(secs)) => {}
        _ = wake.notified() => {}
    }
}

// ---------- entry ----------

pub fn run() {
    let settings = Settings::load();
    let first_run = settings.raw(config::NAME_FILTER_KEY).is_null(); // no identifier yet: ask for it
    let keep = settings.keep_on_top();
    let tray_mode = settings.flag("trayMode", false);
    let widget_w = settings.widget_width();   // remembered corner-drag width

    let state = AppState {
        settings: Mutex::new(settings),
        client: Arc::new(Client::new()),
        wake: Arc::new(Notify::new()),
        pending: Mutex::new(pending::load()),
        cancels: Mutex::new(HashMap::new()),
        detail_box: Mutex::new(None),
        fresh_stats: Mutex::new(HashMap::new()),
        probe_failed: Mutex::new(HashMap::new()),
        probing: Mutex::new(HashSet::new()),
        missing_boxes: Mutex::new(HashMap::new()),
        add_offered_cache: Mutex::new(HashMap::new()),
        add_prices_cache: Mutex::new(HashMap::new()),
        add_avail_cache: Mutex::new(HashMap::new()),
        tray_tip: Mutex::new(tray::tip_text(&model::Snapshot::connecting())),
        tray_placing: AtomicUsize::new(0),
        tray_hover: Mutex::new(None),
        tray_last_up: Mutex::new(None),
        probe_history: Mutex::new(HashMap::new()),
        sys_history: Mutex::new(HashMap::new()),
        last_snapshot: Mutex::new(model::Snapshot::connecting()),
        closing: Mutex::new(HashSet::new()),
        known_boxes: Mutex::new(None),
        sign_in_shown: Mutex::new(None),
        below_since: Mutex::new(HashMap::new()),
        fired: Mutex::new(HashSet::new()),
        close_below_since: Mutex::new(HashMap::new()),
        close_fired: Mutex::new(HashSet::new()),
        close_at: Mutex::new(HashMap::new()),
        alerts: Mutex::new(alerts::load()),
        alert_check: AtomicBool::new(false),
        windows_busy: AtomicBool::new(false),
        pending_update: Mutex::new(None),
    };

    tauri::Builder::default()
        .plugin(tauri_plugin_autostart::init(
            tauri_plugin_autostart::MacosLauncher::LaunchAgent,
            None,
        ))
        .manage(state)
        .on_menu_event(|app, event| on_menu(app, event.id().as_ref()))
        .on_page_load(|wv, p| {
            // The widget keeps its own double-click (tray mode); the toast and tray tip are reused
            // windows, never closed.
            if p.event() == tauri::webview::PageLoadEvent::Finished
                && !["widget", "toast", "traytip"].contains(&wv.label())
            {
                let _ = wv.eval(DOUBLE_CLICK_CLOSES);
                let _ = wv.eval(RIGHT_CLICK_REFRESH);
            }
        })
        .invoke_handler(tauri::generate_handler![
            boot_info,
            refresh_now,
            add_watch,
            remove_watch,
            watch_match,
            resize,
            set_widget_opacity,
            set_widget_width,
            sign_in,
            nebius_sign_in,
            provision_gpus,
            machine_name,
            offered_zones,
            region_prices,
            region_availability,
            get_pending,
            cancel_pending,
            get_alerts,
            create_alert,
            create_cheaper_alert,
            swap_now,
            cancel_alert,
            create_machine,
            close_machine,
            cancel_auto_close,
            provision_profiles,
            set_provision_profile,
            present_toast_window,
            hide_toast_window,
            present_traytip,
            enter_tray_mode,
            close_window,
            get_settings,
            apply_settings,
            export_settings,
            import_settings,
            display_types,
            slack_test,
            check_updates,
            open_update_window,
            update_info,
            perform_update,
            update_progress,
            set_dismissed_update,
            open_settings,
            show_menu,
            show_refresh_menu,
            open_detail,
            get_detail_box,
            fit_window,
            gpu_detail,
            gpu_history,
            ssh_command,
            open_terminal_ssh,
            copy_text,
            open_cud_console,
            open_releases,
            get_note,
            set_note,
            get_snapshot,
            open_usage_plot,
            advisor
        ])
        .setup(move |app| {
            let handle = app.handle().clone();

            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);

            // tray: the util badge (repainted when the hover text changes; not a template — tray-icon's
            // default — since its colour is the point) and our own hover tip, not a native tooltip
            let menu = build_menu(&handle)?;
            TrayIconBuilder::with_id("main")
                .icon(tray_image(&handle, &model::Snapshot::connecting(), 0))
                .menu(&menu)
                .show_menu_on_left_click(false) // on_tray_event opens it, so a double-click can be told apart
                .on_tray_icon_event(|tray, e| on_tray_event(tray.app_handle(), e))
                .build(app)?;

            // widget window: apply on-top + park top-right
            if let Some(w) = app.get_webview_window("widget") {
                let _ = w.set_always_on_top(keep);
                #[cfg(target_os = "macos")]
                let _ = w.set_visible_on_all_workspaces(keep);
                // Restore the remembered width (height is re-fit to content by the frontend).
                if let Ok(h) = w.inner_size() {
                    let sf = w.scale_factor().unwrap_or(1.0);
                    let _ = w.set_size(tauri::LogicalSize::new(widget_w, h.height as f64 / sf));
                }
                // Top-right of the work area, clear of the menu bar (y 20 sat under it) and the taskbar.
                if let (Ok(Some(mon)), Ok(h)) = (w.current_monitor(), w.outer_size()) {
                    let (sf, wa) = (mon.scale_factor(), mon.work_area());
                    let size = tauri::LogicalSize::new(widget_w, h.height as f64 / sf);
                    let x = wa.position.x + wa.size.width as i32 - ((widget_w + 20.0) * sf) as i32;
                    place(&w, tauri::PhysicalPosition::new(x, wa.position.y + (20.0 * sf) as i32), size);
                }
                // Created hidden (tauri.conf.json), so a launch in tray mode never flashes it.
                if !tray_mode {
                    let _ = w.show();
                }
                // The bar went light/dark: repaint the badge for its count's colour (the text is
                // unchanged, so clear it or update_tray_status skips the repaint).
                let app = handle.clone();
                w.on_window_event(move |e| {
                    if let tauri::WindowEvent::ThemeChanged(_) = e {
                        let st = app.state::<AppState>();
                        st.tray_tip.lock().unwrap().clear();
                        let snap = st.last_snapshot.lock().unwrap().clone();
                        update_tray_status(&app, &snap);
                    }
                });
            }

            if first_run {
                open_settings(handle.clone()); // as the Swift app's isFirstRun prompt
            }
            spawn_poll_loop(handle.clone());
            spawn_update_check_loop(handle);
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("error while building GCPilot")
        .run(|_app, _event| {
            // Opening the app again leaves tray mode: the way back when the menu bar hides the tray
            // icon (notch overflow, Menu Bar settings), as the Swift app's applicationShouldHandleReopen.
            #[cfg(target_os = "macos")]
            if let tauri::RunEvent::Reopen { .. } = _event {
                if _app.state::<AppState>().settings().flag("trayMode", false) {
                    apply_tray_mode(_app, false);
                }
            }
        });
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The sign-in banner asks for what the pill's Sign in link runs (app.js signInFix), Nebius's first.
    #[test]
    fn the_sign_in_banner_follows_the_pills_rule() {
        let snap = |error: Option<&str>, pe: &[&str]| model::Snapshot {
            error: error.map(String::from),
            project_errors: pe.iter().map(|e| e.to_string()).collect(),
            ..Default::default()
        };
        let nebius_out = format!("Nebius project p: {}", nebius::SIGN_IN_NEEDED);
        assert_eq!(sign_in_need(&snap(Some("gcloud auth failed — run: gcloud auth login"), &[])), Some("sign_in"));
        assert_eq!(sign_in_need(&snap(None, &["GCP: HTTP 401: expired"])), Some("sign_in"));
        assert_eq!(sign_in_need(&snap(None, &[&nebius_out])), Some("nebius_sign_in"));
        assert_eq!(sign_in_need(&snap(None, &["GCP: HTTP 401: expired", &nebius_out])), Some("nebius_sign_in"));
        assert_eq!(sign_in_need(&snap(None, &["Nebius project p: HTTP 403 permission denied"])), None);
        assert_eq!(sign_in_need(&snap(Some("no projects set — Settings › Connection"), &[])), None);
        assert_eq!(sign_in_need(&snap(None, &["GCP: connection reset"])), None);
        assert_eq!(sign_in_need(&snap(None, &[])), None);
        // One keyword list in both languages.
        assert!(include_str!("../../src/app.js")
            .contains(r#"["gcloud", "sa key", "auth", "token", "401", "403", "unauthenticated", "permission"]"#));
    }

    /// A reading holds 90 s, a failed try (a just-booted box refusing SSH) only 30 s. Swift pins the same.
    #[test]
    fn a_failed_probe_retries_sooner() {
        let ago = |s: u64| Some(Instant::now() - Duration::from_secs(s));
        assert!(probe_due(None, None) && !probe_due(ago(60), None) && probe_due(ago(100), None));
        assert!(!probe_due(None, ago(10)) && probe_due(None, ago(40)) && !probe_due(ago(100), ago(10)));
    }

    #[test]
    fn one_bad_pass_is_not_an_outage() {
        assert!(!report_offline(1, false));   // a blip keeps the last rows
        assert!(report_offline(2, false));    // a second failure is an outage
        assert!(report_offline(1, true));     // …but nothing to keep = report at once
        assert!(!model::Snapshot::connecting().offline() && model::Snapshot::failure("x").offline()); // launch screen is no outage
    }

    /// Auto-close and swaps delete only the identifier's own boxes: never a watch-list box, nothing
    /// while the identifier is empty. Same fixture as the selfcheck.
    #[test]
    fn only_owned_boxes_can_be_closed() {
        assert!(owns("Alice-h100-8g", "alice"));
        assert!(!owns("bob-h100-8g", "alice")); // a watch-list row
        assert!(!owns("alice-h100-8g", ""));    // no identifier: every box shows, none is closed
        // Whole dash-separated parts only: another user's name that merely contains it is not theirs.
        assert!(!owns("malice-h100-8g", "alice") && owns("run123-alice-h100x8", "alice"));
        assert!(owns("g42bob-h100-8g-x", "42bob") && !owns("gpu-h100-8g-box", "pu")); // the 'g' only before a digit
        // The shape must follow: "alex" is not alex-chen, whose identifier the shape follows.
        assert!(!owns("alex-chen-h100-8g-box", "alex") && owns("alex-chen-h100-8g-box", "alex-chen"));
        assert!(owns("alice-rtx-pro-6000-8g-a", "alice") && owns("alice-cpu-n2-standard-8c-a", "alice")); // GPU keys
        assert!(owns("sky-mig-3f9a1c2e-carol-h100x8-u-b8-0d1e2f3a-x7k2", "carol") && owns("carol-e2-custom-16-65536", "carol"));
        assert!(!owns("alice-dev", "alice") && owns("alice-dev-alice-h100-8g", "alice")); // every occurrence is tried
    }

    /// A closing mark is one box: its same-named twin in another zone stays unmarked, and the mark
    /// goes once its own box leaves the list.
    #[test]
    fn a_closing_mark_is_one_box_not_its_twin() {
        let row = |zone: &str| model::Row { name: "a-h100-8g-x".into(), zone: zone.into(), project: "p".into(), ..Default::default() };
        let mut closing = HashSet::from([close_key("p", "us-east1-b", "a-h100-8g-x")]);
        assert!(!drop_gone(&mut closing, &[row("us-east1-b"), row("us-west1-a")]));
        assert!(!closing.contains(&close_key("p", "us-west1-a", "a-h100-8g-x")));
        assert!(drop_gone(&mut closing, &[row("us-west1-a")]) && closing.is_empty()); // its box went, the twin stays
    }

    /// The hardware alert: "both" fires only when GPU AND CPU are low, and a source the box never
    /// reported abstains instead of silencing the alert (CPU needs the SSH probe).
    #[test]
    fn both_means_gpu_and_cpu_are_idle() {
        let row = |gpu: Option<f64>, cpu: Option<f64>| model::Row {
            gpu_stats: gpu.map(|u| vec![model::GpuStat { id: 0, util: Some(u), ..Default::default() }])
                .unwrap_or_default(),
            cpu_pct: cpu,
            ..Default::default()
        };
        assert_eq!(is_low(&row(Some(0.0), Some(90.0)), "average", "both", 30.0, false), Some(false));
        assert_eq!(is_low(&row(Some(0.0), Some(3.0)), "average", "both", 30.0, false), Some(true));
        assert_eq!(is_low(&row(Some(0.0), None), "average", "both", 30.0, false), Some(true));
        assert_eq!(is_low(&row(None, None), "average", "both", 30.0, false), None);
        assert_eq!(is_low(&row(Some(0.0), Some(90.0)), "average", "gpu", 30.0, false), Some(true));
        assert_eq!(is_low(&row(Some(0.0), Some(90.0)), "average", "cpu", 30.0, false), Some(false));
        // Network traffic counts as activity only when the setting says so.
        let mut moving = row(Some(0.0), Some(3.0));
        moving.net_in = Some(85_200_000.0);
        assert_eq!((is_low(&moving, "average", "both", 30.0, false), is_low(&moving, "average", "both", 30.0, true)), (Some(true), Some(false)));
        assert_eq!(util_text(&row(Some(0.0), Some(3.0)), "average", "both"), "GPU 0%, CPU 3%");
    }

    /// The probe cache must keep a reading on screen LONGER than a re-probe takes (the longest refresh
    /// Settings offers, 60s, plus the probe's kill timeout), or the util cell blanks to "·" while the
    /// replacement probe is in flight — the bug this pair of constants exists to prevent.
    #[test]
    fn probe_keep_outlasts_a_reprobe() {
        assert!(PROBE_KEEP >= PROBE_TTL + Duration::from_secs(60 + gpuprobe::PROBE_TIMEOUT_SECS));
    }

    /// The ready/gone diff: the first box of an empty fleet is announced, nothing is before a baseline
    /// exists, one absent poll is silent (a box back in time never left), two are a deletion, and a
    /// poll where a project failed to list counts for nothing.
    #[test]
    fn ready_and_gone_need_a_baseline_and_two_misses() {
        let fleet = |ids: &[&str]| ids.iter().map(|id| (id.to_string(), format!("box-{id}"))).collect::<HashMap<_, _>>();
        let mut missing = HashMap::new();
        let (ready, gone, known) = tally(None, &fleet(&["a"]), true, &mut missing); // launch: a baseline only
        assert!(ready.is_empty() && gone.is_empty() && known == Some(fleet(&["a"])));
        let (ready, _, known) = tally(Some(fleet(&[])), &fleet(&["a"]), true, &mut missing); // 0 → 1 box
        assert_eq!(ready, ["box-a"]);
        let (_, gone, known) = tally(known, &fleet(&[]), true, &mut missing); // one miss
        assert!(gone.is_empty() && known == Some(fleet(&["a"])), "one absent poll is silent and stays known");
        let (ready, gone, known) = tally(known, &fleet(&[]), false, &mut missing); // its project failed
        assert!(ready.is_empty() && gone.is_empty() && known == Some(fleet(&["a"])) && missing["a"].1 == 1, "not a second miss");
        let (ready, gone, known) = tally(known, &fleet(&["a"]), true, &mut missing); // back
        assert!(ready.is_empty() && gone.is_empty() && missing.is_empty());
        let (_, _, known) = tally(known, &fleet(&[]), true, &mut missing);
        let (_, gone, known) = tally(known, &fleet(&[]), true, &mut missing); // a second miss
        assert!(gone == ["box-a"] && known == Some(fleet(&[])) && missing.is_empty());
        // A re-baseline (filter change) drops the misses too: a box absent just before it isn't announced.
        let (_, _, known) = tally(Some(fleet(&["b"])), &fleet(&[]), true, &mut missing);
        assert_eq!(missing.len(), 1);
        let (_, _, _) = tally(None, &fleet(&[]), true, &mut missing);
        assert!(missing.is_empty() && known == Some(fleet(&["b"])));
    }

    /// A popup opens beside the widget as Swift's placeNearWidget: left, else right, below, above (moved
    /// up off the Dock as needed); with no room on any side, the roomier one, clamped on-screen.
    #[test]
    fn popups_open_beside_the_widget() {
        let (mac, win) = ([0.0, 25.0, 1440.0, 875.0], (420.0, 380.0));
        assert_eq!(beside([1100.0, 40.0, 300.0, 200.0], mac, win), (668.0, 40.0)); // left
        assert_eq!(beside([1100.0, 700.0, 300.0, 150.0], mac, win), (668.0, 512.0)); // left, moved up
        assert_eq!(beside([10.0, 40.0, 300.0, 200.0], mac, win), (322.0, 40.0)); // right
        let narrow = [0.0, 0.0, 800.0, 1000.0];
        assert_eq!(beside([200.0, 100.0, 400.0, 100.0], narrow, win), (200.0, 212.0)); // below
        assert_eq!(beside([200.0, 700.0, 400.0, 100.0], narrow, win), (200.0, 308.0)); // above
        assert_eq!(beside([50.0, 100.0, 600.0, 300.0], [0.0, 0.0, 800.0, 500.0], win), (372.0, 100.0)); // none: right
    }

    /// A low episode fires once after its duration, a box with no reading keeps its timer, and
    /// recovering (or vanishing) ends it — the tracker behind the alert and the auto-close that DELETES.
    #[test]
    fn a_low_episode_fires_once() {
        let (mut since, mut fired) = (HashMap::new(), HashSet::new());
        let (t0, dur) = (Instant::now(), Duration::from_secs(300));
        let mut poll = |low: Option<bool>, at: u64| {
            low_episodes(&mut since, &mut fired, &[("b1".to_string(), low)], dur, t0 + Duration::from_secs(at))
        };
        assert_eq!(poll(Some(true), 0), (vec![], vec![])); // armed
        assert_eq!(poll(None, 200), (vec![], vec![])); // no reading: the timer carries
        assert_eq!(poll(Some(true), 300), (vec!["b1".to_string()], vec![]));
        assert_eq!(poll(Some(true), 900), (vec![], vec![])); // once per episode
        assert_eq!(poll(Some(false), 960), (vec![], vec!["b1".to_string()])); // recovered
        assert_eq!(poll(Some(true), 1000), (vec![], vec![])); // a new episode starts over
        assert!(low_episodes(&mut since, &mut fired, &[], dur, t0).1.is_empty() && since.is_empty()); // gone
    }

    /// Auto-close counts down before it deletes (times are offsets from one instant, never the clock):
    /// at a poll a box no longer idle (recovered, gone, or auto-close off) stops its countdown, even when
    /// due; between polls only the deadline counts. Cancel restarts the idle time, so the next countdown
    /// needs another whole duration. Same cases as the Swift selfcheck.
    #[test]
    fn an_auto_close_counts_down_and_can_be_cancelled() {
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);
        let ids = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let set = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<HashSet<_>>();
        let due = HashMap::from([("a".to_string(), t0 + AUTO_CLOSE_COUNTDOWN), ("b".to_string(), t0 + AUTO_CLOSE_COUNTDOWN)]);
        assert_eq!(countdown_step(&due, Some(&set(&["a", "b"])), at(60)), (ids(&[]), ids(&[]))); // an idle box counts on
        assert_eq!(countdown_step(&due, Some(&set(&["a"])), at(60)), (ids(&[]), ids(&["b"]))); // recovered or gone: stops
        assert_eq!(countdown_step(&due, None, at(119)), (ids(&[]), ids(&[]))); // nothing closes early
        assert_eq!(countdown_step(&due, None, at(120)), (ids(&["a", "b"]), ids(&[]))); // at 0 the box closes
        assert_eq!(countdown_step(&due, Some(&set(&[])), at(120)), (ids(&[]), ids(&["a", "b"]))); // not idle: never closed
        let (mut since, mut fired) = (HashMap::from([("a".to_string(), at(0))]), HashSet::from(["a".to_string()]));
        restart_idle("a", &mut since, &mut fired, at(100));
        let dur = Duration::from_secs(60);
        let mut idle_at = |s: u64| low_episodes(&mut since, &mut fired, &[("a".to_string(), Some(true))], dur, at(s)).0;
        assert!(idle_at(159).is_empty());
        assert_eq!(idle_at(160), ids(&["a"])); // after Cancel, a whole idle duration again
        assert_eq!(auto_close_text("carol-h100x8-a (8×H100)", 10.0, 30, Some("2:00")),
                   "AUTO-CLOSING carol-h100x8-a (8×H100) in 2:00 — idle < 10% for 30 min");
        assert_eq!(auto_close_text("x", 10.5, 30, None), "AUTO-CLOSING x: idle < 10% for 30 min");
    }

    /// Auto-close judges idle by the alert's rule: a box at 0% GPU that is downloading is busy.
    #[test]
    fn a_downloading_box_is_not_idle() {
        let r = model::Row { gpu_stats: vec![model::GpuStat { util: Some(0.0), ..Default::default() }],
                             net_in: Some(85_200_000.0), ..Default::default() };
        assert_eq!(is_low(&r, "average", "gpu", 10.0, true), Some(false));
        assert_eq!(is_low(&r, "average", "gpu", 10.0, false), Some(true));
    }

    /// A swap's request outlives its create (gcloud returns before a poll lists the box), so
    /// reconcile_pending can retire the pricier box; any other finished request goes.
    #[test]
    fn a_swap_stays_pending_until_its_box_is_listed() {
        let req = |name: &str, swap: bool| PendingBox {
            name: name.into(), gpu: "H100".into(), count: 8, spot: true, scope: "All areas".into(), boot_gb: 100,
            status: String::new(), failed: false, region: None, regions: vec![], run_hours: 0, submitted_at: 0,
            swap_close: swap.then(|| pending::SwapClose { name: "old".into(), zone: "z".into(), project: "p".into() }),
        };
        let (plain, swap, other) = (req("a", false), req("b", true), req("c", false));
        assert!(!pending_after_create(&plain, &plain.key()));
        assert!(pending_after_create(&swap, &swap.key()) && pending_after_create(&other, &plain.key()));
    }

    /// Every name a create sends is one GCE takes, and a swap's never matches the box it replaces.
    #[test]
    fn machine_names_are_gce_names() {
        assert_eq!(make_machine_name("alicé", "H100", 8, "run."), "alic-h100-8g-run");
        assert_eq!(make_machine_name("42bob", "CPU n2-standard", 8, "x"), "g42bob-cpu-n2-standard-8c-x"); // vCPUs, not GPUs
        assert_eq!(make_machine_name("", "H100-MEGA", 8, "box"), "gpu-h100-mega-8g-box");
        let long = make_machine_name(&"a".repeat(70), "H100", 8, "x");
        assert!(long.len() <= 63 && !long.ends_with('-'));
        assert_ne!(make_machine_name("alice", "H100", 8, "swap-us-central1"), make_machine_name("alice", "H100", 8, "swap-us-east4"));
        // The identifier as the filter reads it matches what Add machine builds from it.
        let id = settings::gce_chars("Alice.Smith");
        assert!(make_machine_name(&id, "H100", 8, "x").contains(&id));
    }

    /// Open in Terminal takes only GCE names (the page could send anything), and each word reaches the
    /// shell single-quoted, so a gcloud under a folder with a space stays one word. Same fixture as the
    /// Swift selfcheck.
    #[test]
    fn the_terminal_runs_only_quoted_gce_words() {
        assert!(gce_name("alice-h100-8g") && gce_name("us-east4-a") && project_ref("my-project") && project_ref("123456789012"));
        assert!(!gce_name("a;b") && !gce_name("x-") && !gce_name("Alice") && !gce_name("") && !gce_name(&"a".repeat(64)));
        assert!(!project_ref("proj") && !project_ref("example.com:my-project") && !project_ref("--zone"));
        let line = terminal_line(&["/opt/my sdk/bin/gcloud", "auth", "login"]);
        assert_eq!(line.as_deref(), if cfg!(windows) { None } else { Some("'/opt/my sdk/bin/gcloud' 'auth' 'login'") });
        assert_eq!(terminal_line(&["gcloud", "compute", "ssh", "a;b"]), None);
        assert_eq!(terminal_line(&["it's"]), None);
    }

    /// The two metric sets must stay disjoint: a local-only metric that leaked into the GCP list
    /// (or vice versa) would be queried against the Monitoring API as a bogus metric type and the
    /// chart would silently stay empty.
    #[test]
    fn local_metrics_are_not_monitoring_series() {
        for m in LOCAL_METRICS {
            assert!(!gcp::GPU_METRICS.contains(&m), "{m} has no Monitoring series");
        }
    }

    #[test]
    fn a_window_off_its_screen_comes_back_onto_it() {
        // A 1920x1080 pt screen at scale 2 with a 30 pt menu bar and an 86 pt Dock, in physical pixels.
        let area = (0.0, 60.0, 3840.0, 1928.0);
        let widget = (1060.0, 392.0); // 530x196 pt
        // Seen on 2026-12-10: the widget had crept 110 pt above the top of the screen. Only y moves.
        assert_eq!(on_screen((2456.0, -220.0), widget, &[area], area, 40.0), (2456.0, 60.0));
        // Fully on the screen: unchanged. Past the right or bottom edge: moved in by what sticks out.
        assert_eq!(on_screen((100.0, 500.0), widget, &[area], area, 40.0), (100.0, 500.0));
        assert_eq!(on_screen((3500.0, 1800.0), widget, &[area], area, 40.0), (2780.0, 1596.0));
        // On no screen (its display unplugged): top-right of the fallback, the margin in.
        assert_eq!(on_screen((5000.0, 200.0), widget, &[area], area, 40.0), (2740.0, 100.0));
        // Taller than the work area: its top stays on it.
        assert_eq!(on_screen((100.0, 500.0), (1060.0, 2400.0), &[area], area, 40.0), (100.0, 60.0));
        // Across two screens: onto the one it overlaps most.
        let right = (3840.0, 0.0, 2560.0, 1440.0);
        assert_eq!(on_screen((3500.0, 100.0), widget, &[area, right], area, 40.0), (3840.0, 100.0));
    }
}
