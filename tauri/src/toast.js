// GCPilot external toast window. Listens for "toast" events (emitted by Rust), renders a stack of
// pills, sizes+positions the window over the top-center of the widget's screen, and hides itself
// when empty — mirroring the Swift app's floating notification panels.
const stack = $("stack");
// A banner may take 60% of the screen (at most 1000px) before it wraps: a fixed 560px wrapped a
// 76-character alert with most of the screen free.
const MAX = Math.min(1000, Math.max(560, Math.round(screen.availWidth * 0.6)));
document.documentElement.style.setProperty("--toast-max", `${MAX}px`);
const ICON = { preempt: "⚡", ready: "✅", alert: "⚠", price: "🔔", autoclose: "⚠", signin: "🔑" };
// Util, price, auto-close and sign-in toasts linger 30 s (the widget keeps the state), preempt/ready 8 s;
// the cheaper-found Request waits for you. The Swift app's alertLinger.
const LINGER = { alert: 30000, price: 30000, autoclose: 30000, signin: 30000 };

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

function clearAlert(id, kind) {
  // The condition recovered (a low-util box is busy again, a countdown's box is) — remove that toast, and
  // only that one: a box's low-util alert and its auto-close countdown are cleared apart.
  stack.querySelectorAll(".toast").forEach((el) => { if (el.dataset.boxId === id && el.dataset.kind === kind) el.remove(); });
  refresh();
}

// The narrowest width in [lo, hi] at which lines(width) is still at most `most` (a wider line never needs
// more lines); hi when even that is not.
function narrowest(lines, lo, hi, most) {
  while (lo < hi) {
    const mid = Math.floor((lo + hi) / 2);
    if (lines(mid) <= most) hi = mid; else lo = mid + 1;
  }
  return hi;
}

// One line when the message fits; else the fewest lines the width cap allows, as even as the spaces let
// them be: the narrowest width that needs no more lines, so a two-line banner is about half the text wide
// (ToastView.lines). CSS text-wrap: balance evens the lines but leaves the pill at the cap.
function balance(el, msg) {
  const words = [...msg.querySelectorAll(".w")];
  // A word that starts left of the one before it starts a line.
  const lines = (w) => {
    msg.style.width = `${w}px`;
    return words.reduce((n, x, i) => (i && x.offsetLeft <= words[i - 1].offsetLeft ? n + 1 : n), 1);
  };
  const cap = Math.floor(MAX - (el.getBoundingClientRect().width - msg.getBoundingClientRect().width));
  msg.style.flex = "none";
  const most = lines(cap);
  if (most === 1) { msg.style.width = msg.style.flex = ""; return; }
  // Never under the widest word: it stands on a line of its own at any width.
  const widest = Math.min(cap, Math.ceil(Math.max(...words.map((x) => x.getBoundingClientRect().width))));
  lines(narrowest(lines, widest, cap, most));
}

const mmss = (s) => `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;

function addToast(kind, text, action, id, secs) {
  const el = document.createElement("div");
  el.className = "toast toast-" + (kind || "alert");
  el.dataset.kind = kind || "alert";
  if (id) el.dataset.boxId = id;   // lets toast-clear find this box's toast on recovery
  const msg = document.createElement("span");
  msg.className = "toast-msg";
  // An auto-close countdown: its {left} word ticks down to the delete (Rust deletes at 0).
  const countdown = kind === "autoclose" && secs > 0;
  let clock = null;
  // Each word in a nowrap span, so lines break only at spaces and a box name never splits.
  for (const part of `${ICON[kind] || "⚠"} ${text}`.split(/(\s+)/)) {
    if (!part) continue;
    if (/^\s+$/.test(part)) { msg.append(part); continue; }
    const w = document.createElement("span");
    w.className = "w";
    w.textContent = part;
    if (countdown && part === "{left}") clock = w;
    msg.append(w);
  }
  // Copy the message itself, without the icon glyph the pill prefixes it with.
  const copy = document.createElement("button");
  copy.className = "toast-copy";
  copy.textContent = "⧉";
  copy.title = "Copy this message";
  copy.onclick = () => copyField(clock ? text.replace("{left}", clock.textContent) : text, copy);
  const x = document.createElement("button");
  x.className = "toast-x";
  x.textContent = "✕";
  const kill = () => { el.remove(); refresh(); };
  x.onclick = kill;
  el.append(msg);
  // A toast that names a fix carries the button that runs it: `cmd` is a plain command name (a
  // sign-in), anything else is the cheaper-price swap payload.
  if (action) {
    const req = document.createElement("button");
    req.className = "toast-req";
    req.textContent = action.label || "Request";
    req.onclick = () => {
      if (action.cmd) {
        invoke(action.cmd).catch(() => {});
        kill();
        return;
      }
      invoke("swap_now", {
        scope: action.scope, region: action.region, bootGb: action.bootGb,
        oldName: action.oldName, oldZone: action.oldZone, oldProject: action.oldProject,
      }).catch(() => {});
      kill();
    };
    el.append(req);
  }
  if (clock) {
    // Only Cancel, the delete or the box no longer idle (toast-clear) ends a countdown: no ✕ and no
    // double-click, since a hidden countdown would still delete its box.
    const end = Date.now() + secs * 1000;
    const tick = () => { clock.textContent = mmss(Math.max(0, Math.ceil((end - Date.now()) / 1000))); };
    tick();
    const timer = setInterval(() => (el.isConnected ? tick() : clearInterval(timer)), 250);
    const cancel = document.createElement("button");
    cancel.className = "toast-req";
    cancel.textContent = "Cancel";
    cancel.onclick = () => { invoke("cancel_auto_close", { id }).catch(() => {}); kill(); };
    el.append(cancel, copy);
  } else {
    el.addEventListener("dblclick", kill);   // a double-click anywhere on a banner closes it
    el.append(copy, x);
  }
  stack.appendChild(el);
  balance(el, msg);
  present();
  // preempt/ready auto-dismiss after 8s, util, price, auto-close and sign-in toasts after 30s; a swap
  // Request or a countdown waits.
  if (!clock && !(action && !action.cmd)) setTimeout(kill, LINGER[kind] || 8000);
}

async function main() {
  await listen("toast", (e) => { if (e.payload) addToast(e.payload.kind, e.payload.text, e.payload.action, e.payload.id, e.payload.secs); });
  await listen("toast-clear", (e) => { if (e.payload && e.payload.id) clearAlert(e.payload.id, e.payload.kind); });
}
main();
