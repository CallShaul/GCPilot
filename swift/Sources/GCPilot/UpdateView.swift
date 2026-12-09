import SwiftUI

/// Backs the auto-update popup. AppDelegate drives `phase` from the update script's progress
/// file; the view switches from the Update/Later choice to a progress line (or an error) once
/// the update starts.
@MainActor
final class UpdatePrompt: ObservableObject {
    let latest: String
    let canSelfUpdate = Updater.canSelfUpdate(repoPath: Settings.repoPath)   // false: a downloaded app
    @Published var updating = false
    @Published var phase = ""          // "pulling" | "building" | "installing" | "done" | "ERROR: …"
    var onUpdate: () -> Void = {}
    var onLater: () -> Void = {}       // "Later" — records the version as dismissed
    var onClose: () -> Void = {}       // plain close (error state) — does NOT dismiss, so a transient failure re-prompts

    init(latest: String) { self.latest = latest }

    /// Non-nil while the script reported a failure (the text after "ERROR: ").
    var errorText: String? {
        phase.hasPrefix("ERROR:") ? String(phase.dropFirst("ERROR:".count)).trimmingCharacters(in: .whitespaces) : nil
    }
}

/// Small "Update available" window shown beside the widget. Update runs the rebuild silently,
/// streaming a progress line; the app relaunches itself at the end.
struct UpdateView: View {
    @ObservedObject var p: UpdatePrompt

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Update available").font(.headline)
            Text("GCPilot \(p.latest) is available — you have \(Config.version).")
                .font(.system(size: 12)).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if p.updating {
                if let err = p.errorText {
                    Text(err).font(.system(size: 11, design: .monospaced)).foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Update manually:  cd <your GCPilot>/swift && git pull && ./install.sh")
                        .font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    HStack { Spacer(); Button("Close") { p.onClose() } }
                } else {
                    ProgressView(value: fraction(p.phase)) {
                        Text(label(p.phase)).font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    .progressViewStyle(.linear)
                    .animation(.easeInOut(duration: 0.3), value: p.phase)
                }
            } else {
                Text(p.canSelfUpdate ? "It will pull the latest, rebuild, and relaunch — takes about a minute."
                                     : "Download opens its release page: open the .dmg there and drag GCPilot to Applications, replacing this one.")
                    .font(.system(size: 11)).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Later") { p.onLater() }
                    Button(p.canSelfUpdate ? "Update" : "Download") { p.onUpdate() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    /// Phase → bar fill. The build reports no real %, so this advances by stage.
    private func fraction(_ s: String) -> Double {
        switch s {
        case "pulling":    return 0.2
        case "building":   return 0.65
        case "installing": return 0.9
        case "done":       return 1.0
        default:           return 0.08
        }
    }

    private func label(_ s: String) -> String {
        switch s {
        case "pulling":    return "Pulling latest…"
        case "building":   return "Building…"
        case "installing": return "Installing & relaunching…"
        case "done":       return "Done — relaunching…"
        default:           return "Updating…"
        }
    }
}
