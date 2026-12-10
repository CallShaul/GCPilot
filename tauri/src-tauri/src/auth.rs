//! Auth + token exchange + subprocess exec + CLI discovery.
//! Ports GCPClient's ServiceAccount.load / accessToken / gcloudToken / makeJWT,
//! Exec.run, and Tool.find. Cross-platform (macOS + Windows): the SA key comes from the OS
//! keychain (the item the Swift app reads too), a file / env path, or else the gcloud login.

use std::sync::Mutex;
use std::time::{Duration, Instant};

/// The five per-service OAuth scopes, space-joined EXACTLY as in makeJWT: compute/monitoring/
/// logging read-only + cloud-billing read-only, and BigQuery, whose billing-export query creates a
/// query job (the readonly scope can't run one). Scoped per service, not cloud-platform-wide.
const SCOPES: &str = "https://www.googleapis.com/auth/compute.readonly \
https://www.googleapis.com/auth/monitoring.read \
https://www.googleapis.com/auth/logging.read \
https://www.googleapis.com/auth/cloud-billing.readonly \
https://www.googleapis.com/auth/bigquery";

const DEFAULT_TOKEN_URI: &str = "https://oauth2.googleapis.com/token";

/// A loaded service-account key (the fields makeJWT needs).
struct ServiceAccount {
    client_email: String,
    private_key: String, // PKCS#8 PEM
    token_uri: String,
}

/// JWT claims for the jwt-bearer grant. Field names ARE the JSON keys.
#[derive(serde::Serialize)]
struct Claims {
    iss: String,
    scope: String,
    aud: String,
    iat: i64,
    exp: i64,
}

/// Token cache + credential exchange. Mirrors the actor's `cachedToken`, but stores the
/// absolute `Instant` at which the token expires (Instant has no wall-clock reference).
pub struct Auth {
    /// (token, expiry_instant); reused iff now + 60s < expiry_instant.
    cached: Mutex<Option<(String, Instant)>>,
}

impl Auth {
    pub fn new() -> Auth {
        Auth {
            cached: Mutex::new(None),
        }
    }

    /// Drop the cached token (used by the one-shot 401/403 auth retry).
    pub fn clear(&self) {
        *self.cached.lock().unwrap() = None;
    }

    /// A valid access token: reuse the cached one until ~60s before expiry, else mint a
    /// fresh one. Prefer a viewer SA key (no reauth prompts); if none loads, fall back to
    /// the user's gcloud login. A JWT-exchange failure with a valid key is NOT masked by
    /// gcloud (matches `guard let sa = try? ...` — only a load failure falls through).
    pub async fn access_token(&self, sa_key_path: &str) -> crate::model::Result<String> {
        {
            let guard = self.cached.lock().unwrap();
            if let Some((tok, exp)) = guard.as_ref() {
                if Instant::now() + Duration::from_secs(60) < *exp {
                    return Ok(tok.clone());
                }
            }
        }
        match service_account_load(sa_key_path).await {
            Ok(sa) => self.token_via_sa(sa).await,
            Err(_) => self.gcloud_token().await,
        }
    }

    /// Service-account path: sign a JWT and exchange it at the token endpoint.
    async fn token_via_sa(&self, sa: ServiceAccount) -> crate::model::Result<String> {
        let jwt = make_jwt(&sa)?;
        // RAW urlencoded body — the assertion is already URL-safe base64 (jsonwebtoken emits
        // base64url without padding), and the grant_type has no reserved chars to escape.
        let body = format!(
            "grant_type=urn:ietf:params:oauth:grant-type:jwt-bearer&assertion={}",
            jwt
        );
        let resp = crate::gcp::http()
            .post(sa.token_uri.as_str())
            .header("Content-Type", "application/x-www-form-urlencoded")
            .body(body)
            .send()
            .await
            .map_err(|e| crate::model::AppError(e.to_string()))?;

        let status = resp.status().as_u16();
        let text = resp.text().await.unwrap_or_default();
        // Any of {non-200, non-JSON, missing access_token} => the same "token exchange:" error.
        let obj = serde_json::from_str::<serde_json::Value>(&text).ok().filter(|_| status == 200);
        let tok = obj
            .as_ref()
            .and_then(|o| o.get("access_token")?.as_str())
            .ok_or_else(|| crate::model::AppError(format!("token exchange: {}", first_chars(&text, 160))))?
            .to_string();
        let ttl = obj.and_then(|o| o.get("expires_in")?.as_i64()).unwrap_or(3600);
        let exp = Instant::now() + Duration::from_secs(ttl.max(0) as u64);
        *self.cached.lock().unwrap() = Some((tok.clone(), exp));
        Ok(tok)
    }

