import SwiftUI

/// Form to provision a new GPU box. Full name is
/// <identifier>-<gpu>-<count>g-<suffix> (identifier from Settings; <count>c for a CPU type).
struct AddMachineView: View {
    @ObservedObject var model: MeterModel
    let dismiss: () -> Void

    @State private var gpu = "H100"
    @State private var count = 8
    @State private var scope: Provision.Scope = .all
    @State private var prov: Provisioning = .spot
    @State private var runHours = 0        // "Run for" cap (--max-run-duration); 0 = no cap
    @State private var suffix = ""
    @State private var bootGB = Settings.provisionBootDiskGB   // boot-disk size for this box (GB)
    @State private var offered: [String] = []
    @State private var checking = false
    @State private var zoneGen = 0                          // a newer zone check supersedes one in flight
    @State private var selectedRegions: Set<String> = []   // pinned regions; empty = walk the whole area
    @State private var profile = Settings.activeProvisionProfile
    @StateObject private var table = RegionTable()

    private var spec: Provision.GPU { Provision.gpu(gpu)! }   // the Type picker offers only Provision.gpus
    /// The suffix as the name uses it: machineName maps a space to "-", and a name can't end in one.
    private var trimmedSuffix: String { suffix.trimmingCharacters(in: .whitespaces) }
    private var name: String {
        model.machineName(gpu: gpu, count: count, suffix: trimmedSuffix.isEmpty ? "box" : trimmedSuffix)
    }
    private var valid: Bool { !trimmedSuffix.isEmpty }
    private var scopedZones: [String] { offered.filter(scope.contains) }
    private var priceKey: String { "\(gpu)|\(count)|\(prov.rawValue)|\(scope.rawValue)" }
    /// The pinned regions in table order.
    private var pinnedRegions: [String] { table.ranked.map(\.region).filter(selectedRegions.contains) }

    var body: some View {
        // Height free: sizeToContent fits the window as prices and availability load.
        ScrollView {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add machine").font(.headline)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
                MachineRows(profile: $profile, gpu: $gpu, count: $count, prov: $prov, runHours: $runHours, scope: $scope)
                GridRow {
                    Text("Boot disk").foregroundColor(.secondary)
                    BootDiskField(gb: $bootGB).help("Boot disk size for the new box.")
                }
                GridRow {
                    Text("Name").foregroundColor(.secondary)
                    TextField("suffix", text: $suffix)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160).onSubmit(create)
                        .help("Suffix appended to the generated box name.")
                }
            }

            // Capacity checker: where GCP currently offers this type (not live spot capacity).
            Text(checking ? "checking availability…"
                          : "Offered in \(scopedZones.count) zone(s): "
                            + scopedZones.prefix(6).joined(separator: ", ")
                            + (scopedZones.count > 6 ? " …" : ""))
                .font(.caption2)
                .foregroundColor(scopedZones.isEmpty && !checking ? .orange : .secondary)
                .fixedSize(horizontal: false, vertical: true)

            // Per-region price for THIS exact hardware — pick the cheapest region for the same box.
            if table.pricing || !table.prices.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    RegionTableView(table: table, title: "Price by region", prov: prov, selected: $selectedRegions, showQuota: true)
                    HStack(alignment: .top, spacing: 8) {
                        // Several regions often quote the same price, and pinning one of them only
                        // throws away capacity at no saving.
                        Button("All") { selectedRegions = Set(table.prices.map(\.region)) }
                        Button("Cheapest") { selectedRegions = Set(table.prices.filter { $0.hr != nil && $0.hr == table.cheapestHr }.map(\.region)) }
                        Text(pinnedRegions.isEmpty
                             ? "Tap regions to target them; otherwise the box walks every GCP region below, in this order."
                             : "Targeting \(pinnedRegions.joined(separator: ", ")) — tries only \(pinnedRegions.count == 1 ? "that region's" : "their") zones.")
                            .font(.system(size: 9)).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .buttonStyle(.link).font(.system(size: 9))
                }
            }

