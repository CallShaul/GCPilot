// GCPilot external toast window. Listens for "toast" events (emitted by Rust), renders a stack of
// pills, sizes+positions the window over the top-center of the widget's screen, and hides itself
// when empty — mirroring the Swift app's floating notification panels.
const stack = $("stack");
// A banner may take 60% of the screen (at most 1000px) before it wraps: a fixed 560px wrapped a
// 76-character alert with most of the screen free.
document.documentElement.style.setProperty(
  "--toast-max", `${Math.min(1000, Math.max(560, Math.round(screen.availWidth * 0.6)))}px`);
const ICON = { preempt: "⚡", ready: "✅", alert: "⚠", price: "🔔" };
// Util and price toasts linger 30 s (the widget keeps the state), preempt/ready 8 s; one with an
// action (the cheaper-found Request) waits for you. The Swift app's alertLinger.
const LINGER = { alert: 30000, price: 30000 };

function present() {
  // Measure the content and hand the size to Rust, which positions + shows the window.
  requestAnimationFrame(() => {
    const w = Math.ceil(stack.getBoundingClientRect().width) || 380;
    const h = Math.ceil(stack.getBoundingClientRect().height) || 40;
    invoke("present_toast_window", { width: Math.max(w, 240), height: h }).catch(() => {});
  });
}

function refresh() {
  if (!stack.children.length) invoke("hide_toast_window").catch(() => {});
  else present();
}

function clearAlert(id) {
  // The condition recovered (a low-util box is busy again) — remove that toast, and only that one.
  stack.querySelectorAll(".toast").forEach((el) => { if (el.dataset.boxId === id) el.remove(); });
  refresh();
}

function addToast(kind, text, action, id) {
  const el = document.createElement("div");
  el.className = "toast toast-" + (kind || "alert");
  if (id) el.dataset.boxId = id;   // lets toast-clear find this box's alert on recovery
  const msg = document.createElement("span");
  msg.className = "toast-msg";
  // Each word in a nowrap span, so lines break only at spaces and a box name never splits.
  for (const part of `${ICON[kind] || "⚠"} ${text}`.split(/(\s+)/)) {
    if (!part) continue;
    if (/^\s+$/.test(part)) { msg.append(part); continue; }
    const w = document.createElement("span");
    w.className = "w";
    w.textContent = part;
    msg.append(w);
  }
  // Copy the message itself, without the icon glyph the pill prefixes it with.
  const copy = document.createElement("button");
  copy.className = "toast-copy";
  copy.textContent = "⧉";
  copy.title = "Copy this message";
  copy.onclick = () => copyField(text, copy);
  const x = document.createElement("button");
  x.className = "toast-x";
  x.textContent = "✕";
  const kill = () => { el.remove(); refresh(); };
  x.onclick = kill;
  el.addEventListener("dblclick", kill);   // a double-click anywhere on a banner closes it
  el.append(msg);
  // A cheaper-price toast carries the swap payload for its Request button.
  if (action) {
    const req = document.createElement("button");
    req.className = "toast-req";
    req.textContent = action.label || "Request";
    req.onclick = () => {
      invoke("swap_now", {
        scope: action.scope, region: action.region, bootGb: action.bootGb,
        oldName: action.oldName, oldZone: action.oldZone, oldProject: action.oldProject,
      }).catch(() => {});
      kill();
    };
    el.append(req);
  }
  el.append(copy, x);
  stack.appendChild(el);
  present();
  // preempt/ready auto-dismiss after 8s, util and price toasts after 30s; a Request one waits.
  if (!action) setTimeout(kill, LINGER[kind] || 8000);
}

async function main() {
  await listen("toast", (e) => { if (e.payload) addToast(e.payload.kind, e.payload.text, e.payload.action, e.payload.id); });
  await listen("toast-clear", (e) => { if (e.payload && e.payload.id) clearAlert(e.payload.id); });
}
main();
