// GCPilot — Add-machine window. Ports AddMachineView.swift: the shared form and price table
// (provision-form.js) plus this page's own parts: region pins, the quota column, the capacity
// line, the name, and create.

let runHours = 0;                  // "Run for" cap (--max-run-duration); 0 = no cap
let suffix = "";
let offered = [];                  // live capacity zones in the Area (informational)
let checking = false;
let selectedRegions = new Set();   // pinned regions; empty = walk the whole area
// The pinned regions in table order.
const pinnedRegions = () => rankRegions(prices, avail).map((p) => p.region).filter((r) => selectedRegions.has(r));

const suffixInput = $("suffix"), capacityEl = $("capacity"), priceCaption = $("price-caption"),
      nameEl = $("name-preview"), cpuNote = $("cpu-note"), descEl = $("desc"), createBtn = $("create");

const valid = () => suffix.trim().length > 0;

// This page's part of a form change (provision-form.js changed): pins, capacity and the name.
function onFormChange(what) {
  if (what === "gpu" || what === "profile") selectedRegions = new Set();
  if (what !== "prov") fetchOffered();   // offered zones are per machine type, Area and project
  if (what !== "prov" && what !== "scope") scheduleName();
  updateDerived();
}
function onPricesLoaded() {
  selectedRegions = new Set([...selectedRegions].filter((r) => prices.some((p) => p.region === r)));   // drop pins the new list lacks
}

// ---------- derived, non-focus UI ----------
function updateDerived() {
  const s = spec();
  descEl.textContent =
    prov === "spot"
      ? "SPOT — cheaper (~⅓ price), can be preempted (deleted, or stopped per Settings). Walks the chosen area(s) for capacity; this can take a while."
      : "ON-DEMAND — full price, won't be preempted.";
  if (s && s.isCpu) {
    const mt = (s.machineTypes || {})[count] || "";
    cpuNote.textContent = `${mt} · ${count} vCPU · ${count * (s.name.includes("highmem") ? 8 : 4)} GB RAM — no GPU`;
    cpuNote.classList.remove("hidden");
  }
  else cpuNote.classList.add("hidden");
  createBtn.disabled = !valid();
}

// ---------- capacity line ----------
function renderCapacity() {
  if (checking) { capacityEl.textContent = "checking availability…"; capacityEl.classList.remove("empty"); return; }
  const n = offered.length;
  capacityEl.textContent = `Offered in ${n} zone(s): ${offered.slice(0, 6).join(", ")}${n > 6 ? " …" : ""}`;
  capacityEl.classList.toggle("empty", n === 0);
}

let zoneReq = 0;
async function fetchOffered() {
  const my = ++zoneReq;
  checking = true; offered = []; renderCapacity();
  let z = [];
  try { z = await invoke("offered_zones", { gpu, count, scope }); } catch (_) { z = []; }
  if (my !== zoneReq) return;
  offered = Array.isArray(z) ? z : [];
  checking = false; renderCapacity();
}

// ---------- price table: pins + quota ----------
function renderPriceCaption() {
  const pins = pinnedRegions();
  // Several regions often quote the same price, and pinning one of them only throws away capacity
  // at no saving — hence All / Cheapest.
  priceCaption.innerHTML = `<a class="pick" data-pick="all">All</a> <a class="pick" data-pick="cheapest">Cheapest</a> ` + esc(pins.length
    ? `Targeting ${pins.join(", ")} — tries only ${pins.length === 1 ? "that region's" : "their"} zones.`
    : "Tap regions to target them; otherwise the box walks every GCP region below, in this order.");
  priceCaption.querySelectorAll(".pick").forEach((a) => {
    a.onclick = () => {
      const min = cheapestHr();
      selectedRegions = new Set(prices.filter((p) => a.dataset.pick === "all" || p.hr === min).map((p) => p.region));
      renderPrices();
    };
  });
}

// GPU quota left in this region for the current pricing model (spot and on-demand draw from
// separate quotas). "no quota" = a confirmed zero limit (creating here always fails, regardless of
// capacity); "N left" = headroom; "—" = quota couldn't be resolved for this GPU (not the same as 0).
function quotaCell(region) {
  const a = avail[region];
  if (!a || a.quotaLimit == null) return `<span class="pmeta dim">${availLoading ? "…" : "—"}</span>`;
  if (a.quotaLimit <= 0) return `<span class="pmeta red" title="Confirmed zero quota — creating here always fails">no quota</span>`;
  const left = Math.round(a.quotaLimit - (a.quotaUsage ?? 0));
  const cls = left > 0 ? "green" : "red";
  return `<span class="pmeta ${cls}" title="GPU quota in this region: ${Math.round(a.quotaUsage ?? 0)} used of ${Math.round(a.quotaLimit)}">${left} left</span>`;
}

function renderPrices() {
  syncPriceBlock();
  const min = cheapestHr();
  priceList.innerHTML = rankRegions(prices, avail).map((item) => {
    const cheapest = item.hr != null && item.hr === min;
    const picked = selectedRegions.has(item.region);
    return `<div class="prow${picked ? " picked" : ""}" data-region="${esc(item.region)}">
        <span class="dot${picked ? " on" : ""}"></span>
        <span class="pregion">${esc(item.region)}${cheapest ? ` <span class="cheapest">cheapest</span>` : ""}</span>
        ${avgText(item) || `<span class="c-avail">${availCell(item.region)}</span>
        <span class="c-preempt">${preemptCell(item.region)}</span>
        <span class="c-quota">${quotaCell(item.region)}</span>`}
        <span class="pprice ${priceClass(item, cheapest)}">${esc(priceText(item))}</span>
      </div>`;
  }).join("");
  priceList.querySelectorAll(".prow").forEach((el) => {
    el.onclick = () => {
      const r = el.dataset.region;
      if (!selectedRegions.delete(r)) selectedRegions.add(r);   // pin / unpin
      renderPrices();
    };
  });
  renderPriceCaption();
}

// ---------- name preview ----------
let nameReq = 0, nameTimer = null;
function scheduleName() { clearTimeout(nameTimer); nameTimer = setTimeout(loadName, 180); }
async function loadName() {
  const my = ++nameReq;
  let nm = "";
  try { nm = await invoke("machine_name", { gpu, count, suffix: suffix.trim() || "box" }); } catch (_) { nm = ""; }
  if (my === nameReq) nameEl.textContent = nm || "";
}

async function create() {
  if (!valid()) return;
  try {
    await invoke("create_machine", {
      // Nothing ticked: every region in the table's order (best availability, then cheapest), not
      // the zone table's, which is US first.
      gpu, count, scope, provisioning: prov, suffix: suffix.trim(), bootGb, runHours,
      // A Nebius region is tried only when ticked.
      regions: pinnedRegions().length ? pinnedRegions() : rankRegions(prices, avail).map((p) => p.region).filter((r) => !r.startsWith("nebius:")),
    });
  } catch (_) { /* Rust side surfaces failures via provision_status */ }
  closeWindow();
}

async function main() {
  $("run-hours").onchange = (e) => { runHours = Number(e.target.value) || 0; };
  suffixInput.oninput = () => { suffix = suffixInput.value; updateDerived(); scheduleName(); };
  suffixInput.onkeydown = (e) => { if (e.key === "Enter" && valid()) create(); };
  $("cancel").onclick = closeWindow;
  createBtn.onclick = create;
  await bootForm();
  suffixInput.focus();
}

main();
