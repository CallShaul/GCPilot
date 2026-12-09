//! SkyPilot's public GCP price catalog (vms.csv, downloaded and cached) — ports
//! Pricing.swift. MONEY-CRITICAL: the whole-node USD/hr is the SUM of a MACHINE row
//! (CPU+RAM base) and an ACCELERATOR row (the GPUs), so the arithmetic and the spot
//! cap must match the Swift verbatim.
//!
//! Columns: InstanceType,vCPUs,MemoryGiB,AcceleratorName,AcceleratorCount,
//!          GpuInfo,Region,AvailabilityZone,Price,SpotPrice

use std::collections::HashMap;

/// One priced row: on-demand $/hr plus an optional spot $/hr (blank in the CSV → None).
#[derive(Clone, Copy, Debug)]
pub struct Rate {
    pub od: f64,
    pub spot: Option<f64>,
}

/// The parsed catalog: machine bases keyed by (instanceType, region) and accelerator
/// costs keyed by (acceleratorName, count, region).
#[derive(Clone, Debug, Default)]
pub struct SkyCatalog {
    machines: HashMap<(String, String), Rate>,
    accels: HashMap<(String, i64, String), Rate>,
}

impl SkyCatalog {
    /// Parse a SkyPilot GCP vms.csv. Naive CSV: split on '\n' dropping empty lines, drop the
    /// header, split each line on ',' KEEPING empty fields (no quote handling).
    pub fn parse(text: &str) -> SkyCatalog {
        let mut machines: HashMap<(String, String), Rate> = HashMap::new();
        let mut accels: HashMap<(String, i64, String), Rate> = HashMap::new();
        // Duplicate rows (one per zone) keep the cheapest of each price.
        let merge = |r: &mut Rate, od: f64, spot: Option<f64>| {
            r.od = r.od.min(od);
            r.spot = min_opt(r.spot, spot);
        };

        for line in text.split('\n').filter(|l| !l.is_empty()).skip(1) {
            let fields: Vec<&str> = line.split(',').collect();
            if fields.len() < 10 {
                continue;
            }
            let od: f64 = match fields[8].parse() {
                Ok(v) => v,
                Err(_) => continue,
            };
            let type_ = fields[0];
            let accel = fields[3];
            let region = fields[6];
            let spot: Option<f64> = fields[9].parse().ok(); // blank / bad → None

            if !type_.is_empty() {
                // machine row: GPU machine base OR a CPU-only machine
                machines.entry((type_.to_string(), region.to_string())).and_modify(|r| merge(r, od, spot)).or_insert(Rate { od, spot });
            } else if !accel.is_empty() && !accel.starts_with("tpu-") {
                // accelerator row: "8" or "8.0"
                let cnt = fields[4].parse::<f64>().unwrap_or(0.0) as i64;
                if cnt <= 0 {
                    continue;
                }
                accels.entry((accel.to_string(), cnt, region.to_string())).and_modify(|r| merge(r, od, spot)).or_insert(Rate { od, spot });
            }
        }
        SkyCatalog { machines, accels }
    }

    /// Whole-node USD/hr = machine base + accelerator cost, or None if any part can't be
    /// priced (the row reads unpriced). Spot is capped at on-demand, since GCP
    /// spot is never above on-demand and some catalog accelerator spot figures are stale.
    pub fn hourly(
        &self,
        instance_type: &str,
        region: &str,
        spot: bool,
        billing: Option<&crate::billing_catalog::GpuPrices>,
        attached: Option<(&str, i64)>,
    ) -> Option<f64> {
        let m = self
            .machines
            .get(&(instance_type.to_string(), region.to_string()))?;

        let (name, count) = match accelerator(instance_type)
            .map(|(n, c)| (n.to_string(), c))
            .or_else(|| attached.filter(|&(n, c)| !n.is_empty() && c > 0).map(|(n, c)| (n.to_string(), c)))
        {
            Some(nc) => nc,
            None => {
                // Only a known CPU-only family uses its base as the whole price, or an n1 host whose
                // `attached` says it carries no GPUs. Other GPU families (and an n1 with unknown GPUs)
                // return None so a CPU base is never passed off as a GPU box's price.
                let no_gpus = crate::config::gpus_attached(instance_type) && attached.is_some_and(|(_, c)| c == 0);
                return if is_cpu_family(instance_type) || no_gpus {
                    if spot {
                        m.spot
                    } else {
                        Some(m.od)
                    }
                } else {
                    None
                };
            }
        };

        // GPU per-unit price: prefer the Cloud Billing Catalog (live, real spot) when present
        // for this accelerator+region; else the SkyPilot accelerator row.
        if let Some(g) = billing.and_then(|b| b.per_gpu(&name, region, spot)) {
            let base = if spot { m.spot } else { Some(m.od) };
            return base.map(|b| b + count as f64 * g); // authoritative GPU price — no spot cap
        }

        let a = self.accels.get(&(name, count, region.to_string()))?;
        let od = m.od + a.od;
        if !spot {
            return Some(od);
        }
        match (m.spot, a.spot) {
            (Some(ms), Some(asp)) => Some((ms + asp).min(od)), // SkyPilot spot can be stale → cap
            _ => None,
        }
    }

