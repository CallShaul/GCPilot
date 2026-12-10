// GCPilot — Settings window. Replicates SettingsView.swift's sections + fields.

// ---------- local mutable state ----------
let overSpot = {};        // region -> mt -> $/hr
let overOnDemand = {};
let priceSpot = true;     // which table the editor targets
let typeList = [];        // [{ mt, label }]
let typeLabel = {};       // mt -> label
let curStat = "average";  // active utilStat segment
let curSources = "both";  // active utilSources segment (which readings the alert judges on)
let curPeriod = "Monthly";// active leaderPeriod segment
let loaded = {};          // form() as loaded — save() sends only what differs, so it never
                          // re-writes a key the other app changed while this window was open

// ---------- helpers ----------
const num = (v, d) => {
  if (typeof v === "number" && !isNaN(v)) return v;
  if (v != null && v !== "" && !isNaN(Number(v))) return Number(v);
  return d;
};
function deepCopy(o) { try { return JSON.parse(JSON.stringify(o || {})); } catch (_) { return {}; } }

function segSelect(segEl, attr, val) {
  segEl.querySelectorAll("button").forEach((b) => b.classList.toggle("active", b.dataset[attr] === String(val)));
}
// Enable/disable a whole sub-group (rows, segmented controls, field stacks).
function setGroupDisabled(el, dis) {
  el.classList.toggle("disabled", dis);
  el.querySelectorAll("input, select, button").forEach((x) => { x.disabled = dis; });
}

// ---------- dependent enable/disable ----------
function syncDeps() {
  setGroupDisabled($("alert-dur-row"), num($("alertThreshold").value, 0) === 0);
  const ac = $("autoCloseEnabled").checked;
  setGroupDisabled($("autoclose-thresh-row"), !ac);
  setGroupDisabled($("autoclose-dur-row"), !ac);
  const lb = $("leaderboardOn").checked;
  setGroupDisabled($("leader-seg"), !lb);
  setGroupDisabled($("leader-n-row"), !lb);
  setGroupDisabled($("billing-fields"), !$("billingEnabled").checked);
  syncSlackTest();
}
function syncSlackTest() {
  $("slack-test").disabled = $("slackWebhook").value.trim() === "";
}

// ---------- slider value labels ----------
function pct(v) { return v === 0 ? "off" : v + "%"; }
function updateThreshVal() { $("alertThreshold-val").textContent = pct(num($("alertThreshold").value, 0)); }
function updateOpacityVal() { $("widgetOpacity-val").textContent = num($("widgetOpacity").value, 100) + "%"; }
function updateAutoVal() { $("autoCloseThreshold-val").textContent = pct(num($("autoCloseThreshold").value, 0)); }

// ---------- manual pricing: type suggestions (any machine type can be typed) ----------
function renderTypeOptions() {
  $("price-types").innerHTML = typeList
    .map((t) => `<option value="${esc(t.mt)}">${esc(t.label || t.mt)}</option>`)
    .join("");
}

// ---------- manual pricing: override list for the selected table ----------
function renderOverrides() {
  const table = priceSpot ? overSpot : overOnDemand;
  const rows = [];
  Object.keys(table).forEach((region) => {
    const inner = table[region] || {};
    Object.keys(inner).forEach((mt) => rows.push({ region, mt, price: inner[mt] }));
  });
  rows.sort((a, b) => (a.region + "|" + a.mt).localeCompare(b.region + "|" + b.mt));

  const list = $("override-list");
  if (!rows.length) {
    list.innerHTML = `<div class="ov-empty">No ${priceSpot ? "spot" : "on-demand"} overrides — catalog prices used.</div>`;
    return;
  }
  list.innerHTML = rows.map((r) => {
    const lbl = typeLabel[r.mt] || r.mt;
    return `<div class="ovrow" data-region="${esc(r.region)}" data-mt="${esc(r.mt)}">
        <span class="ovregion">${esc(r.region)}</span><span class="mid">·</span>
        <span class="ovmt">${esc(lbl)}</span><span class="mid">·</span>
        <span class="ovprice">$${Number(r.price).toFixed(2)}/hr</span>
        <button type="button" class="ovx" title="remove">✕</button>
      </div>`;
  }).join("");
  list.querySelectorAll(".ovx").forEach((btn) => {
    btn.onclick = () => {
      const row = btn.closest(".ovrow");
      setOverride(row.dataset.region, row.dataset.mt, null);
    };
  });
}

