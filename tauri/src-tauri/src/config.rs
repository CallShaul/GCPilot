//! Compile-time constants + static catalogs (ports Config + Provision from Config.swift).
//! Pure data — no user state. `Config.display` and the SkyPilot accel maps are
//! money-adjacent (they supply GPU counts), so keep them verbatim.

// Cargo.toml's version, which must equal Config.swift's (updater.rs's test pins the two together).
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
pub const REPO_SLUG: &str = "CallShaul/GCPilot";
pub const NAME_FILTER_KEY: &str = "nameFilter";
pub const DEFAULT_REFRESH: i64 = 30;

/// An n1 host carries ATTACHED GPUs its machine type doesn't name (T4 and V100 share
/// n1-standard-8), so the type alone can't be priced, reversed, or asked about capacity.
pub fn gpus_attached(mt: &str) -> bool {
    mt.starts_with("n1-")
}

/// machineType basename → (display label, gpu count). Only these types get a GPU count; the
/// manual-pricing dropdown lists them. Labels use U+00D7 "×".
pub const DISPLAY: &[(&str, &str, i64)] = &[
    ("a3-ultragpu-8g", "8×H200", 8),
    ("a3-megagpu-8g", "8×H100-MEGA", 8),
    ("a3-highgpu-8g", "8×H100", 8),
    ("a3-highgpu-4g", "4×H100", 4),
    ("a3-highgpu-2g", "2×H100", 2),
    ("a3-highgpu-1g", "1×H100", 1),
    ("a2-ultragpu-8g", "8×A100-80", 8),
    ("a2-ultragpu-4g", "4×A100-80", 4),
    ("a2-ultragpu-2g", "2×A100-80", 2),
    ("a2-ultragpu-1g", "1×A100-80", 1),
    ("a2-highgpu-8g", "8×A100-40", 8),
    ("a2-highgpu-4g", "4×A100-40", 4),
    ("a2-highgpu-2g", "2×A100-40", 2),
    ("a2-highgpu-1g", "1×A100-40", 1),
    ("a2-megagpu-16g", "16×A100-40", 16),
    ("a4-highgpu-8g", "8×B200", 8),
    ("a4x-highgpu-4g", "4×GB200", 4),
    // g2 bundles L4s (counts: gcloud compute machine-types describe, 2026-09-30)
    ("g2-standard-4", "1×L4", 1),
    ("g2-standard-8", "1×L4", 1),
    ("g2-standard-12", "1×L4", 1),
    ("g2-standard-16", "1×L4", 1),
    ("g2-standard-32", "1×L4", 1),
    ("g2-standard-24", "2×L4", 2),
    ("g2-standard-48", "4×L4", 4),
    ("g2-standard-96", "8×L4", 8),
    // g4 bundles RTX PRO 6000s (the SkyPilot catalog prices RTXPRO6000 ×1/2/4/8)
    ("g4-standard-48", "1×RTX PRO 6000", 1),
    ("g4-standard-96", "2×RTX PRO 6000", 2),
    ("g4-standard-192", "4×RTX PRO 6000", 4),
    ("g4-standard-384", "8×RTX PRO 6000", 8),
];

pub fn display(mt: &str) -> Option<(&'static str, i64)> {
    DISPLAY.iter().find(|d| d.0 == mt).map(|&(_, l, g)| (l, g))
}

/// display[mt].label ?? "<gpus>×<accel>" (attached GPUs) ?? mt, plus " od" suffix for on-demand
/// rows (Row.label rule).
pub fn row_label(mt: &str, spot: bool, accel: &str, gpus: i64) -> String {
    let base = match display(mt) {
        Some((l, _)) => l.to_string(),
        None if !accel.is_empty() && gpus > 0 => format!("{gpus}×{accel}"),
        None => mt.to_string(),
    };
    if spot {
        base
    } else {
        format!("{} od", base)
    }
}