    /// Fresh local cache → download the public SkyPilot catalog & cache it → stale cache →
    /// None (every box unpriced until a download succeeds).
    pub async fn load_or_fetch() -> Option<SkyCatalog> {
        if let Some(t) = cached_text(7.0) {
            return Some(Self::parse(&t));
        }
        if let Some(t) = download().await {
            write_cache(&t);
            return Some(Self::parse(&t));
        }
        cached_text(f64::MAX).map(|t| Self::parse(&t))
    }
}

/// Map a GPU machine type to its catalog (acceleratorName, count). None unless the type has a
/// positive GPU count in `config::display`. Prefix ORDER MATTERS (mirrors the Swift).
pub fn accelerator(mt: &str) -> Option<(&'static str, i64)> {
    let count = crate::config::display(mt)?.1;
    if count <= 0 {
        return None;
    }
    let name = if mt.starts_with("a2-ultragpu") {
        "A100-80GB"
    } else if mt.starts_with("a2-") {
        "A100"
    } else if mt.starts_with("a3-megagpu") {
        "H100-MEGA"
    } else if mt.starts_with("a3-ultragpu") {
        "H200"
    } else if mt.starts_with("a3-") {
        "H100"
    } else if mt.starts_with("a4x-") {
        "GB200"
    } else if mt.starts_with("a4-") {
        "B200"
    } else if mt.starts_with("g2-") {
        "L4"
    } else if mt.starts_with("g4-") {
        "RTXPRO6000"
    } else {
        return None;
    };
    Some((name, count))
}

/// A GCE accelerator type in catalog spelling: "nvidia-tesla-t4" → "T4", "nvidia-l4" → "L4".
pub fn accel_name(accelerator: &str) -> String {
    accelerator.trim_start_matches("nvidia-").trim_start_matches("tesla-").to_uppercase()
}

/// CPU-only machine families (no attachable GPU): every one the SkyPilot catalog prices (2026-09-24).
/// Excludes n1 (n1 supports attached GPUs). Pricing.isCPUFamily.
pub fn is_cpu_family(mt: &str) -> bool {
    [
        "n2-", "n2d-", "n4-", "n4a-", "n4d-", "e2-", "c2-", "c2d-", "c3-", "c3d-", "c4-", "c4d-", "t2d-", "t2a-",
        "z3-", "m1-", "m3-", "h3-", "h4d-", "f1-", "g1-",
    ]
    .iter()
    .any(|p| mt.starts_with(p))
}

fn min_opt(a: Option<f64>, b: Option<f64>) -> Option<f64> {
    match (a, b) {
        (Some(x), Some(y)) => Some(x.min(y)),
        _ => a.or(b),
    }
}

// ---------- cached / downloaded catalog ----------

/// Fresh cache text iff mtime within `max_age_days * 86400`s AND it contains "InstanceType".
fn cached_text(max_age_days: f64) -> Option<String> {
    let path = crate::settings::catalog_cache_path();
    let meta = std::fs::metadata(&path).ok()?;
    let modified = meta.modified().ok()?;
    // Swift compares Date().timeIntervalSince(mod); a future mtime yields a negative interval
    // (always <= max) → treat as fresh.
    let age = std::time::SystemTime::now()
        .duration_since(modified)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0);
    if age > max_age_days * 86_400.0 {
        return None;
    }
    let text = std::fs::read_to_string(&path).ok()?;
    if !text.contains("InstanceType") {
        return None;
    }
    Some(text)
}

/// Write via a sibling temp file + rename: the Swift app reads the same file, and a half-written
/// one still holds the header, so it would pass as a fresh catalog with rows missing.
fn write_cache(text: &str) {
    let path = crate::settings::catalog_cache_path();
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let tmp = path.with_extension("tmp");
    if std::fs::write(&tmp, text).is_ok() {
        let _ = std::fs::rename(&tmp, &path);
    }
}

/// Download the public GCP catalog. SkyPilot bumps the version dir (v5, v6…), so probe
/// newest-first and take the first that looks like a real catalog.
async fn download() -> Option<String> {
    let repo =
        "https://raw.githubusercontent.com/skypilot-org/skypilot-catalog/master/catalogs";
    // ponytail: fixed version window v5…v9; widen if SkyPilot ever jumps past v9.
    for v in [9, 8, 7, 6, 5] {
        let url = format!("{}/v{}/gcp/vms.csv", repo, v);
        let resp = match crate::gcp::http().get(&url).timeout(std::time::Duration::from_secs(30)).send().await {
            Ok(r) => r,
            Err(_) => continue,
        };
        if resp.status().as_u16() != 200 {
            continue;
        }
        let body = match resp.text().await {
            Ok(b) => b,
            Err(_) => continue,
        };
        if body.contains("InstanceType") && body.contains("SpotPrice") {
            return Some(body);
        }
    }
    None
}

