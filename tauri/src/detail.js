// GCPilot — machine-details window. Ports MachineDetailView.swift: identity header +
// collapsible MACHINE / CPU & RAM / GPUS / ACTIONS sections, live CPU/RAM/disk gauges,
// the per-GPU table, and a history line chart drawn on a <canvas>. GPU metrics come from
// Cloud Monitoring; CPU and RAM come from the locally-sampled SSH probes (GCP publishes
// neither for these boxes).

// ---------- metric catalog ----------
// key -> { ipc metric name, y-axis pinned to 0..100, no GCP series behind it }
const METRICS = {
  util: { ipc: "sm_utilization", pct: true, local: false },
  power: { ipc: "power_consumption", pct: false, local: false },
  temp: { ipc: "temperature", pct: false, local: false },
  cpu: { ipc: "cpu", pct: true, local: true },
  ram: { ipc: "ram", pct: true, local: true },
};

// one colored line per GPU index (Chart-style categorical palette)
const LINE_COLORS = [
  "#3dcf8f", "#f5b83d", "#e8735c", "#8c9efa",
  "#5cc8e8", "#d98ce8", "#e8c15c", "#8ce8b0",
];
function gpuColor(id) {
  const n = Number(id);
  const i = Number.isFinite(n) ? n : 0;
  return LINE_COLORS[((i % LINE_COLORS.length) + LINE_COLORS.length) % LINE_COLORS.length];
}

// ---------- state ----------
let row = null;             // from get_detail_box()
let detailGpus = [];        // from gpu_detail() -> has mem
let sys = null;             // from gpu_detail(), else the last background probe
let gpuError = null;        // nvidia-smi's complaint when the box answers but its GPUs don't
let metric = "util";
let rangeVal = "3600";      // <select> value ("max" is special)
let history = {};           // gpu-index -> [{t,v}]
let historyLoading = false;
let noteLoaded = false;     // until then the field is empty, and saving it would erase the note

// ---------- refs ----------
const nameEl = $("name"), badgeEl = $("badge"), metaEl = $("meta"), ipEl = $("ip"),
      tableWrap = $("table-wrap"), gaugesEl = $("gauges"), noteEl = $("note"),
      metricSeg = $("metric-seg"), rangeSel = $("range"),
      canvas = $("chart"), chartEmpty = $("chart-empty");

// ---------- helpers ----------
// current stats: prefer the SSH detail (has mem); fall back to the seed passed in.
const stats = () => (detailGpus.length ? detailGpus : (row ? row.gpuStats || [] : []));

// ---------- render: header ----------
function renderHeader() {
  nameEl.textContent = row.name || "";
  // Next to the GPU shape, where the eye looks for "what is this box".
  const prov = row.spot ? "spot" : "on-demand";
  badgeEl.textContent = prov.toUpperCase();
  badgeEl.className = "badge " + (prov === "on-demand" ? "ondemand" : prov);
  badgeEl.title = prov === "spot" ? "Spot: ~⅓ the price, can be preempted." : "On-demand: full price, not preempted.";
  $("meta-label").textContent = row.label || "";
  metaEl.textContent = `· ${row.region || ""} · up ${upTime(row.ageSeconds)}`;
  if (row.ip) {
    ipEl.textContent = `IP ${row.ip}`;
    $("ip-row").classList.remove("hidden");
  } else {
    $("ip-row").classList.add("hidden");
  }
}

// ---------- render: per-GPU table ----------
function renderTable() {
  if (Number(row && row.gpus) === 0) return;   // no GPUs: the table is hidden (see applyCPUOnly)
  if (gpuError) {   // the util/dash rows would pass a dead box off as idle
    tableWrap.innerHTML = `<div class="reading"><span class="u-red">GPUs not responding — nvidia-smi: ${esc(gpuError)}</span></div>`;
    return;
  }
  const gs = stats();
  if (!gs.length) {
    tableWrap.innerHTML = `<div class="reading">Reading GPUs over SSH…</div>`;
    return;
  }
  const head =
    `<div class="th">GPU</div><div class="th">UTIL</div><div class="th">PWR</div>` +
    `<div class="th">TEMP</div><div class="th">MEM</div>`;
  const rows = gs.map((g) => {
    const util = g.util != null ? `${Math.round(g.util)}%` : "—";
    const pwr = g.powerW != null ? `${Math.round(g.powerW)}W` : "—";
    const temp = g.tempC != null ? `${Math.round(g.tempC)}°` : "—";
    const mem = (g.memGb != null && g.memTotalGb != null)
      ? `${Math.round(g.memGb)}/${Math.ceil(g.memTotalGb)}G` : "—";
    const uCls = utilTint(g.util, "muted");
    return (
      `<div class="td gpu">#${esc(g.id)}</div>` +
      `<div class="td ${uCls}">${esc(util)}</div>` +
      `<div class="td ${g.powerW != null ? "" : "muted"}">${esc(pwr)}</div>` +
      `<div class="td ${g.tempC != null ? "" : "muted"}">${esc(temp)}</div>` +
      `<div class="td ${mem !== "—" ? "" : "muted"}">${esc(mem)}</div>`
    );
  }).join("");
  tableWrap.innerHTML = `<div class="table">${head}${rows}</div>`;
}

