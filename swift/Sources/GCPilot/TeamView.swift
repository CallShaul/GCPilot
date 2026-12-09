import SwiftUI

/// Whole-org GPU usage: every running box grouped by user, with per-machine
/// utilization and rate. Read-only.
struct TeamView: View {
    @ObservedObject var model: MeterModel

    private var groups: [(user: String, rows: [Row], hr: Double)] {
        Dictionary(grouping: model.snapshot.allRows) { userOf($0.name) }
            .map { (user: $0.key, rows: $0.value.sorted { $0.hr > $1.hr },
                    hr: $0.value.reduce(0) { $0 + $1.hr }) }
            .sorted { $0.hr > $1.hr }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                let all = model.snapshot.allRows
                Text("\(all.count) boxes · \(all.reduce(0) { $0 + $1.gpus }) GPUs · $\(Int(all.reduce(0) { $0 + $1.hr }.rounded()))/hr")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                ForEach(groups, id: \.user) { g in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(g.user).font(.system(size: 12, weight: .semibold, design: .monospaced))
                            Spacer()
                            Text("$\(Int(g.hr.rounded()))/hr").font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        ForEach(g.rows) { r in
                            let u = model.utilStat.reduce(r.gpuStats)
                            HStack(spacing: 8) {
                                Text(r.name).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 6)
                                Text(r.label).foregroundColor(.secondary)
                                Text(u.map { "\(Int($0.rounded()))%" } ?? "·")
                                    .foregroundColor(MeterView.utilTint(u, none: .secondary)).frame(width: 40, alignment: .trailing)
                                Text("$\(Int(r.hr.rounded()))/hr").foregroundColor(.secondary)
                                    .frame(width: 56, alignment: .trailing)
                            }.font(.system(size: 11, design: .monospaced))
                        }
                    }
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 440)   // height free: the window sizes to the content (AppDelegate.sizeToContent)
    }
}
