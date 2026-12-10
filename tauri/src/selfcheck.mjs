// The frontend's logic with no Rust behind it: the order the Add-machine table shows regions in
// (also the order a create walks them) and the usage plot's steps. `node src/selfcheck.mjs`.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import vm from "node:vm";

// The pages' scripts touch window.__TAURI__ and the DOM as they load: an inert stand-in for both,
// which reads as 0 in arithmetic (the plot sizes its canvas).
const inert = new Proxy(function () {}, { get: (_, k) => (k === Symbol.toPrimitive ? () => 0 : inert), apply: () => inert, set: () => true });
const load = (...files) => {
  const page = vm.createContext({ window: inert, document: inert });
  for (const f of files) vm.runInContext(readFileSync(new URL(f, import.meta.url), "utf8"), page);
  return page;
};

const form = load("common.js", "provision-form.js");
const rank = (prices, avail) => form.rankRegions(prices, avail).map((p) => p.region);
const prices = [{ region: "a", hr: 1 }, { region: "b", hr: 2 }, { region: "c", hr: 3 }, { region: "d", hr: null }];
assert.deepEqual(rank(prices, {}), ["a", "b", "c", "d"], "no availability yet: the price order, unpriced last");
assert.deepEqual(rank(prices, { c: { obtainability: 0.9, preemptionRate: 0.1 }, b: { obtainability: 0.5 } }), ["c", "b", "a", "d"],
                 "scored regions first, best (obtainability − preemption) first, whatever the price");
assert.deepEqual(rank(prices, { b: { obtainability: 0.8 }, a: { obtainability: 0.8 } }), ["a", "b", "c", "d"], "a tie goes to the cheaper");
// A Nebius row shows its 7-day mean beside its name; a GCP row (avg null) shows nothing.
assert.match(vm.runInContext("avgText({ region: 'nebius:me-west1', hr: 24, avg: 16 })", form), /7d avg \$16\.00/);
assert.equal(vm.runInContext("avgText({ region: 'us-central1', hr: 2, avg: null })", form), "");

// 200 one-hour steps from t = 0: a box over half of step 5 reads half its rate there, and one running
// until now holds the last step to the right edge.
const plot = load("common.js", "usage-plot.js");
vm.runInContext(`Date.now = () => 720000e3; rangeHours = 200;
  intervals = [{ start: 18000, end: 19800, rate: 2, gpus: 1 }, { start: 718200, end: 720000, rate: 3, gpus: 1 }];`, plot);
assert.deepEqual(Array.from(plot.series(), (s) => s.v), Array.from({ length: 201 }, (_, i) => (i === 5 ? 1 : i >= 199 ? 1.5 : 0)),
                 "each step is its bucket's mean, and the last holds until now");
// The widget header: the title shrinks only while the row overflows, never below 70 %, and comes back.
const widget = load("common.js", "app.js");
const titleName = { style: { fontSize: "" } };
let rest = 200;   // px of the row that is not the title (dot, status, gaps, clock); the title is 141 px at 17 px
const header = { clientWidth: 348, querySelector: () => titleName,
                 get scrollWidth() { return rest + (141 * parseFloat(titleName.style.fontSize || "17")) / 17; } };
widget.document = { querySelector: () => header };
widget.getComputedStyle = (el) => ({ fontSize: el.style.fontSize || "17px" });
widget.fitTitle();
assert.equal(titleName.style.fontSize, "", "a row that fits keeps the title at its CSS size");
rest = 230; widget.fitTitle();
assert.equal(titleName.style.fontSize, "14px", "the largest half-pixel size that fits (230 + 141 × 14 / 17 = 346 ≤ 348)");
rest = 400; widget.fitTitle();
assert.equal(titleName.style.fontSize, "12px", "a row that never fits stops at 70 % (11.9 px), not below");
rest = 200; widget.fitTitle();
assert.equal(titleName.style.fontSize, "", "the full size comes back when the status gets short again");
// A closing mark is one box: its same-named twin in another zone stays a live row.
vm.runInContext(`boot = { ...boot, alertThreshold: 0 };
  closingSet = new Set([boxKey({ project: "p", zone: "us-east1-b", name: "a-h100-8g-x" })]);`, widget);