// ---------- render: CPU / RAM / disk gauges ----------
// CPU: busy is good on a paid box, so it reuses the util tint (red when idle). RAM and disk run
// the other way — filling up is the warning. Both return one of the u-* classes, whose color the
// bar picks up through currentColor.
function fillClass(frac) {
  return frac >= 0.9 ? "u-red" : (frac >= 0.75 ? "u-amber" : "u-green");
}

// One bar row: label, bar filled to `frac`, the reading, then a grey detail.
function gauge(label, frac, value, sub, cls) {
  const w = Math.round(Math.min(Math.max(frac || 0, 0), 1) * 100);
  return (
    `<div class="gauge">` +
    `<span class="g-label">${esc(label)}</span>` +
    `<span class="bar"><i class="${cls}" style="width:${w}%"></i></span>` +
    `<span class="g-val">${esc(value)}</span>` +
    (sub ? `<span class="g-sub">${esc(sub)}</span>` : "") +
    `</div>`
  );
}

function renderGauges() {
  // As MachineDetailView: the placeholder until a probe returns a reading, then a CPU row always ("—"
  // when the box gave none).
  if (!sys) {
    gaugesEl.innerHTML = `<div class="reading">Reading the machine over SSH…</div>`;
    return;
  }
  const rows = [];
  const sub = (sys.load1 != null && sys.cores != null)
    ? `load ${sys.load1.toFixed(1)} / ${Math.round(sys.cores)} cores` : null;
  rows.push(gauge("CPU", (sys.cpuPct || 0) / 100, sys.cpuPct != null ? `${Math.round(sys.cpuPct)}%` : "—", sub, utilTint(sys.cpuPct)));
  if (sys.memUsedGb != null && sys.memTotalGb > 0) {
    const f = sys.memUsedGb / sys.memTotalGb;
    rows.push(gauge("RAM", f, `${Math.round(sys.memUsedGb)}/${Math.round(sys.memTotalGb)} GB`,
                    `${Math.round(f * 100)}%`, fillClass(f)));
  }
  if (sys.diskUsedGb != null && sys.diskTotalGb > 0) {
    const f = sys.diskUsedGb / sys.diskTotalGb;
    rows.push(gauge("Disk", f, `${Math.round(sys.diskUsedGb)}/${Math.round(sys.diskTotalGb)} GB`,
                    `${Math.round(f * 100)}%`, fillClass(f)));
  }
  gaugesEl.innerHTML = rows.join("");
}

// ---------- gpu_detail (SSH; ~5-8s) ----------
let detailReq = 0;
async function loadDetail() {
  const my = ++detailReq;
  let res = null;
  try {
    res = await invoke("gpu_detail", { project: row.project, zone: row.zone, name: row.name, instanceId: row.id });
  } catch (_) { res = null; }
  if (my !== detailReq) return;
  // A failed or timed-out probe keeps the last good reading, as the Mac app's refreshDetail.
  if (res && Array.isArray(res.gpus) && res.gpus.length) detailGpus = res.gpus;
  if (res && res.sys) sys = res.sys;
  if (res && res.sys) gpuError = res.gpuError || null;   // a failed SSH keeps the last verdict
  renderTable();
  renderGauges();
}

// ---------- gpu_history + chart ----------
let historyReq = 0;
async function loadHistory() {
  if ($("sec-gpus").classList.contains("hidden")) return;   // collapsed: nothing to draw (expanding loads it)
  const my = ++historyReq;
  historyLoading = true;
  drawChart();
  const secs = rangeVal === "max" ? Math.max(Number(row.ageSeconds) || 0, 600) : Number(rangeVal);
  let res = {};
  try {
    res = await invoke("gpu_history", {
      project: row.project, instanceId: row.id, metric: METRICS[metric].ipc, seconds: secs,
    });
  } catch (_) { res = {}; }
  if (my !== historyReq) return;
  history = res && typeof res === "object" ? res : {};
  historyLoading = false;
  drawChart();
}