// ---------- watch list (managed live via add_watch/remove_watch, not the Save batch) ----------
let watch = [];
function renderWatch() {
  const list = $("watch-list");
  if (!watch.length) {
    list.innerHTML = `<div class="ov-empty">No extra boxes followed.</div>`;
    return;
  }
  list.innerHTML = watch
    .map((e) => `<div class="watchrow"><span class="watch-entry">${esc(e)}</span><button type="button" class="ovx" data-rm="${esc(e)}" title="remove">✕</button></div>`)
    .join("");
  list.querySelectorAll(".ovx").forEach((btn) => {
    btn.onclick = async () => {
      const e = btn.dataset.rm;
      try { await invoke("remove_watch", { entry: e }); } catch (_) {}
      watch = watch.filter((x) => x !== e);
      renderWatch();
    };
  });
}
async function addWatch() {
  const e = $("watch-input").value.trim();
  if (!e) return;
  try { await invoke("add_watch", { entry: e }); } catch (_) {}
  if (!watch.includes(e)) watch.push(e);
  $("watch-input").value = "";
  renderWatch();
}

// Set (price != null) or clear (price == null) an override in the selected table.
// Removes empty inner objects, mirroring SettingsView.setPrice.
function setOverride(region, mt, price) {
  region = String(region || "").trim();
  if (!region || !mt) return;
  const table = priceSpot ? overSpot : overOnDemand;
  if (price == null) {
    if (table[region]) {
      delete table[region][mt];
      if (Object.keys(table[region]).length === 0) delete table[region];
    }
  } else {
    if (!table[region]) table[region] = {};
    table[region][mt] = price;
  }
  renderOverrides();
}

