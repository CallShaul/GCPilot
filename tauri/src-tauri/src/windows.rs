//! Accrued-cost window reconstruction — ports `windowedCost` + `userOf` from
//! GCPClient.swift / Model.swift. MONEY-CRITICAL: rebuilds real box lifespans from
//! audit-log create/delete intervals plus currently-running uptime, then accrues
//! cost (priced) or GPU-hours (unpriced) into the day/week/month/half/year windows,
//! the per-user leaderboard, and the raw intervals the usage-over-time plot needs.

use crate::config;
use crate::model::{AuditEvent, CostInterval, GceBox, UserSpend, WindowsData, LEADER_PERIODS};
use chrono::Utc;
use std::collections::{BTreeMap, HashMap, HashSet};

/// A reconstructed box-lifespan interval (Swift's local `IV` tuple).
struct Iv {
    start: f64,
    end: f64,
    rate: f64,
    gpus: i64,
    user: String,
    mine: bool,
}

/// `factor`: $ (rate) for money, or GPUs for GPU-hours — the display windows/board
/// use the requested `priced` unit.
fn factor(iv: &Iv, priced: bool) -> f64 {
    if priced {
        iv.rate
    } else {
        iv.gpus as f64
    }
}

/// Overlap of an interval with the last `hours` window, weighted by `factor`.
/// ov = min(end, now) - max(start, now - hours*3600); contributes only when ov > 0.
fn overlap(iv: &Iv, hours: f64, now: f64, priced: bool) -> f64 {
    let ov = iv.end.min(now) - iv.start.max(now - hours * 3600.0);
    if ov > 0.0 {
        factor(iv, priced) * ov / 3600.0
    } else {
        0.0
    }
}

/// Best-effort username from a box name: first token that isn't a run-id hash,
/// a shape (h100/8g/a100…), or infra noise (sky/mig/head…). Faithful to
/// `userOf(_:)` in Model.swift (split omits empty subsequences).
pub fn user_of(name: &str) -> String {
    let lower = name.to_lowercase();
    // split(separator:) in Swift omits empty subsequences — filter empties to match.
    let toks: Vec<&str> = lower.split('-').filter(|t| !t.is_empty()).collect();
    for t in &toks {
        if !is_noise(t) {
            return t.to_string();
        }
    }
    if let Some(t) = toks.first() {
        return t.to_string();
    }
    name.to_string()
}

fn is_noise(t: &str) -> bool {
    const INFRA: [&str; 9] = [
        "sky", "mig", "vm", "instance", "group", "head", "compute", "worker", "default",
    ];
    if INFRA.contains(&t) {
        return true;
    }
    // run-id hash: 6+ hex chars, or 4+ with a digit (SkyPilot's sky-3f9a-…).
    if (t.len() >= 6 || (t.len() >= 4 && t.chars().any(|c| c.is_ascii_digit()))) && t.chars().all(|c| c.is_ascii_hexdigit()) {
        return true;
    }
    if is_shape(t) {
        return true;
    }
    // pure number.
    if !t.is_empty() && t.chars().all(|c| c.is_ascii_digit()) {
        return true;
    }
    false
}

/// A machine shape token: letters then digits (h100, gb200, l4, a3, h200x8) or digits then letters (8g,
/// 80gb), 1-2 letters each — not a handle with digits (bob2, user01). isShape in Model.swift.
pub fn is_shape(t: &str) -> bool {
    let lead = t.chars().take_while(|c| c.is_ascii_lowercase()).count();
    let digits = t[lead..].chars().take_while(|c| c.is_ascii_digit()).count();
    let rest = &t[lead + digits..];
    digits > 0
        && match lead {
            1 | 2 => rest.is_empty() || (rest.len() > 1 && rest.starts_with('x') && rest[1..].chars().all(|c| c.is_ascii_digit())),
            0 => (1..=2).contains(&rest.len()) && rest.chars().all(|c| c.is_ascii_lowercase()),
            _ => false,
        }
}

/// One run of a box rebuilt from its audit entries: an insert (or a restart) to its end, or to now.
pub struct Run<'a> {
    pub start: f64,
    pub end: f64,
    /// The insert that opened the run: its machine type, GPUs, region, spot flag and name. A restart's
    /// entry names no machine type, so a restart runs as the run before it.
    pub shape: &'a AuditEvent,
}

