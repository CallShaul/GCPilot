import SwiftUI
import Charts

/// Usage over time: the real history of your GPU burn, reconstructed from your boxes'
/// actual lifespans (audit-log intervals), bucketed across the chosen range — spend
/// rate ($/hr) or GPUs in use, not the cumulative window totals shown on the widget.
struct UsagePlotView: View {
    @ObservedObject var model: MeterModel
    @State private var range: LeaderPeriod = .month
    @State private var showGPUs = false

    private var snap: Snapshot { model.snapshot }
    private let amber = Color(red: 0.96, green: 0.72, blue: 0.24)
    private let green = Color(red: 0.24, green: 0.81, blue: 0.56)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Usage over time").font(.headline)
                Spacer()
                Picker("", selection: $showGPUs) {
                    Text("$/hr").tag(false); Text("GPUs").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 110)
            }
            Picker("", selection: $range) {
                ForEach(LeaderPeriod.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()

            if snap.windows.costIntervals.isEmpty {
                Text(model.historyLoading ? "loading history…" : "no history yet")
                    .font(.caption).foregroundColor(.secondary).frame(maxWidth: .infinity, minHeight: 200)
            } else {
                let color = showGPUs ? green : amber
                Chart(usageSeries(snap.windows.costIntervals, hours: range.hours, gpus: showGPUs, now: Date())) { s in
                    AreaMark(x: .value("time", s.t), y: .value("v", s.v))
                        .foregroundStyle(color.opacity(0.22)).interpolationMethod(.stepEnd)
                    LineMark(x: .value("time", s.t), y: .value("v", s.v))
                        .foregroundStyle(color).interpolationMethod(.stepEnd)
                }
                .chartYAxisLabel(showGPUs ? "GPUs in use" : "$/hr")
                .frame(height: 200)
            }
            Text(showGPUs
                 ? "GPUs in use over time (area under the curve ≈ GPU-hours)."
                 : "Spend rate ($/hr) over time — from your boxes' real lifespans (audit history).")
                .font(.system(size: 10)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(width: 380)
    }
}
