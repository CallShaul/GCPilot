//! Menu-bar / taskbar-tray status: the util badge icon and the "all machines" hover text.
//! Pure functions, so both are pinned by tests; lib.rs owns the tray icon and the tip window.

use crate::model;

/// Tray canvas in px for the badge's labels. macOS draws a tray icon 18pt tall keeping its aspect
/// (tray-icon 0.24), so the 25×18pt badge @2x plus the wider of the count and the total beside it,
/// and the placing count left of it; Windows tray icons are square, so there the counts go under the
/// badge (badge_icon).
pub fn icon_size(boxes: Option<usize>, cost: Option<&str>, placing: usize) -> (u32, u32) {
    if cfg!(target_os = "windows") {
        (32, 32)
    } else {
        (50 + (labels_width(boxes, cost, 2.0) + text_width(placing_label(placing).len(), 2.0)) as u32, 36)
    }
}

/// The badge's count: boxes billing now, or "?" when it is unknown (tray_boxes).
fn count_label(boxes: Option<usize>) -> String {
    boxes.map_or("?".into(), |n| n.to_string())
}

/// The badge's orange bottom-left number: requests still trying to get a box; none drawn at 0.
fn placing_label(n: usize) -> String {
    if n == 0 { String::new() } else { n.to_string() }
}

/// Px `n` glyphs take at `du` px per digit-grid unit (a glyph is 4 wide plus its ~1.4 stroke, 1.6 apart).
fn text_width(n: usize, du: f64) -> f64 {
    if n == 0 { 0.0 } else { ((n as f64 * 5.6 - 0.2) * du).ceil() }
}

/// Px the wider of the count and the total takes.
fn labels_width(boxes: Option<usize>, cost: Option<&str>, du: f64) -> f64 {
    text_width(count_label(boxes).len().max(cost.map_or(0, str::len)), du)
}

/// The badge's total above the count: the listed boxes' $/hr rounded to whole dollars (86.72 reads
/// "87$", 86.49 "86$"). None while the count is unknown or zero. Same rule as swift MeterModel.trayCost.
pub fn tray_cost(snap: &model::Snapshot) -> Option<String> {
    tray_boxes(snap).filter(|&n| n > 0).map(|_| format!("{}$", snap.hr.round() as i64))
}

/// A box's one source: a GPU box reads its MEAN per-GPU util, a CPU-only box its CPU%.
fn box_source(r: &model::Row) -> &'static str {
    if r.gpus > 0 { "gpu" } else { "cpu" }
}

/// U: the mean of every listed box's reading. None = nothing reported, no rows, or offline (an
/// error snapshot has no rows).
pub fn overall_util(snap: &model::Snapshot) -> Option<f64> {
    let v: Vec<f64> =
        snap.rows.iter().filter_map(|r| crate::util_readings(r, "average", box_source(r)).pop()).map(|(_, u)| u).collect();
    (!v.is_empty()).then(|| v.iter().sum::<f64>() / v.len() as f64)
}

/// Utilization → the icon's red(0%)→amber(50%)→green(100%) gradient: app.js utilColor's amber and
/// green, but a true red, since the widget's soft red filling the whole oval read as orange.
pub fn util_rgb(u: f64) -> [u8; 3] {
    const RED: [f64; 3] = [215.0, 0.0, 21.0]; // #D70015: #FF3B30 still read orange at 6%
    const AMBER: [f64; 3] = [245.0, 184.0, 61.0];
    const GREEN: [f64; 3] = [61.0, 207.0, 143.0];
    let t = u.clamp(0.0, 100.0) / 100.0;
    let (a, b, k) = if t < 0.5 { (RED, AMBER, t / 0.5) } else { (AMBER, GREEN, (t - 0.5) / 0.5) };
    std::array::from_fn(|i| (a[i] + (b[i] - a[i]) * k).round() as u8)
}

