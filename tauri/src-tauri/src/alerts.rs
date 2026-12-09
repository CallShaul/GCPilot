//! Price alerts — watch a GPU config for a region that is BOTH at/under a target $/hr AND
//! obtainable, then either notify the user (sound + popup) or auto-create the box. Persisted so
//! a long-running watch survives restarts. Sibling of `pending`.

use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PriceAlert {
    pub name: String,        // unique id + display label
    #[serde(default = "default_kind")]
    pub kind: String,        // "target" (watch a config for a target $/hr) | "cheaper" (watch my boxes)
    pub gpu: String,
    pub count: i64,
    pub spot: bool,          // the pricing model
    pub scope: String,       // an Area: config::in_scope ("All areas", "US only", "Europe", …)
    pub target_price: f64,   // target: fire when an obtainable region is at/under this $/hr
    #[serde(default)]
    pub margin: f64,         // cheaper: fire when one of my boxes could be >= this many $/hr cheaper
    #[serde(default)]
    pub swap: bool,          // cheaper: auto-create the cheaper box + delete the pricier once it's up
    pub action: String,      // "notify" | "create"
    #[serde(default = "default_boot_gb")]
    pub boot_gb: i64,        // boot-disk size for the auto-created box (create action only)
    #[serde(default)]
    pub status: String,      // "watching" | "triggered"
    #[serde(default)]
    pub last_checked: i64,   // epoch secs — throttles the advice calls
    #[serde(default)]
    pub hit_price: Option<f64>,
}

impl PriceAlert {
    pub fn prov(&self) -> &str {
        if self.spot { "spot" } else { "on-demand" }
    }
}

fn default_boot_gb() -> i64 {
    500
}

fn default_kind() -> String {
    "target".to_string()
}

pub fn load() -> Vec<PriceAlert> {
    crate::settings::load_list("alerts.json")
}

pub fn save(list: &[PriceAlert]) {
    crate::settings::save_list("alerts.json", list)
}

#[cfg(test)]
mod tests {
    /// A saved alert reads its pricing from its spot flag. Mirrors the swift selfcheck.
    #[test]
    fn saved_alerts_read_their_spot_flag() {
        let a = |extra: &str| -> super::PriceAlert {
            serde_json::from_str(&format!(
                r#"{{"name":"a","gpu":"H100","count":8,"scope":"All areas","targetPrice":20,"action":"notify"{extra}}}"#
            )).unwrap()
        };
        assert_eq!(a(r#","spot":false"#).prov(), "on-demand");
        assert_eq!(a(r#","spot":true"#).prov(), "spot");
    }
}
