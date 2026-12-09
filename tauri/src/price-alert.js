// GCPilot — Create-price-alert window. Ports PriceAlertView.swift: the shared form and a read-only
// price table (provision-form.js), but instead of provisioning it saves a watch: notify (or
// auto-create) when an obtainable region drops to ≤ a target $/hr — or one on my own boxes.

let suggested = "";   // the target last filled in from prices; a typed one differs (PriceAlertView's)

const targetEl = $("target"), hintEl = $("pa-hint"), createBtn = $("create");

// The first cheapest region, for the hint and the suggested target.
const cheapest = () => prices.reduce((m, p) => (p.hr != null && (m == null || p.hr < m.hr) ? p : m), null);
const valid = () => Number(targetEl.value) > 0;

function onFormChange() { updateDerived(); }
function onPricesLoaded() {
  // Re-suggest on every price load (a switch to on-demand must not keep spot's target) until typed over.
  const c = cheapest();
  if (c && (!targetEl.value || targetEl.value === suggested)) targetEl.value = suggested = Number(c.hr).toFixed(2);
  updateDerived();
}

function updateDerived() {
  createBtn.disabled = !valid();
  const c = cheapest();
  hintEl.textContent = (c ? `Cheapest right now: $${Number(c.hr).toFixed(2)}/hr in ${c.region}. ` : "")
    + "The alert fires when any region in the chosen area is obtainable at or below your target.";
}

function renderPrices() {
  syncPriceBlock();
  const min = cheapestHr();
  priceList.innerHTML = rankRegions(prices, avail).map((item) => {
    const isCheap = item.hr != null && item.hr === min;
    return `<div class="prow" data-region="${esc(item.region)}">
        <span class="pregion">${esc(item.region)}${isCheap ? ` <span class="cheapest">cheapest</span>` : ""}</span>
        ${avgText(item) || `<span class="c-avail">${availCell(item.region)}</span>
        <span class="c-preempt">${preemptCell(item.region)}</span>`}
        <span class="pprice ${priceClass(item, isCheap)}">${esc(priceText(item))}</span>
      </div>`;
  }).join("");
}

function currentAction() { return document.querySelector('input[name="action"]:checked')?.value || "notify"; }
function syncBootVisibility() {
  const show = currentAction() === "create";
  $("boot-label").style.display = show ? "" : "none";
  $("boot-row").style.display = show ? "" : "none";
}

async function createAlert() {
  if (!valid()) return;
  try {
    await invoke("create_alert", { gpu, count, provisioning: prov, scope, targetPrice: Number(targetEl.value), action: currentAction(), bootGb });
  } catch (_) {}
  closeWindow();
}
// "Watch my hardware" — a cheaper-than-mine alert (independent of the Type/Count/Pricing above,
// which describe the target-price alert). Uses the chosen Area for which regions to check.
async function createCheaperAlert() {
  const margin = Math.max(0, Number($("margin").value) || 0);
  const swap = $("swap").checked;
  try {
    await invoke("create_cheaper_alert", { scope, margin, swap, bootGb });
  } catch (_) {}
  closeWindow();
}

function main() {
  targetEl.oninput = updateDerived;
  document.querySelectorAll('input[name="action"]').forEach((r) => { r.onchange = syncBootVisibility; });
  syncBootVisibility();
  $("cancel").onclick = closeWindow;
  createBtn.onclick = createAlert;
  $("create-cheaper").onclick = createCheaperAlert;
  // The cheaper watch only ever covers boxes the identifier owns: none while it is empty.
  invoke("boot_info").then((b) => { $("create-cheaper").disabled = !b.nameFilter; }).catch(() => {});
  bootForm();
}

main();
