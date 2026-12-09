import SwiftUI

/// Commitment (CUD) advisor panel — advisory only, never purchases. GPU-aware:
/// recommends committing steady on-demand baselines, leaving spot/bursty alone.
struct AdvisorView: View {
    @ObservedObject var model: MeterModel

    private var report: AdvisorReport? { model.advisorReport }
    private var liability: Double { (report?.recs ?? []).reduce(0) { $0 + $1.worstCaseLiability } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Commitment Advisor").font(.system(size: 18, weight: .semibold, design: .rounded))
                Text("Advisory only — this never buys anything. GPU-aware CUD guidance from your "
                     + "billing account's observed usage.").font(.caption).foregroundColor(.secondary)

                // Non-cancellable warning (always shown)
                Text("⚠︎ Commitments cannot be cancelled — you owe the full term even at zero usage. "
                     + "Worst-case term liability across these recs: $\(Int(liability.rounded()))")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(.white).padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(red: 0.74, green: 0.18, blue: 0.15)))

                // Risk slider (maps to floor percentile)
                HStack(spacing: 10) {
                    Text("Risk").font(.callout)
                    Slider(value: $model.advisorFloorPct, in: 3...30, step: 1) { editing in
                        if !editing { model.runAdvisor() }
                    }
                    Text(model.advisorFloorPct <= 8 ? "conservative"
                         : model.advisorFloorPct <= 18 ? "balanced" : "aggressive")
                        .font(.system(.caption, design: .monospaced)).frame(width: 90, alignment: .trailing)
                }

                if model.advisorLoading {
                    Text("analyzing usage history…").font(.caption).foregroundColor(.secondary)
                } else if let r = report {
                    Text("Total est. monthly savings: $\(Int(r.totalMonthlySavings.rounded()))")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    ForEach(r.recs) { rec in card(rec) }
                    if r.recs.isEmpty {
                        Text("No commitment opportunities — your usage is bursty/spot, which CUDs don't help.")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(r.caveats, id: \.self) { Text("• \($0)").font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary) }
                    }
                    Link("Open Committed Use Discounts in GCP Console →",
                         destination: URL(string: "https://console.cloud.google.com/compute/commitments")!)
                        .font(.caption)
                } else {
                    Text("Couldn't build a report (needs usage history / gcloud access).")
                        .font(.caption).foregroundColor(.secondary)
                }
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 460)   // height free: the window sizes to the content (AppDelegate.sizeToContent)
        .onAppear { if model.advisorReport == nil { model.runAdvisor() } }
    }

    private func card(_ rec: CUDRec) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("\(rec.gpu) · \(rec.region)").font(.system(size: 12, weight: .semibold, design: .monospaced))
                Spacer()
                Text(rec.workload).font(.system(size: 9, weight: .medium))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(rec.recommend == "none" ? Color.gray.opacity(0.25) : Color.green.opacity(0.25)))
            }
            HStack {
                Text(rec.recommend == "none" ? "→ keep on spot (no CUD)" : "→ \(rec.recommend)")
                    .font(.system(size: 11, design: .monospaced))
                Spacer()
                if rec.monthlySavings > 0 {
                    Text("save ~$\(Int(rec.monthlySavings.rounded()))/mo").font(.system(size: 11, design: .monospaced)).foregroundColor(.green)
                }
            }
            if rec.worstCaseLiability > 0 {
                Text("floor \(Int(rec.onDemandFloorGPUs)) GPU · worst-case liability $\(Int(rec.worstCaseLiability.rounded())) · confidence \(rec.confidence)")
                    .font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary)
            }
            Text(rec.rationale).font(.system(size: 10)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.gray.opacity(0.1)))
    }
}
