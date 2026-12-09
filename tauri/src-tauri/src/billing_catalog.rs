//! GCP Cloud Billing Catalog (Compute Engine SKUs) — authoritative, live per-region GPU
//! prices, including real spot. Opt-in: when enabled, the per-GPU price comes from here
//! (SkyPilot's H100/A100-80GB spot is unreliable), combined with SkyPilot's CPU+RAM machine
//! base. Validated: A100 on-demand SKU = $2.9339 == SkyPilot's A100 accel.
//!
//! Faithful port of BillingCatalog.swift — MONEY-CRITICAL: constants, filters, and the
//! dedup rules (on-demand keep max, spot keep min) match the Swift logic exactly.

use std::collections::HashMap;
use std::time::Duration;

/// Compute Engine billing service id.
pub const COMPUTE_SERVICE: &str = "6F81-5844-456A";

/// Per-region (on-demand, spot) $/hr for one accelerator keyword.
#[derive(Clone, Copy, Debug, Default)]
struct Cell {
    od: Option<f64>,
    spot: Option<f64>,
}

/// Per-GPU $/hr, by accelerator keyword → region → (on-demand, spot).
#[derive(Default)]
pub struct GpuPrices {
    by_accel: HashMap<String, HashMap<String, Cell>>,
}

impl GpuPrices {
    pub fn is_empty(&self) -> bool {
        self.by_accel.is_empty()
    }

    pub fn per_gpu(&self, accel: &str, region: &str, spot: bool) -> Option<f64> {
        let c = self.by_accel.get(accel)?.get(region)?;
        if spot {
            c.spot
        } else {
            c.od
        }
    }
}

/// Returns (prices, complete). complete == paginated to the end; a partial result from an
/// early error is (partial, false) so the caller can cache it only briefly. `None` = total
/// failure (not even the first page succeeded).
pub async fn fetch(token: &str) -> Option<(GpuPrices, bool)> {
    let base = format!(
        "https://cloudbilling.googleapis.com/v1/services/{}/skus",
        COMPUTE_SERVICE
    );
    let mut prices = GpuPrices::default();
    let mut page_token: Option<String> = None;
    let mut got = false;

    for _ in 0..12 {
        // page cap
        let mut params: Vec<(&str, &str)> = vec![("pageSize", "5000"), ("currencyCode", "USD")];
        if let Some(t) = page_token.as_deref() {
            params.push(("pageToken", t));
        }
        let resp = crate::gcp::http()
            .get(base.as_str())
            .query(&params)
            .bearer_auth(token)
            .timeout(Duration::from_secs(30))
            .send()
            .await;

        // Mirror the Swift guard: any of {network error, non-200, JSON not an object}
        // aborts the fetch — partial if a prior page succeeded, else total failure.
        let obj: serde_json::Value = match resp {
            Ok(r) if r.status().as_u16() == 200 => match r.json::<serde_json::Value>().await {
                Ok(v) if v.is_object() => v,
                _ => return if got { Some((prices, false)) } else { None },
            },
            _ => return if got { Some((prices, false)) } else { None },
        };
        got = true;

        if let Some(skus) = obj.get("skus").and_then(|v| v.as_array()) {
            for sku in skus {
                absorb(sku, &mut prices);
            }
        }

        match obj.get("nextPageToken").and_then(|v| v.as_str()) {
            Some(next) if !next.is_empty() => page_token = Some(next.to_string()),
            _ => return Some((prices, true)), // exhausted → complete
        }
    }
    Some((prices, false)) // hit the page cap without exhausting → incomplete
}

/// Fold one SKU into the table. HARD filters (not soft preference): the on-demand price is ONLY a
/// standalone GPU SKU; spot is ONLY a Spot Preemptible SKU. DWS "Defined Duration" (a discounted
/// queued product), commitments, and reservations are excluded entirely — otherwise a region lacking
/// a standalone SKU would silently adopt the ~half-price DWS rate. None = the SKU isn't one.
fn absorb(sku: &serde_json::Value, prices: &mut GpuPrices) -> Option<()> {
    let cat = sku.get("category")?.as_object()?;
    if cat.get("resourceGroup")?.as_str()? != "GPU" {
        return None;
    }
    let desc = sku.get("description")?.as_str()?;
    let accel = accelerator(desc)?;
    const EXCLUDE: [&str; 6] = ["Commitment", "Reserved", "Calendar", "Sole Tenancy", "Defined Duration", "DWS"];
    if EXCLUDE.iter().any(|&e| desc.contains(e)) {
        return None;
    }
    let usage = cat.get("usageType")?.as_str()?;
    if usage != "OnDemand" && usage != "Preemptible" {
        return None;
    }
    // serviceRegions must be a string array, as Swift's `as? [String]`: any other element rejects the SKU.
    let regions: Vec<&str> = sku.get("serviceRegions")?.as_array()?.iter().map(serde_json::Value::as_str).collect::<Option<_>>()?;
    let price = unit_price(sku).filter(|p| *p > 0.0)?;

    // Spot iff the description says so (authoritative — some spot SKUs are mislabeled
    // usageType=OnDemand) or usageType is Preemptible.
    let spot = desc.contains("Spot Preemptible") || usage == "Preemptible";
    // On-demand must be the STANDALONE GPU SKU ("… GPU running in <geo>"), never an
    // "attached to … VMs" variant. Anything else falls through to the SkyPilot catalog.
    if !spot && desc.contains("attached to") {
        return None;
    }

    for region in regions {
        let cell = prices.by_accel.entry(accel.to_string()).or_default().entry(region.to_string()).or_default();
        // Dedup defensively: on-demand keep the higher (never under-report), spot the lower.
        if spot {
            cell.spot = Some(cell.spot.map_or(price, |e| e.min(price)));
        } else {
            cell.od = Some(cell.od.map_or(price, |e| e.max(price)));
        }
    }
    Some(())
}

