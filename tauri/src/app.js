// GCPilot widget frontend — renders the Snapshot pushed from Rust, drives the
// window chrome (drag, fit-to-content, tray-independent context menu). Ports MeterView.swift.
const appWindow = window.__TAURI__.window.getCurrentWindow();
const { LogicalSize } = window.__TAURI__.window;

const WIDTH = 380;
const MAX_ROWS = 6;

let boot = { version: "", orgName: "", refresh: 30, widgetOpacity: 1, accruedSpendOn: false, leaderboardOn: false, leaderboardN: 5, leaderPeriod: "Monthly", utilStat: "average", utilSources: "both", alertThreshold: 50, boxNotes: {} };
let snap = { error: "connecting…", rows: [] };
let pending = [];
let alertsList = [];
let closingSet = new Set();
let listExpanded = true; // start showing ALL machines (window auto-fits them); user can collapse
let leaderExpanded = false;
let gridExpanded = false;  // accrued-spend grid collapsed by default; expandable like the leaderboard
let confirmPending = null; // "name|spot" of the pending row whose ✕ asks first (the Swift widget's alert)
let passStatus = "";       // what the pass in flight is doing ("listing instances — p…"), for the connecting screen

// ---------- formatters (MUST-MATCH money display) ----------
const rateStr = (v) => "$" + Number(v).toFixed(2);
const money = (v) => "$" + Math.round(v).toLocaleString("en-US");
const gpuHours = (h) => (h >= 1000 ? (h / 1000).toFixed(1) + "k GPU·h" : Math.round(h) + " GPU·h");
const fmtWindow = (v, hours) => (hours ? gpuHours(v) : money(v));
const pad = (n) => String(n).padStart(2, "0");

// The readings the hardware alert judges on (ports MeterModel.readings): GPU reduced by
// utilStat, CPU as the whole-box figure the SSH probe reports. A source the box never answered
// is simply absent.
function utilReadings(r) {
  const out = [];
  if (boot.utilSources !== "cpu") {
    const g = reduceUtil(r.gpuStats, boot.utilStat);
    if (g != null) out.push(["GPU", g]);
  }
  if (boot.utilSources !== "gpu" && r.cpuPct != null) out.push(["CPU", r.cpuPct]);
  return out;
}
// Is the box idle? EVERY selected source that reported must be below the threshold, so "both"
// keeps a box busy on CPU quiet; a source with no reading abstains. null = nothing reported.
function isLow(r) {
  // Counting network traffic as activity, a box downloading or uploading is busy, not idle.
  if (boot.alertCountsNet !== false && netBusy(r)) return false;
  const v = utilReadings(r);
  if (!v.length) return null;
  return v.every(([, u]) => u < boot.alertThreshold);
}
const utilText = (r) => utilReadings(r).map(([n, u]) => `${n} ${Math.round(u)}%`).join(", ");

// Utilization → a soft red(0%)→amber(50%)→green(100%) gradient, purely a function of the
// value so both apps agree. The alert state still shows via the row's red styling.
function utilColor(u) {
  if (u == null) return "var(--dim)";
  const RED = [232, 115, 92], AMBER = [245, 184, 61], GREEN = [61, 207, 143]; // = --red/--amber/--green
  const t = Math.max(0, Math.min(100, u)) / 100;
  const lerp = (a, b, k) => a.map((x, i) => Math.round(x + (b[i] - x) * k));
  const [r, g, bl] = t < 0.5 ? lerp(RED, AMBER, t / 0.5) : lerp(AMBER, GREEN, (t - 0.5) / 0.5);
  return `rgb(${r}, ${g}, ${bl})`;
}

// One util figure with a tiny "GPU"/"CPU" caption above it, colored by the value.
// "·" when there's no reading (GPU cell on a CPU-only box, or an unreachable probe).
// A box's network rate shows from this many bytes/s: idle traffic (agents, SSH) measured at most
// 0.16 MB/s on 9 running boxes (2026-10-28). Same as swift MeterModel.netBusyBps.
const NET_BUSY = 1e6;
let showNet = false; // the NET column shows whenever a listed box has a network reading (render sets it)
const netBusy = (r) => Math.max(r.netIn || 0, r.netOut || 0) >= NET_BUSY;
const hasNet = (r) => r.netIn != null || r.netOut != null;

// The faster direction in MB/s under a "NET MB/s" caption: "↓85", "↑0.1" below 10; blue from NET_BUSY
// up, where it also counts as activity. "·" = no reading for this box.
function netCell(r) {
  const [arrow, v] = (r.netOut || 0) > (r.netIn || 0) ? ["↑", r.netOut] : ["↓", r.netIn];
  const mb = (v || 0) / 1e6;
  const text = v == null ? "·" : arrow + (mb < 10 ? mb.toFixed(1) : Math.round(mb));
  return `<span class="ucell ncell"><span class="ulabel">NET MB/s</span><span class="uval" style="color:${(v || 0) >= NET_BUSY ? "var(--pend)" : "var(--dim)"}">${text}</span></span>`;
}

// " · network ↓0.02 ↑2.49 MB/s" (Cloud Monitoring, 2-3 min behind); "" with no reading.
function netHelp(r) {
  if (r.netIn == null && r.netOut == null) return "";
  return ` · network ↓${((r.netIn || 0) / 1e6).toFixed(2)} ↑${((r.netOut || 0) / 1e6).toFixed(2)} MB/s`;
}

