// GCPilot — Team GPU usage window. Ports TeamView.swift: every running org box grouped by user,
// with per-machine utilization (the user's utilStat, as TeamView) and $/hr. Read-only.

let utilStat = "average";

// ---------- $/hr, whole-dollar (matches Int(_.rounded())) ----------
const dollarHr = (v) => "$" + Math.round(Number(v) || 0) + "/hr";

// ---------- name middle-truncation (.truncationMode(.middle)) ----------
// A pinned tail + an ellipsized head reproduces the middle "…" via CSS flex.
function nameHTML(name) {
  const n = String(name);
  const tail = n.length > 8 ? 6 : 0;
  const head = tail ? n.slice(0, n.length - tail) : n;
  const end = tail ? n.slice(n.length - tail) : "";
  return `<span class="name"><span class="nhead">${esc(head)}</span><span class="ntail">${esc(end)}</span></span>`;
}

const win = $("win");

// ---------- grouping (matches TeamView.groups) ----------
// allRows by their user (Row.user, windows::user_of, as the leaderboard credits them); rows within a
// group by hr desc; groups by total hr desc.
function groupsOf(allRows) {
  const by = new Map();
  for (const r of allRows) {
    if (!by.has(r.user)) by.set(r.user, []);
    by.get(r.user).push(r);
  }
  return [...by.entries()]
    .map(([user, rows]) => ({
      user,
      rows: rows.slice().sort((a, b) => b.hr - a.hr),
      hr: rows.reduce((s, r) => s + (Number(r.hr) || 0), 0),
    }))
    .sort((a, b) => b.hr - a.hr);
}

// ---------- render ----------
function render(snap) {
  const all = Array.isArray(snap && snap.allRows) ? snap.allRows : [];
  const totalGpus = all.reduce((s, r) => s + (Number(r.gpus) || 0), 0);
  const totalHr = all.reduce((s, r) => s + (Number(r.hr) || 0), 0);

  const summary =
    `<div class="summary">${all.length} boxes · ${totalGpus} GPUs · ${esc(dollarHr(totalHr))}</div>`;

  const groups = groupsOf(all).map((g) => {
    const rows = g.rows.map((r) => {
      const u = reduceUtil(r.gpuStats, utilStat);
      const util = u == null ? "·" : `${Math.round(u)}%`;
      return (
        `<div class="row">` +
          nameHTML(r.name) +
          `<span class="spacer"></span>` +
          `<span class="label">${esc(r.label || "")}</span>` +
          `<span class="util ${utilTint(u, "u-null")}">${esc(util)}</span>` +
          `<span class="rate">${esc(dollarHr(r.hr))}</span>` +
        `</div>`
      );
    }).join("");
    return (
      `<div class="group">` +
        `<div class="ghead">` +
          `<span class="guser">${esc(g.user)}</span>` +
          `<span class="grate">${esc(dollarHr(g.hr))}</span>` +
        `</div>` +
        rows +
      `</div>`
    );
  }).join("");

  win.innerHTML = summary + groups;
}

// ---------- boot ----------
// The snapshot now, then every one the poll loop emits (as usage-plot.js), the utilStat whenever
// Settings change it.
let last = null;
async function readStat() {
  try { utilStat = (await invoke("boot_info")).utilStat || "average"; } catch (_) {}
}
async function main() {
  closeOnEscape();
  await readStat();
  listen("snapshot", (e) => render((last = e.payload)));
  listen("settings_changed", async () => { await readStat(); if (last) render(last); });
  try { render((last = await invoke("get_snapshot"))); } catch (_) {}
}

main();
