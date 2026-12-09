//! Pending create-requests — persisted so a spot box that can take hours to land isn't a
//! ghost the user can't see or cancel. Ports the PendingBox model from Model.swift.

use serde::{Deserialize, Serialize};

/// The pricier box a swap-created pending box should replace: deleted only once THIS box is
/// confirmed running (reconcile_pending), so a swap never loses the old box before its replacement.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SwapClose {
    pub name: String,
    pub zone: String,
    pub project: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingBox {
    pub name: String,
    pub gpu: String,
    pub count: i64,
    pub spot: bool,
    pub scope: String,
    pub boot_gb: i64,
    pub status: String,
    #[serde(default)]
    pub failed: bool,
    /// Pre-multi-select single pin; still read so saved requests resume (see `pinned`).
    #[serde(default)]
    pub region: Option<String>,
    /// Pinned regions (cheapest first); empty = walk the whole area.
    #[serde(default)]
    pub regions: Vec<String>,
    /// "Run for" cap in hours (--max-run-duration); 0 = none.
    #[serde(default)]
    pub run_hours: i64,
    #[serde(default)]
    pub swap_close: Option<SwapClose>,
    /// When it was requested (epoch secs; 0 = saved before this was kept), for the row's tooltip.
    #[serde(default)]
    pub submitted_at: i64,
}

/// A request's key: its name + pricing model (create_machine_inner keeps one request per name, of
/// either model). One definition for every site that builds it from raw parts (create_machine,
/// cancel_pending, reconcile over live rows) and PendingBox itself.
pub fn key_of(name: &str, spot: bool) -> String {
    format!("{}#{}", name, if spot { "spot" } else { "od" })
}

impl PendingBox {
    /// The regions this request may try — the multi-select pin, or an older saved single one.
    pub fn pinned(&self) -> Vec<String> {
        if self.regions.is_empty() { self.region.clone().into_iter().collect() } else { self.regions.clone() }
    }
    pub fn key(&self) -> String {
        key_of(&self.name, self.spot)
    }
}

pub fn load() -> Vec<PendingBox> {
    crate::settings::load_list("pending.json")
}

pub fn save(list: &[PendingBox]) {
    crate::settings::save_list("pending.json", list)
}