function utilCell(label, v) {
  const pct = v != null ? Math.round(v) + "%" : "·";
  return `<span class="ucell"><span class="ulabel">${label}</span><span class="uval" style="color:${utilColor(v)}">${pct}</span></span>`;
}

// ---------- status line ----------
function statusLine(s) {
  if (noProjects(s)) return { text: "NO PROJECTS", color: "var(--amber)", help: "No GCP or Nebius projects to scan yet. Add them in Settings › Connection." };
  if (s.error) return { text: "OFFLINE", color: "var(--red)", ...signInFix(s), help: errorHelp(s.error) };
  // A wedged pass leaves real numbers on screen that are no longer true — say so rather than let
  // the pill keep claiming LIVE (lib.rs POLL_DEADLINE).
  if (s.stale) return { text: "STALE", color: "var(--amber)", help: "A refresh has not come back for over 150s, so these numbers are older than one poll — the machine type, IP and rate may all belong to a box that is gone. Retrying every " + boot.refresh + "s." };
  const pe = s.projectErrors || [];
  if (pe.length) {
    return { text: pe.length + (pe.length > 1 ? " PROJECTS" : " PROJECT") + " FAILED", color: "var(--amber)", ...signInFix(s),
             help: pe.join("\n") + "\n\nBoxes from the other projects are shown." };
  }
  if (s.billingFailed) return { text: "BILLING FAILED", color: "var(--amber)", help: "Your required BigQuery billing export query failed, so accrued windows show GPU-hours of usage instead of dollars. Check the billing table / permissions in Settings." };
  // Only warn about undercounted accrued spend if the user is actually showing it (accrued-spend
  // grid / leaderboard are opt-in, off by default).
  if (s.costIncomplete && (boot.accruedSpendOn || boot.leaderboardOn)) return { text: "COST PARTIAL", color: "var(--amber)", help: "Cloud Logging access was denied for a project holding your boxes (or its audit history ran past the 10,000-entry read cap), so torn-down boxes are missing — the accrued-spend and leaderboard totals undercount real spend. Grant logging.read (or a broader role)." };
  return { text: "LIVE", color: "var(--green)", help: "Connected. GCP: boxes from the Compute API, GPU load from Cloud Monitoring. Nebius: boxes from the nebius CLI, GPU load over SSH. Updates every " + boot.refresh + "s." };
}
function noProjects(s) { return (s.error || "").startsWith("no projects set"); }   // client.rs NO_PROJECTS
// The sign-in a click runs: Nebius's for a signed-out CLI (nebius.rs SIGN_IN_NEEDED: offline with Nebius
// alone, or one failed project), gcloud's for GCP's (offline, or "GCP: …" beside Nebius boxes, client.rs
// live). A Nebius project's error is never GCP's, whatever its words.
function signInFix(s) {
  const pe = s.projectErrors || [];
  if ([s.error || "", ...pe].some((e) => e.includes("Nebius sign-in needed"))) {
    return { fix: "nebius_sign_in", fixTip: "Click to sign in to Nebius: its sign-in page opens in your browser." };
  }
  const gcp = (e) => !e.startsWith("Nebius project") && isAuthLike(e);
  if (s.error ? gcp(s.error) : pe.some((e) => e.startsWith("GCP: ") && gcp(e))) return { fix: "sign_in", fixTip: "Click to run gcloud auth login." };
  return { fix: null };
}
function isAuthLike(err) {
  const e = (err || "").toLowerCase();
  return ["gcloud", "sa key", "auth", "token", "401", "403", "unauthenticated", "permission"].some((k) => e.includes(k));
}
function errorHelp(err) {
  if ((err || "").startsWith("Nebius project")) return "Last poll failed: " + err + "\nCheck your network and that the nebius CLI is signed in.";
  if (!isAuthLike(err)) return "Last poll failed: " + err + "\nCheck your network and that gcloud is authenticated.";
  return "SA-key / auth error — what's missing\n\nGCPilot needs GCP access. It tries a service-account key, then the gcloud CLI — this error means neither worked.\n\nFix (do ONE):\n• Install Google Cloud SDK, then run:  gcloud auth login\n• Or store a service-account key in the OS keychain, or set its path in Settings › Connection.\n\nCheck:  which gcloud   and   gcloud auth list";
}

// ---------- render ----------
function render() {

  const sl = statusLine(snap);
  document.getElementById("pill-dot").style.background = sl.color;
  const pillText = document.getElementById("pill-text");
  pillText.textContent = sl.text;
  pillText.style.color = sl.color;
  // Every place that NAMES a re-auth also runs it: a pill that only describes the fix makes the
  // user retype a command the app can launch.
  const pill = document.getElementById("pill");
  pill.dataset.tip = sl.fix ? sl.help + "\n\n" + sl.fixTip : sl.help;
  pill.classList.toggle("clickable", !!sl.fix);
  pill.onclick = sl.fix ? () => invoke(sl.fix).catch(() => {}) : null;
  document.getElementById("title").dataset.tip = "GCPilot v" + boot.version + (boot.orgName ? " · " + boot.orgName : "") + " — live GPU spend & utilization on GCP and Nebius. Right-click for the menu.";

  const rows = snap.rows || [];
  const alerting = boot.alertThreshold > 0 ? rows.filter((r) => isLow(r) === true) : [];
  const warn = !snap.error && alerting.length > 0;
  document.getElementById("card").classList.toggle("warn", warn);

  const body = document.getElementById("body");
  // Every poll redraws the list: an expanded one keeps the place the user scrolled to.
  const old = body.querySelector(".rows.scroll");
  const top = old ? old.scrollTop : 0;
  body.innerHTML = snap.error ? errorBody(snap) : liveBody(snap, rows, alerting, warn);
  const list = body.querySelector(".rows.scroll");
  if (list) list.scrollTop = top;

  wireBody();
  requestAnimationFrame(fit);
}