            Text(name).font(.system(.callout, design: .monospaced))
            if spec.isCPU {
                Text("\(spec.machineTypes[count] ?? "") · \(count) vCPU · \(spec.ramGB(count)) GB RAM — no GPU")
                    .font(.caption2).foregroundColor(.secondary)
            }
            Text(provisioningNote)
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Button("Create", action: create).keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .padding(20)
        }
        .frame(width: 480)
        .onChange(of: gpu) { _ in selectedRegions = [] }
        // Drop the pins a newly landed list lacks (a load clears the list first, so skip that).
        .onChange(of: table.prices.map(\.region)) { if !$0.isEmpty { selectedRegions.formIntersection($0) } }
        .onChange(of: profile) { p in
            Settings.setProvisionProfile(p)   // project/SA/image change → recheck capacity, prices, availability
            model.clearAddMenuCache()         // profile changes the numbers → drop the 60s caches
            selectedRegions = []
            Task { await checkCapacity(); await table.load(model, gpu: gpu, count: count, prov: prov, scope: scope) }
        }
        .task(id: "\(gpu)|\(count)") { await checkCapacity() }   // offered zones are per machine type
        .task(id: priceKey) { await table.load(model, gpu: gpu, count: count, prov: prov, scope: scope) }
    }

    private var provisioningNote: String {
        switch prov {
        case .spot:
            return "SPOT — cheaper (~⅓ price), can be preempted (deleted, or stopped per Settings). Walks the "
                 + "chosen area(s) for capacity; this can take a while."
        case .onDemand:
            return "ON-DEMAND — full price, won't be preempted."
        }
    }

    private func checkCapacity() async {
        zoneGen += 1
        let my = zoneGen, s = spec, c = count
        checking = true; offered = []
        let live = await model.offeredZonesCached(s, count: c)
        guard my == zoneGen else { return }   // a newer selection's check owns the line
        // CPU: the zones a create would try (the zones setting when set).
        offered = s.isCPU ? Provision.zones(s, .all, live: live) : live
        checking = false
    }

    private func create() {
        guard valid else { return }
        // Nothing ticked: every region in the table's order (best availability, then cheapest), not the
        // zone table's, which is US first.
        model.createMachine(gpu: gpu, count: count, scope: scope, provisioning: prov, suffix: trimmedSuffix,
                            // A Nebius region is tried only when ticked.
                            bootGB: bootGB, regions: pinnedRegions.isEmpty ? table.ranked.map(\.region).filter { Nebius.region($0) == nil } : pinnedRegions,
                            runHours: runHours)
        dismiss()
    }
}

/// The machine pickers Add machine and Create price alert share, as rows of the caller's Grid:
/// Environment (with two or more profiles), Type, Count, Pricing, Run for (given `runHours`), Area.
struct MachineRows: View {
    @Binding var profile: String
    @Binding var gpu: String
    @Binding var count: Int
    @Binding var prov: Provisioning
    var runHours: Binding<Int>? = nil
    @Binding var scope: Provision.Scope

    private var spec: Provision.GPU { Provision.gpu(gpu)! }   // the Type picker offers only Provision.gpus

