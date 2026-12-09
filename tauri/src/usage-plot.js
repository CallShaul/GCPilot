// GCPilot — Usage-plot window. Ports UsagePlotView.swift: header + $/hr|GPUs
// toggle + range picker + one stepped area+line chart (Swift Charts .stepEnd,
// i.e. step-after) reconstructed from your boxes' real lifespans. Vanilla JS,
// self-contained (strict CSP — drawn on a <canvas>, no chart libs).

// ---------- palette (matches styles.css) ----------
const MODE = {
  rate: { line: "#f5b83d", area: "rgba(245, 184, 61, 0.22)" }, // amber, $/hr
  gpu:  { line: "#3dcf8f", area: "rgba(61, 207, 143, 0.22)" }, // green, GPUs
};
const MUT = "#8c94a1", DIM = "#6b757f";
const FONT = '9px ui-monospace, "SF Mono", Menlo, Consolas, monospace';

// ---------- state ----------
let showGPUs = false;        // false = $/hr (default), true = GPUs in use
let rangeHours = 730;        // Weekly 168 / Monthly 730 / 6-month 4380 / Yearly 8760
let intervals = [];          // costIntervals: [{ start, end, rate, gpus }]
let loaded = false;          // the audit windows have landed (snapshot.historyLoaded)

// ---------- refs ----------
const metricSeg = $("metric-seg"), rangeSeg = $("range-seg"),
      canvas = $("chart"), chartEmpty = $("chart-empty"), captionEl = $("caption");

// ---------- sampling (MUST match Model.swift usageSeries()) ----------
// 200 steps across the range, each the MEAN over its bucket [t, t+step) of Σ rate ($/hr) or Σ gpus
// of the intervals running then: a box shorter than a step still counts, and the area under the
// steps is exact (≈ GPU-hours). A closing point at now holds the last step there.
function series() {
  const now = Date.now() / 1000;
  const span = rangeHours * 3600;
  const start = now - span;
  const n = 200;
  const step = span / n;
  const out = [];
  for (let i = 0; i < n; i++) {
    const t = start + i * step;
    let v = 0;
    for (const iv of intervals) {
      const overlap = Math.min(+iv.end, t + step) - Math.max(+iv.start, t);
      if (overlap > 0) v += (showGPUs ? Number(iv.gpus) : Number(iv.rate)) * overlap;
    }
    out.push({ t, v: v / step });
  }
  out.push({ t: now, v: out[out.length - 1].v });
  return out;
}

// ---------- formatting ----------
const MON = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
function fmtDate(sec) {
  const d = new Date(sec * 1000);
  if (rangeHours <= 730) return `${d.getMonth() + 1}/${d.getDate()}`;          // week & month
  if (rangeHours <= 4380) return `${MON[d.getMonth()]} ${d.getDate()}`;         // 6-month
  return `${MON[d.getMonth()]} '${String(d.getFullYear()).slice(2)}`;           // year
}
function fmtY(v) {
  if (showGPUs) return String(Math.round(v));
  if (v === 0) return "$0";
  if (v >= 100) return "$" + v.toFixed(0);
  if (v >= 10) return "$" + v.toFixed(1);
  return "$" + v.toFixed(2);
}
function captionText() {
  if (showGPUs) return "GPUs in use over time (area under the curve ≈ GPU-hours).";
  return "Spend rate ($/hr) over time — from your boxes' real lifespans (audit history).";
}