/// 0-9, "?" and "$" for the badge's count and total, as round-capped strokes on a 4 × 6 grid (y up):
/// Rust has no font to raster with (the Swift app draws the system font).
const DIGITS: [&[&[(f64, f64)]]; 12] = [
    &[&[(0.0, 1.0), (0.0, 5.0), (1.0, 6.0), (3.0, 6.0), (4.0, 5.0), (4.0, 1.0), (3.0, 0.0), (1.0, 0.0), (0.0, 1.0)]],
    &[&[(1.0, 5.0), (2.5, 6.0), (2.5, 0.0)]],
    &[&[(0.0, 5.0), (1.0, 6.0), (3.0, 6.0), (4.0, 5.0), (4.0, 4.0), (0.0, 0.0), (4.0, 0.0)]],
    &[&[(0.0, 5.0), (1.0, 6.0), (3.0, 6.0), (4.0, 5.0), (4.0, 4.0), (3.0, 3.0), (1.5, 3.0)],
      &[(3.0, 3.0), (4.0, 2.0), (4.0, 1.0), (3.0, 0.0), (1.0, 0.0), (0.0, 1.0)]],
    &[&[(3.0, 0.0), (3.0, 6.0), (0.0, 2.0), (4.0, 2.0)]],
    &[&[(4.0, 6.0), (0.0, 6.0), (0.0, 3.5), (3.0, 3.5), (4.0, 2.5), (4.0, 1.0), (3.0, 0.0), (0.0, 0.0)]],
    &[&[(3.5, 6.0), (1.0, 6.0), (0.0, 5.0), (0.0, 1.0), (1.0, 0.0), (3.0, 0.0), (4.0, 1.0), (4.0, 2.5), (3.0, 3.5), (0.0, 3.5)]],
    &[&[(0.0, 6.0), (4.0, 6.0), (1.5, 0.0)]],
    &[&[(1.0, 3.0), (0.0, 4.0), (0.0, 5.0), (1.0, 6.0), (3.0, 6.0), (4.0, 5.0), (4.0, 4.0), (3.0, 3.0), (1.0, 3.0),
        (0.0, 2.0), (0.0, 1.0), (1.0, 0.0), (3.0, 0.0), (4.0, 1.0), (4.0, 2.0), (3.0, 3.0)]],
    &[&[(0.5, 0.0), (3.0, 0.0), (4.0, 1.0), (4.0, 5.0), (3.0, 6.0), (1.0, 6.0), (0.0, 5.0), (0.0, 3.5), (1.0, 2.5), (4.0, 2.5)]],
    &[&[(0.0, 5.0), (1.0, 6.0), (3.0, 6.0), (4.0, 5.0), (4.0, 4.2), (2.0, 3.0), (2.0, 2.4)], &[(2.0, 0.1), (2.0, 0.2)]],
    &[&[(4.0, 4.4), (3.2, 5.2), (0.8, 5.2), (0.0, 4.4), (0.0, 3.8), (0.8, 3.0), (3.2, 3.0), (4.0, 2.2), (4.0, 1.6),
        (3.2, 0.8), (0.8, 0.8), (0.0, 1.6)], &[(2.0, 0.0), (2.0, 6.0)]],
];

/// The processor mark drawn white on the badge's 24×17 pt oval, in pt: a rounded-square outline
/// (`side`, corner radius `corner`, stroke width `frame`), `pins` round-capped pins on each side
/// (`gap` apart, `pin_len` long, `pin_w` wide) and a solid die in the middle. An original drawing,
/// no icon set. The same numbers as swift MeterModel.chip.
struct Chip { side: f64, corner: f64, frame: f64, pins: usize, gap: f64, pin_len: f64, pin_w: f64, die: f64, die_corner: f64 }
const CHIP: Chip = Chip { side: 7.4, corner: 1.2, frame: 1.3, pins: 3, gap: 2.1, pin_len: 1.9, pin_w: 1.1, die: 2.6, die_corner: 0.4 };

/// The white edge inside the badge's oval, in pt, so the badge shows on a bar of its own colour
/// (2026-12-10: a blue badge on a blue bar was barely seen). The same as swift MeterModel.ring.
const RING: f64 = 1.0;

