//! Commitment (CUD) advisor — the Committed-Use-Discount recommendation engine.
//!
//! Ports `GCPClient.advisor(lookbackDays:floorPct:)` from `GCPClient.swift` VERBATIM.
//! **MONEY-CRITICAL**: every dollar formula, discount, and threshold below is a
//! MUST-MATCH item (mirrors the GCPClient.swift advisor). Advisory only — this never purchases.
//!
//! This module is PURE COMPUTATION (no network, no I/O). The caller fetches the
//! audit events + running-box list and supplies an on-demand rate closure; we
//! reconstruct on-demand-vs-spot GPU usage per (gpuKey, region) and estimate the
//! floor-commit savings/liability. An unpriced segment is kept at $0/GPU, as Swift's `rate`
//! returns 0: its GPUs still count, and the `per_gpu_od > 0` check keeps it from a $0 CUD rec.

use crate::config;
use crate::model::{AuditEvent, GceBox};
use std::collections::BTreeMap;

/// One Committed-Use-Discount recommendation (advisory only — never purchases).
#[derive(Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CudRec {
    pub gpu: String,
    pub region: String,
    pub workload: String,
    pub on_demand_floor_gpus: f64,
    pub recommend: String,
    pub monthly_savings: f64,
    pub worst_case_liability: f64,
    pub confidence: String,
    pub rationale: String,
}

/// The full advisor output: ranked recs + total monthly savings + fixed caveats.
#[derive(Clone, Default, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AdvisorReport {
    pub recs: Vec<CudRec>,
    pub total_monthly_savings: f64,
    pub caveats: Vec<String>,
}

/// A reconstructed on-demand/spot GPU usage segment, filed under its (gpuKey, region).
struct Seg {
    start: f64, // epoch seconds (fractional allowed — running boxes carry sub-hour age)
    end: f64,
    spot: bool,
    gpus: i64,
    per_gpu_od: f64,
}

/// `percentile(xs, p)` (p in 0–100): sort ascending, index by
/// `clamp((p/100)*(len-1), 0, len-1)` truncated toward zero. Empty → 0.
fn percentile(xs: &[f64], p: f64) -> f64 {
    if xs.is_empty() {
        return 0.0;
    }
    let mut v = xs.to_vec();
    v.sort_by(f64::total_cmp);
    let n = v.len();
    let idx = ((p / 100.0) * ((n - 1) as f64)) as i64;
    let idx = idx.clamp(0, (n - 1) as i64) as usize;
    v[idx]
}

/// `add(mt, attached, region, spot, start, end)` — file one usage segment into `by_dim`.
/// `shape` = (machine type, attached accelerator, its count). Mirrors the Swift `add` closure: skip
/// non-GPU types. Keyed by the GPU in catalog spelling (pricing::accelerator, so every g2 shape is
/// one L4 dimension); an n1 host by the GPUs ATTACHED to it (T4, V100), which its type doesn't name.
fn add_seg(
    by_dim: &mut BTreeMap<(String, String), Vec<Seg>>,
    rate_od: &dyn Fn(&str, &str, &str, i64) -> Option<f64>,
    (mt, accel, attached): (&str, &str, i64),
    region: &str,
    spot: bool,
    start: f64,
    end: f64,
) {
    let n1 = config::gpus_attached(mt) && attached > 0 && !accel.is_empty();
    let (key, gpus) = if n1 {
        (accel.to_string(), attached)
    } else {
        let Some((g, c)) = crate::pricing::accelerator(mt) else { return };
        (g.to_string(), c)
    };
    // perGpuOD = rate(catalog, mt, region, spot:false).hr / max(1, gpus)  — 0 when unpriced
    let per_gpu_od = rate_od(mt, region, accel, attached).unwrap_or(0.0) / (gpus.max(1) as f64);
    by_dim.entry((key, region.to_string())).or_default().push(Seg { start, end, spot, gpus, per_gpu_od });
}