function errorBody(s) {
  const tip = esc(noProjects(s) ? statusLine(s).help : errorHelp(s.error));
  const fix = signInFix(s).fix;
  const btn = noProjects(s)
    ? `<button class="signin no-drag" id="open-settings">Open Settings →</button>`
    : fix === "nebius_sign_in"
      ? `<button class="signin no-drag" id="signin-nebius" data-tip="Its sign-in page opens in your browser; then the meter recovers automatically.">Sign in to Nebius →</button>`
    : fix === "sign_in"
      ? `<button class="signin no-drag" id="signin" data-tip="Launches gcloud auth login in a terminal — finish the browser sign-in and the meter recovers automatically. (Needs the Google Cloud SDK.)">Sign in to GCP →</button>`
      : "";
  return `
    <div class="err-amount" data-tip="${tip}">$—</div>
    <div class="err-text" data-tip="${tip}">${esc(s.error)}</div>
    ${btn}
    ${passStatus ? `<div class="status-line">${esc(passStatus)}</div>` : ""}
  `;
}

function liveBody(s, rows, alerting, warn) {
  const shown = listExpanded ? rows : rows.slice(0, MAX_ROWS);
  showNet = shown.some(hasNet);
  const rowsHtml = shown.map((r, i) => rowHtml(r, i)).join("");
  const more = rows.length > MAX_ROWS ? `<button class="expand no-drag" id="expand">${listExpanded ? "show less" : "+" + (rows.length - MAX_ROWS) + " more"}</button>` : "";
  const hours = s.billingFailed;   // the windows are GPU-hours, not dollars
  // "…" until the first audit pass lands: a $0 there would read as real spend.
  const cell = (label, v, extra = "") => `<div class="cell ${extra}"><span class="clabel">${label}</span><span class="cval ${extra && warn ? "warn" : ""}">${s.historyLoaded ? fmtWindow(v, hours) : "…"}</span></div>`;
  // Collapsible accrued-spend grid — toggle header mirrors the per-user leaderboard.
  const gridHead = `<button class="leader-toggle no-drag" id="grid-toggle"><span class="caret">${gridExpanded ? "▾" : "▸"}</span><span>ACCRUED ${hours ? "USAGE" : "SPEND"}</span></button>`;
  const gridCells = `
    <div class="grid" id="grid" data-tip="Actual accrued ${hours ? "GPU-hours" : "cost"} over each window — real box lifespans (audit logs + current uptime). Not a projection. Click for a plot.">
      ${cell("DAY", s.day)}${cell("WEEK", s.week)}${cell("MONTH", s.month)}
      ${cell("6MO", s.half)}${cell("YEAR", s.year, "year")}
    </div>`;
  const grid = gridExpanded ? gridHead + gridCells : gridHead;
  return `
    <div class="rateline" data-tip="Live spend rate right now: the sum of every counted box's hourly rate (spot or on-demand). Multiply by hours to project.">
      <span class="rate">${rateStr(s.hr)}</span><span class="per">/hr</span>
      <span class="spacer"></span>
      ${alerting.length ? `<span class="low">⚠ ${alerting.length} low</span>` : ""}
      <span class="gpucount">${s.gpus} GPU's</span>
    </div>
    ${idleDiskLine(s)}
    ${transferLine(s)}
    ${alertRows()}
    ${pendingRows()}
    <div class="rows ${listExpanded && rows.length * 24 > 600 ? "scroll" : ""}">${rowsHtml || ""}</div>
    ${more}
    ${boot.accruedSpendOn ? `<div class="divider"></div>${grid}` : ""}
    ${boot.leaderboardOn ? leaderboardHtml(s) : ""}
  `;
}

// Disks bill per GB-month whether or not anything runs on them. A preempted box is STOPPED, not
// deleted, so its boot disk stays attached and autoDelete never fires — invisible in a stray-disk
// sweep. No dollars here on purpose: the Cloud Billing API may not be enabled, so a $/GB-month would be made up.
function idleDiskLine(s) {
  const disks = s.idleDisks || [];
  if (!disks.length) return "";
  const gb = disks.reduce((a, d) => a + Number(d.sizeGb || 0), 0);
  const size = gb >= 1000 ? `${(gb / 1000).toFixed(1)} TB` : `${gb} GB`;
  const tip = disks
    .map(
      (d) =>
        `${d.name} · ${d.sizeGb} GB ${d.diskType} · ${d.zone} · ${Math.round(d.ageDays)}d old · ` +
        (d.attachedTo ? `attached to ${d.attachedTo} (not running)` : "detached"),
    )
    .join("\n");
  return `<div class="idledisks" data-tip="Billing with nothing running on them — a stopped box keeps its boot disk, and autoDelete only fires on DELETE.\n\n${esc(tip)}\n\nDelete them in the console once you are sure the data is safe.">💾 ${disks.length} idle disk${disks.length > 1 ? "s" : ""} · ${size}</div>`;
}

