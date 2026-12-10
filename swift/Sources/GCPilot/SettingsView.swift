import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Per-user settings. Shown on first run and from right-click → Settings.
struct SettingsView: View {
    @ObservedObject var model: MeterModel
    let dismiss: () -> Void

    @State private var draft = ""
    @State private var watchDraft = ""
    @State private var refreshSecs = Config.defaultRefresh
    @State private var opacity: Double = 1.0     // widget window transparency
    @State private var stat: UtilStat = .average
    @State private var sources: UtilSources = .both
    @State private var countsNet = true
    @State private var threshold: Double = 50
    @State private var durationMin = 5

    @State private var autoClose = false
    @State private var autoThreshold: Double = 10
    @State private var autoDuration = 30
    @State private var accruedOn = false
    @State private var leaderOn = false
    @State private var leaderN = 5
    @State private var leaderPeriod: LeaderPeriod = .month
    @State private var notifyOn = true
    @State private var sshProbe = true
    @State private var gpuOnly = false
    @State private var launchLogin = false
    @State private var slack = ""

    // GCP connection + billing + manual pricing
    @State private var org = ""
    @State private var projects = ""
    @State private var nebius = ""
    @State private var updateFound: String? = nil   // version the last check found, if newer
    @State private var saKey = ""
    @State private var billingOn = false
    @State private var billingTable = ""
    @State private var billingProject = ""
    @State private var pricesSpot: [String: [String: Double]] = [:]      // region -> mt -> $/hr
    @State private var pricesOnDemand: [String: [String: Double]] = [:]
    @State private var useBilling = false        // fetch live prices from the Billing Catalog
    @State private var priceSpot = true         // which table the editor targets
    @State private var newPriceRegion = ""
    @State private var newPriceType = ""
    @State private var newPriceStr = ""
    @State private var updateStatus = ""

    // Provisioning template (create machine) — all user-defined, nothing baked in code.
    @State private var provProject = ""
    @State private var provSA = ""
    @State private var provImage = ""
    @State private var provStartup = ""
    @State private var provExtra = ""
    @State private var provNetwork = "default"
    @State private var provSubnet = ""
    @State private var provSubnetProject = ""
    @State private var provLabels = ""
    @State private var provTags = ""
    @State private var provSSHVia = "auto"
    @State private var provZones = ""
    @State private var provSpotTerm = "DELETE"
    @State private var provExternalIP = true
    @State private var provOSLogin = true
    @State private var provGPUDriver = true