// ---------- load ----------
// get_settings returns every key, resolved through the Rust accessors; the guards below cover a null.
async function load() {
  let s = {};
  try { s = (await invoke("get_settings")) || {}; } catch (_) { s = {}; }

  $("nameFilter").value = s.nameFilter || "";
  $("gpuOnly").checked = !!s.gpuOnly;
  $("file-status").textContent = "";
  watch = Array.isArray(s.watchList) ? s.watchList.slice() : [];
  renderWatch();
  $("refresh").value = String(num(s.refresh, 30));
  $("widgetOpacity").value = String(Math.round(num(s.widgetOpacity, 1) * 100));
  updateOpacityVal();
  $("launchAtLogin").checked = !!s.launchAtLogin;

  curStat = s.utilStat || "average";
  segSelect($("util-seg"), "stat", curStat);
  curSources = s.utilSources || "both";
  segSelect($("sources-seg"), "sources", curSources);
  setGroupDisabled($("util-seg"), curSources === "cpu");   // no GPUs to combine on the CPU rule
  $("alertThreshold").value = String(num(s.alertThreshold, 50));
  updateThreshVal();
  $("alertDurationMin").value = String(num(s.alertDurationMin, 5));

  $("autoCloseEnabled").checked = !!s.autoCloseEnabled;
  $("autoCloseThreshold").value = String(num(s.autoCloseThreshold, 10));
  updateAutoVal();
  $("autoCloseDurationMin").value = String(num(s.autoCloseDurationMin, 30));

  $("accruedSpendOn").checked = !!s.accruedSpendOn;
  $("leaderboardOn").checked = !!s.leaderboardOn;
  curPeriod = s.leaderPeriod || "Monthly";
  segSelect($("leader-seg"), "period", curPeriod);
  $("leaderboardN").value = String(num(s.leaderboardN, 5));

  $("notifyOn").checked = s.notifyOn !== false;
  $("alertCountsNet").checked = s.alertCountsNet !== false;
  $("sshProbe").checked = s.sshProbe !== false;
  $("slackWebhook").value = s.slackWebhook || "";

  $("orgName").value = s.orgName || "";
  $("projectIDs").value = s.projectIDs || "";
  $("nebiusProjects").value = s.nebiusProjects || "";
  if (!/[^,;\s]/.test((s.projectIDs || "") + (s.nebiusProjects || ""))) $("tab-seg").querySelector('[data-tab="connection"]').click(); // a project to scan is required there
  $("saKeyPath").value = s.saKeyPath || "";
  $("billingEnabled").checked = !!s.billingEnabled;
  $("billingTable").value = s.billingTable || "";
  $("billingProject").value = s.billingProject || "";

  $("useBillingCatalog").checked = !!s.useBillingCatalog;
  overSpot = deepCopy(s.priceOverridesSpot);
  overOnDemand = deepCopy(s.priceOverridesOnDemand);
  priceSpot = true;
  segSelect($("price-seg"), "spot", "1");

  $("provisionProject").value = s.provisionProject || "";
  $("provisionServiceAccount").value = s.provisionServiceAccount || "";
  $("provisionImage").value = s.provisionImage || "";
  $("provisionStartupScript").value = s.provisionStartupScript || "";
  $("provisionExtraMetadata").value = s.provisionExtraMetadata || "";
  // With profiles in use, the fields are the active profile's, and Save writes them to it.
  $("profile-note").textContent = s.provisionProfile
    ? `Profile "${s.provisionProfile}" is active: these are its values, and Save writes them to it (provisionProfiles in the settings file).` : "";
  $("profile-note").classList.toggle("hidden", !s.provisionProfile);
  for (const k of ["provisionNetwork", "provisionSubnet", "provisionSubnetProject", "provisionLabels", "provisionNetworkTags", "provisionSSHVia", "provisionZones", "provisionSpotTermination"]) $(k).value = s[k] ?? "";
  for (const k of ["provisionExternalIP", "provisionOSLogin", "provisionInstallGPUDriver"]) $(k).checked = s[k] !== false;
  $("provisionCreateFlags").textContent = s.provisionCreateFlags || "none"; // read-only: not in form()

  $("version").textContent = s.version ? "ver. " + s.version : "";

  // machine types for the override editor dropdown
  try { typeList = await invoke("display_types"); } catch (_) { typeList = []; }
  if (!Array.isArray(typeList)) typeList = [];
  typeList = typeList.slice().sort((a, b) => String(a.mt).localeCompare(String(b.mt)));
  typeLabel = {};
  typeList.forEach((t) => { typeLabel[t.mt] = t.label || t.mt; });
  renderTypeOptions();
  renderOverrides();

  syncDeps();
  loaded = deepCopy(form()); // a copy: the override tables are edited in place
  // No identifier saved yet (the first run): Save writes it even left empty, or every launch
  // would open this window again.
  if (!s.nameFilterSet) delete loaded.nameFilter;
}