// The billing month's paid data transfer: the widget line, its hover text, and whether something is
// missing (amber). Transfer.swift's summary writes the same words; both self-checks hold the same text.
function transferSummary(t) {
  const sum = (parts) => parts.reduce((a, p) => a + p.usd, 0);
  const num = (v, places) => v.toLocaleString("en-US", { minimumFractionDigits: places, maximumFractionDigits: places });
  const usd = (v) => "$" + num(v, 2); // cents: a transfer bill is often a few dollars
  const labels = { internet: "To the internet", regions: "Between regions", zones: "Between zones", other: "Other (CDN, Interconnect, snapshots)" };
  const rows = (parts, mark) => {
    const shown = parts.filter((p) => p.gib > 0 || p.usd > 0);
    return shown.length ? shown.map((p) => `  ${labels[p.kind] || p.kind}: ${num(p.gib, 1)} GiB · ${mark}${usd(p.usd)}`).join("\n") : "  none";
  };
  const low = t.unpriced || t.unread.length > 0;
  const est = `~${usd(sum(t.estimated))}${low ? "+" : ""} estimated`;
  const line =
    `⇅ Transfer ${t.month}: ` +
    (t.billing === "" ? `${usd(sum(t.validated))} validated + ${est}` : `${est} · ${t.billing === "off" ? "not validated" : "validation failed"}`);
  const when = (secs) => {
    const d = new Date(secs * 1000), two = (n) => String(n).padStart(2, "0");
    const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    return `${months[d.getMonth()]} ${d.getDate()}, ${two(d.getHours())}:${two(d.getMinutes())}`;
  };
  const tip = [
    `Paid data transfer in Google's billing month (${t.month}), in every scanned project.`,
    "First it estimates: Google's live traffic counters (Cloud Monitoring) times Google's list prices, read every 10 minutes.\n" +
      "Then it validates: the billing export's billed cost replaces the estimate, up to its newest bill line (a few hours to a day behind).",
  ];
  if (t.billing === "") tip.push(`Validated, from the billing export${t.validatedTo != null ? `, through ${when(t.validatedTo)}` : ""}:\n${rows(t.validated, "")}`);
  else if (t.billing === "off") tip.push("Not validated: no billing export is set (Settings › Cloud Billing export).");
  else tip.push("Not validated: the billing export query failed, so this is the estimate only.");
  tip.push((t.billing === "" && t.validatedTo != null ? "Estimated, since then:\n" : "Estimated, since the month began:\n") + rows(t.estimated, "~"));
  tip.push(
    "The estimate counts traffic to the internet (other clouds, such as Nebius, included) and between regions. " +
      "Traffic between zones, and a box that reads a bucket in another region, show only once validated.",
  );
  if (t.unread.length) tip.push(`Counters not read in ${t.unread.join(", ")} (Cloud Monitoring refused or failed; tried again in 10 minutes), so the estimate is low.`);
  if (t.unpriced) tip.push("Some traffic has no list price (the price list was not read, or it has no such route), so the estimate is low.");
  return { line, tip: tip.join("\n\n"), warn: low || t.billing === "failed" };
}

function transferLine(s) {
  if (!s.transfer) return "";
  const { line, tip, warn } = transferSummary(s.transfer);
  return `<div class="transfer${warn ? " warn" : ""}" data-tip="${esc(tip)}">${esc(line)}</div>`;
}

function alertRows() {
  if (!alertsList.length) return "";
  return `<div class="rows">${alertsList
    .map((a) => {
      const cheaper = a.kind === "cheaper";
      const triggered = a.status === "triggered";
      const kind = cheaper
        ? `my boxes${a.swap ? " · auto-swap" : ""}`
        : `${a.count}×${a.gpu} · ${a.spot ? "spot" : "on-demand"}`;
      const usd = (v) => "$" + Number(v || 0).toFixed(2);   // the MeterView alert-row strings
      const status = triggered
        ? `hit ${usd(a.hitPrice)}`
        : cheaper
          ? `≥ ${usd(a.margin)} cheaper · ${a.swap ? "auto-swap" : "notify"}`
          : `≤ ${usd(a.targetPrice)} · ${a.action === "create" ? "auto" : "notify"}`;
      const tip = cheaper
        ? `Cheaper-price watch on your boxes (≥ ${usd(a.margin)}/hr saving), then ${a.swap ? "auto-swap" : "notify"}. Click ✕ to cancel.`
        : `Price alert: ${a.count}×${a.gpu} ${a.spot ? "spot" : "on-demand"} when obtainable at ≤ ${usd(a.targetPrice)}/hr, then ${a.action === "create" ? "auto-create" : "notify"}. Click ✕ to cancel.`;
      const label = cheaper ? "cheaper watch" : `${esc(a.gpu)}×${a.count}`;
      const color = triggered ? "var(--green)" : "#f5d140";
      return `<div class="row alertrow${triggered ? " hit" : ""}" data-cancel-alert="${esc(a.name)}" data-tip="${esc(tip)}">
        <span class="name" style="color:${color}">🔔 ${label}</span>
        <span class="spacer"></span>
        <span class="kind" style="color:${cheaper ? "var(--amber)" : (a.spot ? "var(--green)" : "var(--amber)")}">${esc(kind)}</span>
        <span class="pstatus">${esc(status)}</span>
        <span class="cancel-x">✕</span>
      </div>`;
    })
    .join("")}</div>`;
}