function drawChart() {
  if (!canvas.clientWidth) return;   // GPUS section collapsed — nothing to draw into
  const { ctx, w, h } = sizeCanvas(canvas);
  ctx.clearRect(0, 0, w, h);

  // flatten series
  const series = Object.entries(history)
    .map(([id, seq]) => [id, (Array.isArray(seq) ? seq : []).slice().sort((a, b) => a.t - b.t)])
    .filter(([, seq]) => seq.length > 0);

  if (!series.length) {
    // Cloud Monitoring only records GPU history for full 8-GPU A3 nodes, and nothing at all for
    // CPU/RAM; explain which case the empty chart is.
    const mt = row.machineType || "";
    const has = /^a3-.*-8g$/.test(mt);
    chartEmpty.textContent = historyLoading ? "loading…"
      : METRICS[metric].local ? "CPU/RAM have no GCP series — sampled locally since launch (fills over time)"
      : has ? "no data for this range"
      : "GCP records GPU history only for 8-GPU H100/H200 — sampling live (fills over time)";
    chartEmpty.classList.remove("hidden");
    return;
  }
  chartEmpty.classList.add("hidden");

  // domains
  let tmin = Infinity, tmax = -Infinity, vmin = Infinity, vmax = -Infinity;
  for (const [, seq] of series) {
    for (const p of seq) {
      if (p.t < tmin) tmin = p.t;
      if (p.t > tmax) tmax = p.t;
      if (p.v < vmin) vmin = p.v;
      if (p.v > vmax) vmax = p.v;
    }
  }
  let vlo, vhi;
  if (METRICS[metric].pct) { vlo = 0; vhi = 100; }
  else if (vmax === vmin) { vlo = vmin - 1; vhi = vmax + 1; }
  else { const pad = (vmax - vmin) * 0.08; vlo = vmin - pad; vhi = vmax + pad; }

  const padL = 6, padR = 6, padT = 8, padB = 8;
  const plotW = w - padL - padR, plotH = h - padT - padB;
  const spanT = tmax - tmin || 1;
  const spanV = vhi - vlo || 1;
  const X = (t) => padL + ((t - tmin) / spanT) * plotW;
  const Y = (v) => padT + (1 - (v - vlo) / spanV) * plotH;

  // faint horizontal gridlines
  ctx.strokeStyle = "rgba(255,255,255,0.05)";
  ctx.lineWidth = 1;
  for (let i = 1; i <= 2; i++) {
    const gy = padT + (plotH * i) / 3;
    ctx.beginPath();
    ctx.moveTo(padL, gy);
    ctx.lineTo(w - padR, gy);
    ctx.stroke();
  }

  // one line per GPU
  ctx.lineWidth = 1.5;
  ctx.lineJoin = "round";
  ctx.lineCap = "round";
  for (const [id, seq] of series) {
    ctx.strokeStyle = gpuColor(id);
    ctx.beginPath();
    seq.forEach((p, i) => {
      const x = X(p.t), y = Y(p.v);
      if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
    });
    ctx.stroke();
  }
}

// ---------- note ----------
async function loadNote() {
  let t = "";
  try { t = await invoke("get_note", { name: row.name }); } catch (_) { t = ""; }
  noteEl.value = t || "";
  noteLoaded = true;
}
function saveNote() {
  if (row && noteLoaded) invoke("set_note", { name: row.name, text: noteEl.value }).catch(() => {});
}

// ---------- watch list ----------
// Show "Unwatch" only if this box is on the watch list (matched an IP/name entry). Removing those
// entries stops it showing on the widget — unless it also matches your name filter, which is fine.
let watchEntries = [];
async function refreshWatchButton() {
  try { watchEntries = await invoke("watch_match", { name: row.name, ip: row.ip || "" }); } catch (_) { watchEntries = []; }
  $("unwatch").classList.toggle("hidden", !watchEntries.length);
}
async function unwatch() {
  for (const e of watchEntries) { try { await invoke("remove_watch", { entry: e }); } catch (_) {} }
  watchEntries = [];
  $("unwatch").classList.add("hidden");
}