    /// User-credential token via the gcloud CLI (it handles refresh + reauth itself).
    async fn gcloud_token(&self) -> crate::model::Result<String> {
        let tok = self.gcloud_token_raw().await?;
        let exp = Instant::now() + Duration::from_secs(50 * 60); // gcloud tokens ~1h
        *self.cached.lock().unwrap() = Some((tok.clone(), exp));
        Ok(tok)
    }

    /// Mint a gcloud user token WITHOUT caching it — used by the billing-catalog fallback so it
    /// can't clobber the SA-preferred `cached` token that drives every other request.
    pub(crate) async fn gcloud_token_raw(&self) -> crate::model::Result<String> {
        let bin = gcloud().ok_or_else(|| {
            crate::model::AppError(
                "gcloud not found — install Google Cloud SDK, then run: gcloud auth login"
                    .to_string(),
            )
        })?;
        let (status, out, _err) = run(&bin, &["auth", "print-access-token"], Some(25)).await;
        let tok = out.trim().to_string();
        if status != 0 || tok.len() <= 40 {
            return Err(crate::model::AppError(
                "gcloud auth failed — run: gcloud auth login".to_string(),
            ));
        }
        Ok(tok)
    }
}

/// True when an SA key actually resolves — i.e. the SA is the primary identity (so the billing
/// fallback should try the user's gcloud login when the SA can't read the SKU catalog).
pub(crate) async fn has_sa_key(sa_key_path: &str) -> bool {
    service_account_load(sa_key_path).await.is_ok()
}

/// Load the SA key JSON and parse the fields makeJWT needs.
async fn service_account_load(sa_key_path: &str) -> crate::model::Result<ServiceAccount> {
    let obj = serde_json::from_str::<serde_json::Value>(&key_json(sa_key_path).await?).ok();
    let field = |k: &str| Some(obj.as_ref()?.get(k)?.as_str()?.to_string());
    match (field("client_email"), field("private_key")) {
        (Some(client_email), Some(private_key)) => Ok(ServiceAccount {
            client_email,
            private_key,
            token_uri: field("token_uri").unwrap_or_else(|| DEFAULT_TOKEN_URI.to_string()),
        }),
        _ => Err(crate::model::AppError("service-account JSON missing client_email / private_key".to_string())),
    }
}

/// SA-key source resolution, as GCPClient.keyJSON: 1) the OS keychain, else ONE file: saKeyPath
/// when set, else $GCP_SA_KEY, else ~/.config/gcpilot/sa-key.json. A stale saKeyPath therefore
/// falls back to the gcloud login in both apps rather than to another key. None → Err.
async fn key_json(sa_key_path: &str) -> crate::model::Result<String> {
    if let Some(text) = keychain_key().await {
        return Ok(text);
    }
    let path = match (sa_key_path.is_empty(), std::env::var_os("GCP_SA_KEY")) {
        (false, _) => std::path::PathBuf::from(sa_key_path),
        (true, Some(env)) => std::path::PathBuf::from(env),
        (true, None) => crate::settings::home().join(".config").join("gcpilot").join("sa-key.json"),
    };
    std::fs::read_to_string(&path).map_err(|_| {
        crate::model::AppError(format!(
            "no SA key in the keychain (service 'GCPilot', account 'saKey') or at {}",
            path.display()
        ))
    })
}

