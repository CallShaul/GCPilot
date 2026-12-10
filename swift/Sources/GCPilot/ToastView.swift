import AppKit
import SwiftUI

/// On-screen banner: red auto-close (a countdown with Cancel, then the delete), orange low-util alert
/// and box gone, green ready / price / cheaper box. Each has a Close, or Cancel, or both.
struct ToastView: View {
    let text: String
    static let red = Color(red: 0.74, green: 0.18, blue: 0.15)
    var bg = ToastView.red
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
    /// splits, not even at its hyphens. One line when it fits in `maxLine` pt; else the fewest lines that
    /// width allows, as even as the spaces let them be: the narrowest width that needs no more lines (as
    /// CSS text-wrap: balance; toast.js does the same). A full line over a short one read badly.
    /// Text's own wrapping broke lines at hyphens, and its width came out a hair short of the measured
    /// one line, so a 66-character alert wrapped its last word (Shaul, 2026-11-26).
    var lines: [String] { Self.balanced(text, cap: Self.maxLine) }
    static func balanced(_ text: String, cap: CGFloat) -> [String] {
        let most = wrap(text, cap).count
        var hi = cap.rounded(.down)
        // Widths are whole points (width rounds up), so this finds the narrowest exactly; never under the
        // widest word, which stands on a line of its own at any width.
        var lo = min(hi, text.split(whereSeparator: \.isWhitespace).map { width(String($0)) }.max() ?? 0)
        while lo < hi {
            let mid = ((lo + hi) / 2).rounded(.down)
            if wrap(text, mid).count <= most { hi = mid } else { lo = mid + 1 }
        }
        return wrap(text, hi)
    }
    /// Greedy: each line takes words while it stays within `cap` pt; a word wider than that stands alone.
    static func wrap(_ text: String, _ cap: CGFloat) -> [String] {
        text.components(separatedBy: "\n").flatMap { para -> [String] in
            var out: [String] = [], cur = ""
            for w in para.components(separatedBy: " ") {
                let cand = cur.isEmpty ? w : cur + " " + w
                if !cur.isEmpty, width(cand) > cap { out.append(cur); cur = w } else { cur = cand }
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