/// isGPU(mt): a GPU family prefix (every DISPLAY type has one).
pub fn is_gpu(mt: &str) -> bool {
    ["a2-", "a3-", "a4-", "a4x-", "g2-", "g4-"].iter().any(|p| mt.starts_with(p))
}

// ---------- Provision catalog ----------

#[derive(Clone, Copy, Debug)]
pub struct Gpu {
    pub name: &'static str,
    pub accelerator: &'static str, // "" => CPU-only
    pub machine_types: &'static [(i64, &'static str)], // the counts on offer, ascending
    pub zones: &'static [&'static str],
    pub vram_gb: i64, // per GPU; 0 for a CPU type
}
impl Gpu {
    pub fn is_cpu(&self) -> bool {
        self.accelerator.is_empty()
    }
    /// The machine type that carries `count` of this GPU (vCPUs for a CPU type).
    pub fn machine_type(&self, count: i64) -> Option<&'static str> {
        self.machine_types.iter().find(|(c, _)| *c == count).map(|&(_, m)| m)
    }
}

pub const CPU_ZONES: &[&str] = &[
    "us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f", "us-east1-b",
    "us-east4-a", "us-west1-a", "europe-west1-b", "europe-west4-a", "asia-southeast1-a",
    "asia-northeast1-a",
];

/// US first, then the rest, as every table.
const H100_ZONES: &[&str] = &[
    "us-central1-a", "us-central1-b", "us-central1-c", "us-east4-a", "us-east4-b", "us-east4-c", "us-east5-a",
    "us-west1-a", "us-west1-b", "us-west4-a", "asia-east1-c", "asia-northeast1-b", "asia-northeast1-c",
    "asia-northeast3-a", "asia-northeast3-c", "asia-south1-b", "asia-south1-c", "asia-south2-b",
    "asia-southeast1-b", "asia-southeast1-c", "australia-southeast1-c", "australia-southeast2-b",
    "europe-north1-c", "europe-west1-b", "europe-west1-c", "europe-west2-b", "europe-west2-c", "europe-west3-a",
    "europe-west3-c", "europe-west4-b", "europe-west4-c", "europe-west9-c", "northamerica-northeast2-c",
];