/// The keychain item both apps read: service "GCPilot", account "saKey" — what the Mac README's
/// `security -i` line stores (the key's client_email / private_key / token_uri go in on stdin as
/// hex, so they never sit in argv or on the clipboard). On macOS it is read through
/// /usr/bin/security, as GCPClient.fromKeychain does: the item trusts that tool only, so the Security
/// framework would ask about this binary, again after every rebuild. Elsewhere through keyring.
async fn keychain_key() -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        let (status, out, _) = run("/usr/bin/security", &["find-generic-password", "-s", "GCPilot", "-a", "saKey", "-w"], Some(10)).await;
        (status == 0).then(|| from_security(&out)).flatten()
    }
    #[cfg(not(target_os = "macos"))]
    {
        let key = keyring::Entry::new("GCPilot", "saKey").ok()?.get_password().ok()?;
        (!key.trim().is_empty()).then_some(key)
    }
}

/// `security -w` prints a secret holding a newline (a key JSON stored as the multi-line file) as
/// hex. JSON always has non-hex characters ({, "), so an all-hex line can only be that form.
#[cfg(any(target_os = "macos", test))]
fn from_security(out: &str) -> Option<String> {
    let s = out.trim();
    if s.is_empty() {
        return None;
    }
    if s.len() % 2 == 1 || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Some(s.to_string());
    }
    let bytes: Option<Vec<u8>> = (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).ok()).collect();
    String::from_utf8(bytes?).ok()
}

/// RS256-sign the claims into a compact JWS. from_rsa_pem accepts PKCS#8 PEM (GCP keys).
fn make_jwt(sa: &ServiceAccount) -> crate::model::Result<String> {
    let now = chrono::Utc::now().timestamp();
    let header = jsonwebtoken::Header::new(jsonwebtoken::Algorithm::RS256);
    let claims = Claims {
        iss: sa.client_email.clone(),
        scope: SCOPES.to_string(),
        aud: sa.token_uri.clone(),
        iat: now,
        exp: now + 3600,
    };
    let key = jsonwebtoken::EncodingKey::from_rsa_pem(sa.private_key.as_bytes())
        .map_err(|e| crate::model::AppError(format!("key import failed ({})", e)))?;
    jsonwebtoken::encode(&header, &claims, &key)
        .map_err(|e| crate::model::AppError(format!("signing failed ({})", e)))
}

/// Swift `String.prefix(n)` analogue — first `n` chars (not bytes).
fn first_chars(s: &str, n: usize) -> String {
    s.chars().take(n).collect()
}

// ---------------------------------------------------------------------------
// Tool discovery
// ---------------------------------------------------------------------------

/// The gcloud CLI: the bash script `gcloud` on macOS/Linux; on Windows the SDK's gcloud.cmd (its
/// extensionless `gcloud` is the same bash script, for Git Bash, which CreateProcess can't run).
pub fn gcloud() -> Option<String> {
    tool_find(if cfg!(windows) { &["gcloud.cmd", "gcloud.exe"] } else { &["gcloud"] })
}

/// Locate a CLI tool (gcloud) across the usual install dirs, then $PATH. Ports Tool.find,
/// cross-platform: a GUI-launched app gets a minimal PATH, so probe the known SDK dirs
/// first; on macOS/Linux the user's login shell is the last resort, as in Tool.find.
pub fn tool_find(names: &[&str]) -> Option<String> {
    #[cfg(not(windows))]
    {
        tool_find_unix(names)
    }
    #[cfg(windows)]
    {
        tool_find_windows(names)
    }
}

