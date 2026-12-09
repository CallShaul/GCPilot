import SwiftUI
import Charts
import AppKit

/// Machine detail for one box: identity, live CPU / RAM / disk gauges, the per-GPU table, and a
/// history plot. GPU metrics come from Cloud Monitoring (per GPU); CPU and RAM come from the
/// locally-sampled SSH probes, since GCP publishes neither for these machines. Sections collapse
/// so an 8-GPU table can be folded away. Refreshes on the model's timer; click outside to dismiss.
struct MachineDetailView: View {
    @ObservedObject var model: MeterModel
    /// The row as it was when the popover opened. Only an identity — read `row` for anything
    /// displayed, so a value that has since changed isn't shown as current.
    let opened: Row
    var dismiss: () -> Void = {}

    /// The live row for this box, by name, zone and project (Row.live): a preempted and rebuilt spot box
    /// comes back with a new instance id, machine type, IP and rate, and a twin elsewhere is another box.
    private var row: Row { opened.live(in: model.snapshot.rows + model.snapshot.allRows) }

    @State private var metric: PlotMetric = .util
    @State private var range: PlotRange = .h1
    @State private var history: [Int: [(Date, Double)]] = [:]
    @State private var loading = false
    @State private var confirmClose = false
    @State private var noteText = ""
    // Sections start open. Not persisted — it's a popover, and the next open is a fresh read.
    @State private var showMachine = true
    @State private var showSystem = true
    @State private var showGPUs = true
    @State private var showActions = true

    private var stats: [GPUStat] { model.detail.isEmpty ? row.gpuStats : model.detail }
    private let barW: CGFloat = 64

    private struct PlotPoint: Identifiable {
        let gpu: Int, t: Date, v: Double
        var id: String { "\(gpu)-\(t.timeIntervalSince1970)" }
    }
    /// No accelerator on this box, so every GPU-shaped control is noise: the per-GPU table reads
    /// "Reading GPUs over SSH…" forever, and GPU/PWR/TMP plot nothing. GCE guests can't stand in
    /// for them either — measured on an n2-standard-32: no thermal_zone, no /sys/class/hwmon,
    /// empty /sys/class/powercap, no coretemp. The hypervisor exposes neither temperature nor
    /// power, so there is nothing truthful to put in those tabs.
    private var isCPUOnly: Bool { row.gpus == 0 }
    private var metrics: [PlotMetric] {
        isCPUOnly ? PlotMetric.allCases.filter(\.localOnly) : PlotMetric.allCases
    }

    private var points: [PlotPoint] {
        history.flatMap { gpu, seq in seq.map { PlotPoint(gpu: gpu, t: $0.0, v: $0.1) } }
    }

