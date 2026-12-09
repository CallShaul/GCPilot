import Foundation

/// Box-level system stats from the same SSH call as the GPU stats.
struct SysStat {
    var cpuPct: Double?      // 1-min load / cores
    var load1: Double?       // raw 1-min loadavg …
    var cores: Double?       // … and the core count it was divided by (both shown in machine details)
    var memUsedGB: Double?, memTotalGB: Double?
    var diskUsedGB: Double?, diskTotalGB: Double?
    var netIn: Double?, netOut: Double?   // bytes/s over a 1-s sample of /proc/net/dev
}

/// One SSH probe's result. `gpuError` is nvidia-smi's last line when the box answered but listed
/// no GPU: a driver that lost its GPUs prints "No devices were found".
struct Probe { var gpus: [GPUStat] = []; var sys: SysStat?; var gpuError: String? }

/// Live per-GPU detail + box system stats via `nvidia-smi` over `gcloud compute ssh`.
/// The only source of GPU memory (GCP has no native metric; only the Ops Agent reports one,
/// and a box may not run it) and it's real-time. Nonisolated/continuation-based so the ~10s SSH
/// never blocks an actor.
enum GPUProbe {
    /// A probe is killed past this, so one hung box can't hang the fan-out. Tauri's PROBE_TIMEOUT_SECS.
    static let timeout: TimeInterval = 25

    /// ssh never prompts, and gives up on a box that doesn't answer.
    static let sshOpts = ["-o", "ConnectTimeout=12", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2", "-o", "BatchMode=yes"]

    /// A row's probe: gcloud's, or for a Nebius box (gcloud can't reach one) plain ssh to its listed IP.
    static func smi(_ b: Row) async -> Probe {
        guard Nebius.region(b.zone) != nil else { return await smi(project: b.project, zone: b.zone, name: b.name) }
        guard let a = Nebius.sshArgv(id: b.id, ip: b.ip), let ssh = Tool.find(["ssh"]) else { return Probe() }
        let r = await Exec.run(ssh, sshOpts + a.dropFirst() + [cmd], env: Exec.toolEnv, timeout: timeout)
        return r.status == 0 ? parse(r.out) : Probe()
    }

    static func smi(project: String, zone: String, name: String) async -> Probe {
        guard !zone.isEmpty else { return Probe() }
        let r = await Provisioner.run(
            ["compute", "ssh", name, "--zone", zone, "--project", project, "-q"] + Settings.sshViaFlags + [
             "--ssh-flag=" + sshOpts.joined(separator: " "), "--command", cmd], timeout: timeout)
        return r.ok ? parse(r.message) : Probe()
    }

    static let cmd = "nvidia-smi --query-gpu=index,utilization.gpu,memory.used,memory.total,"
            + "power.draw,temperature.gpu --format=csv,noheader,nounits 2>&1; echo ===SYS===; "
            + "free -m | awk '/Mem:/{printf \"MEM %.1f %.1f\\n\",$3/1024,$2/1024}'; "
            + "df -BG / | awk 'NR==2{printf \"DISK %d %d\\n\",$3,$2}'; "
            + "echo LOAD $(cut -d' ' -f1 /proc/loadavg) $(nproc); "
            // Network bytes in/out on the real NICs, read twice 1 s apart: live, where Cloud
            // Monitoring's rate lags 2-3 min. Virtual links (loopback, docker bridges, veths) would
            // count a container's traffic twice.
            + "n(){ sed 1,2d /proc/net/dev | tr : ' ' | awk '$1!~/^(lo|docker|veth|br-|virbr)/{r+=$2;t+=$10} "
            + "END{printf \"%.0f %.0f\", r, t}'; }; a=$(n); sleep 1; echo NET $a $(n)"

    /// The probe's output: nvidia-smi's CSV, then ===SYS=== and the MEM / DISK / LOAD lines.
    static func parse(_ text: String) -> Probe {
        let parts = text.components(separatedBy: "===SYS===")
        var probe = Probe()
        probe.gpus = parts[0].split(separator: "\n").compactMap { line in
            let c = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard c.count >= 6, let idx = Int(c[0]) else { return nil }
            return GPUStat(id: idx, util: Double(c[1]), powerW: Double(c[4]), tempC: Double(c[5]),
                           memGB: Double(c[2]).map { $0 / 1024 }, memTotalGB: Double(c[3]).map { $0 / 1024 })
        }
        if probe.gpus.isEmpty, parts.count > 1 {   // the box answered, so the silence is the GPUs'
            probe.gpuError = parts[0].split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .last { !$0.isEmpty }
        }
        if parts.count > 1 {
            var s = SysStat(); var load: Double?, cores: Double?
            for line in parts[1].split(separator: "\n") {
                let f = line.split(separator: " ").map(String.init)
                switch f.first {
                case "MEM":  if f.count >= 3 { s.memUsedGB = Double(f[1]); s.memTotalGB = Double(f[2]) }
                case "DISK": if f.count >= 3 { s.diskUsedGB = Double(f[1]); s.diskTotalGB = Double(f[2]) }
                case "LOAD": if f.count >= 3 { load = Double(f[1]); cores = Double(f[2]) }
                case "NET":
                    if f.count >= 5, let r1 = Double(f[1]), let t1 = Double(f[2]), let r2 = Double(f[3]), let t2 = Double(f[4]) {
                        (s.netIn, s.netOut) = (max(0, r2 - r1), max(0, t2 - t1))
                    }
                default: break
                }
            }
            s.load1 = load; s.cores = cores
            if let l = load, let c = cores, c > 0 { s.cpuPct = min(100, l / c * 100) }
            probe.sys = s
        }
        return probe
    }
}