/// RGBA pixels of the badge (swift AppDelegate.utilBar): a 24×17 pt oval coloured by `u`
/// in util_rgb (red idle → green busy; blue only with no boxes at all, gray with boxes but no
/// reading yet) with the white CHIP on it, and `boxes`, the number billing now, at its bottom-right
/// outside the oval, with `cost` (tray_cost) at its top-right: white on a `dark` bar, black on a
/// light one. `placing`, the requests still trying to get a box, sits orange at its bottom-left (none
/// at 0). A wide canvas moves the oval right to make room for it; a square one draws it in the
/// band under the oval, left of the count. boxes None = the count is unknown (tray_boxes): a gray
/// oval, whatever `u`, and "?". A white RING lines the oval's rim. 4×4 samples a pixel.
pub fn badge_icon(u: Option<f64>, boxes: Option<usize>, cost: Option<&str>, placing: usize, dark: bool, w: u32, h: u32) -> Vec<u8> {
    const WHITE: [f64; 3] = [255.0, 255.0, 255.0];
    const ORANGE: [f64; 3] = [255.0, 149.0, 0.0]; // swift NSColor.systemOrange
    let digit = if dark { WHITE } else { [0.0; 3] };
    let (fw, fh) = (w as f64, h as f64);
    // A wide (macOS) canvas puts the count beside the oval, 6 pt tall, and the total above it; a
    // square (Windows) one puts the count under it, in the band the full-width oval leaves, and has
    // no room for the total (the hover text has it). Either way the count is bottom-right.
    let square = w == h;
    let cost = if square { None } else { cost };
    let du = if square { (fh - 2.0 - (fw - 2.0) * 17.0 / 24.0) / 7.4 } else { fh / 18.0 }; // px per digit-grid unit
    let dw = labels_width(boxes, cost, du);
    let lw = if square { 0.0 } else { text_width(placing_label(placing).len(), du) };
    // The oval; y up.
    let ow = if square { fw - 2.0 } else { (fw - dw - lw - 2.0).min((fh - 2.0) * 24.0 / 17.0) };
    let oh = ow * 17.0 / 24.0;
    let (cx, cy) = if square { (fw / 2.0, fh - 1.0 - oh / 2.0) } else { (lw + (fw - dw - lw) / 2.0, fh / 2.0) };
    // The oval with its rim moved `inset` px in.
    let in_oval = |px: f64, py: f64, inset: f64| {
        ((px - cx) / (ow / 2.0 - inset)).powi(2) + ((py - cy) / (oh / 2.0 - inset)).powi(2) <= 1.0
    };
    // The chip, in pt from the oval's centre (ow px = 24 pt), drawn as swift drawChip strokes it.
    let in_chip = |px: f64, py: f64| {
        let (dx, dy) = ((px - cx) * 24.0 / ow, (py - cy) * 24.0 / ow);
        // Signed distance to a centred rounded square of half side `half` and corner radius `r`.
        let rsq = |half: f64, r: f64| {
            let (qx, qy) = (dx.abs() - half + r, dy.abs() - half + r);
            qx.max(0.0).hypot(qy.max(0.0)) + qx.max(qy).min(0.0) - r
        };
        // A pin along `u`, from the outline's middle outwards, `v` across it.
        let (h, k) = (CHIP.side / 2.0, (CHIP.pins - 1) as f64 / 2.0);
        let pin = |u: f64, v: f64| (0..CHIP.pins).any(|i| {
            (u - u.clamp(h, h + CHIP.pin_len)).hypot(v - (i as f64 - k) * CHIP.gap) <= CHIP.pin_w / 2.0
        });
        rsq(h, CHIP.corner).abs() <= CHIP.frame / 2.0 || rsq(CHIP.die / 2.0, CHIP.die_corner) <= 0.0
            || pin(dx.abs(), dy) || pin(dy.abs(), dx)
    };
    // The labels' strokes and ink, in grid units from the canvas' bottom-left (strokes 0.7 wide
    // each side of a line, 0.4 for the "$" so only the number is bold): right of the oval the count
    // on the bottom edge and the total on the top edge, the placing count at the bottom-left.
    let right = (fw - dw) / du;
    let mut segs = Vec::new();
    for (label, x0, dy, ink) in [
        (count_label(boxes), right, 0.7, digit),
        (cost.unwrap_or("").to_string(), right, fh / du - 6.7, digit),
        (placing_label(placing), 0.0, 0.7, ORANGE),
    ] {
        for (i, b) in label.bytes().enumerate() {
            let dx = x0 + 0.7 + i as f64 * 5.6;
            let glyph = match b { b'?' => 10, b'$' => 11, _ => (b - b'0') as usize };
            let r = if b == b'$' { 0.4 } else { 0.7 };
            for line in DIGITS[glyph] {
                segs.extend(line.windows(2).map(|p| ((p[0].0 + dx, p[0].1 + dy), (p[1].0 + dx, p[1].1 + dy), r, ink)));
            }
        }
    }
    let in_digits = |px: f64, py: f64| {
        let (gx, gy) = (px / du, py / du);
        segs.iter().find(|&&((ax, ay), (bx, by), r, _)| {
            let (vx, vy) = (bx - ax, by - ay);
            let t = (((gx - ax) * vx + (gy - ay) * vy) / (vx * vx + vy * vy)).clamp(0.0, 1.0);
            (gx - ax - vx * t).powi(2) + (gy - ay - vy * t).powi(2) <= r * r
        }).map(|s| s.3)
    };
    let fill = match (boxes, u) {
        (Some(0), _) => [0.0, 122.0, 255.0], // no boxes (swift noBoxBlue)
        (Some(_), Some(u)) => util_rgb(u).map(f64::from),
        _ => [115.0; 3], // no reading yet, or the count is unknown
    };
    let mut px = vec![0u8; (w * h * 4) as usize];
    for y in 0..h {
        for x in 0..w {
            let (mut sum, mut n) = ([0.0; 3], 0.0);
            for j in 0..4 {
                for i in 0..4 {
                    let (sx, sy) = (x as f64 + (i as f64 + 0.5) / 4.0, fh - (y + 1) as f64 + (j as f64 + 0.5) / 4.0);
                    let c = if in_chip(sx, sy) {
                        WHITE
                    } else if in_oval(sx, sy, 0.0) {
                        if in_oval(sx, sy, RING * ow / 24.0) { fill } else { WHITE } // ow px = 24 pt
                    } else if let Some(ink) = in_digits(sx, sy) {
                        ink
                    } else {
                        continue;
                    };
                    (0..3).for_each(|k| sum[k] += c[k]);
                    n += 1.0;
                }
            }
            if n > 0.0 {
                let i = ((y * w + x) * 4) as usize;
                (0..3).for_each(|k| px[i + k] = (sum[k] / n).round() as u8);
                px[i + 3] = (n / 16.0 * 255.0).round() as u8;
            }
        }
    }
    px
}