/// Map a SKU description to our accelerator keyword.
pub fn accelerator(desc: &str) -> Option<&'static str> {
    if desc.contains("A100 80GB") {
        return Some("A100-80GB");
    }
    if desc.contains("A100") {
        return Some("A100");
    }
    if desc.contains("H200") {
        return Some("H200");
    }
    if desc.contains("H100") {
        return Some(if desc.contains("Plus") || desc.contains("Mega") {
            "H100-MEGA"
        } else {
            "H100"
        });
    }
    if desc.contains("GB200") {
        return Some("GB200");
    }
    if desc.contains("B200") {
        return Some("B200");
    }
    None
}

/// Per-GPU-hour unit price ($) from a SKU, or `None` if it isn't an hourly GPU price.
pub fn unit_price(sku: &serde_json::Value) -> Option<f64> {
    let pi = sku.get("pricingInfo")?.as_array()?.first()?;
    let pe = pi.get("pricingExpression")?.as_object()?;
    if pe.get("usageUnit").and_then(|v| v.as_str()) != Some("h") {
        return None;
    }
    let up = pe
        .get("tieredRates")?
        .as_array()?
        .last()?
        .get("unitPrice")?
        .as_object()?;
    let units = up
        .get("units")
        .and_then(|v| v.as_str())
        .unwrap_or("0")
        .parse::<f64>()
        .unwrap_or(0.0);
    // nanos may be int or float; as_f64 handles both.
    let nanos = up.get("nanos").and_then(|v| v.as_f64()).unwrap_or(0.0);
    Some(units + nanos / 1e9)
}

// MARK: - self-check (ports billingCatalogDemo)

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Build a SKU Value matching the Swift demo's `sku(...)` fixture: `units` is a String,
    /// `nanos` an integer number.
    fn sku(desc: &str, usage: &str, units: i64, nanos: i64, regions: &[&str]) -> serde_json::Value {
        json!({
            "description": desc,
            "serviceRegions": regions,
            "category": {"resourceGroup": "GPU", "usageType": usage},
            "pricingInfo": [{"pricingExpression": {
                "usageUnit": "h",
                "tieredRates": [{"unitPrice": {"units": units.to_string(), "nanos": nanos}}]
            }}]
        })
    }

    #[test]
    fn billing_catalog_demo() {
        assert_eq!(
            accelerator("Nvidia Tesla A100 GPU running in Americas"),
            Some("A100")
        );
        assert_eq!(
            accelerator("Nvidia Tesla A100 80GB GPU running in Americas"),
            Some("A100-80GB")
        );
        assert_eq!(
            accelerator("Nvidia H100 80GB GPU attached to Spot Preemptible VMs"),
            Some("H100")
        );
        assert_eq!(
            accelerator("Nvidia H100 80GB Plus GPU running in Americas"),
            Some("H100-MEGA")
        );
        assert_eq!(accelerator("H200 141GB GPU running in Americas"), Some("H200"));
        assert_eq!(accelerator("N2 Instance Core"), None);

        let mut p = GpuPrices::default();
        // standalone OD
        absorb(
            &sku("Nvidia H100 80GB GPU running in Americas", "OnDemand", 9, 796550569, &["us-central1"]),
            &mut p,
        );
        // DWS: MUST be ignored
        absorb(
            &sku("Nvidia H100 80GB GPU attached to DWS Defined Duration VMs running in Americas", "OnDemand", 4, 200760000, &["us-central1"]),
            &mut p,
        );
        absorb(
            &sku("Nvidia H100 80GB GPU attached to Spot Preemptible VMs running in Americas", "Preemptible", 5, 338700000, &["us-central1"]),
            &mut p,
        );
        // mislabeled OnDemand → spot
        absorb(
            &sku("Spot Preemptible A4 Nvidia B200 (1 gpu slice) running in Americas", "OnDemand", 4, 718300000, &["us-central1"]),
            &mut p,
        );
        absorb(
            &sku("A4 Nvidia B200 (1 gpu slice) running in Americas", "OnDemand", 16, 110000000, &["us-central1"]),
            &mut p,
        );
        // reserved: ignored
        absorb(
            &sku("Nvidia Tesla A100 GPU running in Reserved something", "OnDemand", 9, 0, &["us-central1"]),
            &mut p,
        );

        // DWS must NOT lower the standalone on-demand price.
        assert!((p.per_gpu("H100", "us-central1", false).unwrap_or(0.0) - 9.796550569).abs() < 0.0001);
        assert!((p.per_gpu("H100", "us-central1", true).unwrap_or(0.0) - 5.3387).abs() < 0.0001);
        // Mislabeled "Spot Preemptible … OnDemand" B200 goes to spot, and never pollutes on-demand.
        assert!((p.per_gpu("B200", "us-central1", false).unwrap_or(0.0) - 16.11).abs() < 0.0001);
        assert!((p.per_gpu("B200", "us-central1", true).unwrap_or(0.0) - 4.7183).abs() < 0.0001);
    }
}