    var body: some View {
        let profileNames = Settings.provisionProfileNames
        if profileNames.count >= 2 {
            GridRow {
                Text("Environment").foregroundColor(.secondary)
                Picker("", selection: $profile) {
                    ForEach(profileNames, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().fixedSize()
                .help("Which provisioning profile (project, image, service account, startup script, metadata) to build from.")
            }
        }
        GridRow {
            Text("Type").foregroundColor(.secondary)
            Picker("", selection: $gpu) {
                ForEach(Provision.gpus.filter { !$0.counts.isEmpty }) { g in   // B300 only with Nebius set up
                    Text(g.menuLabel).tag(g.name)
                }
            }.labelsHidden().fixedSize()
            .onChange(of: gpu) { _ in if !spec.counts.contains(count) { count = spec.counts.last ?? 8 } }
        }
        GridRow {
            Text(spec.isCPU ? "vCPUs" : "Count").foregroundColor(.secondary)
            Picker("", selection: $count) {
                ForEach(spec.counts, id: \.self) { Text("\($0)").tag($0) }
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        GridRow {
            Text("Pricing").foregroundColor(.secondary)
            Picker("", selection: $prov) {
                ForEach(Provisioning.allCases) { Text($0.label).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        if let runHours {
            GridRow {
                Text("Run for").foregroundColor(.secondary)
                Picker("", selection: runHours) {
                    Text("no cap").tag(0)
                    ForEach(Provision.runDurationChoices, id: \.self) { h in
                        Text(h < 24 ? "\(h)h" : "\(h / 24)d").tag(h)
                    }
                }.labelsHidden().fixedSize()
                .help("Hard run-time cap: when it's reached, GCP ends the box with the spot-termination "
                      + "action from Settings (DELETE by default).")
            }
        }
        GridRow {
            Text("Area").foregroundColor(.secondary)
            Picker("", selection: $scope) {
                ForEach(Provision.Scope.allCases) { Text($0.rawValue).tag($0) }
            }.labelsHidden().fixedSize()
        }
    }
}

/// Boot-disk size, typable as well as steppable: ±20 GB is fine for the usual sizes, but a run that
/// needs 1500 GB of dataset shouldn't take 50 clicks to ask for it.
struct BootDiskField: View {
    @Binding var gb: Int

    var body: some View {
        Stepper(value: $gb, in: 20...4000, step: 20) {
            HStack(spacing: 4) {
                TextField("", value: $gb, format: .number)
                    .textFieldStyle(.roundedBorder).frame(width: 56)
                    .multilineTextAlignment(.trailing)
                Text("GB").foregroundColor(.secondary)
            }
        }
        .fixedSize()
        // A typed value commits straight to the binding, so clamp here rather than in the field: the
        // stepper's own range only guards its ± buttons.
        .onChange(of: gb) { v in
            let c = min(max(v, 20), 4000)
            if c != v { gb = c }
        }
    }
}

/// The per-region numbers behind Add machine and Create price alert: $/hr for one selection, then
/// obtainability, preemption and quota as each region lands, from the model's 60 s caches. A newer
/// load supersedes one in flight (gen), so a slower answer for the previous selection never lands last.
@MainActor
final class RegionTable: ObservableObject {
    @Published private(set) var prices: [(region: String, hr: Double?)] = []   // cheapest first
    @Published private(set) var pricing = false
    @Published private(set) var avail: [String: Provisioner.Availability] = [:]   // region → obtainability/preemption/quota
    @Published private(set) var availLoading = false
    @Published private(set) var avg: [String: Double] = [:]   // a Nebius region's 7-day mean $/hr
    private var gen = 0

    /// The table's order, and a create's walk with nothing ticked.
    var ranked: [(region: String, hr: Double?)] { Provisioner.rank(prices, avail: avail) }
    var cheapestHr: Double? { prices.compactMap(\.hr).min() }   // every region at it is "cheapest"

    func load(_ model: MeterModel, gpu: String, count: Int, prov: Provisioning, scope: Provision.Scope) async {
        gen += 1
        let my = gen
        prices = []; avail = [:]; pricing = true   // the last selection's rows must not stand in (a create walks them)
        let v = await model.regionPricesCached(gpu: gpu, count: count, provisioning: prov, scope: scope)
        guard my == gen else { return }
        prices = v; pricing = false
        let neb = await Nebius.quote(gpu: gpu, count: count, scope: scope, projects: Settings.nebiusProjects)   // cached: no second fetch
        guard my == gen else { return }
        avg = Dictionary(neb.map { ($0.region, $0.avg) }, uniquingKeysWith: { a, _ in a })
        // The slower advice API fills in after the prices.
        guard let spec = Provision.gpu(gpu), let mt = spec.machineTypes[count] else { availLoading = false; return }
        // No Area in the key (a region's numbers are its own): seed from the cache (maybe PARTIAL: a window
        // closed mid-load), then fetch only the regions still missing, each cached as it lands.
        let key = "\(gpu)|\(count)|\(prov.rawValue)"
        let shown = Array(v.map(\.region).filter { Nebius.region($0) == nil }.prefix(Provisioner.availMax))   // GCP's advice only
        let cached = model.cachedAvailability(key: key, regions: shown)
        avail = cached
        let missing = shown.filter { cached[$0] == nil }
        availLoading = !missing.isEmpty
        guard availLoading else { return }
        let machineTypes = Set(spec.machineTypes.values), project = Settings.provisionProject, spot = prov == .spot
        await Provisioner.regionAvailability(machineType: mt, accelerator: spec.accelerator,
                                             provisioning: prov, regions: missing) { a in
            guard my == self.gen else { return }
            var a = a
            // Cloud Quotas API returns a limit with no usage — fill from our own already-polled
            // fleet, no extra call: every box (not just yours) of this accelerator + pricing model
            // in the region, in the provisioning project the quota belongs to.
            if a.quotaLimit != nil, a.quotaUsage == nil {
                a.quotaUsage = Double(model.snapshot.allRows
                    .filter { $0.project == project && machineTypes.contains($0.machineType)
                              && $0.spot == spot && $0.region == a.region }
                    .reduce(0) { $0 + $1.gpus })
            }
            self.avail[a.region] = a
            model.mergeAvailability(key: key, a)
        }
        if my == gen { availLoading = false }
    }
}

/// The region table: $/hr, obtainability, preemption and (showQuota) quota per region, in rank order.
/// With `selected`, tapping a row ticks it (the regions a create may try).
struct RegionTableView: View {
    @ObservedObject var table: RegionTable
    let title: String
    let prov: Provisioning
    var selected: Binding<Set<String>>? = nil
    var showQuota = false

    // Column widths shared by the header row and each price row so they line up.
    private static let wAvail: CGFloat = 58
    private static let wPreempt: CGFloat = 58
    private static let wQuota: CGFloat = 64
    private static let wPrice: CGFloat = 70

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(title).font(.caption).foregroundColor(.secondary)
                if table.pricing { Text("· pricing…").font(.caption2).foregroundColor(.secondary) }
                Spacer()
                Text(prov.rawValue).font(.caption2).foregroundColor(.secondary)
            }
            HStack(spacing: 8) {
                Text("REGION").frame(maxWidth: .infinity, alignment: .leading)
                Text("AVAIL").frame(width: Self.wAvail, alignment: .center)
                    .help("Spot only — the advice API takes no on-demand. Obtainability (0–100%). "
                          + "GCP's own estimate — from the Compute advice.capacity API — of the chance "
                          + "a create request for this exact machine type succeeds in this region right now. "
                          + "Green ≥70%, amber ≥30%, red below.")
                Text("PREEMPT").frame(width: Self.wPreempt, alignment: .center)
                    .help("Spot only — on-demand boxes are never preempted. "
                          + "Spot preemption rate. The mean of the last 30 daily preemption rates "
                          + "for this machine type in the region's best zone — each day's rate is "
                          + "the share of running spot VMs GCP reclaimed — from the "
                          + "advice.capacityHistory API. Lower is better; green ≤15%, amber ≤40%, red above.")
                if showQuota {
                    Text("QUOTA").frame(width: Self.wQuota, alignment: .center)
                        .help("GCE GPU quota left in this region for the current pricing model "
                              + "(spot and on-demand draw from separate quotas). \"no quota\" = a "
                              + "confirmed zero limit - creating here will always fail regardless of "
                              + "capacity or retries. \"—\" = quota couldn't be resolved for this GPU.")
                }
                Text("$/HR").frame(width: Self.wPrice, alignment: .trailing)
            }
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundColor(.secondary)
            .padding(.horizontal, 5).padding(.leading, selected == nil ? 0 : 18)   // clears the rows' tick box
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(table.ranked, id: \.region) { row($0) }
                }
            }
            .frame(maxHeight: 132)
        }
    }

    private func row(_ item: (region: String, hr: Double?)) -> some View {
        let cheapest = item.hr != nil && item.hr == table.cheapestHr
        let picked = selected?.wrappedValue.contains(item.region) ?? false
        return HStack(spacing: 8) {
            if selected != nil {
                Image(systemName: picked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 10)).foregroundColor(picked ? .accentColor : .secondary)
            }
            HStack(spacing: 4) {
                Text(item.region).font(.system(.caption, design: .monospaced))
                if cheapest { Text("cheapest").font(.system(size: 9)).foregroundColor(.green) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if let a = table.avg[item.region] {   // Nebius: its 7-day mean in place of GCP's availability cells
                Text(String(format: "7d avg $%.2f", a)).font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                    .help("Mean of the last 7 days' hourly spot prices")
            } else {
                availCell(item.region).frame(width: Self.wAvail, alignment: .center)
                preemptCell(item.region).frame(width: Self.wPreempt, alignment: .center)
                if showQuota { quotaCell(item.region).frame(width: Self.wQuota, alignment: .center) }
            }
            Text(item.hr.map { String(format: "$%.2f/hr", $0) } ?? "—")
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(item.hr == nil ? .secondary : (cheapest ? .green : .primary))
                .frame(width: Self.wPrice, alignment: .trailing)
        }
        .padding(.vertical, 3).padding(.horizontal, 5)
        .background(picked ? Color.accentColor.opacity(0.15) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            guard let selected else { return }
            if picked { selected.wrappedValue.remove(item.region) } else { selected.wrappedValue.insert(item.region) }
        }
    }

    private var pendingCell: some View {
        Text(table.availLoading ? "…" : "—").font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
    }

    // Obtainability cell (◍, chance of getting the box) from GCP's advice API.
    @ViewBuilder private func availCell(_ region: String) -> some View {
        if let a = table.avail[region], let o = a.obtainability {
            Text("◍ \(Int((o * 100).rounded()))%")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(o >= 0.7 ? .green : (o >= 0.3 ? .orange : .red))
                .help("Chance GCP can create this box right now" + uptimeText(a.estUptimeHrs))
        } else { pendingCell }
    }

    /// " · ~3h est. uptime", or "" without an estimate.
    private func uptimeText(_ hrs: Double?) -> String {
        guard let hrs, hrs > 0 else { return "" }
        return " · ~\(hrs >= 1 ? "\(Int(hrs.rounded()))h" : "\(Int((hrs * 60).rounded()))m") est. uptime"
    }

    // 30-day mean spot preemption cell (⚡).
    @ViewBuilder private func preemptCell(_ region: String) -> some View {
        if let p = table.avail[region]?.preemptionRate {
            Text("⚡\(Int((p * 100).rounded()))%")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(p <= 0.15 ? .green : p <= 0.4 ? .orange : .red)
                .help("Mean daily spot preemption rate over the last 30 days")
        } else { pendingCell }
    }

    // GCE GPU quota remaining in this region, for this pricing model (spot draws from a separate
    // preemptible quota than on-demand). "no quota" = a real, confirmed zero limit. "—" = GCPilot
    // couldn't resolve a quota metric for this accelerator here (newer GPU families sometimes
    // aren't tracked per-region) - not the same thing, so it's shown distinctly from "no quota".
    @ViewBuilder private func quotaCell(_ region: String) -> some View {
        if let limit = table.avail[region]?.quotaLimit, let usage = table.avail[region]?.quotaUsage {
            if limit <= 0 {
                Text("no quota").font(.system(size: 9, design: .monospaced)).foregroundColor(.red)
            } else {
                let left = Int((limit - usage).rounded())
                Text("\(left) left")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(left > 0 ? .green : .red)
                    .help("GPU quota in this region: \(Int(usage)) used of \(Int(limit))")
            }
        } else { pendingCell }
    }
}