// ---------- save ----------
function form() {
  return {
    refresh: num($("refresh").value, 30),
    nameFilter: $("nameFilter").value,
    gpuOnly: $("gpuOnly").checked,
    utilStat: curStat,
    utilSources: curSources,
    alertThreshold: num($("alertThreshold").value, 0),
    alertDurationMin: num($("alertDurationMin").value, 5),
    autoCloseEnabled: $("autoCloseEnabled").checked,
    autoCloseThreshold: num($("autoCloseThreshold").value, 0),
    autoCloseDurationMin: num($("autoCloseDurationMin").value, 30),
    accruedSpendOn: $("accruedSpendOn").checked,
    leaderboardOn: $("leaderboardOn").checked,
    leaderboardN: num($("leaderboardN").value, 5),
    leaderPeriod: curPeriod,
    notifyOn: $("notifyOn").checked,
    alertCountsNet: $("alertCountsNet").checked,
    sshProbe: $("sshProbe").checked,
    slackWebhook: $("slackWebhook").value.trim(),
    launchAtLogin: $("launchAtLogin").checked,
    orgName: $("orgName").value,
    projectIDs: $("projectIDs").value,
    nebiusProjects: $("nebiusProjects").value,
    saKeyPath: $("saKeyPath").value,
    billingEnabled: $("billingEnabled").checked,
    billingTable: $("billingTable").value,
    billingProject: $("billingProject").value,
    useBillingCatalog: $("useBillingCatalog").checked,
    priceOverridesSpot: overSpot,
    priceOverridesOnDemand: overOnDemand,
    provisionProject: $("provisionProject").value,
    provisionServiceAccount: $("provisionServiceAccount").value,
    provisionImage: $("provisionImage").value,
    provisionStartupScript: $("provisionStartupScript").value,
    provisionExtraMetadata: $("provisionExtraMetadata").value,
    provisionNetwork: $("provisionNetwork").value.trim() || "default",
    provisionSubnet: $("provisionSubnet").value,
    provisionSubnetProject: $("provisionSubnetProject").value,
    provisionExternalIP: $("provisionExternalIP").checked,
    provisionSSHVia: $("provisionSSHVia").value,
    provisionOSLogin: $("provisionOSLogin").checked,
    provisionInstallGPUDriver: $("provisionInstallGPUDriver").checked,
    provisionLabels: $("provisionLabels").value,
    provisionNetworkTags: $("provisionNetworkTags").value,
    provisionZones: $("provisionZones").value,
    provisionSpotTermination: $("provisionSpotTermination").value,
  };
}

async function save() {
  const cur = form();
  const patch = {};
  for (const k in cur) if (JSON.stringify(cur[k]) !== JSON.stringify(loaded[k])) patch[k] = cur[k];
  if (Object.keys(patch).length) {
    try { await invoke("apply_settings", { patch }); } catch (_) { /* Rust side surfaces failures */ }
  }
  closeWindow();
}

// ---------- Load… / Save to Downloads (the shareable keys, as the Mac app's Load… / Save to file…) ----------
async function saveToFile() {
  try { $("file-status").textContent = "saved to " + await invoke("export_settings"); }
  catch (e) { $("file-status").textContent = "not saved: " + e; }
}
async function loadFromFile() {
  const f = $("load-input").files[0];
  $("load-input").value = ""; // the same file picked again still fires change
  if (!f) return;
  let obj = null;
  try { obj = JSON.parse(await f.text()); } catch (_) {}
  if (!obj || typeof obj !== "object" || Array.isArray(obj)) { $("file-status").textContent = f.name + " is not a JSON object"; return; }
  try { await invoke("import_settings", { obj }); } catch (_) {}
  await load(); // show the imported values
  $("file-status").textContent = "loaded " + f.name;
}