/// Every run in the audit history, the one walk the windows and the advisor share. A run that never
/// ended closes at `now` unless its box is running (that box counts by its uptime instead). Grouped by
/// project, zone and name: a name is unique per zone of one project only, and two boxes' entries must
/// not interleave. `running` matches on zone + name, as a box's project may be listed by number.
pub fn runs<'a>(events: &'a [AuditEvent], running: &[GceBox], now: f64) -> Vec<Run<'a>> {
    let mut by_box: BTreeMap<(&str, &str, &str), Vec<&AuditEvent>> = BTreeMap::new();
    for e in events {
        by_box.entry((e.project.as_str(), e.zone.as_str(), e.name.as_str())).or_default().push(e);
    }
    let running: HashSet<(&str, &str)> = running.iter().map(|b| (b.zone.as_str(), b.name.as_str())).collect();
    let mut out = Vec::new();
    for ((_, zone, name), mut evs) in by_box {
        evs.sort_by_key(|e| e.time);
        let (mut open, mut last): (Option<(f64, &AuditEvent)>, Option<&AuditEvent>) = (None, None);
        for e in evs {
            if !e.insert {
                if let Some((start, shape)) = open.take() {
                    out.push(Run { start, end: e.time as f64, shape });
                    last = Some(shape);
                }
            } else if open.is_none() {
                open = Some((e.time as f64, if e.mt.is_empty() { last.unwrap_or(e) } else { e }));
            }
        }
        if let Some((start, shape)) = open.filter(|_| !running.contains(&(zone, name))) {
            out.push(Run { start, end: now, shape });
        }
    }
    out
}

