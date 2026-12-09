// GCPilot tray hover tip — every machine's status beside the tray / menu-bar icon. Rust pushes the
// text ("traytip") on hover and after every poll; this page renders it, measures itself and hands
// the size to present_traytip, which places + shows the window only while the icon is hovered.
const stack = $("stack");
const tip = $("tip");

listen("traytip", (e) => {
  tip.textContent = String(e.payload || "");
  const r = stack.getBoundingClientRect(); // forces layout: no frame to wait for in a hidden window
  invoke("present_traytip", { width: Math.ceil(r.width), height: Math.ceil(r.height) }).catch(() => {});
});
