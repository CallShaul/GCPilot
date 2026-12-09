import AppKit
import SwiftUI

/// On-screen banner: red util-alert (with Close), or a colored event notification
/// (orange preemption / green ready) that auto-dismisses.
struct ToastView: View {
    let text: String
    var bg = Color(red: 0.74, green: 0.18, blue: 0.15)
    private let fg = Color.white
    var icon = "exclamationmark.triangle.fill"
    var actionTitle: String? = nil          // optional primary action (e.g. "Request") shown before Close
    var onAction: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).foregroundColor(fg)
            Text(lines.joined(separator: "\n"))
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundColor(fg)
                // A gcloud error is a paragraph, not a phrase: on one line it ran off both edges of
                // the screen. It is broken into lines here, capped so the banner never spans the
                // whole display.
                .lineLimit(4)
                .frame(width: textWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)      // drag-select the box name out of the banner
            // ⌘C needs a key window, and these panels are borderless + nonactivating on purpose
            // (they must never steal focus), so copying goes through a button instead.
            CopyButton(text: text, help: "Copy this message")
                .font(.system(size: 10)).buttonStyle(.borderless).foregroundColor(fg).fixedSize()
            // fixedSize: a squeezed button wrapped its own label mid-word ("Clo" / "se").
            if let actionTitle, let onAction {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.borderless).foregroundColor(fg)
                    .font(.system(size: 12, weight: .bold)).fixedSize()
            }
            if let onClose {
                Button("Close", action: onClose)
                    .buttonStyle(.borderless).foregroundColor(fg)
                    .font(.system(size: 12, weight: .semibold)).fixedSize()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 12).fill(bg))
    }

    /// The message broken at spaces only, so a word (a box name such as `data-prep-n2-highmem-32`) never
    /// splits, not even at its hyphens; a line holds at most `maxLine` pt unless one word is wider.
    /// Text's own wrapping broke lines at hyphens, and its width came out a hair short of the measured
    /// one line, so a 66-character alert wrapped its last word (Shaul, 2026-11-26).
    var lines: [String] {
        text.components(separatedBy: "\n").flatMap { para -> [String] in
            var out: [String] = [], cur = ""
            for w in para.components(separatedBy: " ") {
                let cand = cur.isEmpty ? w : cur + " " + w
                if !cur.isEmpty, Self.width(cand) > Self.maxLine { out.append(cur); cur = w } else { cur = cand }
            }
            return out + [cur]
        }
    }
    /// 60% of the screen, at most 1000 pt: a fixed 560 pt wrapped a 76-character alert on a
    /// 1920 pt display with most of the screen free (Shaul, 2026-11-26: "plenty of screen room").
    static var maxLine: CGFloat { min(1000, max(560, (NSScreen.main?.visibleFrame.width ?? 1440) * 0.6)) }
    static func width(_ s: String) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .medium)]).width)
    }
    /// The widest line, plus the 2 × 5 pt line-fragment padding selectable text draws inside its box:
    /// without it every line was 10 pt too narrow and wrapped its last word.
    private var textWidth: CGFloat { (lines.map(Self.width).max() ?? 0) + 12 }
}

/// ⧉ that copies `text` and turns ✓ for a moment — a copy's only confirmation. With `title`, a text
/// button ("Copy SSH") that reads "Copied ✓" instead. The whole padded frame takes the click: a
/// `.plain` button otherwise hit-tests only the glyph's own pixels, and a 9 pt icon mostly missed.
struct CopyButton: View {
    let text: String
    let help: String
    var title: String? = nil
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
        } label: {
            if let title {
                Text(copied ? "Copied ✓" : title)
            } else {
                Image(systemName: copied ? "checkmark" : "doc.on.doc").padding(3).contentShape(Rectangle())
            }
        }
        .help(copied ? "Copied" : help)
    }
}
