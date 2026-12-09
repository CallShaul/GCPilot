//! Live per-GPU detail + box system stats via `nvidia-smi` over `gcloud compute ssh`.
//! Faithful port of GPUProbe.swift. This SSH read is the ONLY source of GPU memory (GCP
//! has no native GPU-memory metric; only the Ops Agent reports one, and a box may not run it)
//! and it also carries box-level CPU/RAM/disk from the same round-trip.

use crate::model::GpuStat;

/// Box-level system stats parsed from the same SSH call as the GPU stats.
/// Serializes camelCase so the frontend reads natural names.
#[derive(Clone, Debug, Default, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SysStat {
    pub cpu_pct: Option<f64>, // 1-min load / cores, capped at 100
    pub load1: Option<f64>,   // raw 1-min loadavg …
    pub cores: Option<f64>,   // … and the core count it was divided by (shown in machine details)
    pub mem_used_gb: Option<f64>,
    pub mem_total_gb: Option<f64>,
    pub disk_used_gb: Option<f64>,
    pub disk_total_gb: Option<f64>,
    pub net_in: Option<f64>,  // bytes/s over a 1-s sample of /proc/net/dev
    pub net_out: Option<f64>,
}

/// One SSH probe's result.
#[derive(Default)]
pub struct Probe {
    pub gpus: Vec<GpuStat>,
    pub sys: Option<SysStat>,
    /// nvidia-smi's last line when the box answered but listed no GPU: a driver that lost its
    /// GPUs prints "No devices were found".
    pub gpu_error: Option<String>,
}

/// Longest one probe may take before it is killed (lib.rs's PROBE_KEEP must outlast a re-probe).
pub const PROBE_TIMEOUT_SECS: u64 = 25;

/// The `gcloud compute ssh` flag for the provisionSSHVia setting; "auto" = none, gcloud decides.
pub fn ssh_via_flag(via: &str) -> Option<&'static str> {
    match via {
        "iap" => Some("--tunnel-through-iap"),
        "internal" => Some("--internal-ip"),
        _ => None,
    }
}

/// ssh never prompts, and gives up on a box that doesn't answer.
const SSH_OPTS: &str = "-o ConnectTimeout=12 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o BatchMode=yes";

// Single shell line: CSV GPU rows, a ===SYS=== sentinel, then MEM/DISK/LOAD lines.
// The `\n` sequences are literal backslash-n handed to awk's printf, not Rust newlines.
const CMD: &str = "nvidia-smi --query-gpu=index,utilization.gpu,memory.used,memory.total,\
power.draw,temperature.gpu --format=csv,noheader,nounits 2>&1; echo ===SYS===; \
free -m | awk '/Mem:/{printf \"MEM %.1f %.1f\\n\",$3/1024,$2/1024}'; \
df -BG / | awk 'NR==2{printf \"DISK %d %d\\n\",$3,$2}'; \
echo LOAD $(cut -d' ' -f1 /proc/loadavg) $(nproc); \
n(){ sed 1,2d /proc/net/dev | tr : ' ' | awk '$1!~/^(lo|docker|veth|br-|virbr)/{r+=$2;t+=$10} \
END{printf \"%.0f %.0f\", r, t}'; }; a=$(n); sleep 1; echo NET $a $(n)";
// NET: bytes in/out on the real NICs, read twice 1 s apart: live, where Cloud Monitoring's rate
// lags 2-3 min. Virtual links (loopback, docker bridges, veths) would count a container twice.

/// Run `nvidia-smi` + box stats on the instance over `gcloud compute ssh` (`via` as in
/// ssh_via_flag). An empty `Probe` without a zone or gcloud, or on a nonzero SSH exit
/// (unreachable / stopped / auth).
pub async fn smi(project: &str, zone: &str, name: &str, via: &str) -> Probe {
    if zone.is_empty() {
        return Probe::default();
    }

    // Windows' gcloud ssh runs PuTTY's plink, which has no -o options (gcloud passes --ssh-flag on
    // unchanged): -batch is its never-prompt; PROBE_TIMEOUT_SECS bounds the connect there.
    let ssh_flag = if cfg!(windows) { "--ssh-flag=-batch".to_string() } else { format!("--ssh-flag={SSH_OPTS}") };
    let mut args = vec!["compute", "ssh", name, "--zone", zone, "--project", project, "-q", &ssh_flag, "--command", CMD];
    args.extend(ssh_via_flag(via));
    let (true, out) = crate::auth::run_gcloud(&args, PROBE_TIMEOUT_SECS).await else { return Probe::default() };
    parse(&out)
}

/// The same probe over plain ssh, `argv` up to the host (nebius::ssh_argv), for a box gcloud doesn't reach.
pub async fn smi_ssh(argv: &[String]) -> Probe {
    let args: Vec<&str> = SSH_OPTS.split(' ').chain(argv[1..].iter().map(String::as_str)).chain([CMD]).collect();
    match crate::auth::run(&argv[0], &args, Some(PROBE_TIMEOUT_SECS)).await {
        (0, out, _) => parse(&out),
        _ => Probe::default(),
    }
}