#[cfg(not(windows))]
fn tool_find_unix(names: &[&str]) -> Option<String> {
    let home = crate::settings::home();
    let home_s = home.to_string_lossy().to_string();
    let mut dirs: Vec<String> = vec![
        "/opt/homebrew/bin".to_string(),
        "/usr/local/bin".to_string(),
        "/usr/bin".to_string(),
        format!("{}/bin", home_s),
        format!("{}/.local/bin", home_s),
        format!("{}/google-cloud-sdk/bin", home_s),
        "/opt/google-cloud-sdk/bin".to_string(),
        "/usr/local/google-cloud-sdk/bin".to_string(),
        "/opt/homebrew/share/google-cloud-sdk/bin".to_string(),
        format!("{}/Downloads/google-cloud-sdk/bin", home_s),
    ];
    if let Ok(path) = std::env::var("PATH") {
        for d in path.split(':') {
            dirs.push(d.to_string());
        }
    }
    for d in &dirs {
        for n in names {
            let full = format!("{}/{}", d, n);
            if is_executable_file_unix(&full) {
                return Some(full);
            }
        }
    }
    // Last resort: the user's real PATH (asdf/mise shims, a custom SDK prefix), through a login shell
    // that can take seconds — and this runs per gcloud call. A hit is kept while it stays executable; a
    // miss for MISS_TTL, so an SA-key user without gcloud doesn't pay a shell per call, and a later
    // install is still found.
    const MISS_TTL: Duration = Duration::from_secs(300);
    static SEEN: std::sync::OnceLock<Mutex<std::collections::HashMap<String, Result<String, Instant>>>> = std::sync::OnceLock::new();
    let seen = SEEN.get_or_init(Default::default);
    let shell = std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".into());
    for n in names {
        let known = seen.lock().unwrap().get(*n).cloned();
        let hit = match known {
            Some(Ok(p)) if is_executable_file_unix(&p) => Some(p),
            Some(Err(at)) if at.elapsed() < MISS_TTL => None,
            _ => {
                let p = via_login_shell(&shell, n);
                seen.lock().unwrap().insert(n.to_string(), p.clone().ok_or_else(Instant::now));
                p
            }
        };
        if hit.is_some() {
            return hit;
        }
    }
    None
}

/// `command -v <name>` in a login + interactive `shell`, so the user's PATH config is sourced: the
/// last stdout line that is an executable file. stdin/stderr null; given up (and killed) after 5 s.
/// Tool.viaLoginShell.
#[cfg(not(windows))]
fn via_login_shell(shell: &str, name: &str) -> Option<String> {
    use std::io::Read;
    use std::process::{Command, Stdio};
    let mut child = Command::new(shell)
        .args(["-lic", &format!("command -v {name}")])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()
        .ok()?;
    let mut stdout = child.stdout.take()?;
    let (tx, rx) = std::sync::mpsc::channel();
    // A thread, so a shell that leaves a child holding the pipe can't hang the caller past 5 s.
    std::thread::spawn(move || {
        let mut s = String::new();
        let _ = stdout.read_to_string(&mut s);
        let _ = tx.send(s);
    });
    let out = rx.recv_timeout(Duration::from_secs(5));
    let _ = child.kill();
    let _ = child.wait();
    out.ok()?.lines().map(str::trim).rev().find(|l| is_executable_file_unix(l)).map(str::to_string)
}

#[cfg(not(windows))]
fn is_executable_file_unix(path: &str) -> bool {
    use std::os::unix::fs::PermissionsExt;
    match std::fs::metadata(path) {
        Ok(m) => m.is_file() && (m.permissions().mode() & 0o111 != 0),
        Err(_) => false,
    }
}

#[cfg(windows)]
fn tool_find_windows(names: &[&str]) -> Option<String> {
    let mut dirs: Vec<String> = Vec::new();
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        dirs.push(format!(
            "{}\\Google\\Cloud SDK\\google-cloud-sdk\\bin",
            local
        ));
    }
    if let Ok(pf) = std::env::var("ProgramFiles") {
        dirs.push(format!("{}\\Google\\Cloud SDK\\google-cloud-sdk\\bin", pf));
    }
    if let Ok(pfx86) = std::env::var("ProgramFiles(x86)") {
        dirs.push(format!(
            "{}\\Google\\Cloud SDK\\google-cloud-sdk\\bin",
            pfx86
        ));
    }
    if let Ok(path) = std::env::var("PATH") {
        for d in path.split(';') {
            if !d.is_empty() {
                dirs.push(d.to_string());
            }
        }
    }
    for d in &dirs {
        for n in names {
            let full = format!("{}\\{}", d, n);
            if spawnable_on_windows(&full) && std::path::Path::new(&full).is_file() {
                return Some(full);
            }
        }
    }
    None
}