function pendingRows() {
  if (!pending.length) return "";
  return `<div class="rows">${pending
    .map((p) => {
      const c = p.failed ? "var(--red)" : "var(--pend)";
      const kind = `${p.count}×${p.gpu} · ${p.spot ? "spot" : "on-demand"}`;
      const key = p.name + "|" + (p.spot ? "1" : "0");
      const data = `data-cancel="${esc(p.name)}" data-spot="${p.spot ? "1" : "0"}"`;
      // A spot request can wait hours for capacity: one stray click must not throw it away.
      if (confirmPending === key) {
        const msg = p.failed ? `Remove ${p.name} from the list?` : `Stop trying to create ${p.name}? If GCP already created it, it will appear as a normal box.`;
        return `<div class="row pending ${p.failed ? "failed" : ""}" ${data} data-tip="${esc(kind + " — " + msg)}">
        <span class="name" style="color:var(--red)">${p.failed ? "Dismiss request?" : "Cancel request?"}</span>
        <span class="spacer"></span>
        <button class="pconfirm yes no-drag">${p.failed ? "Dismiss" : "Cancel request"}</button>
        <button class="pconfirm no no-drag">${p.failed ? "Keep" : "Keep waiting"}</button>
      </div>`;
      }
      const age = p.submittedAt ? `\n\nRequested ${upTime(Date.now() / 1000 - p.submittedAt)} ago.` : "";
      const tip = `${p.name} — ${kind}, ${p.bootGb}GB disk.\n\nStatus: ${p.status}${age}\n\nClick ✕ to ${p.failed ? "dismiss" : "cancel"} this request.`;
      return `<div class="row pending ${p.failed ? "failed" : ""}" ${data} data-tip="${esc(tip)}">
        <span class="name" style="color:${c}">${p.failed ? "⚠" : "⏳"} ${esc(p.name)}</span>
        <span class="spacer"></span>
        <span class="kind" style="color:${p.spot ? "var(--green)" : "var(--amber)"}">${esc(kind)}</span>
        <span class="pstatus">${esc(p.status)}</span>
        <span class="cancel-x">✕</span>
      </div>`;
    })
    .join("")}</div>`;
}

function rowHtml(r, i) {
  const closing = closingSet.has(boxKey(r));
  const u = reduceUtil(r.gpuStats, boot.utilStat);
  const low = !closing && boot.alertThreshold > 0 && isLow(r) === true;
  const note = (boot.boxNotes || {})[r.name] || "";
  const rd = utilReadings(r);   // the stat names the GPU reduction only, so it shows with a GPU reading
  const util = rd.length ? utilText(r) + (rd.some(([n]) => n === "GPU") ? ` (${boot.utilStat} GPU)` : "") : "hardware util pending";
  const tip = closing
    ? `${r.name} — closing (deleting the VM, ~a minute)…`
    : `${r.name} · ${r.label} · ${r.region} · ${r.spot ? "spot" : "on-demand"} · up ${upTime(r.ageSeconds)} · ${r.estimated ? "unpriced (set it in Settings → Manual pricing)" : rateStr(r.hr) + "/hr"} · ${util}${netHelp(r)}. Click for detail.` + (note ? `  “${note}”` : "");
  const right = closing
    ? `<span class="closing-txt">closing…</span>`
    : `<span class="up">↑${upTime(r.ageSeconds)}</span>
       ${utilCell("GPU", u)}${utilCell("CPU", r.cpuPct)}${showNet ? netCell(r) : ""}
       ${note ? `<span class="up">✎</span>` : ""}
       <span class="rrate">${r.estimated ? "?/hr" : rateStr(r.hr) + "/hr"}</span>`;
  return `
    <div class="row ${closing ? "closing" : low ? "low" : ""}" data-idx="${i}" data-tip="${esc(tip)}">
      <span class="name">${closing ? "⏳ " : ""}${esc(r.name)}</span>
      <span class="spacer"></span>
      ${right}
    </div>`;
}

function leaderboardHtml(s) {
  const usage = s.billingFailed;
  const board = (s.spendBoard && s.spendBoard[boot.leaderPeriod]) || [];
  const caret = leaderExpanded ? "▾" : "▸";
  const head = `<button class="leader-toggle no-drag" id="leader-toggle"><span class="caret">${caret}</span><span>${boot.leaderPeriod.toUpperCase()} ${usage ? "USAGE" : "SPEND"} · PER USER</span></button>`;
  if (!leaderExpanded) return `<div class="divider"></div>${head}`;
  let inner;
  if (!s.historyLoaded) inner = `<div class="board-empty">leaderboard loading…</div>`;
  else if (!board.length) inner = `<div class="board-empty">${usage ? "no usage recorded" : "no spend recorded"}</div>`;
  else inner = `<div class="board">${board.slice(0, boot.leaderboardN).map((b) => `<div class="brow"><span class="bname">${esc(b.user)}</span><span class="bval" style="color:${usage ? "var(--green)" : "var(--amber)"}">${fmtWindow(b.spend, usage)}</span></div>`).join("")}</div>`;
  return `<div class="divider"></div>${head}${inner}`;
}