/// Parse the combined GPU + system stdout into a `Probe`. Private; exercised by the test.
fn parse(text: &str) -> Probe {
    let parts: Vec<&str> = text.split("===SYS===").collect();
    let mut probe = Probe::default();

    probe.gpus = parts[0]
        .split('\n')
        .filter_map(|line| {
            let c: Vec<&str> = line.split(',').map(|s| s.trim()).collect();
            if c.len() < 6 {
                return None;
            }
            let id: i64 = c[0].parse().ok()?;
            Some(GpuStat {
                id,
                util: c[1].parse::<f64>().ok(),
                power_w: c[4].parse::<f64>().ok(),
                temp_c: c[5].parse::<f64>().ok(),
                mem_gb: c[2].parse::<f64>().ok().map(|v| v / 1024.0),
                mem_total_gb: c[3].parse::<f64>().ok().map(|v| v / 1024.0),
            })
        })
        .collect();

    if probe.gpus.is_empty() && parts.len() > 1 {   // the box answered, so the silence is the GPUs'
        probe.gpu_error = parts[0].lines().map(str::trim).filter(|l| !l.is_empty()).last().map(String::from);
    }
    if parts.len() > 1 {
        let mut s = SysStat::default();
        let mut load: Option<f64> = None;
        let mut cores: Option<f64> = None;
        for line in parts[1].split('\n') {
            let f: Vec<&str> = line.split(' ').collect();
            match f.first().copied() {
                Some("MEM") => {
                    if f.len() >= 3 {
                        s.mem_used_gb = f[1].parse().ok();
                        s.mem_total_gb = f[2].parse().ok();
                    }
                }
                Some("DISK") => {
                    if f.len() >= 3 {
                        s.disk_used_gb = f[1].parse().ok();
                        s.disk_total_gb = f[2].parse().ok();
                    }
                }
                Some("LOAD") => {
                    if f.len() >= 3 {
                        load = f[1].parse().ok();
                        cores = f[2].parse().ok();
                    }
                }
                Some("NET") => {
                    let v: Vec<f64> = f[1..].iter().filter_map(|x| x.parse().ok()).collect();
                    if let [r1, t1, r2, t2] = v[..] {
                        (s.net_in, s.net_out) = (Some((r2 - r1).max(0.0)), Some((t2 - t1).max(0.0)));
                    }
                }
                _ => {}
            }
        }
        s.load1 = load;
        s.cores = cores;
        if let (Some(l), Some(c)) = (load, cores) {
            if c > 0.0 {
                s.cpu_pct = Some((l / c * 100.0).min(100.0));
            }
        }
        probe.sys = Some(s);
    }

    probe
}

#[cfg(test)]
mod tests {
    use super::*;

    /// NET: two counter reads 1 s apart → bytes/s in and out.
    #[test]
    fn parses_the_network_sample() {
        let p = parse("===SYS===\nLOAD 0.5 8\nNET 1000 2000 85201000 2002000\n");
        let s = p.sys.unwrap();
        assert_eq!((s.net_in, s.net_out), (Some(85_200_000.0), Some(2_000_000.0)));
        assert_eq!(parse("===SYS===\nNET 1 2\n").sys.unwrap().net_in, None, "a short line reads nothing");
    }

    /// A box whose GPUs fell off the bus still answers SSH, but nvidia-smi lists none.
    #[test]
    fn reports_lost_gpus() {
        let p = parse("Unable to determine the device handle for GPU0: 0000:04:00.0: Unknown Error\n\
                       No devices were found\n===SYS===\nLOAD 0.1 8");
        assert_eq!(p.gpu_error.as_deref(), Some("No devices were found"));
        assert_eq!(parse("0, 100, 40960, 81920, 350, 65\n===SYS===\nLOAD 2.0 8").gpu_error, None);
        assert_eq!(parse("No devices were found").gpu_error, None, "no ===SYS===: the SSH itself failed");
    }

    #[test]
    fn parses_gpu_and_sys() {
        let sample = "0, 100, 40960, 81920, 350, 65\n===SYS===\nMEM 12.0 64.0\nDISK 40 200\nLOAD 2.0 8";
        let p = parse(sample);
        assert_eq!(p.gpus.len(), 1);
        assert_eq!(p.gpus[0].id, 0);
        assert_eq!(p.gpus[0].util, Some(100.0));
        assert_eq!(p.gpus[0].mem_gb, Some(40.0));
        assert_eq!(p.gpus[0].mem_total_gb, Some(80.0));
        assert_eq!(p.gpus[0].power_w, Some(350.0));
        assert_eq!(p.gpus[0].temp_c, Some(65.0));
        let s = p.sys.expect("sys present");
        assert_eq!(s.cpu_pct, Some(25.0));
        assert_eq!(s.load1, Some(2.0));
        assert_eq!(s.cores, Some(8.0));
        assert_eq!(s.mem_used_gb, Some(12.0));
        assert_eq!(s.mem_total_gb, Some(64.0));
        assert_eq!(s.disk_used_gb, Some(40.0));
        assert_eq!(s.disk_total_gb, Some(200.0));
    }
}
