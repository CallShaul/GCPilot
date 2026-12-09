// GCPilot — what Add machine and Create price alert share (AddMachineView / PriceAlertView): the
// Type / Count / Pricing / Area / Environment / Boot disk controls and the per-region price and
// availability table. The page defines renderPrices() (its rows), onFormChange(what) (its part of a
// change) and onPricesLoaded(), which run here.

// ---------- state ----------
let gpus = [];             // provision_gpus: [{ name, isCpu, counts, vramGb, machineTypes }]
let gpu = "H100";
let count = 8;
let prov = "spot";         // spot | on-demand
let scope = "All areas";   // an Area (Provision.Scope raw value), e.g. "All areas", "Europe"
let bootGb = 100;          // replaced by the settings' provisionBootDiskGB in loadProfiles
let prices = [];           // [{ region, hr }], cheapest first, unpriced last (lib.rs quote)
let pricing = false;
let avail = {};            // region -> { obtainability, preemptionRate, estUptimeHrs, quotaLimit, quotaUsage }
let availLoading = false;

const gpuSel = $("gpu"), countSeg = $("count-seg"), pricingSeg = $("pricing-seg"), priceBlock = $("price-block"),
      priceList = $("price-list"), priceLoading = $("price-loading"), priceMode = $("price-mode"),
      countLabel = $("count-label");

// Availability streams in one region at a time (avail_row events, tagged with a token) so the
// table fills as data lands instead of waiting for the slowest call. Stale tokens are ignored.
let availToken = 0;
listen("avail_row", (e) => {
  const p = e.payload;
  if (!p || p.token !== availToken || !p.row) return;
  avail[p.row.region] = p.row;
  renderPrices();
});

const spec = () => gpus.find((g) => g.name === gpu) || null;
// The real minimum: every region at it is "cheapest".
const cheapestHr = () => Math.min(...prices.filter((p) => p.hr != null).map((p) => p.hr));

// Type-dropdown label: GPUs show per-GPU VRAM; CPU families show their vCPU + RAM ranges (the exact
// size is the vCPU count picked below, RAM = vCPU × 4, or × 8 for highmem).
function typeLabel(g) {
  if (g.isCpu && Array.isArray(g.counts) && g.counts.length) {
    const lo = g.counts[0], hi = g.counts[g.counts.length - 1];
    const per = g.name.includes("highmem") ? 8 : 4;
    return `${g.name} · ${lo}–${hi} vCPU · ${lo * per}–${hi * per} GB RAM`;
  }
  // a4x is Arm64 (gcloud compute machine-types describe): an x86_64 boot image can't start it.
  return (g.vramGb > 0 ? `${g.name} · ${g.vramGb}GB` : g.name) + (g.name === "GB200" ? " · needs an arm64 image" : "");
}

function renderTypeOptions() {
  gpuSel.innerHTML = gpus.map((g) => `<option value="${esc(g.name)}"${g.name === gpu ? " selected" : ""}>${esc(typeLabel(g))}</option>`).join("");
}

function renderCounts() {
  const s = spec();
  countSeg.innerHTML = (s ? s.counts : []).map((c) => `<button type="button" data-count="${c}" class="${c === count ? "active" : ""}">${c}</button>`).join("");
  countSeg.querySelectorAll("button").forEach((b) => {
    b.onclick = () => { count = Number(b.dataset.count); changed("count"); };
  });
}

// A new Type keeps the count when it offers it, else takes its largest.
function setGpu(v) {
  gpu = v;
  const s = spec();
  if (s && !s.counts.includes(count)) count = s.counts[s.counts.length - 1];
}

// After any change — what = "gpu" | "count" | "prov" | "scope" | "profile": the shared parts redraw,
// the page does its own, then the prices reload.
function changed(what) {
  // The last selection's rows, or its answer still in flight, must not stand in: a create walks them.
  prices = []; avail = {}; pricing = true; priceReq++;
  const s = spec();
  countLabel.textContent = s && s.isCpu ? "vCPUs" : "Count";
  priceMode.textContent = prov;
  pricingSeg.querySelectorAll("button").forEach((x) => x.classList.toggle("active", x.dataset.prov === prov));
  renderCounts();
  renderPrices();
  onFormChange(what);
  schedulePrices();
}

// ---------- price by region ----------
function syncPriceBlock() {
  priceBlock.classList.toggle("hidden", !(pricing || prices.length > 0));
  priceLoading.classList.toggle("hidden", !pricing);
}

// Rank regions by "best": highest obtainability, lowest preemption (score = avail − preempt), then
// cheaper. Regions with no availability data yet score −Infinity, so they keep the price order. Also
// the order a create with no pinned region walks.
function rankRegions(prices, avail) {
  const score = (r) => (avail[r] && avail[r].obtainability != null ? avail[r].obtainability - (avail[r].preemptionRate ?? 0) : -Infinity);
  return prices.slice().sort((x, y) => (score(y.region) - score(x.region)) || ((x.hr ?? Infinity) - (y.hr ?? Infinity)));
}