// ---------- canvas ----------
function draw() {
  const { ctx, w, h } = sizeCanvas(canvas);
  ctx.clearRect(0, 0, w, h);

  const data = series();
  const padL = 44, padR = 14, padT = 14, padB = 22;
  const plotW = w - padL - padR, plotH = h - padT - padB;

  const now = Date.now() / 1000, span = rangeHours * 3600, tmin = now - span;
  let maxV = 0;
  for (const s of data) if (s.v > maxV) maxV = s.v;
  let vhi = maxV <= 0 ? 1 : maxV * 1.15;
  if (showGPUs) vhi = Math.max(1, Math.ceil(vhi));

  const X = (t) => padL + ((t - tmin) / span) * plotW;
  const Y = (v) => padT + (1 - v / vhi) * plotH;
  const mode = showGPUs ? MODE.gpu : MODE.rate;

  // faint horizontal gridlines + y-axis tick values
  ctx.font = FONT;
  const nDiv = 4;
  for (let i = 0; i <= nDiv; i++) {
    const f = i / nDiv, gy = padT + plotH * f;
    ctx.strokeStyle = "rgba(255,255,255,0.06)";
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(padL, gy);
    ctx.lineTo(w - padR, gy);
    ctx.stroke();
    ctx.fillStyle = MUT;
    ctx.textAlign = "right";
    ctx.textBaseline = "middle";
    ctx.fillText(fmtY(vhi * (1 - f)), padL - 6, gy);
  }

  // rotated y-axis label
  ctx.save();
  ctx.translate(11, padT + plotH / 2);
  ctx.rotate(-Math.PI / 2);
  ctx.textAlign = "center";
  ctx.textBaseline = "middle";
  ctx.fillStyle = MUT;
  ctx.fillText(showGPUs ? "GPUs in use" : "$/hr", 0, 0);
  ctx.restore();

  // stepped path (step-after == Swift Charts .stepEnd): hold y_{i-1} across to
  // x_i, then step to y_i.
  const pts = data.map((s) => ({ x: X(s.t), y: Y(s.v) }));
  const last = pts.length - 1;
  const y0 = Y(0);

  // area under the curve
  ctx.beginPath();
  ctx.moveTo(pts[0].x, y0);
  ctx.lineTo(pts[0].x, pts[0].y);
  for (let i = 1; i <= last; i++) {
    ctx.lineTo(pts[i].x, pts[i - 1].y);
    ctx.lineTo(pts[i].x, pts[i].y);
  }
  ctx.lineTo(pts[last].x, y0);
  ctx.closePath();
  ctx.fillStyle = mode.area;
  ctx.fill();

  // line on top
  ctx.beginPath();
  ctx.moveTo(pts[0].x, pts[0].y);
  for (let i = 1; i <= last; i++) {
    ctx.lineTo(pts[i].x, pts[i - 1].y);
    ctx.lineTo(pts[i].x, pts[i].y);
  }
  ctx.strokeStyle = mode.line;
  ctx.lineWidth = 1.5;
  ctx.lineJoin = "round";
  ctx.lineCap = "butt";
  ctx.stroke();

  // x-axis time labels
  ctx.fillStyle = DIM;
  ctx.textBaseline = "alphabetic";
  [0, 1 / 3, 2 / 3, 1].forEach((f) => {
    const x = padL + f * plotW, t = tmin + f * span;
    ctx.textAlign = f === 0 ? "left" : (f === 1 ? "right" : "center");
    ctx.fillText(fmtDate(t), x, h - 7);
  });
}

// ---------- render ----------
function showEmpty(msg) {
  const { ctx, w, h } = sizeCanvas(canvas);
  ctx.clearRect(0, 0, w, h);
  chartEmpty.textContent = msg;
  chartEmpty.classList.remove("hidden");
}

function render() {
  captionEl.textContent = captionText();
  if (!intervals.length) return showEmpty(loaded ? "no history yet" : "loading history…");
  chartEmpty.classList.add("hidden");
  draw();
}

// ---------- boot ----------
function main() {
  metricSeg.querySelectorAll("button").forEach((b) => {
    b.onclick = () => {
      showGPUs = b.dataset.gpus === "1";
      metricSeg.querySelectorAll("button").forEach((x) => x.classList.toggle("active", x === b));
      render();
    };
  });
  rangeSeg.querySelectorAll("button").forEach((b) => {
    b.onclick = () => {
      rangeHours = Number(b.dataset.hours);
      rangeSeg.querySelectorAll("button").forEach((x) => x.classList.toggle("active", x === b));
      render();
    };
  });
  closeOnEscape();
  window.addEventListener("resize", render);

  render();   // "loading history…" until the snapshot lands
  boot();
}

// The snapshot now, then every one the poll loop emits: a window opened before the first audit
// pass fills in when it lands (UsagePlotView observes the model the same way).
function apply(snap) {
  if (!snap || typeof snap !== "object") return;
  intervals = Array.isArray(snap.costIntervals) ? snap.costIntervals : [];
  loaded = !!snap.historyLoaded;
  render();
}
async function boot() {
  await listen("snapshot", (e) => apply(e.payload));
  try { apply(await invoke("get_snapshot")); } catch (_) {}
}

main();