// MARK: - self-check (ports pricingDemo verbatim)

#[cfg(test)]
mod tests {
    use super::*;

    const FIXTURE: &str = "InstanceType,vCPUs,MemoryGiB,AcceleratorName,AcceleratorCount,GpuInfo,Region,AvailabilityZone,Price,SpotPrice\n\
a3-highgpu-8g,208,1872,,,,us-central1,us-central1-a,9.46006,5.15632\n\
,,,H100,8,,us-central1,us-central1-a,33.60609,42.7096\n\
a2-highgpu-8g,96,680,,,,us-central1,us-central1-a,5.9,3.1\n\
,,,A100,8,,us-central1,us-central1-a,23.47126,12.3192\n\
n2-standard-8,8,32,,,,us-central1,us-central1-a,0.38804,0.09411\n\
c4d-standard-8,8,31,,,,us-central1,us-central1-a,0.36999,0.1573\n\
n1-standard-16,16,60,,,,us-central1,us-central1-a,0.76,0.35672\n\
,,,T4,1,,us-central1,us-central1-a,0.35,0.1905\n\
g2-standard-4,4,16,,,,us-central1,us-central1-a,0.28,0.08\n\
,,,L4,1,,us-central1,us-central1-a,0.56004,0.336\n\
n1-standard-8,8,30,,,,us-central1,us-central1-a,0.38,0.22791";

    fn approx(a: Option<f64>, b: f64) -> bool {
        a.map(|v| (v - b).abs() < 0.001).unwrap_or(false)
    }

    #[test]
    fn pricing_demo() {
        let cat = SkyCatalog::parse(FIXTURE);
        // machine (CPU+RAM) + accelerator (the GPUs); real price is the sum.
        assert!(approx(
            cat.hourly("a3-highgpu-8g", "us-central1", false, None, None),
            43.06615
        )); // 9.46+33.61
        assert!(approx(
            cat.hourly("a3-highgpu-8g", "us-central1", true, None, None),
            43.06615
        )); // spot capped at OD
        assert!(approx(
            cat.hourly("a2-highgpu-8g", "us-central1", false, None, None),
            29.37126
        )); // 5.9+23.47
        assert!(approx(
            cat.hourly("a2-highgpu-8g", "us-central1", true, None, None),
            15.4192
        )); // 3.1+12.32
        assert!(approx(
            cat.hourly("n2-standard-8", "us-central1", false, None, None),
            0.38804
        )); // CPU: base IS the price
        assert!(approx(
            cat.hourly("n2-standard-8", "us-central1", true, None, None),
            0.09411
        ));
        assert!(approx(cat.hourly("c4d-standard-8", "us-central1", false, None, None), 0.36999)); // "c4-" isn't "c4d-"
        // g2 bundles its L4: base + the L4 row, never the CPU base alone
        assert!(approx(
            cat.hourly("g2-standard-4", "us-central1", false, None, None),
            0.84004
        ));
        assert!(cat
            .hourly("g2-standard-4", "europe-west4", false, None, None)
            .is_none());
        // no rows in that region
        assert!(cat
            .hourly("a3-highgpu-8g", "asia-south1", false, None, None)
            .is_none());
    }

    /// n1 + 1×T4 is the shape whose GPUs are ATTACHED, not implied by the machine type: the
    /// widget showed "?/hr" for such boxes because nothing could price them.
    #[test]
    fn attached_accelerator_prices_the_whole_node() {
        let cat = SkyCatalog::parse(FIXTURE);
        assert!(cat
            .hourly("n1-standard-16", "us-central1", true, None, None)
            .is_none()); // unknown accelerator → still not passed off as the CPU base
        assert!(approx(
            cat.hourly("n1-standard-16", "us-central1", true, None, Some(("T4", 1))),
            0.54722
        )); // 0.35672 + 0.1905
        assert!(approx(
            cat.hourly("n1-standard-16", "us-central1", false, None, Some(("T4", 1))),
            1.11
        )); // 0.76 + 0.35
        // An n1 box listed with no guestAccelerators is CPU-only: its base is the price.
        assert!(approx(cat.hourly("n1-standard-8", "us-central1", false, None, Some(("", 0))), 0.38));
        assert_eq!(accel_name("nvidia-tesla-t4"), "T4");
        assert_eq!(accel_name("nvidia-l4"), "L4");
        assert_eq!(accel_name("nvidia-tesla-v100"), "V100");
    }
}