// ---------- action buttons ----------
async function sshCommand() {
  try { return await invoke("ssh_command", { name: row.name, zone: row.zone, project: row.project }); }
  catch (_) { return ""; }
}
async function copySsh(e) {
  const btn = e.currentTarget; // gone once the await returns
  copyField(await sshCommand(), btn);
}
async function openSsh(e) {
  const btn = e.currentTarget; // gone once the await returns
  // Rust builds the line from the box's name, zone and project (each checked against GCE's grammar); a box
  // it refuses gets its command copied instead (as MachineDetailView's Open).
  let opened = true;
  try { opened = await invoke("open_terminal_ssh", { name: row.name, zone: row.zone, project: row.project }); } catch (_) {}
  if (!opened) copyField(await sshCommand(), btn);
}
// "Are you sure?" in the native <dialog> (the webview has no window.confirm): Cancel and Escape
// dismiss it, Close machine deletes the box.
function closeMachine() {
  $("confirm-title").textContent = `Close ${row.name}?`;
  $("confirm").showModal();
}
function confirmClose() {
  invoke("close_machine", { name: row.name, zone: row.zone, project: row.project }).catch(() => {});
  closeDetail();
}
// Escape and Close machine save the note first: they may beat its blur.
function closeDetail() { saveNote(); closeWindow(); }

// ---------- collapsible sections ----------
function wireSections() {
  document.querySelectorAll(".sec-head").forEach((head) => {
    head.onclick = () => {
      const body = $(`sec-${head.dataset.sec}`);
      const open = body.classList.toggle("hidden");   // returns true once HIDDEN
      head.classList.toggle("collapsed", open);
      // The chart skips its loads while hidden (no width to draw into), so expanding loads it.
      if (head.dataset.sec === "gpus" && !open) requestAnimationFrame(loadHistory);
    };
  });
}

// ---------- wiring ----------
function wire() {
  metricSeg.querySelectorAll("button").forEach((b) => {
    b.onclick = () => {
      metric = b.dataset.metric;
      metricSeg.querySelectorAll("button").forEach((x) => x.classList.toggle("active", x === b));
      loadHistory();
    };
  });
  rangeSel.onchange = () => { rangeVal = rangeSel.value; loadHistory(); };

  noteEl.onblur = saveNote;
  noteEl.onkeydown = (e) => { if (e.key === "Enter") { saveNote(); noteEl.blur(); } };
  // A pause in typing saves too: the title bar's close runs no JS, so no blur may come.
  let noteT = null;
  noteEl.oninput = () => { clearTimeout(noteT); noteT = setTimeout(saveNote, 400); };

  $("copy-ssh").onclick = copySsh;
  $("open").onclick = openSsh;
  $("close-machine").onclick = closeMachine;
  $("confirm-close").onclick = confirmClose;

  $("copy-name").onclick = (e) => copyField(row && row.name, e.currentTarget);
  $("copy-ip").onclick = (e) => copyField(row && row.ip, e.currentTarget);
  $("unwatch").onclick = unwatch;

  closeOnEscape(() => { if (!$("confirm").open) closeDetail(); });   // an open dialog takes its own Escape
  window.addEventListener("resize", drawChart);
}

// No accelerator: hide every GPU-shaped control (a GCE guest exposes no temperature or power either).
function applyCPUOnly() {
  if (Number(row && row.gpus) > 0) return;
  const head = $("sec-gpus").parentElement.querySelector(".sec-head");
  head.innerHTML = `<span class="chev">▾</span>HISTORY`;   // same button, so its handler survives
  head.title = "Show or hide history";
  tableWrap.classList.add("hidden");
  for (const key of ["util", "power", "temp"]) {
    const b = metricSeg.querySelector(`[data-metric="${key}"]`);
    if (b) b.classList.add("hidden");
  }
  metric = "cpu";
  metricSeg.querySelectorAll("button").forEach((x) =>
    x.classList.toggle("active", x.dataset.metric === "cpu"));
}

// ---------- boot ----------
async function main() {
  wire();
  wireSections();
  try { row = await invoke("get_detail_box"); } catch (_) { row = null; }
  if (!row) { closeWindow(); return; }
  applyCPUOnly();

  renderHeader();
  refreshWatchButton();
  sys = row.sys || null;   // the last background probe's (open_detail), so CPU/RAM show at once
  renderTable();       // seed from row.gpuStats
  renderGauges();      // else "Reading the machine over SSH…" until the probe lands
  loadNote();

  loadDetail();        // fills mem + sys
  loadHistory();       // draws the chart for util/1h

  // The live row, by project, zone and name (MachineDetailView.row; a same-named box in another zone
  // is another box), from every poll's snapshot: a spot box preempted and rebuilt comes back with a
  // new id, machine type, IP and rate.
  listen("snapshot", (e) => {
    const live = [...(e.payload.rows || []), ...(e.payload.allRows || [])].find((r) => boxKey(r) === boxKey(row));
    if (live) { row = live; renderHeader(); }
  });
  // The SSH probe and the history, every 30s.
  setInterval(() => { loadDetail(); loadHistory(); }, 30000);
}

main();
