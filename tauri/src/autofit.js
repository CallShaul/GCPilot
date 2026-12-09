// GCPilot — open a window at the size its content actually needs, so nothing starts hidden behind
// a scrollbar. Keeps fitting while async content lands, and stops for good the moment the user
// resizes the window by hand: their size wins, and the page's own overflow scrolls from then on.
// Loaded by every window except settings (too much content to ever fit) and the widget/toast,
// which size themselves.
(function () {
  const FLOOR = { w: 200, h: 200 }; // mirrors fit_window's own floors, which are the backstop

  let userResized = false;
  let applied = null; // the size the window actually BECAME after our last fit
  let busy = false;
  let stuck = null; // a target the monitor clamp refuses — don't keep asking for it

  // set_size sizes the whole window, decorations included, so the viewport comes back short by the
  // title bar (32pt on macOS). Rust can't compensate — outer_size() and inner_size() report the
  // same value there — so the shortfall is learned here from what the window actually became.
  const chrome = { w: 0, h: 0 };

  const settled = () => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)));

  // Content box = furthest right/bottom edge of body's in-flow children + body padding. body's own
  // scrollHeight is useless here: several pages set min-height:100vh, so it can never report less
  // than the current window height and the window could only ever grow.
  function contentSize() {
    const cs = getComputedStyle(document.body);
    let right = 0;
    let bottom = 0;
    for (const el of document.body.children) {
      const st = getComputedStyle(el);
      if (st.position === "fixed" || st.display === "none") continue;   // e.g. the confirm overlay
      const r = el.getBoundingClientRect();
      right = Math.max(right, r.right + window.scrollX);
      bottom = Math.max(bottom, r.bottom + window.scrollY);
    }
    return {
      w: Math.ceil(right + (parseFloat(cs.paddingRight) || 0)),
      h: Math.ceil(bottom + (parseFloat(cs.paddingBottom) || 0)),
    };
  }

  // Width is GROW-ONLY on purpose. Narrowing the window hides the vertical scrollbar, which makes
  // the content measure ~17pt narrower, which narrows the window again — a ratchet that walked
  // these windows down 17pt per pass. Pages are designed for their opening width; only height
  // needs fitting, plus width if the content genuinely doesn't fit.
  function target() {
    const need = contentSize();
    return {
      w: Math.max(need.w, window.innerWidth, FLOOR.w),
      h: Math.max(need.h, FLOOR.h),
    };
  }

  async function fit() {
    if (userResized || busy) return;
    const t = target();
    if (!t.w || !t.h) return;
    if (Math.abs(t.h - window.innerHeight) <= 2 && t.w - window.innerWidth <= 2) return;
    if (stuck && stuck.w === t.w && stuck.h === t.h) return; // already as big as this screen allows
    busy = true;
    const before = { w: window.innerWidth, h: window.innerHeight };
    let capped = false;
    try {
      // fit_window returns what it applied after its own monitor clamp: a smaller number than we
      // asked for means the content simply doesn't fit this screen.
      const r = await invoke("fit_window", { width: t.w + chrome.w, height: t.h + chrome.h });
      capped = Array.isArray(r) && (r[0] < t.w + chrome.w - 2 || r[1] < t.h + chrome.h - 2);
    } catch (_) {
      /* window gone, or the command isn't there — leave the size alone */
    }
    await settled();
    // Record what we GOT, never what we asked for: the user-resize latch compares against this, so
    // our own shortfall can't be mistaken for the user dragging the frame.
    applied = { w: window.innerWidth, h: window.innerHeight };
    const shortW = t.w - applied.w;
    const shortH = t.h - applied.h;
    // Only learn from a shortfall the frame caused. Against the monitor clamp the shortfall is the
    // part that doesn't fit the screen, and adding THAT to chrome inflates it on every pass.
    if (!capped) {
      if (shortW > 2) chrome.w += shortW;
      if (shortH > 2) chrome.h += shortH;
    }
    stuck = capped ? { w: t.w, h: t.h } : null;
    busy = false;
    // One more pass with the overhead just learned — unless the window didn't move at all, which
    // means it's already at the monitor clamp and the page has to scroll after all.
    if (!capped && (shortW > 2 || shortH > 2) && (applied.w !== before.w || applied.h !== before.h)) fit();
  }

  // A resize we didn't ask for is the user dragging the frame.
  window.addEventListener("resize", () => {
    if (busy || !applied) return;
    if (Math.abs(window.innerWidth - applied.w) > 2 || Math.abs(window.innerHeight - applied.h) > 2) {
      userResized = true;
    }
  });

  const kick = () => requestAnimationFrame(fit);
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", kick);
  else kick();
  window.addEventListener("load", kick);
  if (window.ResizeObserver) {
    const ro = new ResizeObserver(fit);
    ro.observe(document.body);
    for (const el of document.body.children) ro.observe(el);
  }
})();