/// Zones: gcloud compute accelerator-types list, 2026-09-30 (a create also intersects them with
/// the live list).
pub const GPUS: &[Gpu] = &[
    Gpu {
        name: "H100",
        accelerator: "nvidia-h100-80gb",
        machine_types: &[(1, "a3-highgpu-1g"), (2, "a3-highgpu-2g"), (4, "a3-highgpu-4g"), (8, "a3-highgpu-8g")],
        zones: H100_ZONES,
        vram_gb: 80,
    },
    Gpu {
        name: "H100-MEGA",
        accelerator: "nvidia-h100-mega-80gb",
        machine_types: &[(8, "a3-megagpu-8g")],
        // a3-megagpu-8g, not its GPU: 21 of the H100's zones (machine-types list and the SkyPilot catalog).
        zones: &[
            "us-central1-a", "us-central1-b", "us-central1-c", "us-east4-a", "us-east4-b", "us-east4-c", "us-east5-a",
            "us-west1-a", "us-west1-b", "us-west4-a", "asia-east1-c", "asia-northeast1-b", "asia-southeast1-b",
            "asia-southeast1-c", "australia-southeast1-c", "europe-north1-c", "europe-west1-b", "europe-west1-c",
            "europe-west3-c", "europe-west4-b", "europe-west4-c",
        ],
        vram_gb: 80,
    },
    Gpu {
        name: "H200",
        accelerator: "nvidia-h200-141gb",
        machine_types: &[(8, "a3-ultragpu-8g")],
        zones: &[
            "us-central1-b", "us-east4-b", "us-east5-a", "us-south1-b", "us-west1-c",
            "europe-west1-b", "europe-west4-a", "asia-south1-b", "asia-south2-c",
        ],
        vram_gb: 141,
    },
    Gpu {
        name: "A100",
        accelerator: "nvidia-tesla-a100",
        machine_types: &[
            (1, "a2-highgpu-1g"), (2, "a2-highgpu-2g"), (4, "a2-highgpu-4g"),
            (8, "a2-highgpu-8g"), (16, "a2-megagpu-16g"),
        ],
        zones: &[
            "us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f", "us-east1-b",
            "us-west1-b", "us-west3-b", "us-west4-b", "asia-northeast1-a", "asia-northeast1-c",
            "asia-northeast3-a", "asia-northeast3-b", "asia-southeast1-a", "asia-southeast1-b",
            "asia-southeast1-c", "europe-west4-a", "europe-west4-b", "me-west1-a", "me-west1-c",
        ],
        vram_gb: 40,
    },
    Gpu {
        name: "A100-80",
        accelerator: "nvidia-a100-80gb",
        machine_types: &[(1, "a2-ultragpu-1g"), (2, "a2-ultragpu-2g"), (4, "a2-ultragpu-4g"), (8, "a2-ultragpu-8g")],
        zones: &[
            "us-central1-a", "us-central1-c", "us-east4-c", "us-east5-a", "us-east5-b",
            "europe-west4-a", "asia-southeast1-c",
        ],
        vram_gb: 80,
    },
    Gpu {
        name: "B200",
        accelerator: "nvidia-b200",
        machine_types: &[(8, "a4-highgpu-8g")],
        zones: &[
            "us-central1-b", "us-east1-b", "us-east1-d", "us-east4-b", "us-south1-b", "us-west2-c",
            "us-west3-b", "us-west3-c", "asia-northeast1-b", "asia-south2-c", "asia-southeast1-b",
            "europe-north1-b", "europe-north1-c", "europe-west1-b", "europe-west4-b",
        ],
        vram_gb: 180,
    },
    // Nebius only (nebius.rs): GCP has no B300 machine type. 270 GB: docs.nebius.com/compute/virtual-machines/types.
    Gpu { name: "B300", accelerator: "nvidia-b300", machine_types: &[], zones: &[], vram_gb: 270 },
    Gpu {
        name: "GB200",
        accelerator: "nvidia-gb200",
        machine_types: &[(4, "a4x-highgpu-4g")],
        zones: &["us-central1-a", "us-central1-b", "us-east1-d", "us-east4-b", "europe-west4-b"],
        vram_gb: 186,
    },
    Gpu {
        name: "L4",
        accelerator: "nvidia-l4",
        machine_types: &[(1, "g2-standard-4"), (2, "g2-standard-24"), (4, "g2-standard-48"), (8, "g2-standard-96")],
        zones: &[
            "us-central1-a", "us-central1-b", "us-central1-c", "us-east1-b", "us-east1-c", "us-east1-d",
            "us-east4-a", "us-east4-c", "us-west1-a", "us-west1-b", "us-west1-c", "us-west4-a", "us-west4-c",
            "asia-east1-a", "asia-east1-b", "asia-east1-c", "asia-northeast1-a", "asia-northeast1-b",
            "asia-northeast1-c", "asia-northeast3-a", "asia-northeast3-b", "asia-south1-a", "asia-south1-b",
            "asia-south1-c", "asia-southeast1-a", "asia-southeast1-b", "asia-southeast1-c", "europe-west1-b",
            "europe-west1-c", "europe-west2-a", "europe-west2-b", "europe-west3-a", "europe-west3-b",
            "europe-west4-a", "europe-west4-b", "europe-west4-c", "europe-west6-b", "europe-west6-c",
            "me-central2-a", "me-central2-c", "northamerica-northeast1-b", "northamerica-northeast1-c",
            "northamerica-northeast2-a", "northamerica-northeast2-b",
        ],
        vram_gb: 24,
    },
    Gpu {
        name: "RTX-PRO-6000",
        accelerator: "nvidia-rtx-pro-6000",
        machine_types: &[(1, "g4-standard-48"), (2, "g4-standard-96"), (4, "g4-standard-192"), (8, "g4-standard-384")],
        // The zones the SkyPilot catalog prices RTXPRO6000 in, 2026-09-30.
        zones: &[
            "us-central1-b", "us-central1-c", "us-central1-f", "us-east1-b", "us-east1-d", "us-east4-b", "us-east4-c",
            "us-east5-a", "us-east5-b", "us-east5-c", "us-south1-a", "us-south1-b", "us-west1-a", "us-west1-b",
            "us-west1-c", "us-west3-a", "us-west4-a", "us-west4-b", "us-west4-c", "asia-east1-a", "asia-east1-b",
            "asia-south1-c", "asia-south2-a", "asia-south2-c", "asia-southeast1-a", "asia-southeast1-b",
            "asia-southeast1-c", "asia-southeast2-b", "asia-southeast2-c", "europe-north1-a", "europe-north1-b",
            "europe-north1-c", "europe-west1-b", "europe-west1-c", "europe-west10-b", "europe-west2-b",
            "europe-west2-c", "europe-west4-a", "europe-west4-b", "europe-west4-c", "europe-west8-b",
            "europe-west8-c", "me-central2-a",
        ],
        vram_gb: 96,
    },
    Gpu {
        name: "T4",
        accelerator: "nvidia-tesla-t4",
        machine_types: &[(1, "n1-standard-8"), (2, "n1-standard-16"), (4, "n1-standard-32")],
        zones: &[
            "us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f", "us-east1-b", "us-east1-c",
            "us-east1-d", "us-east4-a", "us-east4-b", "us-east4-c", "us-west1-a", "us-west1-b", "us-west2-b",
            "us-west2-c", "us-west3-b", "us-west4-a", "us-west4-b", "asia-east1-a", "asia-east1-c",
            "asia-east2-a", "asia-east2-c", "asia-northeast1-a", "asia-northeast1-c", "asia-northeast3-b",
            "asia-northeast3-c", "asia-south1-a", "asia-south1-b", "asia-southeast1-a", "asia-southeast1-b",
            "asia-southeast1-c", "asia-southeast2-a", "asia-southeast2-b", "australia-southeast1-a",
            "australia-southeast1-c", "europe-central2-b", "europe-central2-c", "europe-west1-b",
            "europe-west1-c", "europe-west1-d", "europe-west2-a", "europe-west2-b", "europe-west3-b",
            "europe-west4-a", "europe-west4-b", "europe-west4-c", "me-west1-b", "me-west1-c",
            "northamerica-northeast1-c", "southamerica-east1-a", "southamerica-east1-b", "southamerica-east1-c",
        ],
        vram_gb: 16,
    },
    Gpu {
        name: "V100",
        accelerator: "nvidia-tesla-v100",
        machine_types: &[(1, "n1-standard-8"), (2, "n1-standard-16"), (4, "n1-standard-32"), (8, "n1-standard-64")],
        zones: &[
            "us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f", "us-east1-b", "us-east1-c",
            "us-west1-a", "us-west1-b", "asia-east1-c", "europe-west4-a", "europe-west4-b", "europe-west4-c",
        ],
        vram_gb: 16,
    },
    Gpu {
        name: "CPU n2-standard",
        accelerator: "",
        machine_types: &[
            (2, "n2-standard-2"), (4, "n2-standard-4"), (8, "n2-standard-8"),
            (16, "n2-standard-16"), (32, "n2-standard-32"), (64, "n2-standard-64"),
        ],
        zones: CPU_ZONES,
        vram_gb: 0,
    },
    Gpu {
        name: "CPU n2-highmem",
        accelerator: "",
        machine_types: &[
            (2, "n2-highmem-2"), (4, "n2-highmem-4"), (8, "n2-highmem-8"),
            (16, "n2-highmem-16"), (32, "n2-highmem-32"),
        ],
        zones: CPU_ZONES,
        vram_gb: 0,
    },
    Gpu {
        name: "CPU e2-standard",
        accelerator: "",
        machine_types: &[
            (2, "e2-standard-2"), (4, "e2-standard-4"), (8, "e2-standard-8"),
            (16, "e2-standard-16"), (32, "e2-standard-32"),
        ],
        zones: CPU_ZONES,
        vram_gb: 0,
    },
];

