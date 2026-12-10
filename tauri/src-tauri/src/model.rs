//! Shared value types — the frozen contract every other module ports against.
//! Frontend-facing structs serialize as camelCase so the JS reads natural names.
//! Faithful to Model.swift / GCPClient.swift; money fields flagged in-place.

use serde::Serialize;
use std::collections::BTreeMap;

/// A running GCE instance, minimally parsed from the Compute aggregated list.
#[derive(Clone, Debug, Default)]
pub struct GceBox {
    pub id: String,
    pub name: String,
    pub mt: String,
    pub region: String,
    pub zone: String,
    pub project: String,
    pub ip: String,
    pub spot: bool,
    pub gpus: i64,
    /// The catalog name of the box's guestAccelerators ("T4", "L4", "H100"…), empty when it lists
    /// none. Only an n1 host is priced by it: a bundled type's GPUs come from its machine type.
    pub accel: String,
    pub age: f64, // seconds since lastStartTimestamp (else creationTimestamp)
    /// FLEX_START (DWS): no price (no DWS rate here), and a swap must never recreate it as a
    /// preemptible spot box.
    pub dws: bool,
    /// scheduling.maxRunDuration or terminationTime: GCP deletes it at a set time (Run for). A swap would
    /// recreate it without that cap, so check_cheaper never offers one.
    pub capped: bool,
}

/// One GPU's live telemetry. `id` = GPU index within the box. util/power/temp come from
/// Cloud Monitoring OR nvidia-smi (SSH); mem is SSH-only (GCP has no GPU-memory metric).
#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GpuStat {
    pub id: i64,
    pub util: Option<f64>,
    pub power_w: Option<f64>,
    pub temp_c: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mem_gb: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mem_total_gb: Option<f64>,
}

/// A disk that keeps billing while no running box uses it. A stopped (preempted) instance keeps
/// its boot disk attached and `autoDelete` only fires on instance DELETE, so the disk never looks
/// stray in a disks-list sweep — it just bills per GB-month forever.
#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct IdleDisk {
    pub name: String,
    pub zone: String,
    pub size_gb: i64,
    pub disk_type: String,
    /// Instance the disk is still attached to, empty when detached. Never a RUNNING one.
    pub attached_to: String,
    pub age_days: f64,
}

/// A displayed box row (Row in Model.swift).
#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Row {
    pub id: String,
    pub name: String,
    pub label: String,
    pub machine_type: String,
    pub region: String,
    pub spot: bool,       // priced as spot: SPOT, FLEX_START or legacy preemptible (gcp::is_spot)
    pub dws: bool,        // GceBox.dws: FLEX_START, which check_cheaper never swaps
    pub capped: bool,     // GceBox.capped: a Run-for cap, which check_cheaper never swaps
    pub hr: f64,          // $/hr from client::price(); 0 when unpriced
    pub gpus: i64,
    pub accel: String,    // GceBox.accel: an n1 host's attached GPU, for the advisor
    pub estimated: bool,  // unpriced: the UI shows "?"
    pub project: String,
    pub ip: String,
    pub zone: String,
    pub age_seconds: f64,
    pub gpu_stats: Vec<GpuStat>,
    pub cpu_pct: Option<f64>, // whole-box CPU utilization (load/cores), from the SSH probe
    /// Network bytes/s in (download) and out (upload), from Cloud Monitoring (gcp::net_stats).
    pub net_in: Option<f64>,
    pub net_out: Option<f64>,
    pub user: String,         // windows::user_of(name): Team GPU usage groups by it, as the leaderboard
}

impl Row {
    /// What the box is, for the ready banner: "8×H200", or "64 cores CPU" from the machine type
    /// (n2-highmem-64, n2-custom-8-32768). A shared-core type (e2-medium) says just "CPU".
    pub fn hardware(&self) -> String {
        if self.gpus > 0 {
            return self.label.strip_suffix(" od").unwrap_or(&self.label).to_string();
        }
        let t: Vec<&str> = self.machine_type.split('-').collect();
        let i = t.iter().position(|s| *s == "custom").map_or(t.len() - 1, |p| p + 1);
        match t.get(i).and_then(|s| s.parse::<u32>().ok()) {
            Some(n) => format!("{n} cores CPU"),
            None => "CPU".into(),
        }
    }
    /// How every banner names a box: "gpu-box-1 (8×H100)".
    pub fn tag(&self) -> String {
        format!("{} ({})", self.name, self.hardware())
    }
}

/// A lifespan interval used to reconstruct accrued cost (audit + running boxes).
#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CostInterval {
    pub start: i64, // epoch seconds
    pub end: i64,
    pub rate: f64,
    pub gpus: i64,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UserSpend {
    pub user: String,
    pub spend: f64,
}

/// Per-window accrued spend + per-user board (produced by client.windows()).
#[derive(Clone, Debug, Default)]
pub struct WindowsData {
    pub day: f64,
    pub week: f64,
    pub month: f64,
    pub half: f64,
    pub year: f64,
    /// keyed by LeaderPeriod rawValue ("Weekly"/"Monthly"/"6-month"/"Yearly")
    pub spend_board: BTreeMap<String, Vec<UserSpend>>,
    /// The billing export failed, so the windows hold GPU-hours, not dollars.
    pub billing_failed: bool,
    pub cost_incomplete: bool,
    pub cost_intervals: Vec<CostInterval>,
    /// The billing month's paid data transfer: estimated, then validated by the bill.
    pub transfer: Option<crate::transfer::Transfer>,
}

