import Foundation

/// Reads the version in origin/main's Config.swift (local clone → public raw) and compares it
/// with Config.version.
enum Updater {
    struct Result { let latest: String; let newer: Bool }

    static func check() async -> Result? {
        guard let text = await fetchConfig(), let latest = parseVersion(text) else { return nil }
        return Result(latest: latest, newer: isNewer(latest, than: Config.version))
    }

    /// Run the self-update: launch `swift/update.sh` DETACHED (nohup) from the install clone so
    /// it survives install.sh killing this app mid-update. The script pulls `origin/main`,
    /// rebuilds, reinstalls, and relaunches, writing phase names to `progressFile` for the popup.
    /// Returns false only if it couldn't be launched (no repo path / no bash).
    @discardableResult
    static func performUpdate(repoPath: String, progressFile: String) -> Bool {
        guard canSelfUpdate(repoPath: repoPath) else { return false }
        let bash = Tool.find(["bash"]) ?? "/bin/bash"
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let cmd = "nohup \(q(bash)) \(q(repoPath + "/swift/update.sh")) \(q(progressFile)) >/dev/null 2>&1 &"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", cmd]
        p.environment = Exec.toolEnv   // GUI launch needs PATH for git/swift/xcrun
        do { try p.run() } catch { return false }
        return true
    }

    /// A source install (a clone with update.sh) rebuilds itself; a downloaded app opens the release page.
    static func canSelfUpdate(repoPath: String) -> Bool {
        !repoPath.isEmpty && FileManager.default.fileExists(atPath: repoPath + "/swift/update.sh")
    }

    private static func fetchConfig() async -> String? {
        if let s = await gitContents() { return s }               // local clone
        guard let u = URL(string: Config.repoRawBase + Config.configPath),   // public raw (the upstream repo)
              let (d, r) = try? await URLSession.shared.data(from: u),
              (r as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Read Config.swift from `origin/main` of the install clone, reusing the clone's credentials
    /// (the only path that reads a fork, private or not).
    private static func gitContents() async -> String? {
        let path = Settings.repoPath
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path + "/.git"),
              let git = Tool.find(["git"]) else { return nil }
        // Killed past a minute: a fetch waiting on a credential prompt or a dead remote hung every later check.
        _ = await Exec.run(git, ["-C", path, "fetch", "--quiet", "origin"], env: Exec.toolEnv, timeout: 60)
        let r = await Exec.run(git, ["-C", path, "show", "origin/main:\(Config.configPath)"], env: Exec.toolEnv, timeout: 60)
        return (r.status == 0 && r.out.contains("static let version")) ? r.out : nil
    }

    /// Extract `static let version = "x.y.z"` from source text.
    static func parseVersion(_ text: String) -> String? {
        guard let line = text.range(of: #"static let version\s*=\s*"[0-9][0-9.]*""#, options: .regularExpression)
        else { return nil }
        return text[line].range(of: #"[0-9][0-9.]*"#, options: .regularExpression).map { String(text[$0]) }
    }

    /// Numeric dot-separated compare; missing components count as 0.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) where (i < x.count ? x[i] : 0) != (i < y.count ? y[i] : 0) {
            return (i < x.count ? x[i] : 0) > (i < y.count ? y[i] : 0)
        }
        return false
    }
}

// MARK: - self-check

/// Guards version parsing + comparison (the update-detection logic).
func updaterDemo() {
    assert(Updater.parseVersion("  static let version = \"1.2.3\"") == "1.2.3")
    assert(Updater.parseVersion("static let version = \"10.0\"") == "10.0")
    assert(Updater.parseVersion("no version here") == nil)
    assert(Updater.isNewer("1.0.1", than: "1.0.0"))
    assert(Updater.isNewer("1.1.0", than: "1.0.9"))
    assert(Updater.isNewer("2.0", than: "1.9.9"))
    assert(!Updater.isNewer("1.0.0", than: "1.0.0"))
    assert(!Updater.isNewer("1.0.0", than: "1.1.0"))
    assert(!Updater.isNewer("1.0", than: "1.0.0"))
    assert(!Updater.canSelfUpdate(repoPath: ""))   // a downloaded app: Update opens the release page
    print("updaterDemo OK (version parse + compare)")
}