    private let durations = [1, 2, 5, 10, 15, 30, 60]
    @State private var connectionTab = false
    /// fields() as loadState showed them: Save writes only what differs, so it never re-writes a key
    /// the other app changed while this window was open, nor a profile's value into its flat key.
    @State private var loaded: [String: AnyHashable] = [:]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("GCPilot")
                            .font(.system(size: 22, weight: .semibold, design: .rounded)).tracking(1)
                            .foregroundStyle(LinearGradient(colors: [Color(red: 0.96, green: 0.72, blue: 0.24),
                                                                     Color(red: 0.24, green: 0.81, blue: 0.56)],
                                                            startPoint: .leading, endPoint: .trailing).opacity(0.55))
                        Text("ver. \(Config.version)").font(.system(size: 11, design: .rounded))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    // How the app reaches GCP on one tab, everything else on the other.
                    Picker("", selection: $connectionTab) {
                        Text("Settings").tag(false)
                        Text("Connection").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    if !connectionTab {
                        section("Machine name identifier",
                                "Your username as it appears in your box names — no dashes needed, matched "
                                + "anywhere case-insensitively (e.g. \"alice\" matches alice-h100-8g and "
                                + "run123-alice-h100x8). Empty = every box. GPU boxes only hides running "
                                + "CPU-only VMs (GKE nodes, servers) from the widget, Team GPU usage and the "
                                + "leaderboard.") {
                            TextField("your name / username", text: $draft)
                                .textFieldStyle(.roundedBorder).onSubmit(save)
                            Toggle("GPU boxes only", isOn: $gpuOnly)
                        }
                        Divider()
                        section("Watch list",
                                "Extra boxes to always show on the widget even when they don't match your "
                                + "name — an IP (e.g. 203.0.113.7) or any part of a box name. You can also "
                                + "drop a box from here via its detail window.") {
                            HStack(spacing: 8) {
                                TextField("IP or name to follow", text: $watchDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { model.addWatch(watchDraft); watchDraft = "" }
                                Button("Add") { model.addWatch(watchDraft); watchDraft = "" }
                                    .disabled(watchDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                            if model.watchList.isEmpty {
                                Text("No extra boxes followed.").font(.caption).foregroundColor(.secondary)
                            } else {
                                ForEach(model.watchList, id: \.self) { e in
                                    HStack {
                                        Text(e).font(.system(size: 11, design: .monospaced))
                                        Spacer()
                                        Button { model.removeWatch(e) } label: { Text("✕") }
                                            .buttonStyle(.plain).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                        Divider()
                        section("Refresh interval",
                                "How often the widget re-queries GCP for live boxes and GPU utilization.") {
                            Picker("", selection: $refreshSecs) {
                                Text("Every 10s").tag(10); Text("Every 30s").tag(30); Text("Every 60s").tag(60)
                            }.pickerStyle(.segmented).labelsHidden()
                        }
                        Divider()
                        section("Startup",
                                "Launch GCPilot automatically when you log in (registers a macOS "
                                + "login item — works when run from the installed GCPilot.app).") {
                            Toggle("Launch at login", isOn: $launchLogin)
                        }
                        Divider()
                        section("Widget appearance",
                                "Transparency of the floating widget. Drag any of its four corners to "
                                + "resize it — the rounded, colored border stays at every size. Both are "
                                + "remembered across launches.") {
                            HStack(spacing: 10) {
                                Text("Opacity").font(.callout)
                                Slider(value: $opacity, in: 0.3...1.0, step: 0.05)
                                Text("\(Int(opacity * 100))%")
                                    .font(.system(.callout, design: .monospaced)).frame(width: 42, alignment: .trailing)
                            }
                        }
                        Divider()
                        section("Updates", Updater.canSelfUpdate(repoPath: Settings.repoPath)
                                ? "Check GitHub for a newer version. When one exists, Update now pulls it, "
                                  + "rebuilds and relaunches — about a minute. The command below is the "
                                  + "manual equivalent, for when the rebuild can't run."
                                : "Check GitHub for a newer version. When one exists, Update now opens its "
                                  + "release page, where the .dmg is.") {
                            HStack(spacing: 10) {
                                Button("Check for updates") {
                                    updateStatus = "checking…"; updateFound = nil
                                    Task {
                                        if let r = await Updater.check() {
                                            updateStatus = r.newer ? "v\(r.latest) available"
                                                                   : "up to date (v\(Config.version))"
                                            updateFound = r.newer ? r.latest : nil
                                        } else { updateStatus = "check failed — no network? (a private fork is checked only through its local git clone, the repoPath install.sh records)" }
                                    }
                                }
                                // Hands off to the update popup, which owns the whole self-update flow
                                // (progress file, rebuild, relaunch) — nothing is duplicated here.
                                if let latest = updateFound {
                                    Button("Update now") { model.onUpdateAvailable?(latest) }
                                        .keyboardShortcut(.defaultAction)
                                }
                                Text(updateStatus).font(.caption).foregroundColor(.secondary)
                            }
                            if Updater.canSelfUpdate(repoPath: Settings.repoPath) {
                                Text("In your GCPilot folder:  git pull && swift/install.sh")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary).textSelection(.enabled)
                            }
                        }
                        Divider()
                        section("Hardware-utilization alert",
                                "Flag boxes whose hardware stays idle. Pick which readings count — Both "
                                + "alerts only when GPU AND CPU are low, so a box busy on CPU stays quiet "
                                + "— how to combine the box's GPUs (Min = any single GPU low; Average = "
                                + "whole box), the % to alert below (0 = off), and how long it must stay "
                                + "low → banner + sound. A reading a box never reports (CPU needs the SSH "
                                + "probe) is skipped rather than blocking the alert.") {
                            Picker("", selection: $sources) { ForEach(UtilSources.allCases) { Text($0.label).tag($0) } }
                                .pickerStyle(.segmented).labelsHidden()
                            Picker("", selection: $stat) { ForEach(UtilStat.allCases) { Text($0.label).tag($0) } }
                                .pickerStyle(.segmented).labelsHidden()
                                .disabled(sources == .cpu)
                            Toggle("Count network traffic as activity (a box downloading or uploading ≥ 1 MB/s isn't idle)",
                                   isOn: $countsNet)
                            sliderRow("Alert below", $threshold)
                            durationRow("Sustained for", $durationMin).disabled(threshold == 0)
                        }
                        Divider()
                        section("SSH probe",
                                "Every ~90 s the widget runs gcloud compute ssh on each box it shows (up to 8 "
                                + "per poll) for live GPU and CPU readings, the only source of CPU %. On a box "
                                + "or project without OS Login, gcloud adds your SSH key to its metadata. "
                                + "Off while the identifier is empty, when the widget shows every box in the "
                                + "projects. Machine details still probes the box it shows.") {
                            Toggle("Probe shown boxes over SSH", isOn: $sshProbe)
                        }
                        Divider()
                        section("Idle auto-close  ⚠︎ deletes the box",
                                "When ON, a box that stays below this GPU % for this long is automatically "
                                + "DELETED (local disk erased). Uses the same aggregation as the alert above. "
                                + "Only boxes whose name has your identifier as a dash-separated part, never "
                                + "watch-list boxes; off while the identifier is empty. Off by default — use with care.") {
                            Toggle("Enable auto-close", isOn: $autoClose)
                            sliderRow("Idle below", $autoThreshold).disabled(!autoClose)
                            durationRow("For", $autoDuration).disabled(!autoClose)
                        }
                        Divider()
                        section("Widget sections",
                                "Optional spend panels on the widget (off by default). When shown, each is "
                                + "collapsible right on the widget.") {
                            Toggle("Show accrued spend (day / week / month / 6mo / year)", isOn: $accruedOn)
                        }
                        section("Leaderboard", "Per-user ranking across every box in the scanned projects (GPU boxes "
                                + "only when that is on), over the chosen window.") {
                            Toggle("Show spend per user", isOn: $leaderOn)
                            Picker("", selection: $leaderPeriod) {
                                ForEach(LeaderPeriod.allCases) { Text($0.rawValue).tag($0) }
                            }.pickerStyle(.segmented).labelsHidden()
                            .disabled(!leaderOn)
                            HStack(spacing: 10) {
                                Text("Top").font(.callout)
                                Picker("", selection: $leaderN) { ForEach([3, 4, 5, 6, 8], id: \.self) { Text("\($0)").tag($0) } }
                                    .labelsHidden().fixedSize()
                            }.disabled(!leaderOn)
                        }
                        Divider()
                        section("Notifications",
                                "On-screen banners when a tracked box is preempted/deleted (orange) or a "
                                + "new box becomes ready (green).") {
                            Toggle("Preemption / box-ready banners", isOn: $notifyOn)
                        }
                        Divider()
                        section("Slack alerts",
                                "Paste a Slack Incoming Webhook URL to also send low-util alerts, "
                                + "auto-close, and preemption/ready events to a channel. Empty = off. "
                                + "Create one at api.slack.com → Incoming Webhooks. Kept in your login "
                                + "keychain, never in the settings file.") {
                            // Masked: anyone holding the URL can post to the channel (screen shares).
                            SecureField("https://hooks.slack.com/services/…", text: $slack)
                                .textFieldStyle(.roundedBorder).onSubmit(save)
                            Button("Send test message") {
                                model.slackPost("✅ GCPilot test — Slack alerts are wired up.", to: slack)
                            }.disabled(slack.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        Divider()
                        section("Manual pricing (optional)",
                                "On-demand is priced live per-region from the catalog — only add an override "
                                + "for real observed SPOT rates (H100 / A100-80GB spot in the catalog is "
                                + "unreliable) or types it can't price — type any machine type, or pick a GPU "
                                + "one. Region-scoped: an override applies only to that region; other regions "
                                + "keep using the catalog.") {
                            Toggle("Live prices from GCP Cloud Billing Catalog", isOn: $useBilling)
                            Text("Authoritative per-region prices incl. real spot (fixes H100/A100-80GB spot). "
                                 + "Needs the Cloud Billing API (cloudbilling.googleapis.com) enabled, on the "
                                 + "service-account key's project when a key is set; falls back to the SkyPilot "
                                 + "catalog if unavailable.")
                                .font(.caption2).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                            Divider()
                            Picker("", selection: $priceSpot) {
                                Text("Spot").tag(true); Text("On-demand").tag(false)
                            }.pickerStyle(.segmented).labelsHidden()
                            let rows = priceRows(priceSpot ? pricesSpot : pricesOnDemand)
                            ForEach(rows, id: \.id) { row in
                                HStack {
                                    Text(row.region).font(.system(size: 9, design: .monospaced)).foregroundColor(.secondary)
                                        .frame(width: 96, alignment: .leading)
                                    Text(Config.display[row.mt]?.label ?? row.mt).font(.system(.caption, weight: .medium))
                                    Spacer()
                                    Text(String(format: "$%.2f/hr", row.price)).font(.system(.caption, design: .monospaced))
                                    Button { setPrice(row.region, row.mt, nil) } label: { Text("✕") }
                                        .buttonStyle(.plain).foregroundColor(.secondary)
                                }
                            }
                            VStack(spacing: 6) {
                                TextField("region (e.g. us-central1)", text: $newPriceRegion).textFieldStyle(.roundedBorder)
                                HStack {
                                    TextField("machine type", text: $newPriceType).textFieldStyle(.roundedBorder)
                                    Menu("GPU types") {   // suggestions; any type the catalog lacks can be typed
                                        ForEach(Config.display.keys.sorted(), id: \.self) { k in
                                            Button("\(Config.display[k]?.label ?? k)  ·  \(k)") { newPriceType = k }
                                        }
                                    }.fixedSize()
                                    TextField("$/hr", text: $newPriceStr).textFieldStyle(.roundedBorder).frame(width: 64)
                                    Button("Set") {
                                        let mt = newPriceType.trimmingCharacters(in: .whitespaces)
                                        if let p = Double(newPriceStr), p > 0, !mt.isEmpty {
                                            setPrice(newPriceRegion, mt, p); newPriceStr = ""
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        section("GCP connection",
                                "Organization name (shown by the title) and GCP projects to scan (comma-separated). "
                                + "A service-account key in the login keychain (service \"GCPilot\", account "
                                + "\"saKey\") is used first, else the JSON key file below; with neither, your "
                                + "gcloud login.") {
                            TextField("organization name", text: $org).textFieldStyle(.roundedBorder)
                            TextField("project-a, project-b", text: $projects).textFieldStyle(.roundedBorder)
                            TextField("/path/to/service-account.json  (optional)", text: $saKey)
                                .textFieldStyle(.roundedBorder)
                        }
                        Divider()
                        section("Nebius connection",
                                "Nebius projects to scan: one region=project-id per region (comma-separated). "
                                + "Uses your nebius CLI sign-in. Set GCP projects, Nebius projects or both.") {
                            TextField("eu-north1=project-e00…, us-central1=project-e00…", text: $nebius)
                                .textFieldStyle(.roundedBorder)
                        }
                        Divider()
                        section("Cloud Billing export (BigQuery, optional)",
                                "Billing-exact costs. Enable your billing account's DETAILED usage-cost "
                                + "export to BigQuery, then paste the table id. Off = costs are reconstructed "
                                + "from audit logs (directional).") {
                            Toggle("Use BigQuery billing export", isOn: $billingOn)
                            TextField("project.dataset.gcp_billing_export_resource_v1_XXXXXX", text: $billingTable)
                                .textFieldStyle(.roundedBorder)
                                .disabled(!billingOn)
                            TextField("query project (optional — defaults to the table's project)", text: $billingProject)
                                .textFieldStyle(.roundedBorder)
                                .disabled(!billingOn)
                        }
                        Divider()
                        section("Provisioning (create machine)",
                                "Needed only to create boxes from the app. All deployment-specific — "
                                + "nothing is baked into the code. Project + boot image are required; "
                                + "the rest are optional (leave blank to skip). A boot image of the form "
                                + "projects/P/global/images/family/F uses that family's newest image. A "
                                + "subnet project makes the subnet a shared-VPC one. Zones, when set, are "
                                + "the only zones a create tries. Spot termination is what GCP does to a "
                                + "preempted spot box, or one at its Run-for cap. SSH via also applies to "
                                + "the GPU probe, Copy SSH and Open in Terminal. Create flags are set in the "
                                + "settings file (provisionCreateFlags) and only shown here.") {
                            if !Settings.provisionProfileNames.isEmpty {
                                Text("Profile \"\(Settings.activeProvisionProfile)\" is active: these are its values, and "
                                     + "Save writes them to it (provisionProfiles in the settings file).")
                                    .font(.caption2).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
                            }
                            labeledField("Project", "project to create in", $provProject)
                            labeledField("Boot image", "projects/…/global/images/… or a family", $provImage)
                            labeledField("Service acct", "sa@project.iam…  (blank = default)", $provSA)
                            labeledField("Startup URL", "gs://… or https://…", $provStartup)
                            labeledField("Extra metadata", "k=v,k=v", $provExtra)
                            labeledField("Network", "default", $provNetwork)
                            labeledField("Subnet", "subnet name, {region} = the zone's  (optional)", $provSubnet)
                            labeledField("Subnet project", "shared-VPC host  (blank = same)", $provSubnetProject)
                            labeledField("Labels", "k=v,k2=v2", $provLabels)
                            labeledField("Network tags", "tag-a,tag-b", $provTags)
                            labeledField("Zones", "us-central1-a, europe-west4-b  (blank = each type's built-in list)", $provZones)
                            // Read-only, so a value Load… or the team template brought in is seen.
                            let createFlags = Settings.provisionCreateFlags
                            HStack(spacing: 8) {
                                Text("Create flags").font(.caption).frame(width: 92, alignment: .leading)
                                Text(createFlags.isEmpty ? "none" : createFlags)
                                    .font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
                                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            HStack(spacing: 8) {
                                Text("Spot termination").font(.caption).frame(width: 92, alignment: .leading)
                                Picker("", selection: $provSpotTerm) {
                                    Text("delete the box").tag("DELETE")
                                    Text("stop it (disk kept, still billed)").tag("STOP")
                                }.labelsHidden()
                            }
                            HStack(spacing: 8) {
                                Text("SSH via").font(.caption).frame(width: 92, alignment: .leading)
                                Picker("", selection: $provSSHVia) {
                                    Text("auto (gcloud decides)").tag("auto")
                                    Text("IAP tunnel").tag("iap")
                                    Text("internal IP").tag("internal")
                                }.labelsHidden()
                            }
                            Toggle("External IP", isOn: $provExternalIP)
                            Toggle("OS Login", isOn: $provOSLogin)
                            Toggle("Install GPU driver (Deep Learning VM images)", isOn: $provGPUDriver)
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                Button("Load…", action: importSettings).controlSize(.small)
                    .help("Import shareable settings (projects, provisioning, billing, pricing) from a JSON file.")
                Button("Save to file…", action: exportSettings).controlSize(.small)
                    .help("Export shareable settings to a JSON file to share with teammates. "
                          + "Excludes your identifier, Slack webhook, and alert prefs.")
                Spacer()
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }.padding(12)
        }
        .frame(width: 420, height: 560)
        .onAppear(perform: loadState)
        .onChange(of: opacity) { model.setWidgetOpacity($0) }   // live preview + persist
    }

    /// Populate the editable state from the model + persisted settings (on open, and again
    /// after importing a settings file).
    private func loadState() {
        model.loadFileSettings()
        draft = model.nameFilter; refreshSecs = model.refresh; stat = model.utilStat
        sources = model.utilSources; countsNet = model.alertCountsNet
        opacity = model.widgetOpacity
        threshold = model.alertThreshold; durationMin = model.alertDurationMin
        autoClose = model.autoCloseEnabled; autoThreshold = model.autoCloseThreshold
        autoDuration = model.autoCloseDurationMin
        accruedOn = model.accruedSpendOn
        leaderOn = model.leaderboardOn; leaderN = model.leaderboardN
        leaderPeriod = model.leaderPeriod; notifyOn = model.notifyOn
        sshProbe = Settings.sshProbe; gpuOnly = Settings.gpuOnly
        if Settings.projectIDs.isEmpty && Settings.nebiusProjects.isEmpty { connectionTab = true }   // a project to scan is required there
        launchLogin = LoginItem.enabled
        slack = Keychain.get("slackWebhook") ?? ""
        org = Settings.orgName
        projects = SettingsFile.shared.string(forKey: "projectIDs") ?? ""
        nebius = SettingsFile.shared.string(forKey: "nebiusProjects") ?? ""
        saKey = Settings.saKeyPath
        billingOn = Settings.billingEnabled; billingTable = Settings.billingTable
        billingProject = SettingsFile.shared.string(forKey: "billingProject") ?? ""
        pricesSpot = Settings.priceOverridesSpot; pricesOnDemand = Settings.priceOverridesOnDemand
        useBilling = Settings.useBillingCatalog
        provProject = Settings.provisionProjectSetting
        provSA = Settings.provisionServiceAccount; provImage = Settings.provisionImage
        provStartup = Settings.provisionStartupScript; provExtra = Settings.provisionExtraMetadata
        provNetwork = Settings.provisionNetwork; provSubnet = Settings.provisionSubnet
        provSubnetProject = Settings.provisionSubnetProject; provLabels = Settings.provisionLabels
        provTags = Settings.provisionNetworkTags; provSSHVia = Settings.provisionSSHVia
        provZones = Settings.provisionZones.joined(separator: ", "); provSpotTerm = Settings.provisionSpotTermination
        provExternalIP = Settings.provisionExternalIP; provOSLogin = Settings.provisionOSLogin
        provGPUDriver = Settings.provisionInstallGPUDriver
        loaded = fields()
        // No identifier saved yet (the first run): Save writes it even left empty, or every launch
        // would open this window again (isFirstRun keys on the key being absent).
        if SettingsFile.shared.object(forKey: Config.nameFilterKey) == nil { loaded[Config.nameFilterKey] = nil }
    }

    /// Every field Save writes, by its settings key (the Slack webhook's goes to the keychain).
    private func fields() -> [String: AnyHashable] {
        [Config.nameFilterKey: draft, "refresh": refreshSecs, "utilStat": stat.rawValue, "utilSources": sources.rawValue, "alertCountsNet": countsNet,
         "alertThreshold": threshold, "alertDurationMin": durationMin, "autoCloseEnabled": autoClose,
         "autoCloseThreshold": autoThreshold, "autoCloseDurationMin": autoDuration, "accruedSpendOn": accruedOn,
         "leaderboardOn": leaderOn, "leaderboardN": leaderN, "leaderPeriod": leaderPeriod.rawValue,
         "notifyOn": notifyOn, "sshProbe": sshProbe, "gpuOnly": gpuOnly, "slackWebhook": slack,
         "orgName": org, "projectIDs": projects, "nebiusProjects": nebius, "saKeyPath": saKey, "billingEnabled": billingOn,
         "billingTable": billingTable, "billingProject": billingProject, "useBillingCatalog": useBilling,
         "priceOverridesSpot": pricesSpot, "priceOverridesOnDemand": pricesOnDemand,
         "provisionProject": provProject, "provisionServiceAccount": provSA, "provisionImage": provImage,
         "provisionStartupScript": provStartup, "provisionExtraMetadata": provExtra,
         "provisionNetwork": provNetwork.trimmingCharacters(in: .whitespaces).isEmpty ? "default" : provNetwork,
         "provisionSubnet": provSubnet, "provisionSubnetProject": provSubnetProject,
         "provisionLabels": provLabels, "provisionNetworkTags": provTags, "provisionSSHVia": provSSHVia,
         "provisionZones": provZones, "provisionSpotTermination": provSpotTerm,
         "provisionExternalIP": provExternalIP, "provisionOSLogin": provOSLogin,
         "provisionInstallGPUDriver": provGPUDriver]
    }

    /// Export the shareable (team/deployment) settings to a JSON file, never a value that holds a key
    /// (one an older build saved): Settings.holdsKey.
    private func exportSettings() {
        let d = SettingsFile.shared
        var dict: [String: Any] = [:]
        for k in Settings.shareableKeys { if let v = d.object(forKey: k), !Settings.holdsKey(k, v) { dict[k] = v } }
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
        else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "gcpilot-settings.json"
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url { try? data.write(to: url) }
    }

    /// Import shareable settings from a JSON file (only the known shareable keys are applied).
    private func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let data = try? Data(contentsOf: url),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if !SettingsFile.shared.merge(model.withoutKeys(dict.filter { Settings.shareableKeys.contains($0.key) })) {
            model.provisionStatus = MeterModel.notSaved   // as Tauri's import_settings
        }
        loadState()          // reflect the imported values in the UI (loadFileSettings drops what they change)…
        model.refreshNow()   // …and re-scan with them
    }

    /// Flatten region -> mt -> price to sorted rows for display.
    private func priceRows(_ d: [String: [String: Double]]) -> [(id: String, region: String, mt: String, price: Double)] {
        d.flatMap { region, inner in inner.map { (id: "\(region)|\($0.key)", region: region, mt: $0.key, price: $0.value) } }
            .sorted { $0.id < $1.id }
    }

    /// Set or clear a manual price for (region, mt) in the currently-selected (spot / on-demand) table.
    private func setPrice(_ region: String, _ mt: String, _ price: Double?) {
        let r = region.trimmingCharacters(in: .whitespaces)
        guard !r.isEmpty, !mt.isEmpty else { return }
        func apply(_ dict: inout [String: [String: Double]]) {
            var inner = dict[r] ?? [:]
            inner[mt] = price
            dict[r] = inner.isEmpty ? nil : inner
        }
        if priceSpot { apply(&pricesSpot) } else { apply(&pricesOnDemand) }
    }

    private func save() {
        model.applySettings(fields().filter { loaded[$0.key] != $0.value }.mapValues(\.base))
        LoginItem.set(launchLogin)
        dismiss()
    }

    private func labeledField(_ label: String, _ placeholder: String, _ text: Binding<String>) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption).frame(width: 92, alignment: .leading)
            TextField(placeholder, text: text).textFieldStyle(.roundedBorder)
        }
    }

    private func sliderRow(_ label: String, _ value: Binding<Double>) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.callout)
            Slider(value: value, in: 0...100, step: 5)
            Text(value.wrappedValue == 0 ? "off" : "\(Int(value.wrappedValue))%")
                .font(.system(.callout, design: .monospaced)).frame(width: 42, alignment: .trailing)
        }
    }
    private func durationRow(_ label: String, _ value: Binding<Int>) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.callout)
            Picker("", selection: value) { ForEach(durations, id: \.self) { Text("\($0) min").tag($0) } }
                .labelsHidden().fixedSize()
        }
    }

    @ViewBuilder
    private func section<C: View>(_ title: String, _ desc: String,
                                  @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(desc).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            content()
        }
    }
}
