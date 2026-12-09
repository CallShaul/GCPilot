// GCPilot — Commitment Advisor window. Ports AdvisorView.swift. Advisory only,
// never purchases.
const r = (x) => Math.round(Number(x) || 0);

// ---------- refs ----------
const riskEl = $("risk"), riskWordEl = $("risk-word"), warnEl = $("warn"), reportEl = $("report");

// ---------- state ----------
let report = null;   // last AdvisorReport, kept across re-runs
let loading = false;
let floorPct = 7;


// ---------- helpers ----------
function riskWord(p) { return p <= 8 ? "conservative" : p <= 18 ? "balanced" : "aggressive"; }

function liability() {
  const recs = report && report.recs ? report.recs : [];
  return recs.reduce((a, x) => a + (Number(x.worstCaseLiability) || 0), 0);
}

// ---------- render ----------
function renderWarn() {
  warnEl.textContent = "⚠︎ Commitments cannot be cancelled — you owe the full term "
    + "even at zero usage. Worst-case term liability across these recs: $" + r(liability());
}

function card(rec) {
  const none = rec.recommend === "none";
  const savings = Number(rec.monthlySavings) || 0;
  const wc = Number(rec.worstCaseLiability) || 0;
  return `<div class="rec">
      <div class="rec-head">
        <span class="rec-title">${esc(rec.gpu)} · ${esc(rec.region)}</span>
        <span class="cap ${none ? "gray" : "green"}">${esc(rec.workload)}</span>
      </div>
      <div class="rec-line">
        <span class="rec-rec">${none ? "→ keep on spot (no CUD)" : "→ " + esc(rec.recommend)}</span>
        ${savings > 0 ? `<span class="rec-save">save ~$${r(savings)}/mo</span>` : ""}
      </div>
      ${wc > 0 ? `<div class="rec-liab">floor ${r(rec.onDemandFloorGpus)} GPU · worst-case liability $${r(wc)} · confidence ${esc(rec.confidence)}</div>` : ""}
      <div class="rec-rationale">${esc(rec.rationale)}</div>
    </div>`;
}

function render() {
  renderWarn();
  riskWordEl.textContent = riskWord(floorPct);

  if (loading) {
    reportEl.innerHTML = `<div class="muted">analyzing usage history…</div>`;
    return;
  }
  if (!report) {
    reportEl.innerHTML = `<div class="muted">Couldn't build a report (needs usage history / gcloud access).</div>`;
    return;
  }

  const recs = Array.isArray(report.recs) ? report.recs : [];
  let html = `<div class="total">Total est. monthly savings: $${r(report.totalMonthlySavings)}</div>`;
  html += recs.map(card).join("");
  if (recs.length === 0) {
    html += `<div class="muted">No commitment opportunities — your usage is bursty/spot, which CUDs don't help.</div>`;
  }
  const caveats = Array.isArray(report.caveats) ? report.caveats : [];
  if (caveats.length) {
    html += `<ul class="caveats">${caveats.map((c) => `<li>${esc(c)}</li>`).join("")}</ul>`;
  }
  html += `<a class="cud-link" id="cud-link" href="#">Open Committed Use Discounts in GCP Console →</a>`;
  reportEl.innerHTML = html;

  const link = $("cud-link");
  if (link) link.onclick = openConsole;
}

// The browser is opened by Rust (open_cud_console holds the same fixed URL): the webview has no
// opener plugin.
function openConsole(e) {
  if (e) e.preventDefault();
  invoke("open_cud_console").catch(() => {});
}

// ---------- advisor IPC ----------
let req = 0;
async function runAdvisor() {
  const my = ++req;
  loading = true; render();
  let res = null;
  try { res = await invoke("advisor", { lookbackDays: 60, floorPct }); } catch (_) { res = null; }
  if (my !== req) return;               // a newer run superseded this one
  report = res;
  loading = false;
  render();
}

// ---------- boot ----------
async function main() {
  riskEl.value = String(floorPct);
  riskWordEl.textContent = riskWord(floorPct);

  // live label while dragging; re-run the advisor on release (its audit history is cached, so a
  // re-run only recomputes the floor)
  riskEl.oninput = () => { floorPct = Number(riskEl.value); riskWordEl.textContent = riskWord(floorPct); };
  riskEl.onchange = () => { floorPct = Number(riskEl.value); runAdvisor(); };

  closeOnEscape();

  render();
  runAdvisor();   // advisor({ lookbackDays: 60, floorPct: 7 })
}

main();
