import Foundation

/// Run a subprocess, draining stdout AND stderr concurrently so a child that writes a lot
/// to stderr (e.g. `gcloud compute ssh` key/host-key notices) can't fill a pipe buffer and
/// deadlock. Continuation-based, so the wait never blocks an actor. status -1 = spawn failed.
enum Exec {
    static func run(_ executable: String, _ args: [String],
                    env: [String: String]? = nil, timeout: TimeInterval? = nil) async -> (status: Int32, out: String, err: String) {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: executable)
            p.arguments = args
            if let env { p.environment = env }
            let outPipe = Pipe(), errPipe = Pipe()
            p.standardOutput = outPipe; p.standardError = errPipe

            // Event-driven, NOT a blocked thread each on stdout, stderr and waitUntilExit: those starve
            // GCD's pool, and then even calls whose child already exited report a timeout.
            let state = State()
            outPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty {
                    h.readabilityHandler = nil
                    state.finish(cont, mark: { $0.outEOF = true })
                } else {
                    state.append(d, to: \.out)
                }
            }
            errPipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty {
                    h.readabilityHandler = nil
                    state.finish(cont, mark: { $0.errEOF = true })
                } else {
                    state.append(d, to: \.err)
                }
            }
            p.terminationHandler = { proc in
                state.finish(cont, mark: { $0.exited = true; $0.status = proc.terminationStatus })
            }
            do { try p.run() } catch { cont.resume(returning: (-1, "", "\(error)")); return }

            guard let timeout else { return }
            // Hard wall-clock kill so a hung child (e.g. an SSH probe whose remote stalls after
            // connecting, which ServerAlive doesn't always catch) can't live forever and pile up.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                guard !state.isDone else { return }
                if p.isRunning { p.terminate() }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                    if p.isRunning { kill(p.processIdentifier, SIGKILL) }
                    // A child that ignored both signals still owes us an answer.
                    state.giveUp(cont, after: timeout)
                }
            }
        }
    }

    /// Collected output of one `run`, resumed exactly once. Handlers fire on separate queues, so
    /// every field is touched under the lock.
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        var out = Data(), err = Data()
        var outEOF = false, errEOF = false, exited = false, done = false
        var status: Int32 = -1

        var isDone: Bool { lock.lock(); defer { lock.unlock() }; return done }

        func append(_ d: Data, to key: ReferenceWritableKeyPath<State, Data>) {
            lock.lock(); self[keyPath: key].append(d); lock.unlock()
        }

        /// Apply `mark`, then answer the caller once stdout, stderr AND the process are all done.
        func finish(_ cont: CheckedContinuation<(status: Int32, out: String, err: String), Never>,
                    mark: (State) -> Void) {
            lock.lock()
            mark(self)
            guard outEOF, errEOF, exited, !done else { lock.unlock(); return }
            done = true
            let r = (status, String(data: out, encoding: .utf8) ?? "", String(data: err, encoding: .utf8) ?? "")
            lock.unlock()
            cont.resume(returning: r)
        }

        func giveUp(_ cont: CheckedContinuation<(status: Int32, out: String, err: String), Never>,
                    after timeout: TimeInterval) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            lock.unlock()
            cont.resume(returning: (-1, "", "timed out after \(Int(timeout))s"))
        }
    }

    /// `argv` as one line for Terminal's shell, each word single-quoted so a gcloud under a folder with a
    /// space stays one word; nil unless every char is allowlisted, because the line reaches AppleScript's
    /// `do script "…"`: a quote / `;` / `$` / backtick / backslash is refused, so a hostile GCP-returned
    /// name can't break out of the quotes or the script literal. Tauri's terminal_line.
    static func terminalLine(_ argv: [String]) -> String? {
        let safe = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ._/=-")
        guard !argv.isEmpty, argv.allSatisfy({ $0.unicodeScalars.allSatisfy { safe.contains($0) } }) else { return nil }
        return argv.map { "'\($0)'" }.joined(separator: " ")
    }

    /// Run `argv` in Terminal.app via osascript: false, and nothing runs, when terminalLine refuses it
    /// or osascript won't start. Tauri's open_terminal.
    static func openInTerminal(_ argv: [String]) -> Bool {
        guard let line = terminalLine(argv) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "tell application \"Terminal\" to do script \"\(line)\"",
                       "-e", "tell application \"Terminal\" to activate"]
        return (try? p.run()) != nil
    }

    /// PATH a detached (non-shell-launched) app needs so gcloud/ssh and their helpers resolve.
    static var toolEnv: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        // gcloud needs Python 3.10–3.14; a GUI-launched app otherwise finds /usr/bin/python3 (3.9)
        // and refuses to run ("gcloud failed to load … no longer supported"). Pin a compatible one.
        if env["CLOUDSDK_PYTHON"] == nil, let py = compatiblePython() {
            env["CLOUDSDK_PYTHON"] = py
        }
        return env
    }

    /// First installed Homebrew/local python that gcloud accepts (deliberately skips
    /// /usr/bin/python3, which is the unsupported system 3.9). nil if none found.
    private static func compatiblePython() -> String? {
        let candidates = [
            "/opt/homebrew/bin/python3.13", "/opt/homebrew/bin/python3.12",
            "/opt/homebrew/bin/python3.11", "/opt/homebrew/bin/python3.10",
            "/opt/homebrew/bin/python3", "/usr/local/bin/python3",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