/// The hover text: why the count is unknown first (tray_boxes), then a header and one line per
/// listed box. Identical to the Swift app's (same fixture in both tests).
pub fn tip_text(snap: &model::Snapshot) -> String {
    if let Some(e) = &snap.error {
        return format!("GCPilot · OFFLINE — {e}");
    }
    let head: String = snap.project_errors.iter().map(|e| format!("⚠ {e} — box count unknown\n")).collect();
    if snap.rows.is_empty() {
        return head + "GCPilot · no boxes running";
    }
    let n = snap.rows.len();
    let avg = overall_util(snap).map(|u| format!(" · avg {}%", u.round() as i64)).unwrap_or_default();
    let mut lines = vec![format!(
        "GCPilot · {n} {}{avg} · ${:.2}/hr",
        if n == 1 { "box" } else { "boxes" },
        snap.hr
    )];
    for r in &snap.rows {
        let util = match crate::util_text(r, "average", box_source(r)) {
            t if t.is_empty() => "util —".into(),
            t => t,
        };
        let rate = if r.estimated { "$?/hr".into() } else { format!("${:.2}/hr", r.hr) };
        let prov = if r.spot { "spot" } else { "on-demand" };
        let net = net_text(r).map(|t| format!(" · {t}")).unwrap_or_default();
        lines.push(format!("{} · {} · {prov} · {util} · {rate}{net}", r.name, r.label));
    }
    head + &lines.join("\n")
}