/// The whole widget state pushed to the frontend each poll.
#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Snapshot {
    pub rows: Vec<Row>,
    pub gpus: i64,
    pub hr: f64, // aggregate live $/hr
    pub day: f64,
    pub week: f64,
    pub month: f64,
    pub half: f64,
    pub year: f64,
    pub spend_board: BTreeMap<String, Vec<UserSpend>>,
    pub billing_failed: bool, // the windows and board are GPU-hours (WindowsData.billing_failed)
    pub cost_incomplete: bool,
    pub cost_intervals: Vec<CostInterval>,
    /// Disks billing with nothing running on them (see `IdleDisk`).
    pub idle_disks: Vec<IdleDisk>,
    /// The billing month's paid data transfer (WindowsData.transfer); None until the first windows pass.
    pub transfer: Option<crate::transfer::Transfer>,
    pub all_rows: Vec<Row>,
    pub error: Option<String>,
    /// "project X: reason" for each project whose listing failed while others answered.
    pub project_errors: Vec<String>,
    /// A pass outlived the poll deadline, so these numbers are older than one refresh (STALE pill).
    pub stale: bool,
    /// The audit windows have landed; until then the accrued cells and the board read "…".
    pub history_loaded: bool,
}

impl Snapshot {
    pub fn connecting() -> Self {
        Self::failure("connecting…")
    }
    /// An error on screen that is an outage. "connecting…" is the launch screen, not one: counted as
    /// one, a single failed first pass put GCP OFFLINE up at once. Ports Snapshot.offline.
    pub fn offline(&self) -> bool {
        self.error.is_some() && self.error != Snapshot::connecting().error
    }

    pub fn failure(msg: impl Into<String>) -> Self {
        Snapshot {
            error: Some(msg.into()),
            ..Default::default()
        }
    }
    /// Merge a computed windows pass into this live snapshot.
    pub fn apply_windows(&mut self, w: &WindowsData) {
        self.history_loaded = true;
        self.day = w.day;
        self.week = w.week;
        self.month = w.month;
        self.half = w.half;
        self.year = w.year;
        self.spend_board = w.spend_board.clone();
        self.billing_failed = w.billing_failed;
        self.cost_incomplete = w.cost_incomplete;
        self.cost_intervals = w.cost_intervals.clone();
        self.transfer = w.transfer.clone();
    }
}

/// A raw create/delete audit entry (Cloud Logging), for cost reconstruction.
#[derive(Clone, Debug, Default)]
pub struct AuditEvent {
    pub name: String,
    pub insert: bool,
    pub time: i64, // epoch seconds
    pub mt: String,
    pub region: String,
    pub spot: bool,
    /// Inserts only, as on `GceBox`: the GPU count and the catalog name of ATTACHED ones.
    pub gpus: i64,
    pub accel: String,
    /// The box's project and zone: with the name, what tells two same-named boxes apart (names are
    /// unique per zone of one project). The project is the id from the entry's resourceName.
    pub project: String,
    pub zone: String,
}

/// LeaderPeriod rawValue → window hours (matches Model.swift).
pub const LEADER_PERIODS: [(&str, f64); 4] = [
    ("Weekly", 168.0),
    ("Monthly", 730.0),
    ("6-month", 4380.0),
    ("Yearly", 8760.0),
];

/// A carried error whose message contains "HTTP 401"/"HTTP 403" so the
/// one-shot auth retry in client.live() can string-match it.
#[derive(Debug)]
pub struct AppError(pub String);
impl std::fmt::Display for AppError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}", self.0)
    }
}
pub type Result<T> = std::result::Result<T, AppError>;

pub fn is_auth_error(msg: &str) -> bool {
    msg.contains("HTTP 401") || msg.contains("HTTP 403")
}

/// region(fromZone:) — "us-central1-b" → "us-central1".
pub fn region_from_zone(zone: &str) -> String {
    zone.rsplit_once('-').map_or(zone, |(r, _)| r).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    /// The ready banner names the hardware: GPU label without " od", else cores from the type.
    #[test]
    fn hardware_names_gpus_or_cores() {
        let r = |label: &str, mt: &str, gpus: i64| Row { label: label.into(), machine_type: mt.into(), gpus, ..Default::default() };
        assert_eq!(r("8×H200", "a3-ultragpu-8g", 8).hardware(), "8×H200");
        assert_eq!(r("8×H100 od", "a3-highgpu-8g", 8).hardware(), "8×H100");
        assert_eq!(r("CPU", "n2-highmem-64", 0).hardware(), "64 cores CPU");
        assert_eq!(r("CPU od", "e2-standard-8", 0).hardware(), "8 cores CPU");
        assert_eq!(r("CPU", "n2-custom-8-32768", 0).hardware(), "8 cores CPU");
        assert_eq!(r("CPU", "e2-medium", 0).hardware(), "CPU");
        assert_eq!(r("CPU", "", 0).hardware(), "CPU");
        let mut b = r("8×H100-MEGA", "a3-megagpu-8g", 8);
        b.name = "x-wz3z".into();
        assert_eq!(b.tag(), "x-wz3z (8×H100-MEGA)", "every banner names a box this way");
    }
    #[test]
    fn region_helper() {
        assert_eq!(region_from_zone("us-central1-b"), "us-central1");
        assert_eq!(region_from_zone("us-central1"), "us");
        assert_eq!(region_from_zone("solo"), "solo");
    }
    #[test]
    fn auth_match() {
        assert!(is_auth_error("project proj: HTTP 401: nope"));
        assert!(is_auth_error("boom HTTP 403"));
        assert!(!is_auth_error("HTTP 500"));
    }
}
