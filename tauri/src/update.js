// GCPilot update popup. Fetches latest vs current, offers Update/Later; Update runs the silent
// rebuild (perform_update) and streams progress from the update script. The app relaunches itself
// at the end, so a successful run simply replaces this window mid-"installing".
const show = (id, on = true) => { $(id).hidden = !on; };
let latest = "";
let selfUpdate = true;   // false: a downloaded app or Windows, whose Update opens the release page

const LABELS = {
  pulling: "Pulling latest…",
  building: "Building…",
  installing: "Installing & relaunching…",
  done: "Done — relaunching…",
};
// Bar fill per phase (the build reports no real %, so it advances by stage).
const FRAC = { pulling: 20, building: 65, installing: 90, done: 100 };

async function init() {
  let info = null;
  try { info = await invoke("update_info"); } catch (_) {}
  if (!info || !info.newer || !info.latest) {
    $("msg").textContent = "You're up to date" + (info && info.current ? " (v" + info.current + ")" : "") + ".";
    show("sub", false);
    $("update").hidden = true;
    $("later").textContent = "Close";
    show("choice");
    return;
  }
  latest = info.latest;
  $("msg").textContent = `GCPilot ${info.latest} is available — you have ${info.current}.`;
  if (info.self_update === false) {
    selfUpdate = false;
    $("sub").textContent = "Download opens its release page: run the new installer there to replace this version.";
    $("update").textContent = "Download";
  }
  show("choice");
}

async function later() {
  if (latest) { try { await invoke("set_dismissed_update", { version: latest }); } catch (_) {} }
  closeWindow();
}

async function startUpdate() {
  if (!selfUpdate) {
    invoke("open_releases").catch(() => {});
    return closeWindow();
  }
  show("choice", false);
  show("sub", false);
  show("progress");
  try {
    await invoke("perform_update");
  } catch (e) {
    return showError(String(e && e.message ? e.message : e));
  }
  const t = setInterval(async () => {
    let p = "";
    try { p = await invoke("update_progress"); } catch (_) {}
    if (!p) return;
    if (p.startsWith("ERROR:")) { clearInterval(t); return showError(p.slice(6).trim()); }
    $("phase").textContent = LABELS[p] || "Updating…";
    $("up-fill").style.width = (FRAC[p] || 8) + "%";
    // On "installing"/"done" the app is about to be killed & relaunched — nothing more to do.
  }, 500);
}

function showError(msg) {
  show("progress", false);
  show("error");
  $("errtext").textContent = msg || "Update failed.";
  $("errcmd").textContent = "Update manually:  cd <your GCPilot>/tauri && git pull && ./install.sh";   // macOS only: Windows never rebuilds here
}

$("update").onclick = startUpdate;
$("later").onclick = later;
$("close").onclick = closeWindow;
init();