/// A box's network rate shows from this many bytes/s: idle traffic (agents, SSH) measured at most
/// 0.16 MB/s on 9 running boxes (2026-10-28), so a download or upload stands out.
const NET_BUSY_BPS: f64 = 1e6;

/// "↓85 MB/s", "↑12 MB/s" or "↓85 ↑12 MB/s": the directions moving at least NET_BUSY_BPS. None = idle
/// or no reading. Explains GPUs sitting idle while the box downloads or uploads. Same as swift
/// MeterModel.netText.
pub fn net_text(r: &model::Row) -> Option<String> {
    let parts: Vec<String> = [("↓", r.net_in), ("↑", r.net_out)]
        .into_iter()
        .filter_map(|(a, v)| v.filter(|&v| v >= NET_BUSY_BPS).map(|v| format!("{a}{}", (v / 1e6).round() as i64)))
        .collect();
    (!parts.is_empty()).then(|| parts.join(" ") + " MB/s")
}

/// The tray number: boxes billing now. None = not fully known, so a gray icon with "?": offline (a
/// failed sign-in is an error snapshot too), or a project failed to list, which leaves the count a
/// lower bound. Same rule as swift MeterModel.trayBoxes.
pub fn tray_boxes(snap: &model::Snapshot) -> Option<usize> {
    (snap.error.is_none() && snap.project_errors.is_empty()).then_some(snap.rows.len())
}

