import SwiftUI

/// Create a price alert: the Add-machine config controls + the read-only price/availability/
/// preemption table (MachineRows, RegionTableView), but save a watch (notify or auto-create when an
/// obtainable region drops to ≤ a target $/hr) instead of provisioning.
struct PriceAlertView: View {
    @ObservedObject var model: MeterModel
    let dismiss: () -> Void

    @State private var gpu = "H100"
    @State private var count = 8
    @State private var scope: Provision.Scope = .all
    @State private var prov: Provisioning = .spot
    @State private var profile = Settings.activeProvisionProfile
    @StateObject private var table = RegionTable()
    @State private var target = ""
    @State private var suggested = ""   // the target last filled in from prices; a typed one differs
    @State private var action = "notify"
    @State private var bootGB = Settings.provisionBootDiskGB
    @State private var margin = "1"     // cheaper-watch: $/hr saving threshold
    @State private var swap = false     // cheaper-watch: auto-swap the pricier box for the cheaper

    private var priceKey: String { "\(gpu)|\(count)|\(prov.rawValue)|\(scope.rawValue)" }
    /// The cheapest priced region (the prices come cheapest first).
    private var cheapest: (region: String, hr: Double)? {
        table.prices.first { $0.hr != nil }.map { ($0.region, $0.hr!) }
    }
    private var valid: Bool { (Double(target) ?? 0) > 0 }

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 14) {
            Text("Create price alert").font(.headline)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
                MachineRows(profile: $profile, gpu: $gpu, count: $count, prov: $prov, scope: $scope)
            }

            // Read-only reference: current price / availability / preemption per region.
            if table.pricing || !table.prices.isEmpty {
                RegionTableView(table: table, title: "Current status (reference)", prov: prov)
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    Text("Alert at").foregroundColor(.secondary)
                    HStack(spacing: 4) {
                        Text("≤ $")
                        TextField("", text: $target).textFieldStyle(.roundedBorder).frame(width: 80)
                        Text("/hr")
                    }.font(.callout)
                }
                GridRow {
                    Text("When it hits").foregroundColor(.secondary)
                    Picker("", selection: $action) {
                        Text("Notify me (sound + popup)").tag("notify")
                        Text("Create the box automatically").tag("create")
                    }.pickerStyle(.radioGroup).labelsHidden()
                }
                if action == "create" {
                    GridRow {
                        Text("Boot disk").foregroundColor(.secondary)
                        BootDiskField(gb: $bootGB).help("Boot disk size for the box this alert creates.")
                    }
                }
            }

            Text((cheapest.map { "Cheapest now: $\(String(format: "%.2f", $0.hr))/hr in \($0.region). " } ?? "")
                 + "Fires when any region in the area is obtainable at ≤ your target.")
                .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Or: watch my hardware for a cheaper price").font(.subheadline).bold()
                Text("Fires when a box whose name has your identifier as a dash-separated part, in the "
                     + "provisioning project, could be had cheaper elsewhere for the same hardware + pricing "
                     + "model (never a watch-listed box, and none while the identifier is empty). Uses the "
                     + "Area above to decide which regions to check.")
                    .font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text("Alert when cheaper by ≥ $")
                    TextField("", text: $margin).textFieldStyle(.roundedBorder).frame(width: 64)
                    Text("/hr")
                }.font(.callout)
                Toggle(isOn: $swap) {
                    Text("⚠︎ Auto-swap: create the cheaper box from the active provisioning profile (project, "
                         + "image, service account, network; nothing is copied from the old box) and delete the "
                         + "pricier one — the old box is removed only once its replacement is confirmed running.")
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Button("Watch my boxes", action: createCheaper).disabled(model.nameFilter.isEmpty)
                Button("Create alert", action: create).keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }
        .padding(20)
        }
        .frame(width: 480)   // height free: the window sizes to the content (AppDelegate.sizeToContent)
        .onChange(of: profile) { p in
            Settings.setProvisionProfile(p)
            model.clearAddMenuCache()   // profile changes the numbers → drop the 60s caches, as AddMachineView
            Task { await table.load(model, gpu: gpu, count: count, prov: prov, scope: scope) }
        }
        // Re-suggested on every price load (a switch to on-demand must not keep spot's target) until typed over.
        .onChange(of: table.cheapestHr) { c in
            if let c, target.isEmpty || target == suggested { target = String(format: "%.2f", c); suggested = target }
        }
        .task(id: priceKey) { await table.load(model, gpu: gpu, count: count, prov: prov, scope: scope) }
    }

    private func create() {
        guard let t = Double(target), t > 0 else { return }
        model.createAlert(gpu: gpu, count: count, prov: prov, scope: scope, targetPrice: t, action: action, bootGB: bootGB)
        dismiss()
    }

    // "Watch my hardware" — a cheaper-than-mine watch, independent of the Type/Count/Pricing above.
    private func createCheaper() {
        model.createCheaperAlert(scope: scope, margin: max(0, Double(margin) ?? 0), swap: swap, bootGB: bootGB)
        dismiss()
    }
}