/// Actual accrued cost (priced) or GPU-hours (unpriced) per window, from real box
/// lifespans: audit-log runs (torn-down boxes) plus currently-running boxes by their uptime.
/// `prefix` is the lowercased name filter ("" = all). `rate(mt, region, spot, accel, gpus)` returns
/// $/hr (0 when unpriced) — the attached GPUs are what prices an n1 host. `denied` is the set of
/// projects whose audit logs were unavailable. `running` is every running box, gpuOnly or not: one
/// missing from it would read as dead and be billed until now. `gpu_only` (Settings.gpuOnly) keeps
/// CPU-only boxes out of the windows and board.
#[allow(clippy::too_many_arguments)]
pub fn windowed_cost(
    events: &[AuditEvent],
    running: &[GceBox],
    prefix: &str,
    priced: bool,
    gpu_only: bool,
    denied: &HashSet<String>,
    rate: &dyn Fn(&str, &str, bool, &str, i64) -> f64,
) -> WindowsData {
    let now = Utc::now().timestamp() as f64;
    let mine = |name: &str| prefix.is_empty() || name.to_lowercase().contains(prefix);
    let shown = |b: &&GceBox| !gpu_only || b.gpus > 0;

    let mut intervals: Vec<Iv> = Vec::new();
    for run in runs(events, running, now) {
        let e = run.shape;
        let r = rate(&e.mt, &e.region, e.spot, &e.accel, e.gpus);
        // GPU boxes always (their GPU-hours count unpriced); any other once it's priced, unless
        // gpuOnly keeps CPU-only boxes out.
        if e.gpus > 0 || config::is_gpu(&e.mt) || (!gpu_only && r > 0.0) {
            intervals.push(Iv { start: run.start, end: run.end, rate: r, gpus: e.gpus, user: user_of(&e.name), mine: mine(&e.name) });
        }
    }

    // Currently-running boxes: exact lifespan from age (NOT closed from audit above).
    for b in running.iter().filter(shown) {
        intervals.push(Iv {
            start: now - b.age,
            end: now,
            rate: rate(&b.mt, &b.region, b.spot, &b.accel, b.gpus),
            gpus: b.gpus,
            user: user_of(&b.name),
            mine: mine(&b.name),
        });
    }

    let cost = |h: f64| -> f64 {
        intervals
            .iter()
            .filter(|iv| iv.mine)
            .map(|iv| overlap(iv, h, now, priced))
            .sum::<f64>()
    };

    let mut w = WindowsData {
        day: cost(24.0),
        week: cost(168.0),
        month: cost(730.0),
        half: cost(4380.0),
        year: cost(8760.0),
        ..Default::default()
    };

    // Per-user board over ALL intervals (org-wide, not just mine).
    for (raw, hours) in LEADER_PERIODS {
        let mut by_user: HashMap<String, f64> = HashMap::new();
        for iv in &intervals {
            *by_user.entry(iv.user.clone()).or_insert(0.0) += overlap(iv, hours, now, priced);
        }
        let mut spends: Vec<UserSpend> = by_user
            .into_iter()
            .filter(|(_, s)| *s > 0.0)
            .map(|(user, spend)| UserSpend { user, spend })
            .collect();
        spends.sort_by(|a, b| b.spend.total_cmp(&a.spend));
        w.spend_board.insert(raw.to_string(), spends);
    }

    // Raw lifespans of your boxes (clamped to now) for the usage-over-time plot.
    w.cost_intervals = intervals
        .iter()
        .filter(|iv| iv.mine)
        .map(|iv| CostInterval {
            start: iv.start as i64,
            end: iv.end.min(now) as i64,
            rate: iv.rate,
            gpus: iv.gpus,
        })
        .collect();

    // Any project whose audit logs were unreadable makes every window partial: a box of yours that ran
    // there this year and is gone now is missing from the totals, whatever runs there today.
    w.cost_incomplete = !denied.is_empty();
    w // billing_failed stays false here — set by the caller on a BigQuery failure
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn user_of_cases() {
        // First real token wins over shape/number noise.
        assert_eq!(user_of("alice-h100-8g-run"), "alice");
        // Infra noise ("sky") + shape noise ("a3") skipped.
        assert_eq!(user_of("sky-a3-node"), "node");
        // All tokens are noise (sky / shape / hash / worker) → fall back to first token.
        assert_eq!(user_of("sky-h100x8-abc123def456-worker"), "sky");
        // A pure hash falls back sensibly to itself.
        assert_eq!(user_of("deadbeef"), "deadbeef");
        // A pure number falls back sensibly to itself.
        assert_eq!(user_of("12345"), "12345");
        // A handle with digits is a user, not a shape; a short SkyPilot hash is still noise.
        assert_eq!(user_of("bob2-h100-8g-train"), "bob2");
        assert_eq!(user_of("sky-3f9a-alice-head"), "alice");
    }

    #[test]
    fn windowed_cost_running_box() {
        // One running box: 1h of uptime on an 8×H100 spot node at $40/hr.
        let b = GceBox {
            name: "trainbox".into(),
            mt: "a3-highgpu-8g".into(),
            gpus: 8,
            spot: true,
            age: 3600.0,
            project: "proj-a".into(),
            ..Default::default()
        };
        let running = vec![b];
        let denied: HashSet<String> = HashSet::new();
        let rate = |_: &str, _: &str, _: bool, _: &str, _: i64| 40.0_f64;

        // Priced: one hour at $40/hr ⇒ day ≈ 40.
        let w = windowed_cost(&[], &running, "", true, false, &denied, &rate);
        assert!((w.day - 40.0).abs() < 1e-6, "priced day = {}", w.day);
        assert!(!w.cost_incomplete);
        // Board keeps the (positive-spend) user under the "Weekly" rawValue.
        let weekly = w.spend_board.get("Weekly").expect("weekly board");
        assert_eq!(weekly.len(), 1);
        assert_eq!(weekly[0].user, "trainbox");
        assert!((weekly[0].spend - 40.0).abs() < 1e-6);
        // One mine interval recorded for the plot, 8 GPUs.
        assert_eq!(w.cost_intervals.len(), 1);
        assert_eq!(w.cost_intervals[0].gpus, 8);
        assert!((w.cost_intervals[0].rate - 40.0).abs() < 1e-6);

        // Unpriced: gpus is the factor ⇒ 8 GPU-hours over the hour ⇒ day ≈ 8.
        let w2 = windowed_cost(&[], &running, "", false, false, &denied, &rate);
        assert!((w2.day - 8.0).abs() < 1e-6, "unpriced day = {}", w2.day);
    }

    #[test]
    fn windowed_cost_denied_and_prefix() {
        let b = GceBox {
            name: "trainbox".into(),
            mt: "a3-highgpu-8g".into(),
            gpus: 8,
            spot: true,
            age: 3600.0,
            project: "proj-a".into(),
            ..Default::default()
        };
        let running = vec![b];
        let rate = |_: &str, _: &str, _: bool, _: &str, _: i64| 40.0_f64;

        // A denied project flags the pass incomplete, with or without a box of yours running there now:
        // its gone boxes are missing from the windows either way.
        let mut denied: HashSet<String> = HashSet::new();
        denied.insert("proj-a".into());
        let w = windowed_cost(&[], &running, "", true, false, &denied, &rate);
        assert!(w.cost_incomplete);
        assert!(windowed_cost(&[], &running, "zzz", true, false, &denied, &rate).cost_incomplete);
        assert!(windowed_cost(&[], &[], "", true, false, &denied, &rate).cost_incomplete);

        // A prefix that does not match the box name zeroes MY windows but the box
        // still appears on the org-wide board.
        let none: HashSet<String> = HashSet::new();
        let w2 = windowed_cost(&[], &running, "zzz", true, false, &none, &rate);
        assert_eq!(w2.day, 0.0);
        assert!(w2.cost_intervals.is_empty());
        assert_eq!(w2.spend_board.get("Weekly").map(|v| v.len()), Some(1));
    }

    #[test]
    fn windowed_cost_audit_interval() {
        // A torn-down box: insert then delete 2h apart, both inside the day window.
        let now = Utc::now().timestamp();
        let events = vec![
            AuditEvent {
                name: "alice-a3-run".into(),
                insert: true,
                time: now - 3 * 3600,
                mt: "a3-highgpu-8g".into(),
                region: "us-central1".into(),
                spot: true,
                gpus: 8,
                ..Default::default()
            },
            AuditEvent {
                name: "alice-a3-run".into(),
                insert: false,
                time: now - 3600,
                mt: "a3-highgpu-8g".into(),
                region: "us-central1".into(),
                spot: true,
                gpus: 8,
                ..Default::default()
            },
        ];
        let denied: HashSet<String> = HashSet::new();
        let rate = |_: &str, _: &str, _: bool, _: &str, _: i64| 10.0_f64;
        let w = windowed_cost(&events, &[], "", true, false, &denied, &rate);
        // 2 hours at $10/hr ⇒ $20 accrued in the day window.
        assert!((w.day - 20.0).abs() < 1e-6, "audit day = {}", w.day);
        assert_eq!(w.cost_intervals.len(), 1);
        // Stopped (STOP termination / Run-for cap), started again, then deleted: both runs count, the
        // second at the first's rate (a start's entry has no machine type). Same fixture as Swift's.
        let at = |insert: bool, h: i64, mt: &str| AuditEvent {
            name: "bob-a3".into(), insert, time: now - h * 3600, mt: mt.into(), gpus: if mt.is_empty() { 0 } else { 8 },
            ..Default::default()
        };
        let events = [at(true, 5, "a3-highgpu-8g"), at(false, 4, ""), at(true, 3, ""), at(false, 2, "")];
        let w = windowed_cost(&events, &[], "", true, false, &denied, &rate);
        assert!((w.day - 20.0).abs() < 1e-6, "restarted day = {}", w.day);
        assert_eq!(w.cost_intervals.iter().map(|c| c.gpus).collect::<Vec<_>>(), [8, 8]);
    }

    /// CPU-only and n1+attached-GPU boxes used to drop out of the torn-down spend: only bundled-GPU
    /// machine types opened an interval, and nothing priced an n1 host by its GPUs.
    #[test]
    fn priced_cpu_and_attached_gpu_boxes_count() {
        let now = Utc::now().timestamp();
        let ev = |name: &str, insert: bool, h: i64, mt: &str, accel: &str, gpus: i64| AuditEvent {
            name: name.into(),
            insert,
            time: now - h * 3600,
            mt: mt.into(),
            region: "us-central1".into(),
            zone: "us-central1-a".into(),
            accel: accel.into(),
            gpus,
            ..Default::default()
        };
        let events = vec![
            ev("bob-t4", true, 3, "n1-standard-8", "T4", 1), // 1h
            ev("bob-t4", false, 2, "", "", 0),
            ev("bob-cpu", true, 3, "n2-standard-8", "", 0), // 2h
            ev("bob-cpu", false, 1, "", "", 0),
            ev("bob-odd", true, 3, "x9-custom-4", "", 0), // unpriced and no GPU → left out
            ev("bob-odd", false, 1, "", "", 0),
        ];
        let running = vec![GceBox {
            name: "carol-l4".into(),
            mt: "g2-standard-4".into(),
            zone: "us-central1-a".into(),
            accel: "L4".into(),
            gpus: 1,
            age: 3600.0,
            ..Default::default()
        }];
        // The catalogs: an n1 host prices only together with its attached GPU.
        let rate = |mt: &str, _: &str, _: bool, accel: &str, n: i64| match (mt, accel, n) {
            ("n1-standard-8", "T4", 1) => 0.73,
            ("n2-standard-8", _, _) => 0.39,
            ("g2-standard-4", _, _) => 0.71,
            _ => 0.0,
        };
        let w = windowed_cost(&events, &running, "", true, false, &HashSet::new(), &rate);
        assert!((w.day - (0.73 + 2.0 * 0.39 + 0.71)).abs() < 1e-6, "day = {}", w.day);
        assert_eq!(w.cost_intervals.iter().map(|c| c.gpus).sum::<i64>(), 2); // T4 + L4, the CPU box has none
        let board: Vec<&str> = w.spend_board["Weekly"].iter().map(|u| u.user.as_str()).collect();
        assert_eq!(board, ["bob", "carol"]);
        // gpuOnly: CPU-only boxes leave the windows and the board, torn down (bob-cpu) or running
        // (carol-cpu, whose audit insert must not then read as a dead box billed until now).
        let mut events = events;
        events.push(ev("carol-cpu", true, 5, "n2-standard-8", "", 0));
        let mut running = running;
        running.push(GceBox {
            name: "carol-cpu".into(), mt: "n2-standard-8".into(), zone: "us-central1-a".into(), age: 3600.0, ..Default::default()
        });
        let w = windowed_cost(&events, &running, "", true, true, &HashSet::new(), &rate);
        assert!((w.day - (0.73 + 0.71)).abs() < 1e-6, "gpuOnly day = {}", w.day);
        assert_eq!(w.spend_board["Weekly"].iter().map(|u| u.user.as_str()).collect::<Vec<_>>(), ["bob", "carol"]);
    }

    /// Two boxes of one name in two zones (a spot and an on-demand request may share it) are two boxes:
    /// spot $10/hr for 2h, on-demand $30/hr for 3h. By name alone their events interleaved and B's
    /// hours vanished ($20). Same fixture as the Swift selfcheck.
    #[test]
    fn same_name_in_two_zones() {
        let now = Utc::now().timestamp();
        let ev = |insert: bool, h: i64, zone: &str, spot: bool| AuditEvent {
            name: "alice-h100-8g-box".into(),
            insert,
            time: now - h * 3600,
            mt: if insert { "a3-highgpu-8g".into() } else { String::new() },
            region: "us-central1".into(),
            zone: zone.into(),
            spot,
            gpus: if insert { 8 } else { 0 },
            ..Default::default()
        };
        let events = [ev(true, 5, "us-central1-a", true), ev(false, 3, "us-central1-a", false),
                      ev(true, 4, "us-central1-b", false), ev(false, 1, "us-central1-b", false)];
        let rate = |_: &str, _: &str, spot: bool, _: &str, _: i64| if spot { 10.0 } else { 30.0 };
        let w = windowed_cost(&events, &[], "", true, false, &HashSet::new(), &rate);
        assert!((w.day - 110.0).abs() < 1e-6, "day = {}", w.day);
        // The same name in the same zone of two scanned projects (Add machine's names are predictable):
        // dev over 5h→3h and prod over 4h→1h, which by zone + name alone dropped prod's 3 hours.
        let mut events = events;
        for (i, e) in events.iter_mut().enumerate() {
            (e.project, e.zone) = (if i < 2 { "dev" } else { "prod" }.into(), "us-central1-a".into());
        }
        let w = windowed_cost(&events, &[], "", true, false, &HashSet::new(), &rate);
        assert!((w.day - 110.0).abs() < 1e-6, "two projects day = {}", w.day);
    }
}