function wireBody() {
  const si = document.getElementById("signin");
  if (si) si.onclick = () => invoke("sign_in");
  const sn = document.getElementById("signin-nebius");
  if (sn) sn.onclick = () => invoke("nebius_sign_in");
  const os = document.getElementById("open-settings");
  if (os) os.onclick = () => invoke("open_settings");
  const ex = document.getElementById("expand");
  if (ex) ex.onclick = () => { listExpanded = !listExpanded; render(); };
  const lt = document.getElementById("leader-toggle");
  if (lt) lt.onclick = () => { leaderExpanded = !leaderExpanded; render(); };
  const gt = document.getElementById("grid-toggle");
  if (gt) gt.onclick = () => { gridExpanded = !gridExpanded; render(); };
  document.querySelectorAll(".row.alertrow").forEach((el) => {
    const x = el.querySelector(".cancel-x");
    // e.detail < 2: after the re-render a double-click's second click lands on the NEXT row's ✕.
    if (x) x.onclick = (e) => { e.stopPropagation(); if (e.detail < 2) invoke("cancel_alert", { name: el.dataset.cancelAlert }); };
  });
  document.querySelectorAll(".row.pending[data-cancel]").forEach((el) => {
    const key = el.dataset.cancel + "|" + el.dataset.spot;
    const x = el.querySelector(".cancel-x");
    if (x) x.onclick = (e) => { e.stopPropagation(); if (e.detail < 2) { confirmPending = key; render(); } };
    const yes = el.querySelector(".pconfirm.yes"), no = el.querySelector(".pconfirm.no");
    if (yes) yes.onclick = (e) => { e.stopPropagation(); confirmPending = null; invoke("cancel_pending", { name: el.dataset.cancel, spot: el.dataset.spot === "1" }); };
    if (no) no.onclick = (e) => { e.stopPropagation(); confirmPending = null; render(); };
  });
  document.querySelectorAll(".row[data-idx]").forEach((el) => {
    el.onclick = () => { const r = snap.rows[Number(el.dataset.idx)]; if (r) invoke("open_detail", { boxJson: r }); };
    // No per-row context menu — right-clicking a row falls through to the widget's native menu.
  });
  const grid = document.getElementById("grid");
  if (grid) grid.onclick = () => invoke("open_usage_plot");
  attachTips();
}

// ---------- window fit (free 2-D resize) ----------
// Corners resize the window in BOTH dimensions. The .card fills the window (CSS), so the colored
// border always wraps. #inner is the content: at/above the baseline width it's FLUID (rows reflow
// → long names use the extra room); below baseline it's a fixed design-width block scaled down
// (fonts shrink together → the compact default). fit() only sizes #inner and sets the window's
// MIN height to the content, so height can grow past the content (empty card space below) but
// never shrink into it (no clipping, no dropped border). Height is otherwise the user's choice.
const PAD = 6; // the card's inset from the window edge (shadow room)
let lastW = 0,
  lastMinH = 0,
  userSized = false; // true once the user drags a corner — then stop auto-fitting the height
// Nothing in the header row wraps or is cut: beside a long status (12 PROJECTS FAILED) the title
// shrinks, down to 70 %, as MeterView's minimumScaleFactor does.
function fitTitle() {
  const header = document.querySelector(".header"), name = header.querySelector(".title-name");
  name.style.fontSize = "";
  const full = parseFloat(getComputedStyle(name).fontSize);
  for (let px = full - 0.5; px >= full * 0.7 && header.scrollWidth > header.clientWidth; px -= 0.5) name.style.fontSize = px + "px";
}
function fit() {
  const inner = document.getElementById("inner");
  const w = window.innerWidth;
  const availW = w - PAD * 2; // card content width
  if (availW >= WIDTH) {
    inner.style.width = ""; // fluid → reflow
    inner.style.transform = "";
  } else {
    const scale = Math.max(0.28, availW / WIDTH);
    inner.style.width = WIDTH + "px"; // fixed design width, scaled down
    inner.style.transform = `scale(${scale})`;
  }
  fitTitle();
  // visual (post-scale) content height, + shadow room (PAD) + the card's 3px border, so #inner
  // fits inside the fixed frame without the bottom being clipped.
  const contentH = Math.ceil(inner.getBoundingClientRect().height) + PAD * 2 + 4;
  if (Math.abs(contentH - lastMinH) > 0.5) {
    lastMinH = contentH;
    appWindow.setMinSize(new LogicalSize(180, contentH)).catch(() => {});
  }
  // Auto-fit the window height to the content — so it GROWS to show every machine as they load
  // (e.g. watch-list boxes arriving on the first poll) — until the user takes control by dragging
  // a corner, after which their chosen height is respected.
  // Compare with the real height: moving to another display resets it to tauri.conf's 240.
  if (!userSized && Math.abs(contentH - window.innerHeight) > 0.5) {
    invoke("resize", { width: w, height: contentH });
  }
  if (Math.abs(w - lastW) > 0.5) {
    lastW = w;
    saveWidth(w); // remember the corner-drag width for next launch
  }
}
window.addEventListener("resize", () => requestAnimationFrame(fit));