const twin = (zone) => widget.rowHtml({ name: "a-h100-8g-x", zone, project: "p", gpuStats: [], label: "8×H100", region: "r", ageSeconds: 60, hr: 1 }, 0);
assert.match(twin("us-east1-b"), /closing…/, "the box being closed reads closing");
assert.doesNotMatch(twin("us-west1-a"), /closing…/, "its twin in another zone does not");
// The data-transfer line: the same words as Transfer.swift's summary (its transferDemo holds the same text).
const part = (kind, gib, usd) => ({ kind, gib, usd });
const moved = widget.transferSummary({ month: "Dec", billing: "", validatedTo: 100, unread: [], unpriced: false,
  validated: [part("internet", 1024, 110.88), part("regions", 99, 0)], estimated: [part("internet", 50, 5.5), part("regions", 2, 0.05)] });
assert.equal(moved.line, "⇅ Transfer Dec: $110.88 validated + ~$5.55 estimated");
assert.ok(!moved.warn && moved.tip.includes("First it estimates") && moved.tip.includes("Then it validates"));
assert.ok(moved.tip.includes("  To the internet: 1,024.0 GiB · $110.88\n  Between regions: 99.0 GiB · $0.00"));
assert.ok(moved.tip.includes("Estimated, since then:\n  To the internet: 50.0 GiB · ~$5.50\n  Between regions: 2.0 GiB · ~$0.05"));
const unchecked = widget.transferSummary({ month: "Dec", billing: "off", validatedTo: null, unread: ["p"], unpriced: true,
  validated: [], estimated: [part("internet", 5, 0), part("regions", 0, 0)] });
assert.equal(unchecked.line, "⇅ Transfer Dec: ~$0.00+ estimated · not validated");
assert.ok(unchecked.warn && unchecked.tip.includes("Estimated, since the month began:\n  To the internet: 5.0 GiB · ~$0.00"));
assert.ok(unchecked.tip.includes("Counters not read in p"));
// A signed-out Nebius CLI (nebius.rs SIGN_IN_NEEDED, as client.rs names the project) makes the pill run its sign-in.
const pill = (pe) => widget.statusLine({ projectErrors: pe, rows: [] });
assert.equal(pill(["Nebius project p-1: Nebius sign-in needed — click the status pill to sign in"]).fix, "nebius_sign_in");
assert.equal(pill(["project q: HTTP 403"]).fix, null, "another failure offers no sign-in");
// Nebius alone, signed out: offline, and the click signs in to Nebius, never gcloud (client.rs live_once).
const down = (error) => widget.statusLine({ error, rows: [] });
assert.deepEqual([down("Nebius project p-1: Nebius sign-in needed — click the status pill to sign in")].map((l) => [l.text, l.fix]), [["OFFLINE", "nebius_sign_in"]]);
assert.equal(down("Nebius project p-1: permission denied").fix, null, "a Nebius error is never a gcloud sign-in");
assert.equal(down("gcloud: Reauthentication failed").fix, "sign_in");
// GCP down beside Nebius boxes (client.rs live): its sign-in is still one click away.
assert.equal(pill(["GCP: project a: HTTP 401: token expired"]).fix, "sign_in");
assert.equal(widget.statusLine({ rows: [] }).text, "LIVE", "a live pill names no one cloud");
assert.ok(down("no projects set — Settings › Connection").help.includes("GCP or Nebius"));
// A banner too wide for one line takes the narrowest width that needs no more lines (toast.js balance), on
// a stand-in layout: four 40 px words, 10 px spaces. At 150 px it is 3 words over 1; the even 2 + 2 is 90 px.
const toastPage = vm.createContext({ window: inert, document: inert, screen: { availWidth: 1512 } });
for (const f of ["common.js", "toast.js"]) vm.runInContext(readFileSync(new URL(f, import.meta.url), "utf8"), toastPage);
const greedy = (w) => [40, 40, 40, 40].reduce((a, x) => (a.at && a.at + 10 + x <= w ? { n: a.n, at: a.at + 10 + x } : { n: a.n + 1, at: x }), { n: 0, at: 0 }).n;
assert.equal(greedy(150), 2);
assert.equal(toastPage.narrowest(greedy, 40, 150, 2), 90, "two lines as even as the spaces allow");
assert.equal(toastPage.narrowest(greedy, 40, 200, greedy(200)), 190, "one line when it fits");
// The auto-close countdown reads m:ss, as the Swift banner (MeterModel.autoCloseText).
assert.deepEqual(["mmss(120)", "mmss(59)", "mmss(0)"].map((e) => vm.runInContext(e, toastPage)), ["2:00", "0:59", "0:00"]);
// A sign-in banner closes itself after 30 s, as the alerts do (Swift's alertLinger).
assert.equal(vm.runInContext("LINGER.signin", toastPage), 30000, "a sign-in banner lingers 30 s");
console.log("frontend selfcheck passed");
