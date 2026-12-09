// GCPilot — what every page shares: Tauri IPC and the small helpers each page used to copy. Loaded
// first by every page; pages are classic scripts in one global scope, so none redeclares these.
const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;
const $ = (id) => document.getElementById(id);

function esc(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

function closeWindow() { invoke("close_window").catch(() => {}); }

// One box: a name is unique only per zone and project (lib.rs close_key, Row.closeKey).
function boxKey(r) { return `${r.project}/${r.zone}/${r.name}`; }
// Escape closes a popup the way its Cancel does (the widget, toasts and tray tip don't call this).
function closeOnEscape(close = closeWindow) {
  document.addEventListener("keydown", (e) => { if (e.key === "Escape") close(); });
}

// Copy `text` (copy_text IPC) and flash the button ✓ briefly: the webview confirms no copy itself.
function copyField(text, btn) {
  if (!text) return;
  invoke("copy_text", { text }).catch(() => {});
  btn.dataset.label ??= btn.textContent; // not the ✓: a 2nd click inside the flash would keep it
  btn.textContent = "✓";
  setTimeout(() => { btn.textContent = btn.dataset.label; }, 900);
}

// Uptime: "3.4h" under two days, else "2d 5h".
function upTime(sec) {
  const h = (Number(sec) || 0) / 3600;
  if (h < 48) return h.toFixed(1) + "h";
  return Math.floor(h / 24) + "d " + (Math.floor(h) % 24) + "h";
}

// A box's per-GPU utilization reduced to one % by the utilStat (UtilStat.reduce, gcp::reduce_util);
// null without a reading.
function reduceUtil(stats, mode) {
  const xs = (stats || []).map((s) => s.util).filter((u) => u != null);
  if (!xs.length) return null;
  if (mode === "max") return Math.max(...xs);
  if (mode === "min") return Math.min(...xs);
  if (mode === "median") return [...xs].sort((a, b) => a - b)[Math.floor(xs.length / 2)];   // the upper middle
  return xs.reduce((a, b) => a + b, 0) / xs.length; // average
}

// The util tint class (TeamView.color, MachineDetailView.tint): ≥50 green, ≥15 amber, else red;
// `none` without a reading.
function utilTint(u, none = "") {
  return u == null ? none : u >= 50 ? "u-green" : u >= 15 ? "u-amber" : "u-red";
}

// Size a canvas's backing store to its laid-out box at the display's pixel ratio.
function sizeCanvas(canvas) {
  const dpr = window.devicePixelRatio || 1;
  const w = canvas.clientWidth, h = canvas.clientHeight;
  canvas.width = Math.round(w * dpr);
  canvas.height = Math.round(h * dpr);
  const ctx = canvas.getContext("2d");
  ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  return { ctx, w, h };
}