/// Provision.gpu(name). None for a name this build doesn't list (a request or alert saved by
/// another build), which must fail rather than become an H100.
pub fn provision_gpu(name: &str) -> Option<&'static Gpu> {
    GPUS.iter().find(|g| g.name == name)
}

/// Provision.from(machineType) → (gpuName, count), e.g. "a3-megagpu-8g" → ("H100-MEGA", 8). Rebuilds
/// a create request from a running box (price-swap).
pub fn provision_from(mt: &str) -> Option<(&'static str, i64)> {
    if gpus_attached(mt) {
        return None; // n1-standard-8 is both a 1×T4 and a 1×V100 host
    }
    for g in GPUS {
        for (c, m) in g.machine_types {
            if *m == mt {
                return Some((g.name, *c));
            }
        }
    }
    None
}

/// Whether `zone` is in the Area `scope` (Provision.Scope.contains), by its region prefix.
pub fn in_scope(scope: &str, zone: &str) -> bool {
    let any = |ps: &[&str]| ps.iter().any(|p| zone.starts_with(p));
    match scope {
        "US only" => zone.starts_with("us-"),
        "International" => !zone.starts_with("us-"),
        "Americas" => any(&["us-", "northamerica-", "southamerica-"]),
        "Europe" => zone.starts_with("europe-"),
        "Asia-Pacific" => any(&["asia-", "australia-"]),
        "Middle East" => zone.starts_with("me-"),
        "Africa" => zone.starts_with("africa-"), // CPU types only: no GPU zone there (accelerator-types list)
        _ => true, // "All areas"
    }
}

