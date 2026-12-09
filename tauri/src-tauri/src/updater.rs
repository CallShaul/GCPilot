//! Reads the version in origin/main's Config.swift (local clone → public raw) and compares it
//! with config::VERSION. Ports Updater.swift.

use crate::config;
use std::time::Duration;

/// The file whose `static let version` is the release version, both apps'.
const CONFIG_PATH: &str = "swift/Sources/GCPilot/Config.swift";

#[derive(Debug, Clone, serde::Serialize)]
pub struct UpdateResult {
    pub latest: String,
    pub newer: bool,
}

/// Fetch the remote version and compare to the running build. `repo_path` is the local git
/// clone (empty = skip that path). `None` on total failure.
pub async fn check(repo_path: &str) -> Option<UpdateResult> {
    let text = fetch_config(repo_path).await?;
    let latest = parse_version(&text)?;
    let newer = is_newer(&latest, config::VERSION);
    Some(UpdateResult { latest, newer })
}

/// Two sources, in order (only the first reads a fork, private or not):
/// 1. local git clone — `git -C <repo> show origin/main:swift/Sources/GCPilot/Config.swift`
/// 2. public raw HTTP — the upstream REPO_SLUG file
async fn fetch_config(repo_path: &str) -> Option<String> {
    // 1. local git clone
    if !repo_path.is_empty() && std::path::Path::new(repo_path).join(".git").exists() {
        if let Some(git) = crate::auth::tool_find(&["git", "git.exe"]) {
            let _ = crate::auth::run(&git, &["-C", repo_path, "fetch", "--quiet", "origin"], Some(60)).await;
            let (st, out, _) = crate::auth::run(&git, &["-C", repo_path, "show", &format!("origin/main:{CONFIG_PATH}")], Some(60)).await;
            if st == 0 && out.contains("static let version") {
                return Some(out);
            }
        }
    }

    // 2. public raw HTTP — the upstream REPO_SLUG file
    let url = format!("https://raw.githubusercontent.com/{}/main/{CONFIG_PATH}", config::REPO_SLUG);
    let resp = crate::gcp::http()
        .get(&url)
        .header(reqwest::header::USER_AGENT, "GCPilot")
        .timeout(Duration::from_secs(10))
        .send()
        .await
        .ok()?;
    if resp.status().as_u16() != 200 {
        return None;
    }
    let body = resp.text().await.ok()?;
    if body.contains("static let version") {
        Some(body)
    } else {
        None
    }
}

/// Extract the version from `static let version = "x.y.z"`. No regex: find the line containing
/// "static let version", then grab the first `[0-9.]` run starting with a digit.
fn parse_version(text: &str) -> Option<String> {
    let line = text.lines().find(|l| l.contains("static let version"))?;
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_digit() {
            let start = i;
            while i < bytes.len() && (bytes[i].is_ascii_digit() || bytes[i] == b'.') {
                i += 1;
            }
            return Some(line[start..i].to_string());
        }
        i += 1;
    }
    None
}

/// Numeric dot-separated compare: split on '.', parse each part as i64 (bad → 0), pad shorter
/// with 0, compare component-wise; `a > b` at the first difference, else false.
fn is_newer(a: &str, b: &str) -> bool {
    let x: Vec<i64> = a.split('.').map(|p| p.parse::<i64>().unwrap_or(0)).collect();
    let y: Vec<i64> = b.split('.').map(|p| p.parse::<i64>().unwrap_or(0)).collect();
    for i in 0..x.len().max(y.len()) {
        let xi = *x.get(i).unwrap_or(&0);
        let yi = *y.get(i).unwrap_or(&0);
        if xi != yi {
            return xi > yi;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_version_extracts_dotted_numeric() {
        assert_eq!(parse_version("static let version = \"1.2.3\""), Some("1.2.3".to_string()));
        assert_eq!(parse_version("  static let version = \"10.0\""), Some("10.0".to_string()));
        assert_eq!(parse_version("no version here"), None);
    }

    /// Cargo.toml's version is Config.swift's: drifted, a self-updated Tauri app would trail "latest"
    /// and the popup would nag and rebuild every 24h.
    #[test]
    fn cargo_version_is_the_swift_one() {
        assert_eq!(parse_version(include_str!("../../../swift/Sources/GCPilot/Config.swift")).as_deref(), Some(config::VERSION));
    }

    #[test]
    fn is_newer_component_wise() {
        assert!(is_newer("1.0.1", "1.0.0"));
        assert!(is_newer("1.1.0", "1.0.9"));
        assert!(is_newer("2.0", "1.9.9"));
        assert!(!is_newer("1.0.0", "1.0.0"));
        assert!(!is_newer("1.0.0", "1.1.0"));
        assert!(!is_newer("1.0", "1.0.0"));
    }
}