/// Commitment (CUD) advisor — billing-account-wide, from OBSERVED usage history.
///
/// `events` — create/delete audit entries (already fetched, since `now - H*3600`).
/// `running` — the full running-box list (Swift `lastAll`).
/// `lookback_days` — history window; `H = lookback_days*24` hours.
/// `floor_pct` — the conservative usage percentile (the commit-floor candidate).
/// `now` — wall-clock epoch seconds.
/// `rate_od(mt, region, accel, gpus)` — the ON-DEMAND $/hr for the whole node (spot:false), or None;
/// `accel`/`gpus` = the box's attached GPUs, which only an n1 host is priced by.
pub fn advise(
    events: &[AuditEvent],
    running: &[GceBox],
    lookback_days: i64,
    floor_pct: f64,
    now: i64,
    rate_od: &dyn Fn(&str, &str, &str, i64) -> Option<f64>,
) -> AdvisorReport {
    let h_hours: i64 = lookback_days * 24;
    let window_start: i64 = now - h_hours * 3600;

    // Reconstruct on-demand-vs-spot GPU segments per (gpuKey, region): the audit runs (the walk
    // windows.rs prices) plus every running box's live segment (now - age → now).
    let mut by_dim: BTreeMap<(String, String), Vec<Seg>> = BTreeMap::new();
    for run in crate::windows::runs(events, running, now as f64) {
        let e = run.shape;
        add_seg(&mut by_dim, rate_od, (&e.mt, &e.accel, e.gpus), &e.region, e.spot, run.start, run.end);
    }
    for b in running {
        add_seg(&mut by_dim, rate_od, (&b.mt, &b.accel, b.gpus), &b.region, b.spot, now as f64 - b.age, now as f64);
    }

    let window_start_f = window_start as f64;
    let now_f = now as f64;

    let mut report = AdvisorReport::default();
    for ((key, region), segs) in &by_dim {
        let mut od_hourly = vec![0.0f64; h_hours.max(0) as usize];
        let mut ods: Vec<f64> = Vec::new();
        let mut spot_hours = 0.0f64;

        for s in segs {
            let a = s.start.max(window_start_f);
            let b = s.end.min(now_f);
            if b <= a {
                continue;
            }
            // Hour indices (Swift Int(x): truncate toward zero; here x >= 0 → floor).
            let i0 = (((a - window_start_f) / 3600.0) as i64).max(0);
            let i1 = (((b - window_start_f) / 3600.0) as i64).min(h_hours);
            if s.spot {
                spot_hours += (s.gpus * (i1 - i0).max(0)) as f64;
            } else {
                let mut h = i0;
                while h < i1 {
                    od_hourly[h as usize] += s.gpus as f64;
                    h += 1;
                }
                ods.push(s.per_gpu_od);
            }
        }

        let floor = percentile(&od_hourly, floor_pct);
        let stability =
            od_hourly.iter().filter(|&&x| x >= floor && x > 0.0).count() as f64 / h_hours as f64;
        let per_gpu_od = percentile(&ods, 50.0);

        if floor >= 1.0 && per_gpu_od > 0.0 {
            let discount = 0.37; // GPU 1-yr resource CUD estimate (3-yr downgraded, refresh risk)
            let savings = floor * per_gpu_od * discount * 730.0; // MUST-MATCH (730 = hrs/month)
            let liability = floor * per_gpu_od * (1.0 - discount) * 730.0 * 12.0; // MUST-MATCH (12 = months/yr)
            let conf = if lookback_days >= 45 && stability >= 0.95 {
                "high"
            } else if lookback_days >= 30 && stability >= 0.85 {
                "medium"
            } else {
                "low"
            };
            let recommend = if conf == "low" {
                "Resource CUD 1yr (thin data)"
            } else {
                "Resource CUD 1yr"
            };
            report.recs.push(CudRec {
                gpu: key.clone(),
                region: region.clone(),
                workload: "steady on-demand".to_string(),
                on_demand_floor_gpus: floor,
                recommend: recommend.to_string(),
                monthly_savings: savings,
                worst_case_liability: liability,
                confidence: conf.to_string(),
                rationale: format!(
                    "{} on-demand {} GPU(s) run almost always in {} — commit the floor (1yr; 3yr avoided for GPU refresh risk).",
                    floor as i64, key, region
                ),
            });
            report.total_monthly_savings += savings;
        } else if spot_hours > 0.0 {
            report.recs.push(CudRec {
                gpu: key.clone(),
                region: region.clone(),
                workload: "bursty / spot".to_string(),
                on_demand_floor_gpus: 0.0,
                recommend: "none".to_string(),
                monthly_savings: 0.0,
                worst_case_liability: 0.0,
                confidence: "—".to_string(),
                rationale:
                    "Spot usage (already ~⅓ of on-demand, cheaper than any CUD) with no steady on-demand floor — don't commit."
                        .to_string(),
            });
        }
    }

    report.recs.sort_by(|a, b| b.monthly_savings.total_cmp(&a.monthly_savings));
    report.caveats = vec![
        "Estimated from OBSERVED usage (audit history), not the BigQuery billing export — directional, not billing-exact.".to_string(),
        "CUD discount ~37% (1yr) is an estimate. Spot is NOT CUD-eligible; commitments are NON-CANCELLABLE for the full term.".to_string(),
        "Single billing account, analyzed alone (CUDs never pool across accounts). A commitment is a price discount, not a capacity guarantee.".to_string(),
    ];
    report
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::GceBox;

    /// A steady, full-window on-demand GPU box yields a positive-savings 1yr CUD rec;
    /// a full-window spot box in another region yields a "none" (bursty) rec.
    #[test]
    fn steady_on_demand_recommends_cud() {
        let now: i64 = 1_700_000_000;
        let lookback_days: i64 = 60;
        let full_window = (lookback_days * 24 * 3600) as f64; // up the entire window

        let running = vec![
            GceBox {
                name: "trainer-h100".to_string(),
                mt: "a3-highgpu-8g".to_string(), // 8×H100
                region: "us-central1".to_string(),
                spot: false,
                gpus: 8,
                age: full_window,
                ..Default::default()
            },
            GceBox {
                name: "burst-a100".to_string(),
                mt: "a2-highgpu-8g".to_string(), // 8×A100 (spot)
                region: "europe-west4".to_string(),
                spot: true,
                gpus: 8,
                age: full_window,
                ..Default::default()
            },
            GceBox {
                name: "burst-a100-80".to_string(),
                mt: "a2-ultragpu-8g".to_string(), // 8×A100-80 (spot), unpriced below
                region: "us-east5".to_string(),
                spot: true,
                gpus: 8,
                age: full_window,
                ..Default::default()
            },
        ];

        // On-demand whole-node $/hr. Returns None for anything unpriced.
        let rate_od = |mt: &str, _region: &str, _: &str, _: i64| -> Option<f64> {
            match mt {
                "a3-highgpu-8g" => Some(80.0), // per-GPU OD = 10.0
                "a2-highgpu-8g" => Some(40.0), // per-GPU OD = 5.0
                _ => None,
            }
        };

        let report = advise(&[], &running, lookback_days, 7.0, now, &rate_od);

        // Non-empty; the top rec is the steady on-demand H100 commit.
        assert!(!report.recs.is_empty(), "expected at least one rec");
        let top = &report.recs[0];
        assert_eq!(top.recommend, "Resource CUD 1yr");
        assert_eq!(top.gpu, "H100");
        assert_eq!(top.region, "us-central1");
        assert_eq!(top.confidence, "high"); // 60d lookback, stability 1.0
        assert_eq!(top.on_demand_floor_gpus, 8.0);
        assert!(top.monthly_savings > 0.0, "savings must be positive");
        // 8 GPUs * $10/gpu/hr * 0.37 * 730 = 21608.0
        assert!((top.monthly_savings - 21608.0).abs() < 1e-6);
        assert!((top.worst_case_liability - 8.0 * 10.0 * 0.63 * 730.0 * 12.0).abs() < 1e-3);
        assert!(report.total_monthly_savings > 0.0);

        // The spot box yields a "none" (bursty) rec — no floor to commit.
        let bursty = report
            .recs
            .iter()
            .find(|r| r.recommend == "none" && r.gpu == "A100")
            .expect("expected a bursty/spot 'none' rec");
        // Unpriced spot usage still reads "don't commit", as in Swift (catalog spelling: A100-80GB).
        assert!(report.recs.iter().any(|r| r.gpu == "A100-80GB" && r.recommend == "none"));
        assert_eq!(bursty.gpu, "A100");
        assert_eq!(bursty.region, "europe-west4");
        assert_eq!(bursty.confidence, "—");
        assert_eq!(bursty.monthly_savings, 0.0);

        // Sorted descending: steady (positive) precedes bursty (zero), equal savings by (GPU, region), as Swift.
        assert_eq!(report.recs.iter().map(|r| r.gpu.as_str()).collect::<Vec<_>>(), ["H100", "A100", "A100-80GB"]);

        // The three fixed caveats are always present.
        assert_eq!(report.caveats.len(), 3);
    }

    /// No usage at all → no recs, no savings, but caveats still populated.
    #[test]
    fn empty_inputs_yield_no_recs() {
        let rate_od = |_mt: &str, _region: &str, _: &str, _: i64| -> Option<f64> { Some(50.0) };
        let report = advise(&[], &[], 60, 7.0, 1_700_000_000, &rate_od);
        assert!(report.recs.is_empty());
        assert_eq!(report.total_monthly_savings, 0.0);
        assert_eq!(report.caveats.len(), 3);
    }

    /// A steady on-demand n1 host with an attached T4 is a T4 commit: n1 names no GPU, so it used to
    /// drop out. GCPClient.advisor keys it the same way (not checkable there: it fetches its own data).
    #[test]
    fn attached_gpu_host_counts() {
        let running = [GceBox {
            name: "bob-t4".into(),
            mt: "n1-standard-8".into(),
            region: "us-central1".into(),
            accel: "T4".into(),
            gpus: 1,
            age: (60 * 24 * 3600) as f64,
            ..Default::default()
        }];
        let rate_od = |mt: &str, _: &str, accel: &str, n: i64| (mt == "n1-standard-8" && (accel, n) == ("T4", 1)).then_some(0.73);
        let r = advise(&[], &running, 60, 7.0, 1_700_000_000, &rate_od);
        assert_eq!((r.recs.len(), r.recs[0].gpu.as_str(), r.recs[0].on_demand_floor_gpus), (1, "T4", 1.0));
        assert!((r.recs[0].monthly_savings - 0.73 * 0.37 * 730.0).abs() < 1e-6);
    }

    /// A steady on-demand box stopped for host maintenance, restarted by GCP, then deleted: the
    /// restart's entry names no machine type, and it used to drop every hour after it from the floor.
    /// The windows' restart fixture (gcp.rs host_maintenance_stop_and_restart); g2-standard-8 is an L4.
    #[test]
    fn a_restart_keeps_counting_toward_the_floor() {
        let now: i64 = 1_700_000_000;
        let at = |insert: bool, h: i64, mt: &str| AuditEvent {
            name: "bob-l4".into(), insert, time: now - h * 3600, mt: mt.into(), region: "us-central1".into(),
            gpus: if mt.is_empty() { 0 } else { 1 }, ..Default::default()
        };
        let events = [at(true, 24, "g2-standard-8"), at(false, 12, ""), at(true, 11, ""), at(false, 0, "")];
        let rate_od = |mt: &str, _: &str, _: &str, _: i64| (mt == "g2-standard-8").then_some(0.85);
        let r = advise(&events, &[], 1, 7.0, now, &rate_od);
        assert_eq!((r.recs.len(), r.recs[0].gpu.as_str(), r.recs[0].on_demand_floor_gpus), (1, "L4", 1.0));
    }
}