// ---------- wiring ----------
function main() {
  // A downloaded app, and Windows (update.sh is macOS-only), update from the release page; a Windows
  // source build also rebuilds by hand (tauri/README).
  invoke("update_info").then((i) => {
    if (!i || i.self_update !== false) return;
    $("update-desc").textContent = "Check GitHub for a newer version. When one exists, Update now opens its release page, with the new installer.";
    if (/Windows/.test(navigator.userAgent)) $("update-hint").textContent = "From a source build:  git pull; cd tauri; powershell -ExecutionPolicy Bypass -File .\\setup.ps1 build";
    else $("update-hint").style.display = "none";
  }).catch(() => {});
  // segmented: util stat
  $("util-seg").querySelectorAll("button").forEach((b) => {
    b.onclick = () => { curStat = b.dataset.stat; segSelect($("util-seg"), "stat", curStat); };
  });
  // segmented: which hardware readings the alert judges on
  $("sources-seg").querySelectorAll("button").forEach((b) => {
    b.onclick = () => {
      curSources = b.dataset.sources;
      segSelect($("sources-seg"), "sources", curSources);
      setGroupDisabled($("util-seg"), curSources === "cpu");
    };
  });
  // tabs: Settings / Connection
  $("tab-seg").querySelectorAll("button").forEach((b) => {
    b.onclick = () => {
      segSelect($("tab-seg"), "tab", b.dataset.tab);
      for (const t of ["settings", "connection"]) $("tab-" + t).classList.toggle("hidden", t !== b.dataset.tab);
    };
  });
  // segmented: leader period
  $("leader-seg").querySelectorAll("button").forEach((b) => {
    b.onclick = () => { curPeriod = b.dataset.period; segSelect($("leader-seg"), "period", curPeriod); };
  });
  // segmented: spot / on-demand table selector
  $("price-seg").querySelectorAll("button").forEach((b) => {
    b.onclick = () => {
      priceSpot = b.dataset.spot === "1";
      segSelect($("price-seg"), "spot", b.dataset.spot);
      renderOverrides();
    };
  });

  // sliders
  $("alertThreshold").oninput = () => { updateThreshVal(); setGroupDisabled($("alert-dur-row"), num($("alertThreshold").value, 0) === 0); };
  $("autoCloseThreshold").oninput = updateAutoVal;
  // opacity: live preview + persist immediately (like the Swift slider), no Save needed
  $("widgetOpacity").oninput = () => {
    updateOpacityVal();
    invoke("set_widget_opacity", { value: num($("widgetOpacity").value, 100) / 100 }).catch(() => {});
  };

  // dependent toggles
  $("autoCloseEnabled").onchange = syncDeps;
  $("leaderboardOn").onchange = syncDeps;
  $("billingEnabled").onchange = syncDeps;
  $("slackWebhook").oninput = syncSlackTest;

  // updates — a found version hands off to the popup, which owns the actual self-update
  $("check-updates").onclick = async () => {
    const st = $("update-status"), go = $("update-now");
    st.textContent = "checking…";
    go.classList.add("hidden");
    try {
      const r = await invoke("check_updates");
      st.textContent = r && r.status ? r.status : "up to date";
      if (r && r.newer) go.classList.remove("hidden");
    } catch (_) { st.textContent = "check failed (offline / no access)"; }
  };
  $("update-now").onclick = () => {
    invoke("open_update_window").catch(() => {});
    closeWindow();   // the popup takes over from here
  };

  // slack test
  $("slack-test").onclick = async () => {
    const webhook = $("slackWebhook").value.trim();
    if (!webhook) return;
    const btn = $("slack-test");
    const prev = btn.textContent;
    btn.disabled = true;
    btn.textContent = "sending…";
    try { await invoke("slack_test", { webhook }); btn.textContent = "sent ✓"; }
    catch (_) { btn.textContent = "failed"; }
    setTimeout(() => { btn.textContent = prev; syncSlackTest(); }, 1500);
  };

  // manual pricing add
  $("set-price").onclick = () => {
    const region = $("new-price-region").value.trim();
    const mt = $("new-price-type").value.trim();
    const p = parseFloat($("new-price-str").value);
    if (!region || !mt || !(p > 0)) return;
    setOverride(region, mt, p);
    $("new-price-str").value = "";
  };
  $("new-price-str").onkeydown = (e) => { if (e.key === "Enter") $("set-price").click(); };

  // footer
  $("watch-add-btn").onclick = addWatch;
  $("watch-input").onkeydown = (e) => { if (e.key === "Enter") { e.preventDefault(); addWatch(); } };
  $("load-file").onclick = () => $("load-input").click();
  $("load-input").onchange = loadFromFile;
  $("save-file").onclick = saveToFile;
  $("cancel").onclick = closeWindow;
  $("save").onclick = save;
  closeOnEscape();

  load();
}

main();