/// Provision.Scope filter over the zones a create may try: `custom` (the zones setting) when set,
/// else the GPU's own list. A CPU type takes `live` instead (the zones GCP offers its machine type
/// in; empty = unknown), as it runs nearly everywhere: CPU_ZONES only stands in without it.
pub fn zones_for(gpu: &Gpu, scope: &str, custom: &[String], live: &[String]) -> Vec<String> {
    let table: Vec<&str> = match (custom.is_empty(), gpu.is_cpu() && !live.is_empty()) {
        (false, _) => custom.iter().map(String::as_str).collect(),
        (true, true) => live.iter().map(String::as_str).collect(),
        (true, false) => gpu.zones.to_vec(),
    };
    table.into_iter().filter(|z| in_scope(scope, z)).map(|z| z.to_string()).collect()
}

/// `zones` limited to those GCP offers the GPU in (`offered`, the live list; empty = unknown). A
/// static table that matches none of them falls back to itself; the user's own list (`strict`) doesn't.
pub fn offered_only(zones: Vec<String>, offered: &[String], strict: bool) -> Vec<String> {
    if offered.is_empty() {
        return zones;
    }
    let nebius = |z: &String| crate::nebius::region(z).is_some(); // not GCP's to offer
    let live: Vec<String> = zones.iter().filter(|z| offered.contains(z) || nebius(z)).cloned().collect();
    if live.iter().all(nebius) && !strict {
        zones
    } else {
        live
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn display_and_counts() {
        assert_eq!(display("a3-highgpu-8g"), Some(("8×H100", 8)));
        assert_eq!(display("a4x-highgpu-4g"), Some(("4×GB200", 4)));
        assert_eq!(display("g4-standard-192"), Some(("4×RTX PRO 6000", 4)));
        assert!(DISPLAY.iter().all(|d| is_gpu(d.0))); // is_gpu's prefixes cover every DISPLAY type
        assert!(display("n2-standard-8").is_none() && !is_gpu("n2-standard-8")); // a CPU type is neither
    }
    #[test]
    fn provision_from_reverse() {
        assert_eq!(provision_from("a3-megagpu-8g"), Some(("H100-MEGA", 8))); // used by price-swap
        assert_eq!(provision_from("a2-ultragpu-4g"), Some(("A100-80", 4)));
        assert_eq!(provision_from("g2-standard-48"), Some(("L4", 4)));
        assert_eq!(provision_from("g4-standard-96"), Some(("RTX-PRO-6000", 2)));
        assert_eq!(provision_gpu("A100-80").and_then(|g| g.machine_type(4)), Some("a2-ultragpu-4g"));
        assert_eq!(provision_from("n1-standard-8"), None); // T4 or V100: the type can't tell
        assert_eq!(provision_from("totally-unknown"), None);
        assert!(provision_gpu("nope").is_none()); // never an H100 in disguise
    }
    #[test]
    fn custom_zones_replace_the_table() {
        let v = |a: &[&str]| a.iter().map(|z| z.to_string()).collect::<Vec<_>>();
        let t4 = provision_gpu("T4").unwrap();
        let custom = v(&["us-central1-a", "europe-west4-b", "us-west9-z"]);
        assert_eq!(zones_for(t4, "US only", &custom, &[]), v(&["us-central1-a", "us-west9-z"]));
        assert_eq!(zones_for(t4, "Europe", &custom, &[]), v(&["europe-west4-b"]));
        assert_eq!(zones_for(provision_gpu("L4").unwrap(), "All areas", &[], &[])[0], "us-central1-a"); // US first, as every table
        assert!(in_scope("Africa", "africa-south1-a") && !in_scope("Africa", "me-west1-a")); // as Provision.Scope
        let live = v(&["us-central1-a", "europe-west4-b"]);
        assert_eq!(zones_for(t4, "All areas", &[], &live).len(), t4.zones.len()); // unset = the GPU's list
        // A CPU type walks wherever GCP offers it; its small list only without the live one.
        let cpu = provision_gpu("CPU n2-standard").unwrap();
        assert_eq!(zones_for(cpu, "Europe", &[], &v(&["europe-west2-a", "us-east1-b"])), v(&["europe-west2-a"]));
        assert_eq!(zones_for(cpu, "All areas", &[], &[]).len(), CPU_ZONES.len());
        assert_eq!(zones_for(cpu, "All areas", &custom, &live), custom);
        assert_eq!(offered_only(custom.clone(), &live, true), v(&["us-central1-a", "europe-west4-b"]));
        assert!(offered_only(v(&["us-west9-z"]), &live, true).is_empty()); // custom: no zone offers it
        assert_eq!(offered_only(v(&["us-west9-z"]), &live, false), v(&["us-west9-z"])); // stale static table
        assert_eq!(offered_only(custom.clone(), &[], true), custom); // live list unavailable
        // A pinned Nebius region stays; the fallback still judges the GCP zones alone.
        assert_eq!(offered_only(v(&["nebius:eu-north1", "us-west9-z"]), &live, true), v(&["nebius:eu-north1"]));
        assert_eq!(offered_only(v(&["nebius:eu-north1", "us-west9-z"]), &live, false), v(&["nebius:eu-north1", "us-west9-z"]));
    }
    #[test]
    fn row_label_suffix() {
        assert_eq!(row_label("a3-highgpu-8g", true, "", 8), "8×H100");
        assert_eq!(row_label("a3-highgpu-8g", false, "", 8), "8×H100 od");
        assert_eq!(row_label("g2-standard-24", true, "L4", 2), "2×L4");
        assert_eq!(row_label("n1-standard-16", true, "V100", 2), "2×V100"); // attached GPUs name the row
        assert_eq!(row_label("weird-mt", false, "", 0), "weird-mt od");
    }
}