// Persist the width (debounced — corner-drag fires many resize events).
let saveWidthT = null;
function saveWidth(w) {
  clearTimeout(saveWidthT);
  saveWidthT = setTimeout(() => invoke("set_widget_width", { width: w }).catch(() => {}), 250);
}

// Widget transparency (remembered): fade the whole card.
function applyOpacity(v) {
  const o = Math.min(1, Math.max(0.3, Number(v) || 1));
  document.getElementById("card").style.opacity = String(o);
}

// ---------- tooltip ----------
const tip = document.getElementById("tooltip");
const tipText = document.getElementById("tip-text");
const tipCopy = document.getElementById("tip-copy");
// The tip closes on mouse-move and the widget has no text menu, so this button is the only way to
// get a long message (a create error, the idle-disk list) out of the widget.
tipCopy.onclick = (e) => {
  e.stopPropagation(); // the window's click-anywhere closes the tip, and its ✓ with it
  copyField(tipText.textContent, tipCopy);
};
let tipHideT = null;
let tipShowT = null;
// Hide immediately AND cancel any pending delayed-show, so a right-click can't let a scheduled
// tooltip pop up over the menu after the fact.
// A pointer crossing the widget on its way somewhere else should not light up tips behind it;
// only one that stays wants to read something. Same wait in the Swift widget.
const TIP_DELAY = 800;
function hideTipNow() { clearTimeout(tipShowT); clearTimeout(tipHideT); tip.classList.add("hidden"); }
function attachTips() {
  document.querySelectorAll("[data-tip]").forEach((el) => {
    // Delay before showing so a quick mouse pass over things doesn't flash tips everywhere.
    // WebKit keeps the pointer's LAST position after it leaves this borderless window, so a
    // re-render (every poll, or settings applied on closing Settings) fires mouseenter on whatever
    // row lands under that stale spot — the tip flashed until the watchdog below caught it. Ask the
    // OS where the pointer really is before showing.
    el.onmouseenter = () => {
      clearTimeout(tipShowT);
      tipShowT = setTimeout(async () => { if (await pointerInside()) showTip(el); }, TIP_DELAY);
    };
    el.onmouseleave = () => { clearTimeout(tipShowT); scheduleHideTip(); };
  });
}
// The tip is interactive (selectable text): moving INTO it keeps it open so you can select; leaving
// it schedules the hide, so it still closes on mouse-move and never sticks.
tip.addEventListener("mouseenter", () => clearTimeout(tipHideT));
tip.addEventListener("mouseleave", () => scheduleHideTip());
function showTip(el) {
  const text = el.dataset.tip;
  if (!text) return;
  clearTimeout(tipHideT);
  tipText.textContent = text;
  tip.classList.remove("hidden");
  watchPointer();
  const r = el.getBoundingClientRect();
  let x = Math.min(r.left, window.innerWidth - 332);
  let y = r.bottom + 6;
  if (y + tip.offsetHeight > window.innerHeight) y = Math.max(6, r.top - tip.offsetHeight - 6);
  tip.style.left = Math.max(6, x) + "px";
  tip.style.top = y + "px";
}
function scheduleHideTip() {
  tipHideT = setTimeout(() => tip.classList.add("hidden"), 400);
}
// The pointer can leave the widget without any row's mouseleave firing (fast exit, or a poll
// re-render replacing the row mid-hover) — so also hide whenever it leaves the window entirely.
document.addEventListener("mouseleave", hideTipNow);
document.addEventListener("mouseout", (e) => { if (!e.relatedTarget) hideTipNow(); });
window.addEventListener("blur", hideTipNow);

// …and none of those are guaranteed. This window is borderless, non-activating and always on top,
// and WebKit simply stops delivering pointer events once the cursor leaves it — no mouseleave, no
// mouseout, no blur — so a tip could sit on screen over everything after the mouse had gone.
// While a tip is up, compare the REAL cursor with the window rect; the poll stops the moment it
// hides, so an idle widget does no work.
let tipWatch = null;
async function pointerInside() {
  try {
    const [c, p, s] = await Promise.all([
      window.__TAURI__.window.cursorPosition(), appWindow.outerPosition(), appWindow.outerSize(),
    ]);
    return !(c.x < p.x || c.y < p.y || c.x > p.x + s.width || c.y > p.y + s.height);
  } catch (_) { return true; } // no cursor API → the events stay the only path
}
function watchPointer() {
  if (tipWatch) return;
  tipWatch = setInterval(async () => {
    if (tip.classList.contains("hidden")) { clearInterval(tipWatch); tipWatch = null; return; }
    if (!(await pointerInside())) hideTipNow();
  }, 250);
}

// ---------- context menu ----------
// Native menu (Rust) — floats above the small window, so it isn't clipped by the widget bounds.
window.addEventListener("contextmenu", (e) => {
  e.preventDefault();
  hideTipNow();
  invoke("show_menu");
});

// A click anywhere dismisses an open tooltip, as one over the row clicked to open its window.
window.addEventListener("click", hideTipNow);
window.addEventListener("mousedown", (e) => { if (e.button !== 0) hideTipNow(); }); // right/middle press