/// Only an .exe, .cmd or .bat can be started on Windows: the SDK's bin dir also holds an
/// extensionless `gcloud` bash script, which CreateProcess refuses (os error 193).
#[cfg(any(windows, test))]
fn spawnable_on_windows(path: &str) -> bool {
    std::path::Path::new(path).extension().is_some_and(|e| ["exe", "cmd", "bat"].iter().any(|x| e.eq_ignore_ascii_case(x)))
}

// ---------------------------------------------------------------------------
// Subprocess exec
// ---------------------------------------------------------------------------

/// Run a subprocess, draining BOTH stdout and stderr (so a chatty stderr can't deadlock a full
/// pipe), killed after `secs` when given (a hung SSH probe — a remote that stalls after connecting,
/// which ServerAlive doesn't always catch — can't live forever and pile up). Ports Exec.run. Status
/// -1 on spawn failure, a timeout, or a signal with no exit code.
pub async fn run(exe: &str, args: &[&str], secs: Option<u64>) -> (i32, String, String) {
    use std::process::Stdio;
    let mut cmd = tokio::process::Command::new(exe);
    // kill_on_drop: the last resort, for a child still there 2 s after its TERM.
    cmd.args(args).stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped()).kill_on_drop(true);
    apply_tool_env(&mut cmd);
    let child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => return (-1, String::new(), e.to_string()),
    };
    #[cfg(unix)]
    let pid = child.id();
    let wait = child.wait_with_output();
    tokio::pin!(wait);
    let out = match secs {
        None => wait.await,
        Some(s) => match tokio::time::timeout(Duration::from_secs(s), &mut wait).await {
            Ok(o) => o,
            Err(_) => {
                // TERM first, as Exec.run: gcloud (python) passes TERM on to its ssh child, which a
                // KILL would leave running.
                #[cfg(unix)]
                if let Some(pid) = pid {
                    unsafe { libc::kill(pid as i32, libc::SIGTERM) };
                }
                let _ = tokio::time::timeout(Duration::from_secs(2), &mut wait).await;
                Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "timed out"))
            }
        },
    };
    match out {
        Ok(o) => (
            o.status.code().unwrap_or(-1),
            String::from_utf8_lossy(&o.stdout).into_owned(),
            String::from_utf8_lossy(&o.stderr).into_owned(),
        ),
        Err(e) => (-1, String::new(), e.to_string()),
    }
}

/// Run gcloud, killed after `secs` (0 = no limit): (ok, stdout on success / stderr on failure), as
/// Provisioner.run. (false, "gcloud not found") without the CLI.
pub async fn run_gcloud<S: AsRef<str>>(args: &[S], secs: u64) -> (bool, String) {
    let Some(gcloud) = gcloud() else { return (false, "gcloud not found".to_string()) };
    let argv: Vec<&str> = args.iter().map(AsRef::as_ref).collect();
    let (status, out, err) = run(&gcloud, &argv, (secs > 0).then_some(secs)).await;
    (status == 0, if status == 0 { out } else { err })
}

/// A GUI-launched app inherits a minimal environment, so gcloud can't find its helpers and, worse,
/// resolves /usr/bin/python3 (macOS 3.9) which gcloud refuses ("no longer supported"). Prepend the
/// usual tool dirs to PATH and pin CLOUDSDK_PYTHON to a compatible interpreter (skipping the
/// system 3.9). Mirrors the Swift app's Exec.toolEnv. On Windows: no console window per call.
#[cfg(unix)]
pub(crate) fn apply_tool_env(cmd: &mut tokio::process::Command) {
    let base = std::env::var("PATH").unwrap_or_default();
    cmd.env("PATH", format!("/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:{}", base));
    if std::env::var_os("CLOUDSDK_PYTHON").is_none() {
        for p in [
            "/opt/homebrew/bin/python3.13",
            "/opt/homebrew/bin/python3.12",
            "/opt/homebrew/bin/python3.11",
            "/opt/homebrew/bin/python3.10",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
        ] {
            if std::path::Path::new(p).exists() {
                cmd.env("CLOUDSDK_PYTHON", p);
                break;
            }
        }
    }
}
#[cfg(windows)]
pub(crate) fn apply_tool_env(cmd: &mut tokio::process::Command) {
    cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW: a GUI app's console child would flash one
}