/// Top-left of a `tip`-sized window beside the tray `icon`, in logical px ([x, y, w, h] rects):
/// centred below the icon when it sits in the top half of its monitor (the macOS menu bar), above
/// it otherwise (the Windows taskbar), clamped onto the monitor.
pub fn tip_origin(icon: [f64; 4], mon: [f64; 4], tip: (f64, f64)) -> (f64, f64) {
    let ([ix, iy, iw, ih], [mx, my, mw, mh], (tw, th)) = (icon, mon, tip);
    let x = (ix + iw / 2.0 - tw / 2.0).min(mx + mw - tw - 4.0).max(mx + 4.0);
    let y = if iy + ih / 2.0 < my + mh / 2.0 { iy + ih + 4.0 } else { iy - th - 4.0 };
    (x, y.min(my + mh - th).max(my))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The shared hover fixture — the Swift selfcheck pins the same text.
    fn fixture() -> model::Snapshot {
        let gpu = |u: f64| model::GpuStat { util: Some(u), ..Default::default() };
        let row = |name: &str, label: &str, gpus: i64, stats: Vec<model::GpuStat>, cpu: Option<f64>, hr: f64, spot: bool| model::Row {
            name: name.into(),
            label: label.into(),
            gpus,
            gpu_stats: stats,
            cpu_pct: cpu,
            hr,
            spot,
            ..Default::default()
        };
        model::Snapshot {
            rows: vec![
                row("alice-h100-8g", "8×H100", 8, vec![gpu(60.0), gpu(62.0)], Some(30.0), 47.0232, true),
                row("alice-e2-standard-8", "CPU", 0, vec![], Some(12.0), 0.268, false),
                row("x-a100", "1×A100", 1, vec![], None, 3.0, true),
            ],
            hr: 50.29,
            ..Default::default()
        }
    }

    #[test]
    fn hover_text_lists_every_machine() {
        let s = fixture();
        assert_eq!(overall_util(&s), Some(36.5)); // mean(61, 12): the A100 has no reading
        // A GPU box counts its GPUs only: its CPU never stands in, not even when the GPUs report nothing.
        let mut gpu_no_stats = fixture();
        gpu_no_stats.rows.retain(|r| r.name == "x-a100");
        gpu_no_stats.rows[0].cpu_pct = Some(40.0);
        assert_eq!(overall_util(&gpu_no_stats), None);
        assert_eq!(
            tip_text(&s),
            "GCPilot · 3 boxes · avg 37% · $50.29/hr\n\
             alice-h100-8g · 8×H100 · spot · GPU 61% · $47.02/hr\n\
             alice-e2-standard-8 · CPU · on-demand · CPU 12% · $0.27/hr\n\
             x-a100 · 1×A100 · spot · util — · $3.00/hr"
        );
        assert_eq!(tip_text(&model::Snapshot::failure("HTTP 504")), "GCPilot · OFFLINE — HTTP 504");
        assert_eq!(tip_text(&model::Snapshot::default()), "GCPilot · no boxes running");
        // The count not fully known (signed out, offline, a project failed to list): None — a gray
        // "?" — and the hover says why first.
        let signed_out = model::Snapshot::failure("gcloud auth failed — run: gcloud auth login");
        let mut failed = fixture();
        failed.project_errors = vec!["project demo-project: HTTP 403: denied".into()];
        assert_eq!([&s, &signed_out, &model::Snapshot::failure("HTTP 504"), &failed].map(tray_boxes), [Some(3), None, None, None]);
        assert_eq!(tip_text(&signed_out), "GCPilot · OFFLINE — gcloud auth failed — run: gcloud auth login");
        assert_eq!(tip_text(&failed), "⚠ project demo-project: HTTP 403: denied — box count unknown\n".to_owned() + &tip_text(&s));
        // The total above the count: whole dollars, half up; none while the count is unknown or zero.
        let cost = |hr: f64| tray_cost(&model::Snapshot { hr, ..fixture() });
        assert_eq!((cost(50.29), cost(86.72), cost(86.49), cost(86.5)), (Some("50$".into()), Some("87$".into()), Some("86$".into()), Some("87$".into())));
        assert_eq!((tray_cost(&failed), tray_cost(&model::Snapshot::default())), (None, None));
        let mut one = fixture();
        one.rows.truncate(1);
        one.rows[0].estimated = true;
        assert!(tip_text(&one).starts_with("GCPilot · 1 box · avg 61% · "));
        assert!(tip_text(&one).ends_with(" · GPU 61% · $?/hr"));
        one.rows[0].gpu_stats.clear();
        assert!(!tip_text(&one).contains("avg")); // U = nil drops the avg part
    }

    /// The network rate shows only for directions at or above NET_BUSY_BPS, and rides on the box's
    /// hover line. Mirrors the net check in swift/selfcheck.sh.
    #[test]
    fn net_rate_on_the_hover_line() {
        let mut s = fixture();
        assert_eq!(net_text(&s.rows[0]), None, "no reading = nothing shown");
        (s.rows[0].net_in, s.rows[0].net_out) = (Some(85_200_000.0), Some(160_000.0));
        assert_eq!(net_text(&s.rows[0]).as_deref(), Some("↓85 MB/s"), "an idle direction stays out");
        s.rows[0].net_out = Some(2_490_000.0);
        assert_eq!(net_text(&s.rows[0]).as_deref(), Some("↓85 ↑2 MB/s"));
        assert!(tip_text(&s).lines().nth(1).unwrap().ends_with(" · ↓85 ↑2 MB/s"), "{}", tip_text(&s));
    }

    #[test]
    fn icon_gradient() {
        assert_eq!(util_rgb(0.0), [215, 0, 21]);
        assert_eq!(util_rgb(50.0), [245, 184, 61]);
        assert_eq!(util_rgb(100.0), [61, 207, 143]);
        assert_eq!(util_rgb(-5.0), util_rgb(0.0));
        assert_eq!(util_rgb(250.0), util_rgb(100.0));
    }

    /// The oval takes one colour, with the white chip on it: pixels picked fully inside the oval
    /// (2 px a pt here, the centre at (25, 18)).
    #[test]
    fn badge_is_one_colour() {
        let at = |px: &[u8], w: u32, x: u32, y: u32| -> [u8; 4] {
            let i = ((y * w + x) * 4) as usize;
            [px[i], px[i + 1], px[i + 2], px[i + 3]]
        };
        let (gray, blue) = ([115, 115, 115, 255], [0, 122, 255, 255]);
        let (red, amber, green) = ([215, 0, 21, 255], [245, 184, 61, 255], [61, 207, 143, 255]);
        let badge = |u, n| {
            let (w, h) = icon_size(n, None, 0);
            (badge_icon(u, n, None, 0, false, w, h), w)
        };
        let (offline, w) = badge(Some(100.0), None);
        assert_eq!(icon_size(None, None, 0), icon_size(Some(1), None, 0)); // "?" takes one digit's room: the count is unknown
        assert_eq!((at(&offline, w, 8, 26), at(&offline, w, 8, 10)), (gray, gray)); // unknown count: gray, even with a reading
        // Rightwards from the centre on the middle row: the die, the fill inside the outline, the
        // outline, the middle right pin.
        let white = [255, 255, 255, 255];
        assert_eq!([25, 29, 32, 35].map(|x| at(&offline, w, x, 18)), [white, gray, white, white]);
        assert_eq!((at(&offline, w, 0, 0)[3], at(&offline, w, 49, 35)[3]), (0, 0)); // outside the oval
        // The whole oval takes one colour: blue only with no boxes at all, else the util gradient.
        let (none, w0) = badge(None, Some(0));
        assert_eq!((at(&none, w0, 8, 26), at(&none, w0, 8, 10)), (blue, blue));
        for (u, want) in [(0.0, red), (50.0, amber), (100.0, green)] {
            let (px, w) = badge(Some(u), Some(2));
            assert_eq!((at(&px, w, 8, 26), at(&px, w, 8, 10)), (want, want), "u = {u}");
        }
        // A white edge inside the rim, in every state: the oval's left end and top on its centre lines.
        for (u, n) in [(Some(100.0), None), (None, Some(0)), (Some(0.0), Some(2)), (None, Some(1))] {
            let (px, w) = badge(u, n);
            assert_eq!((at(&px, w, 1, 18), at(&px, w, 25, 1)), (white, white), "u = {u:?}, boxes = {n:?}");
        }
        let (unread, w) = badge(None, Some(1)); // boxes, no reading yet: gray, not blue
        assert_eq!(at(&unread, w, 8, 26), gray);
        // The count: right of the oval, bottom-aligned, wider for more digits; black on a light bar,
        // white on a dark one. Edge pixels are partly covered, so any alpha counts.
        let ink = |(px, w): (Vec<u8>, u32), rgb: [u8; 3]| -> Vec<(u32, u32)> {
            (0..36).flat_map(|y| (0..w).map(move |x| (x, y)))
                .filter(|&(x, y)| { let p = at(&px, w, x, y); p[3] > 0 && p[..3] == rgb }).collect()
        };
        let (one, twelve) = (ink(badge(None, Some(1)), [0, 0, 0]), ink(badge(None, Some(12)), [0, 0, 0]));
        assert!(!one.is_empty() && twelve.len() > one.len());
        assert!(one.iter().all(|&(x, y)| x >= 50 && y >= 18), "outside the oval, in the lower half");
        assert!(one.iter().any(|&(_, y)| y == 35), "on the bottom edge");
        let unknown = ink(badge(None, None), [0, 0, 0]); // "?": its own glyph, where a digit goes
        assert!(!unknown.is_empty() && unknown != one && unknown.iter().all(|&(x, y)| x >= 50 && y >= 18));
        let (w1, h1) = icon_size(Some(1), None, 0);
        let on_dark = ink((badge_icon(None, Some(1), None, 0, true, w1, h1), w1), [255, 255, 255]);
        assert_eq!(on_dark.iter().filter(|&&(x, _)| x >= 50).count(), one.len(), "the same digit, white");
        // The total: right of the oval in the upper half, the count unmoved below it; "87$" is 3 glyphs wide.
        let (wc, hc) = icon_size(Some(1), Some("87$"), 0);
        assert_eq!((wc, hc), icon_size(Some(123), None, 0));
        let with_cost = ink((badge_icon(None, Some(1), Some("87$"), 0, false, wc, hc), wc), [0, 0, 0]);
        let (top, bottom): (Vec<_>, Vec<_>) = with_cost.into_iter().partition(|&(_, y)| y < 18);
        assert_eq!(bottom, one, "the count is where it was");
        assert!(!top.is_empty() && top.iter().all(|&(x, _)| x >= 50) && top.iter().any(|&(_, y)| y == 0), "on the top edge");
        let top_ink = |c: &str| {
            let (w, h) = icon_size(Some(1), Some(c), 0);
            ink((badge_icon(None, Some(1), Some(c), 0, false, w, h), w), [0, 0, 0]).iter().filter(|&&(_, y)| y < 18).count()
        };
        assert!(top_ink("8$") > top_ink("8") + 20, "the $ glyph draws");
        // Requests still trying to get a box: orange at the bottom-left, outside the oval, which moves
        // right for it; the count keeps its place from the right edge. None at 0.
        let (wp, hp) = icon_size(Some(1), None, 4);
        let lw = wp - w1;
        assert_eq!((lw, hp), (11, 36)); // one glyph at 2 px a unit
        let placing = badge_icon(Some(100.0), Some(1), None, 4, false, wp, hp);
        let orange = ink((placing.clone(), wp), [255, 149, 0]);
        assert!(!orange.is_empty() && orange.iter().all(|&(x, y)| x < lw && y >= 18), "left of the oval, in the lower half");
        assert!(orange.iter().any(|&(_, y)| y == 35), "on the bottom edge");
        assert_eq!((at(&placing, wp, lw + 8, 26), at(&placing, wp, lw + 8, 10)), (green, green)); // the oval, moved right
        let count: Vec<_> = ink((placing, wp), [0, 0, 0]).into_iter().map(|(x, y)| (x - lw, y)).collect();
        assert_eq!(count, one, "the count, unmoved from the right edge");
        let sq = badge_icon(Some(100.0), Some(12), None, 0, false, 32, 32); // Windows' square canvas: the count under the oval
        assert_eq!((at(&sq, 32, 1, 12), at(&sq, 32, 3, 12)), (white, green)); // the oval keeps its full width
        assert_eq!(at(&sq, 32, 1, 31)[3], 0); // bottom-left: nothing
        assert!((20..32).any(|x| at(&sq, 32, x, 30)[3] > 0), "the count, bottom-right");
        assert_eq!(badge_icon(Some(100.0), Some(12), Some("87$"), 0, false, 32, 32), sq, "no room for the total: it stays in the hover");
        let sqp = badge_icon(Some(100.0), Some(12), None, 3, false, 32, 32); // the placing count fits the band's left end
        assert!((0..8).any(|x| { let p = at(&sqp, 32, x, 30); p[3] > 0 && p[..3] == [255, 149, 0] }), "orange, bottom-left");
        assert_eq!(at(&sqp, 32, 3, 12), green); // the oval stays put
    }

    #[test]
    fn tip_sits_beside_the_icon_on_screen() {
        let mac = [0.0, 0.0, 1440.0, 900.0];
        assert_eq!(tip_origin([1200.0, 0.0, 30.0, 24.0], mac, (300.0, 100.0)), (1065.0, 28.0)); // below
        assert_eq!(tip_origin([1420.0, 0.0, 20.0, 24.0], mac, (300.0, 100.0)).0, 1136.0); // clamped right
        let win = [0.0, 0.0, 1920.0, 1080.0];
        assert_eq!(tip_origin([1800.0, 1040.0, 24.0, 40.0], win, (300.0, 120.0)), (1616.0, 916.0)); // above
    }
}