// ---------- drag: press-and-move anywhere moves the window (a stationary press stays a click) ----
// Pressing text/rows and MOVING drags the widget; pressing and releasing without moving still
// fires the element's click (e.g. open a box's detail). Real controls (buttons/links/grips) never
// start a drag. This is why dragging works from anywhere, not just empty space.
let dragOrigin = null;
document.getElementById("card").addEventListener("mousedown", (e) => {
  if (e.button !== 0) return;
  if (e.target.closest("button, input, a, .no-drag, .grip, .cancel-x")) return;
  // Don't start a window-move when the press lands on selectable text — let the user drag to
  // select/copy it (any element styles.css marks user-select:text). WKWebView exposes only the
  // -webkit- property; WebView2 the standard one.
  for (let n = e.target; n && n.nodeType === 1 && n.id !== "card"; n = n.parentElement) {
    const cs = getComputedStyle(n);
    if ((cs.userSelect || cs.webkitUserSelect) === "text") return;
  }
  dragOrigin = { x: e.screenX, y: e.screenY };
});
window.addEventListener("mousemove", (e) => {
  if (!dragOrigin) return;
  if (Math.abs(e.screenX - dragOrigin.x) + Math.abs(e.screenY - dragOrigin.y) > 4) {
    dragOrigin = null;
    appWindow.startDragging().catch(() => {});
  }
});
window.addEventListener("mouseup", () => { dragOrigin = null; });
// Double-click the widget = tray mode. Not on controls: a double-click on ✕ is two clicks on it.
document.getElementById("card").addEventListener("dblclick", (e) => {
  if (e.target.closest("button, input, a, .no-drag, .grip, .cancel-x, .clickable, #grid")) return;
  hideTipNow();
  invoke("enter_tray_mode");
});

// ---------- resize (drag any of the 4 corners) ----------
document.querySelectorAll(".grip").forEach((g) => {
  g.addEventListener("mousedown", (e) => {
    if (e.button !== 0) return;
    e.preventDefault();
    e.stopPropagation();
    userSized = true; // user is taking control of the size → stop auto-fitting height to content
    appWindow.startResizeDragging(g.dataset.dir).catch(() => {});
  });
});

// ---------- clock ----------
function tickClock() {
  const d = new Date();
  document.getElementById("clock").textContent = pad(d.getHours()) + ":" + pad(d.getMinutes());
}

// ---------- provision banner ----------

// Emitted by the Rust sign_in command; mirrors SIGN_IN_HINT in lib.rs.
const SIGN_IN_HINT = "complete sign-in in the terminal; the meter recovers automatically";
let provisionTimer = null;

// Hide the banner. With `only`, hide it just when it still shows that exact message, so a poll
// never wipes a close/create message the user still needs to read.
function clearProvision(only) {
  const t = document.getElementById("provision-text");
  if (only && t.textContent !== only) return;
  document.getElementById("provision").classList.add("hidden");
  requestAnimationFrame(fit);
}

function showProvision(text) {
  document.getElementById("provision-text").textContent = text;
  document.getElementById("provision").classList.toggle("hidden", !text);
  requestAnimationFrame(fit);
  // Same expiry rule as the macOS app: "…" means work in progress and stays until the outcome
  // replaces it, the sign-in hint outlasts the browser flow, every other message is a one-off.
  clearTimeout(provisionTimer);
  if (text && !text.endsWith("…")) {
    provisionTimer = setTimeout(() => clearProvision(text), text === SIGN_IN_HINT ? 120000 : 10000);
  }
}

// ---------- boot ----------
async function main() {
  try { boot = await invoke("boot_info"); } catch (_) {}
  try { pending = await invoke("get_pending"); } catch (_) {}
  try { alertsList = await invoke("get_alerts"); } catch (_) {}
  applyOpacity(boot.widgetOpacity);
  (function tick() { tickClock(); setTimeout(tick, 60000 - (Date.now() % 60000)); })();   // on the minute
  await listen("status", (e) => {
    passStatus = String(e.payload || "");
    if (snap.error) render();   // shown only on the connecting / offline screen
  });
  await listen("snapshot", (e) => {
    snap = e.payload;
    passStatus = "";            // the pass is over (as MeterModel.status)
    if (!snap.error) clearProvision(SIGN_IN_HINT);   // auth recovered → drop the leftover banner
    render();
  });
  await listen("pending", (e) => {
    pending = e.payload;
    if (!pending.some((p) => p.name + "|" + (p.spot ? "1" : "0") === confirmPending)) confirmPending = null;   // it went
    render();
  });
  await listen("alerts", (e) => { alertsList = e.payload || []; render(); });
  await listen("closing", (e) => { closingSet = new Set(e.payload); render(); });
  // Settings changed (e.g. accrued-spend / leaderboard toggles) → re-read boot flags and redraw.
  await listen("settings_changed", async () => { try { boot = await invoke("boot_info"); } catch (_) {} applyOpacity(boot.widgetOpacity); render(); });
  await listen("widget_opacity", (e) => applyOpacity(e.payload));   // live slider preview
  await listen("provision_status", (e) => showProvision(String(e.payload || "")));
  document.getElementById("provision-dismiss").onclick = () => clearProvision();
  render();
  invoke("refresh_now");
}
main();