// Availability cells from GCP's advice API: the obtainability % (chance of getting the box) and the
// 30-day mean spot preemption %, colored green/amber/red; "…" while loading, "—" when unknown.
function availCell(region) {
  const a = avail[region];
  if (!a || a.obtainability == null) return `<span class="pmeta dim">${availLoading ? "…" : "—"}</span>`;
  const pct = Math.round(a.obtainability * 100);
  const cls = a.obtainability >= 0.7 ? "green" : a.obtainability >= 0.3 ? "amber" : "red";
  const up = a.estUptimeHrs != null && a.estUptimeHrs > 0 ? ` · ~${a.estUptimeHrs >= 1 ? Math.round(a.estUptimeHrs) + "h" : Math.round(a.estUptimeHrs * 60) + "m"} est. uptime` : "";
  return `<span class="pmeta ${cls}" title="Chance GCP can create this box right now${up}">◍ ${pct}%</span>`;
}
function preemptCell(region) {
  const a = avail[region];
  if (!a || a.preemptionRate == null) return `<span class="pmeta dim">${availLoading ? "…" : "—"}</span>`;
  const pct = Math.round(a.preemptionRate * 100);
  const cls = a.preemptionRate <= 0.15 ? "green" : a.preemptionRate <= 0.4 ? "amber" : "red";
  return `<span class="pmeta ${cls}" title="Mean daily spot preemption rate over the last 30 days">⚡ ${pct}%</span>`;
}
const priceText = (item) => (item.hr == null ? "—" : `$${Number(item.hr).toFixed(2)}/hr`);
const priceClass = (item, cheap) => (item.hr == null ? "dim" : cheap ? "green" : "fg");
// A Nebius row's mean spot price over the last 7 days, in place of GCP's availability cells (a GCP row has none).
const avgText = (item) => (item.avg == null ? "" : `<span class="pmeta dim" title="Mean of the last 7 days' hourly spot prices">7d avg $${Number(item.avg).toFixed(2)}</span>`);

// Prices first (fast), then availability (1-2 gcloud calls per region, streamed): one request id, so
// a stale response can't overwrite a newer one.
let priceReq = 0, priceTimer = null;
function schedulePrices() { clearTimeout(priceTimer); priceTimer = setTimeout(loadPrices, 220); }
async function loadPrices() {
  const my = ++priceReq;
  pricing = true; syncPriceBlock();
  let res = [];
  try { res = await invoke("region_prices", { gpu, count, provisioning: prov, scope }); } catch (_) { res = []; }
  if (my !== priceReq) return;
  prices = Array.isArray(res) ? res : [];
  pricing = false;   // renderPrices hides "pricing…"
  onPricesLoaded();
  renderPrices();
  loadAvailability(my);
}
async function loadAvailability(reqId) {
  const regions = prices.map((p) => p.region);
  if (!regions.length) return;
  availToken = reqId;               // rows for older tokens are ignored by the listener
  avail = {}; availLoading = true; renderPrices();
  // Rows arrive via avail_row events (merged above); this resolves when they're all in.
  try { await invoke("region_availability", { gpu, count, provisioning: prov, regions, token: reqId }); } catch (_) {}
  if (reqId !== priceReq) return;   // a newer price load superseded us
  availLoading = false;
  renderPrices();
}

// ---------- boot disk + environment ----------
// A typed size is honored exactly; the ± buttons step it by 20 GB, as the Swift Stepper.
function setBoot(v) {
  bootGb = Math.max(20, Math.min(4000, Math.round(Number(v) || 0)));
  $("boot").value = String(bootGb);
}

// The provisioning-environment (profile) picker, shown with two or more profiles; also the settings'
// boot-disk default.
async function loadProfiles() {
  const label = $("profile-label"), sel = $("profile");
  let info = null;
  try { info = await invoke("provision_profiles"); } catch (_) {}
  if (info && info.bootGb) setBoot(info.bootGb);
  const names = info && Array.isArray(info.names) ? info.names : [];
  if (names.length < 2) return;   // nothing to toggle: the picker stays hidden
  sel.innerHTML = names.map((n) => `<option value="${esc(n)}"${n === info.active ? " selected" : ""}>${esc(n)}</option>`).join("");
  $("profile-wrap").style.display = ""; label.style.display = "";
  sel.title = label.title = "Which provisioning profile (project, image, service account, startup script, metadata) to build from.";
  sel.onchange = async () => {
    try { await invoke("set_provision_profile", { name: sel.value }); } catch (_) {}
    changed("profile");   // project/SA/image → capacity, prices and the name all depend on it
  };
}

// ---------- wiring + boot ----------
gpuSel.onchange = () => { setGpu(gpuSel.value); changed("gpu"); };
$("area").onchange = (e) => { scope = e.target.value; changed("scope"); };
pricingSeg.querySelectorAll("button").forEach((b) => { b.onclick = () => { prov = b.dataset.prov; changed("prov"); }; });
$("boot-dec").onclick = () => setBoot(bootGb - 20);
$("boot-inc").onclick = () => setBoot(bootGb + 20);
$("boot").onchange = () => setBoot($("boot").value);
closeOnEscape();

// The catalog and the profiles, then the first prices.
async function bootForm() {
  try { const g = await invoke("provision_gpus"); if (Array.isArray(g) && g.length) gpus = g; } catch (_) {}
  await loadProfiles();
  if (!gpus.some((x) => x.name === gpu)) gpu = gpus[0]?.name ?? gpu;
  renderTypeOptions();
  setGpu(gpu);
  changed("gpu");
}