    var body: some View {
        NameWrapsColumn(spacing: 8) {
            nameRow
            section("MACHINE", $showMachine) { machineBody }
            section("CPU & RAM", $showSystem) { systemBody }
            section(isCPUOnly ? "HISTORY" : "GPUS", $showGPUs) { gpuBody }
            section("ACTIONS", $showActions) { actionsBody }
        }
        .padding(12)
        .fixedSize()   // shrink the popover to exactly the content size
        // The popover's own double-click close, beside AppDelegate's window-wide one: a double-click
        // anywhere outside a text field closes it (Shaul, 2026-11-26: the window-wide one alone did
        // not close this popover in the installed app). The shape makes the empty gaps count.
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { dismiss() })
        .contextMenu { Button("Refresh") { model.openDetail(row: row) } }   // re-probe now, re-query the plot
        .onAppear {
            model.openDetail(row: row); noteText = model.note(row.name)
            if isCPUOnly, !metric.localOnly { metric = .cpu }   // GPU tabs aren't offered here
        }
        .onDisappear { model.setNote(row.name, noteText); model.closeDetail() }   // a click outside saves it too, as Tauri's blur
        .task(id: "\(metric.rawValue)-\(range.rawValue)-\(model.detailTick)") { await load() }
        .alert("Close \(row.name)?", isPresented: $confirmClose) {
            Button("Cancel", role: .cancel) {}
            Button("Close machine", role: .destructive) { model.closeMachine(row); dismiss() }
        } message: {
            Text("This deletes the VM. Everything on its disks is erased and can't be recovered.")
        }
    }

    // MARK: sections

    /// A collapsible section: a hairline header that toggles, then its content.
    @ViewBuilder private func section<C: View>(_ title: String, _ open: Binding<Bool>,
                                              @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { open.wrappedValue.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: open.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                    Text(title).font(.system(size: 9, weight: .bold, design: .monospaced))
                    // Fixed width on purpose: a bare Rectangle has no ideal width, and the
                    // popover's .fixedSize() resolves that to the maximum — which stretched the
                    // whole window and left the empty gutter on the right.
                    Rectangle().fill(Color.secondary.opacity(0.18)).frame(width: 56, height: 1)
                }
                .foregroundColor(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Show or hide \(title.lowercased())")
            if open.wrappedValue { content() }
        }
    }

    private var nameRow: some View {
        HStack(spacing: 6) {
            Text(row.name).font(.system(size: 13, weight: .semibold, design: .monospaced))
                .textSelection(.enabled)   // select to copy the box name
            CopyButton(text: row.name, help: "Copy the machine name")
                .font(.system(size: 9)).buttonStyle(.plain).foregroundColor(.secondary)
        }
    }

    /// Next to the GPU shape, where the eye looks for "what is this box".
    private var provBadge: some View {
        let c = row.prov == "spot" ? Color(red: 0.24, green: 0.81, blue: 0.56) : Color(red: 0.96, green: 0.72, blue: 0.24)
        return Text(row.prov.uppercased())
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(c.opacity(0.22)))
            .foregroundColor(c)
            .help(row.prov == "spot" ? "Spot: ~⅓ the price, can be preempted."
                  : "On-demand: full price, not preempted.")
    }

    @ViewBuilder private var machineBody: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(row.label)
                provBadge
                Text("· \(row.region) · up \(upTimeString(row.ageSeconds))")
            }
            .font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
            .help("Machine type \(row.machineType) in \(row.region).")
            if !row.ip.isEmpty {
                HStack(spacing: 6) {
                    Text("IP \(row.ip)")
                        .font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
                        .textSelection(.enabled)
                    CopyButton(text: row.ip, help: "Copy the IP address")
                        .font(.system(size: 9)).buttonStyle(.plain).foregroundColor(.secondary)
                }
            }
            HStack(spacing: 8) {
                Image(systemName: "terminal").font(.system(size: 10)).foregroundColor(.secondary)
                TextField("note (saved)", text: $noteText)
                    .textFieldStyle(.roundedBorder).font(.system(size: 11))
                    .frame(width: 200)   // no intrinsic width either — pin it, don't let it flex
                    .onSubmit { model.setNote(row.name, noteText) }
            }
        }
    }

    // MARK: CPU / RAM / disk

    @ViewBuilder private var systemBody: some View {
        if let s = model.detailSys {
            VStack(alignment: .leading, spacing: 4) {
                gauge("CPU", s.cpuPct.map { $0 / 100 },
                      s.cpuPct.map { "\(Int($0.rounded()))%" } ?? "—",
                      coreText(s), MeterView.utilTint(s.cpuPct, none: .primary))
                if let u = s.memUsedGB, let t = s.memTotalGB, t > 0 {
                    gauge("RAM", u / t, "\(Int(u.rounded()))/\(Int(t.rounded())) GB",
                          pctText(u / t), fillTint(u / t))
                }
                if let u = s.diskUsedGB, let t = s.diskTotalGB, t > 0 {
                    gauge("Disk", u / t, "\(Int(u.rounded()))/\(Int(t.rounded())) GB",
                          pctText(u / t), fillTint(u / t))
                }
            }
            .help("Read live over SSH: CPU is the 1-minute loadavg divided by the core count, "
                  + "RAM and disk are `free` and `df` on the box. GCP publishes no CPU or RAM "
                  + "metric for these machines, so this is the only source.")
        } else {
            Text("Reading the machine over SSH…")
                .font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
        }
    }

    /// One labelled bar: `frac` (0…1) fills it, `value` is the reading, `sub` the grey detail.
    private func gauge(_ label: String, _ frac: Double?, _ value: String,
                       _ sub: String?, _ color: Color) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.secondary).frame(width: 28, alignment: .leading)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.18)).frame(width: barW, height: 6)
                Capsule().fill(color)
                    .frame(width: barW * CGFloat(min(max(frac ?? 0, 0), 1)), height: 6)
            }
            Text(value).font(.system(size: 11, design: .monospaced))
            if let sub {
                Text(sub).font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private func coreText(_ s: SysStat) -> String? {
        guard let l = s.load1, let c = s.cores else { return nil }
        return "load \(String(format: "%.1f", l)) / \(Int(c)) cores"
    }
    private func pctText(_ frac: Double) -> String { "\(Int((frac * 100).rounded()))%" }
    /// RAM/disk: filling up is the warning, so this runs the other way to CPU's tint.
    private func fillTint(_ frac: Double) -> Color {
        frac >= 0.9 ? .red : (frac >= 0.75 ? .orange : .green)
    }

    // MARK: GPUs + plot

    @ViewBuilder private var gpuBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !isCPUOnly { currentTable }
            HStack(spacing: 6) {
                Picker("", selection: $metric) {
                    ForEach(metrics) { Text($0.label).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize().controlSize(.small)
                Picker("", selection: $range) {
                    ForEach(PlotRange.allCases) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize().controlSize(.small)
            }
            .help("\(metric.label) history over the selected range. CPU and RAM are sampled locally by "
                  + "GCPilot's SSH probe — GCP has no series for them."
                  + (isCPUOnly ? "  No GPU, and a GCE guest is shown no CPU temperature or power "
                               + "either (no thermal zone, no RAPL), so those tabs are omitted." : ""))
            chart
                .frame(width: 240, height: 88)
        }
    }

    @ViewBuilder private var chart: some View {
        if points.isEmpty {
            RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.12))
                .overlay(Text(loading ? "loading…" : emptyChartText)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary))
        } else {
            let base = Chart(points) { p in
                LineMark(x: .value("Time", p.t), y: .value(metric.label, p.v))
                    .foregroundStyle(by: .value("GPU", "\(p.gpu)"))
                    .interpolationMethod(.monotone)
            }
            .chartLegend(.hidden)
            .chartXAxis { AxisMarks(values: .automatic(desiredCount: 3)) }
            // percentages (GPU util, CPU, RAM) get a pinned axis; watts and °C scale to the data
            if metric == .util || metric.localOnly { base.chartYScale(domain: 0...100) } else { base }
        }
    }

    private var emptyChartText: String {
        if metric.localOnly {
            return "CPU/RAM have no GCP series — sampled\nlocally since launch (fills over time)"
        }
        return hasMonitoringHistory ? "no data for this range"
            : "GCP records GPU history only for 8-GPU\nH100/H200 nodes — sampling live (fills over time)"
    }

    private var currentTable: some View {
        Group {
            if let err = model.detailGPUError {   // the util/dash rows would pass a dead box off as idle
                Text("GPUs not responding — nvidia-smi: \(err)")
                    .font(.system(size: 11, design: .monospaced)).foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if stats.isEmpty {
                Text("Reading GPUs over SSH…")
                    .font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
            } else {
                Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 3) {
                    GridRow { head("GPU"); head("UTIL"); head("PWR"); head("TEMP"); head("MEM") }
                    ForEach(stats) { g in
                        GridRow {
                            Text("#\(g.id)").foregroundColor(.secondary)
                            cell(g.util.map { "\(Int($0.rounded()))%" }, MeterView.utilTint(g.util, none: .primary))
                            cell(g.powerW.map { "\(Int($0.rounded()))W" })
                            cell(g.tempC.map { "\(Int($0.rounded()))°" })
                            cell(memText(g))
                        }
                    }
                }
                .font(.system(size: 12, design: .monospaced))
            }
        }
    }

    // MARK: actions

    private var actionsBody: some View {
        HStack(spacing: 8) {
            CopyButton(text: model.sshCommand(row), help: "Copy the ssh command", title: "Copy SSH").font(.system(size: 11))
            // A line Exec.openInTerminal refuses (its allowlist; the names are GCP-returned) is copied instead.
            Button("Open") {
                if !Exec.openInTerminal(model.sshArgv(row)) { copyToClipboard(model.sshCommand(row)) }
            }.font(.system(size: 11))
            // Shown only when this box is followed via the watch list (an IP/name entry, not your
            // name). Removing those entries stops it appearing on the widget.
            if !model.watchMatches(row).isEmpty {
                Button("Unwatch") { model.watchMatches(row).forEach(model.removeWatch) }
                    .font(.system(size: 11))
                    .help("Stop following this box — remove its watch-list entry")
            }
            Spacer()
            Button("Close machine", role: .destructive) { confirmClose = true }.font(.system(size: 11))
        }
    }

    // Cloud Monitoring only publishes GPU history for full 8-GPU A3 nodes.
    private var hasMonitoringHistory: Bool {
        row.machineType.hasPrefix("a3-") && row.machineType.hasSuffix("-8g")
    }

    private func load() async {
        loading = true
        let secs = range == .max ? Swift.max(row.ageSeconds, 600) : range.seconds
        history = await model.history(project: row.project, id: row.id, metric: metric, seconds: secs)
        // Boxes GCP publishes no series for (partial A3, A100, …) and the CPU/RAM metrics, which
        // have no GCP series at all: fall back to locally-sampled probes.
        if history.isEmpty { history = model.probeHistorySeries(id: row.id, metric: metric, seconds: secs) }
        loading = false
    }

    private func head(_ s: String) -> some View {
        Text(s).font(.system(size: 9, weight: .medium, design: .monospaced)).foregroundColor(.secondary)
    }
    private func cell(_ s: String?, _ color: Color = .primary) -> some View {
        Text(s ?? "—").foregroundColor(s == nil ? .secondary : color)
    }
    private func memText(_ g: GPUStat) -> String? {
        guard let u = g.memGB, let t = g.memTotalGB else { return nil }
        // total rounded up so it reads as the nominal capacity (H200 141, H100 80).
        return "\(Int(u.rounded()))/\(Int(t.rounded(.up)))G"
    }

    private func copyToClipboard(_ s: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string)
    }
}

/// The details popover's column. Its widest section sets the width, and the first subview (the
/// box name) wraps to that width. A plain VStack under .fixedSize() let a long name (58
/// characters, 532 pt) set the window width, so the right half of every section sat empty.
private struct NameWrapsColumn: Layout {
    var spacing: CGFloat
    private func width(_ s: Subviews) -> CGFloat {
        s.dropFirst().map { $0.sizeThatFits(.unspecified).width }.max() ?? s.first?.sizeThatFits(.unspecified).width ?? 0
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews s: Subviews, cache: inout ()) -> CGSize {
        let w = width(s)
        let h = s.map { $0.sizeThatFits(ProposedViewSize(width: w, height: nil)).height }.reduce(0, +)
        return CGSize(width: w, height: h + spacing * CGFloat(max(s.count - 1, 0)))
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews s: Subviews, cache: inout ()) {
        var y = b.minY
        for v in s {
            let h = v.sizeThatFits(ProposedViewSize(width: b.width, height: nil)).height
            v.place(at: CGPoint(x: b.minX, y: y), anchor: .topLeading, proposal: ProposedViewSize(width: b.width, height: h))
            y += h + spacing
        }
    }
}