// ---------------------------------------------------------------------------
// Tests (offline; mirror the Swift self-checks)
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    /// A timed-out tool gets TERM before KILL, so a wrapper like gcloud stops its own child (an ssh)
    /// instead of leaving it running.
    #[cfg(unix)]
    #[tokio::test]
    async fn a_timed_out_tool_stops_its_child() {
        let dir = std::env::temp_dir().join(format!("gcpilot-term-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let pidf = dir.join("child.pid");
        // Stops its child only on TERM, as gcloud does: a KILL leaves the sleep running.
        let script = format!("sleep 120 & echo $! > '{}'; trap 'kill $!; exit 143' TERM; wait", pidf.display());
        let (status, _, err) = run("/bin/bash", &["-c", &script], Some(1)).await;
        assert_eq!((status, err.as_str()), (-1, "timed out"));
        let pid: i32 = std::fs::read_to_string(&pidf).unwrap().trim().parse().unwrap();
        std::fs::remove_dir_all(&dir).ok();
        let deadline = Instant::now() + Duration::from_secs(60);
        while unsafe { libc::kill(pid, 0) } == 0 && Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        let alive = unsafe { libc::kill(pid, 0) } == 0;
        if alive {
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
        assert!(!alive, "the child outlived its wrapper's timeout");
    }

    /// The login-shell fallback takes the last executable line the shell prints (rc-file noise
    /// first). A stand-in shell script, so the test never sources the user's own profile.
    #[cfg(not(windows))]
    #[test]
    fn login_shell_fallback_takes_the_last_executable_line() {
        use std::os::unix::fs::PermissionsExt;
        let sh = std::env::temp_dir().join(format!("gcpilot-test-{}-shell", std::process::id()));
        std::fs::write(&sh, "#!/bin/sh\necho 'welcome to my shell'\necho /bin/sh\necho /no/such/tool\n").unwrap();
        std::fs::set_permissions(&sh, std::fs::Permissions::from_mode(0o700)).unwrap();
        assert_eq!(via_login_shell(&sh.to_string_lossy(), "sh").as_deref(), Some("/bin/sh"));
        assert_eq!(via_login_shell("/no/such/shell", "sh"), None);
        let _ = std::fs::remove_file(&sh);
    }

    #[test]
    fn scopes_exact_shape() {
        assert!(SCOPES.contains("https://www.googleapis.com/auth/compute.readonly"));
        assert!(SCOPES.contains("https://www.googleapis.com/auth/monitoring.read"));
        assert!(SCOPES.contains("https://www.googleapis.com/auth/logging.read"));
        assert!(SCOPES.contains("https://www.googleapis.com/auth/cloud-billing.readonly"));
        assert!(SCOPES.ends_with(" https://www.googleapis.com/auth/bigquery")); // the billing-export query job
        // 5 scopes joined by single spaces => exactly 4 spaces (makeJWT's string, byte for byte).
        assert_eq!(SCOPES.matches(' ').count(), 4);
    }

    /// `security -w`'s hex form of a multi-line key, and the plain form of a one-line one.
    #[test]
    fn keychain_output_decodes() {
        assert_eq!(from_security("7b0a2261223a310a7d\n").as_deref(), Some("{\n\"a\":1\n}"));
        assert_eq!(from_security("{\"a\":1}\n").as_deref(), Some("{\"a\":1}"));
        assert_eq!(from_security(" \n"), None);
    }

    /// Windows starts only these: the SDK's extensionless bash `gcloud` would fail every call.
    #[test]
    fn only_spawnable_windows_tools() {
        assert!(!spawnable_on_windows(r"C:\SDK\bin\gcloud") && spawnable_on_windows(r"C:\SDK\bin\gcloud.cmd"));
        assert!(spawnable_on_windows("git.EXE") && !spawnable_on_windows("gcloud.ps1"));
    }
}
