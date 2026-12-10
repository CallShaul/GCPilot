#!/bin/bash
# Self-check: sign with the app's real key-loading + RS256 code, verify with OpenSSL.
# Fails if ServiceAccount JSON parsing, SecItemImport, or the signature scheme breaks.
set -euo pipefail
# The Swift heredoc below must stay quoted: unquoted, bash expands $0 and $… in the Swift (see there).
grep -q "^cat > main.swift <<'EOF'\$" "$0" || { echo "selfcheck: quote the main.swift heredoc (<<'EOF')" >&2; exit 1; }
SRC="$(cd "$(dirname "$0")" && pwd)/Sources/GCPilot"
DIR=$(mktemp -d); trap 'rm -rf "$DIR"' EXIT; cd "$DIR"

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out key.pem 2>/dev/null
python3 - <<EOF
import json
json.dump({"client_email": "check@example.iam.gserviceaccount.com",
           "private_key": open("key.pem").read(),
           "token_uri": "https://oauth2.googleapis.com/token"}, open("sa.json", "w"))
EOF

# Quoted heredoc: bash expands NOTHING in the Swift below. Unquoted, it turned $0 into the script
# name and needed every $ escaped by hand (it failed twice on 2026-11-26); the temp dir comes in
# as SELFCHECK_DIR instead.
cat > main.swift <<'EOF'
import Foundation
let DIR = ProcessInfo.processInfo.environment["SELFCHECK_DIR"]!   // the temp dir, from the shell (see the heredoc)
setenv("GCPILOT_SETTINGS", "\(DIR)/app/gcpilot-settings.json", 1)   // never the real settings file
// parse, not load: load() tries the login keychain first, and a check must never read a real key.
let sa = try ServiceAccount.parse(Data(contentsOf: URL(fileURLWithPath: "\(DIR)/sa.json")))
precondition(sa.clientEmail == "check@example.iam.gserviceaccount.com")
let msg = Data("gcpilot-selfcheck".utf8)
try RSA.signRS256(msg, pemPKCS8: sa.privateKeyPEM).write(to: URL(fileURLWithPath: "sig.bin"))
try msg.write(to: URL(fileURLWithPath: "msg.bin"))

pricingDemo()   // SkyPilot catalog parse + region-aware lookup logic
billingDemo()   // BigQuery table guard + per-user cost fold
transferDemo()  // data transfer: billing month, bill patterns, list prices, estimate after the bill
// No project: no transfer line, since a $0 would read as measured, and no price read either (Tauri's
// no_project_gives_no_line_and_reads_no_prices).
var transferPricesRead = false
let noProjectLine = await Transfer.month(projects: [], token: "", prices: { transferPricesRead = true; return nil })
precondition(noProjectLine == nil && !transferPricesRead, "no project must give no transfer line and read no prices")
billingCatalogDemo()   // Cloud Billing Catalog SKU parsing
updaterDemo()   // version parse + compare

// The settings file both apps share; two stores on one path stand in for the two apps. A read
// picks up the other app's write (the mtime moved), and a write re-reads the file and changes only
// its own keys, even while its cache is stale.
let cfgPath = "\(DIR)/cfg/gcpilot-settings.json"
let swiftApp = SettingsFile(cfgPath), tauriApp = SettingsFile(cfgPath)
swiftApp.set(30, forKey: "refresh")
precondition(swiftApp.object(forKey: "refresh") as? Int == 30 && tauriApp.object(forKey: "refresh") as? Int == 30)
tauriApp.set(60, forKey: "refresh"); tauriApp.set("alice", forKey: "nameFilter")
precondition(swiftApp.string(forKey: "nameFilter") == "alice", "a read picks up the other app's write")
tauriApp.set(90, forKey: "refresh")
swiftApp.set("demo-project", forKey: "projectIDs")     // its cache still says refresh 60
func onDisk() -> [String: Any] {
    try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: cfgPath))) as! [String: Any]
}
precondition(onDisk()["refresh"] as? Int == 90 && onDisk()["nameFilter"] as? String == "alice"
             && onDisk()["projectIDs"] as? String == "demo-project", "a write clobbered the other app: \(onDisk())")
let perms = { (p: String) in (try! FileManager.default.attributesOfItem(atPath: p))[.posixPermissions] as! Int }
precondition(perms(cfgPath) == 0o600 && perms("\(DIR)/cfg") == 0o700, "settings file must be 0600 in a 0700 dir")
// Migration from the old store fills only the keys the file lacks, and only once; app state and the
// Slack webhook (the keychain, faked here) never land in it; then the team template fills shareable
// keys still missing. Same fixture as Tauri's migrate_fills_missing_and_moves_webhook.
try FileManager.default.createDirectory(atPath: "\(DIR)/repo", withIntermediateDirectories: true)
try Data(#"{"orgName": "Team", "provisionImage": "img", "refresh": 99, "provisionServiceAccount": "{\"private_key\": \"x\"}"}"#.utf8)
    .write(to: URL(fileURLWithPath: "\(DIR)/repo/gcpilot-settings.json"))
let oldStore: [String: Any] = ["refresh": 10, "keepOnTop": false, "orgName": "Acme", "repoPath": "\(DIR)/repo",
                               "slackWebhook": "https://hooks.example.com/x", "priceAlerts": Data(), "boxNotes": ["b1": "note"],
                               "saKeyPath": #"{"private_key": "x"}"#]
var stashed = ""
let mig = Settings.migrate(old: oldStore, into: swiftApp) { stashed = $0; return true }
precondition(mig.migrated && mig.dropHook && stashed == "https://hooks.example.com/x", "the webhook was not moved")
precondition(onDisk()["refresh"] as? Int == 90, "migration overwrote an existing key")
precondition(onDisk()["keepOnTop"] as? Bool == false && onDisk()["orgName"] as? String == "Acme",
             "migration did not fill a missing key (before the team template)")
precondition(onDisk()["provisionImage"] as? String == "img", "the team template did not fill a shareable key")
precondition(onDisk()["slackWebhook"] == nil && onDisk()["priceAlerts"] == nil && onDisk()["boxNotes"] == nil)
precondition(onDisk()["saKeyPath"] == nil && onDisk()["provisionServiceAccount"] == nil,
             "a pasted key must not migrate, nor come from the team template, into the file (Save drops it too)")
var pruned = onDisk(); pruned["keepOnTop"] = nil   // the user removes a key from the file…
try JSONSerialization.data(withJSONObject: pruned).write(to: URL(fileURLWithPath: cfgPath))
_ = Settings.migrate(old: oldStore.merging(["settingsMigrated": true]) { $1 }, into: swiftApp) { _ in true }
precondition(onDisk()["keepOnTop"] == nil, "…and the next launch must not bring the old value back")
// An old build's team seed (no personal key but repoPath): the old store's shareable keys win, as they did
// when that build read it. Same fixture as Tauri's migrate_fills_missing_and_moves_webhook.
try FileManager.default.createDirectory(atPath: "\(DIR)/seed", withIntermediateDirectories: true)
try Data(#"{"provisionImage": "team", "repoPath": "\#(DIR)/repo"}"#.utf8).write(to: URL(fileURLWithPath: "\(DIR)/seed/s.json"))
let seedFile = SettingsFile("\(DIR)/seed/s.json")
_ = Settings.migrate(old: ["provisionImage": "mine"], into: seedFile) { _ in true }
precondition(seedFile.string(forKey: "provisionImage") == "mine", "an old build's seed beat the old store")
// A hand-broken file keeps the last good read, and a write leaves it alone (Tauri's test pins the same).
try Data("{ broken".utf8).write(to: URL(fileURLWithPath: cfgPath))
tauriApp.set(5, forKey: "refresh")
precondition(swiftApp.string(forKey: "nameFilter") == "alice" && (try? String(contentsOfFile: cfgPath, encoding: .utf8)) == "{ broken",
             "a broken settings file must keep the last read and stay as it is")
try Data("\u{feff}{\"refresh\": 7}".utf8).write(to: URL(fileURLWithPath: cfgPath))   // Notepad / PowerShell 5.1
precondition(SettingsFile(cfgPath).object(forKey: "refresh") as? Int == 7, "a BOM is not a broken file (Tauri pins the same)")
// A symlinked file (dotfiles) is written through: the link stays a link.
try FileManager.default.createSymbolicLink(atPath: "\(DIR)/cfg/link.json", withDestinationPath: cfgPath)
SettingsFile("\(DIR)/cfg/link.json").set(8, forKey: "refresh")
precondition(onDisk()["refresh"] as? Int == 8
             && (try? FileManager.default.destinationOfSymbolicLink(atPath: "\(DIR)/cfg/link.json")) == cfgPath,
             "a save replaced the symlink")
print("settings file OK (merge keeps both apps' writes; migration fills only missing keys, once; a broken file is kept)")

// Every error the widget shows goes through localizedDescription: without LocalizedError an AppError
// read "The operation couldn't be completed. (…AppError error 1.)" and hid its message.
precondition(AppError("HTTP 403: denied").localizedDescription == "HTTP 403: denied")

// Provisioning for any organization's VPC (SettingsFile.shared is the temp file set above). Unset is
// what was hardcoded; a profile bool wins, a non-bool falls to the flat key; a shared-VPC subnet goes by
// its full path and carries its own network. Same fixture as Tauri's net_flags / meta tests.
precondition(Provisioner.netArgs(zone: "us-east4-b") == ["--network=default"] && Settings.sshViaFlags.isEmpty)
// The boot-disk type setting replaces pd-ssd only; Hyperdisk families keep Hyperdisk. Tauri's net_flags.
precondition(Provisioner.diskType("a3-highgpu-8g") == "pd-ssd")
SettingsFile.shared.merge(["provisionBootDiskType": "pd-balanced"])
precondition(Provisioner.diskType("a3-highgpu-8g") == "pd-balanced" && Provisioner.diskType("g4-standard-48") == "hyperdisk-balanced")
precondition(Provisioner.metadata(isCPU: false) == "install-nvidia-driver=True,enable-oslogin=TRUE"
             && Provisioner.metadata(isCPU: true) == "enable-oslogin=TRUE")
SettingsFile.shared.merge(["provisionSubnet": "gpu-sub", "provisionLabels": "team=ml,\n env=dev",
                           "provisionNetworkTags": " allow-ssh ,", "provisionOSLogin": false, "provisionSSHVia": "iap",
                           "provisionProfiles": [["name": "p", "externalIP": false, "osLogin": "no", "installGPUDriver": false]]])
precondition(Provisioner.netArgs(zone: "us-east4-b")   // a subnet names its own network
             == ["--subnet=gpu-sub", "--no-address", "--labels=team=ml,env=dev", "--tags=allow-ssh"])
precondition(Provisioner.metadata(isCPU: false) == "enable-oslogin=FALSE" && Settings.sshViaFlags == ["--tunnel-through-iap"])
SettingsFile.shared.merge(["provisionSubnetProject": "host-proj", "provisionSSHVia": "bogus"])
let sharedVPC = Provisioner.netArgs(zone: "us-east4-b")
precondition(sharedVPC.first == "--subnet=projects/host-proj/regions/us-east4/subnetworks/gpu-sub"
             && !sharedVPC.contains { $0.hasPrefix("--network") } && Settings.sshViaFlags.isEmpty)
SettingsFile.shared.merge(["provisionSubnet": "gpu-{region}", "provisionSubnetProject": ""])   // a subnet per region
precondition(Provisioner.netArgs(zone: "us-east4-b").first == "--subnet=gpu-us-east4")
// The extra create flags (an org policy's --shielded-secure-boot) reach the command, right after the metadata.
// Same fixture as Tauri's create_flags_reach_the_command.
SettingsFile.shared.merge(["provisionCreateFlags": " --shielded-secure-boot "])
let createArgv = Provisioner.createArgs(name: "x", gpu: Provision.gpu("H100")!, count: 8, spot: true, zone: "us-east4-b",
                                        bootGB: 100, runHours: 0)
precondition(createArgv[createArgv.firstIndex(of: "--metadata")! + 2] == "--shielded-secure-boot", "\(createArgv)")
// …but none that reads a local file or moves the create to another identity, project or zone: a teammate's
// file can set the key unseen. Same fixture as Tauri's create_flags_reach_the_command.
let keptFlags = try Provisioner.createFlags(" --shielded-secure-boot --reservation-affinity=any ")
precondition(keptFlags == ["--shielded-secure-boot", "--reservation-affinity=any"], "\(keptFlags)")
do { _ = try Provisioner.createFlags("--metadata-from-file=k=/x"); preconditionFailure("a -file flag must be refused") }
catch { precondition(error.localizedDescription == "✗ createFlags: --metadata-from-file is not allowed", "\(error)") }
for f in ["--flags-file=f.yaml", "--node-affinity-file=n.json", "--account=bob@example.com", "--project=p", "--zone",
          "--impersonate-service-account=sa@example.com", "-q", "--Zone=x", "k=/x"] {
    precondition((try? Provisioner.createFlags(f)) == nil, f)
}

// The zone walk: out of capacity is retried, what another zone may fix moves on, and what no zone can
// fix stops at once. Same fixture as Tauri's classify_create_errors.
func fail(_ m: String) -> Provisioner.Fail {
    Provisioner.classify("ERROR: (gcloud.compute.instances.create) Could not fetch resource:\n - " + m)
}
precondition(fail("The zone 'projects/p/zones/us-central1-a' does not have enough resources available to fulfill the request.") == .stockout
             && fail("ZONE_RESOURCE_POOL_EXHAUSTED") == .stockout
             && fail("There is no resource availability in this zone") == .stockout
             && fail("The machine type is currently unavailable") == .stockout && fail("STOCKOUT") == .stockout)
// A dropped connection (the Mac slept, the Wi-Fi went) or a server error is retried too, never a dead zone,
// but only once a lookup says the create did not go through (the walk's transient cases below).
precondition(Provisioner.classify("ERROR: gcloud crashed (ConnectionError): HTTPSConnectionPool(host='compute.googleapis.com', port=443): Max retries exceeded") == .transient
             && fail("The read operation timed out") == .transient && fail("Internal error. Please try again") == .transient)
for m in ["Quota 'PREEMPTIBLE_NVIDIA_H100_GPUS' exceeded. Limit: 0.0 in region us-central1.",
          "Location ZONE:asia-east1-a violates constraint constraints/gcp.resourceLocations on the resource projects/p/zones/asia-east1-a/instances/x.",
          "Constraint constraints/compute.restrictSharedVpcSubnetworks violated for project p.",
          "Invalid value for field 'resource.machineType': 'zones/us-west1-a/machineTypes/a3-highgpu-8g'. Machine type with name 'a3-highgpu-8g' does not exist in zone 'us-west1-a'.",
          "The resource 'projects/p/zones/us-west1-a/acceleratorTypes/nvidia-h100-80gb' was not found",
          "The resource 'projects/host/regions/europe-west4/subnetworks/gpu-sub' was not found",
          "Permission denied on 'locations/us-east5-a' (or it may not exist).",
          "The resource 'projects/p/zones/us-central1-a/disks/x' already exists",
          "something new and unrecognized"] {
    precondition(fail(m) == .skip, "should try the next zone: \(m)")
}
for m in ["The resource 'projects/p/global/images/family/my-image' was not found",
          "The resource 'projects/p/global/images/x' is not available",
          "Invalid value for field 'resource.labels': ''. Label value 'Team' violates format constraints.",
          "Required 'compute.instances.create' permission for 'projects/p/zones/us-central1-a/instances/x'",
          "Compute Engine API has not been used in project 123 before or it is disabled.",
          "The resource 'projects/p/zones/us-central1-a/instances/x' already exists",
          "Quota 'GPUS_ALL_REGIONS' exceeded. Limit: 0.0 globally.",
          "Constraint constraints/compute.vmExternalIpAccess violated for project p. Add instance projects/p/zones/us-central1-a/instances/x to the constraint to use external IP with it."] {
    precondition(fail(m) == .fatal, "no zone can fix: \(m)")
}
precondition(Provisioner.classify("ERROR: (gcloud.compute.instances.create) argument --labels: Bad syntax for dict arg") == .fatal
             && Provisioner.classify("gcloud not found") == .fatal)
precondition(Provisioner.zoneReport([("a-1", "quota"), ("b-1", "policy"), ("a-2", "quota")]) == "a-1, a-2: quota; b-1: policy")
// The walk itself, gcloud scripted per zone and no pause between rounds: a stockout is retried the next
// round, a quota moves on for good, a fatal error stops at once, and the last line says why. Tauri pins the same.
SettingsFile.shared.merge(["provisionProject": "demo-project", "provisionImage": "img"])
final class Lines: @unchecked Sendable { var all: [String] = [] }
// `find` answers the name's lookup, and `looked` lists each lookup's zones: a resumed request looks over both
// zones at the start, and any walk looks over one zone after a transient error.
func walk(_ script: [String: [String]], resumed: Bool = false,
          find: @escaping ([String]) async -> Provisioner.Found = { _ in .nowhere }) async
    -> (ok: Bool, tried: [String], last: String, looked: [String]) {
    var left = script, tried: [String] = []
    let lines = Lines(), looks = Lines()
    let ok = await Provisioner.create(name: "x", gpu: Provision.gpu("H100")!, count: 8, spot: true, zones: ["z1", "z2"],
                                      bootGB: 100, runHours: 0, rounds: 3, pause: 0, resumed: resumed, gcloud: { argv in
        let z = argv[argv.firstIndex(of: "--zone")! + 1]
        tried.append(z)
        let err = left[z]?.isEmpty == false ? left[z]!.removeFirst() : ""   // "" = it lands
        return (err.isEmpty, err)
    }, find: { looks.all.append($0.joined(separator: " ")); return await find($0) }) { lines.all.append($0) }
    return (ok, tried, lines.all.last ?? "", looks.all)
}
let quotaErr = "Quota 'PREEMPTIBLE_NVIDIA_H100_GPUS' exceeded. Limit: 0.0 in region us-central1."
let landed = await walk(["z1": ["ZONE_RESOURCE_POOL_EXHAUSTED"], "z2": [quotaErr]])
precondition(landed.ok && landed.tried == ["z1", "z2", "z1"] && landed.last == "✓ x created in z1" && landed.looked.isEmpty, "\(landed)")
let fatal = await walk(["z1": ["The resource 'projects/p/global/images/x' is not available"]])
precondition(!fatal.ok && fatal.tried == ["z1"] && fatal.last == "✗ x: The resource 'projects/p/global/images/x' is not available", "\(fatal)")
let nowhere = await walk(["z1": [quotaErr], "z2": [quotaErr]])
precondition(!nowhere.ok && nowhere.tried == ["z1", "z2"] && nowhere.last == "✗ x: no zone worked — z1, z2: " + quotaErr, "\(nowhere)")
// A lost answer (a transient error) may hide a box that was made: one found is the request's box, one not
// found is retried as a stockout, and a lookup that fails stops the walk, never a twin in the next zone.
let lostConn = "ERROR: gcloud crashed (ConnectionError): Max retries exceeded"
let madeAnyway = await walk(["z1": [lostConn]]) { $0 == ["z1"] ? .zone("z1") : .nowhere }
precondition(madeAnyway.ok && madeAnyway.tried == ["z1"] && madeAnyway.last == "✓ x created in z1"
             && madeAnyway.looked == ["z1"], "a fresh walk's first lookup is the one after the transient error: \(madeAnyway)")
let notMade = await walk(["z1": [lostConn], "z2": [quotaErr]])
precondition(notMade.ok && notMade.tried == ["z1", "z2", "z1"] && notMade.last == "✓ x created in z1" && notMade.looked == ["z1"], "\(notMade)")
let lostTrack = await walk(["z1": [lostConn]]) { $0 == ["z1"] ? .unknown("HTTP 503") : .nowhere }
precondition(!lostTrack.ok && lostTrack.tried == ["z1"]
             && lostTrack.last == "✗ x: lost contact while creating it in z1 — check whether it exists before you try again", "\(lostTrack)")
// A fresh request never looks first: a box of its name elsewhere is no box of its own.
let fresh = await walk(["z1": []]) { $0 == ["z1", "z2"] ? .zone("z2") : .nowhere }
precondition(fresh.ok && fresh.tried == ["z1"] && fresh.looked.isEmpty && fresh.last == "✓ x created in z1", "\(fresh)")
// A resumed request looks over every zone first: a box its quit run made lands it, none found walks on, and
// a lookup that fails stops it with the lookup's reason.
let earlier = await walk(["z1": []], resumed: true) { $0 == ["z1", "z2"] ? .zone("z2") : .nowhere }
precondition(earlier.ok && earlier.tried.isEmpty && earlier.looked == ["z1 z2"] && earlier.last == "✓ x created in z2", "\(earlier)")
let resumedNone = await walk(["z1": []], resumed: true)
precondition(resumedNone.ok && resumedNone.tried == ["z1"] && resumedNone.looked == ["z1 z2"], "\(resumedNone)")
let unchecked = await walk(["z1": []], resumed: true) { _ in .unknown("Nebius sign-in needed — click the status pill to sign in") }
precondition(!unchecked.ok && unchecked.tried.isEmpty && unchecked.last
             == "✗ x: could not check whether it was already created — Nebius sign-in needed — click the status pill to sign in", "\(unchecked)")
// A refused create flag fails the request before any zone is tried, and says which.
SettingsFile.shared.merge(["provisionCreateFlags": "--metadata-from-file=k=/x"])
let refusedWalk = await walk(["z1": []])
precondition(!refusedWalk.ok && refusedWalk.tried.isEmpty
             && refusedWalk.last == "✗ createFlags: --metadata-from-file is not allowed", "\(refusedWalk)")
SettingsFile.shared.merge(["provisionCreateFlags": ""])
// gcloud's real cause sits on its "- …" lines, under a useless header: keep both. Tauri's gcloud_reason_keeps_detail_bullet.
let reason = Provisioner.gcloudReason("ERROR: (gcloud.compute.instances.create) Could not fetch resource:\n - " + quotaErr)
precondition(reason.contains("Could not fetch resource") && reason.contains("exceeded") && Provisioner.gcloudReason("") == "create failed")
// Quota metric names (classic) and families (Cloud Quotas). Tauri's quota_metric_and_family.
precondition(Provisioner.quotaMetric(accelerator: "nvidia-a100-80gb", spot: false) == "NVIDIA_A100_80GB_GPUS"
             && Provisioner.quotaMetric(accelerator: "nvidia-a100-80gb", spot: true) == "PREEMPTIBLE_NVIDIA_A100_80GB_GPUS"
             && Provisioner.quotaMetric(accelerator: "nvidia-tesla-a100", spot: false) == "NVIDIA_A100_GPUS"
             && Provisioner.quotaMetric(accelerator: "", spot: false) == nil
             && Provisioner.cloudQuotasFamily(accelerator: "nvidia-h100-mega-80gb") == "H100-MEGA"
             && Provisioner.cloudQuotasFamily(accelerator: "nvidia-gb200") == nil)
// The advice and quota answers as gcloud prints them (shapes checked live): a renamed field must fail here,
// not read as "—". Same fixtures as Tauri's.
let ob = Provisioner.parseObtainability(#"{"recommendations":[{"scores":{"estimatedUptime":"600s","obtainability":0.9},"shards":[{"zone":"projects/p/zones/us-central1-a"}]}]}"#)
precondition(ob?.score == 0.9 && ob?.zone == "us-central1-a" && ob?.uptimeSecs == 600, "\(String(describing: ob))")
precondition(Provisioner.parsePreemption(#"{"preemptionHistory":[{"preemptionRate":0.07},{"preemptionRate":0.06}]}"#)
                 .map { abs($0 - 0.065) < 1e-9 } == true)
// A quota reads only when its metric is listed with both numbers; an absent or unreadable one is unknown ("—").
let t4Quota = Provisioner.parseClassicQuota(#"{"quotas":[{"metric":"NVIDIA_T4_GPUS","limit":8.0,"usage":2.0}]}"#, metric: "NVIDIA_T4_GPUS")
precondition(t4Quota?.limit == 8 && t4Quota?.usage == 2
             && Provisioner.parseClassicQuota(#"{"quotas":[{"metric":"CPUS","limit":8.0,"usage":2.0}]}"#, metric: "NVIDIA_T4_GPUS") == nil
             && Provisioner.parseClassicQuota(#"{"quotas":[{"metric":"NVIDIA_T4_GPUS"}]}"#, metric: "NVIDIA_T4_GPUS") == nil)
precondition(Provisioner.parseSpotLimit([["applicableLocations": ["us-central1"], "details": ["value": "128"]]], region: "us-central1") == 128
             && Provisioner.parseSpotLimit([["applicableLocations": ["us-east4"], "details": ["value": "8"]]], region: "us-central1") == nil)
// The price table's order, which a create walks with nothing ticked: regions with availability
// (obtainability − preemption) first, best first; ties and the rest go to the cheaper.
func avail(_ r: String, _ o: Double, _ p: Double?) -> Provisioner.Availability {
    Provisioner.Availability(region: r, obtainability: o, estUptimeHrs: nil, preemptionRate: p, quotaLimit: nil, quotaUsage: nil)
}
let ranked = Provisioner.rank([("a", 3), ("b", 1), ("c", 2), ("d", nil), ("e", 5)],
                              avail: ["c": avail("c", 0.9, 0.1), "e": avail("e", 0.9, 0.1), "a": avail("a", 0.5, nil)])
precondition(ranked.map(\.region) == ["c", "e", "a", "b", "d"], "\(ranked.map(\.region))")
print("provisioning OK (network/subnet/ssh flags; zone walk skips what another zone may fix, stops on the rest)")

// The zones setting replaces the GPU's own list; a create keeps only zones the live list offers (a
// stale static table falls back to itself, the user's list doesn't). Run-for caps and image families
// are create flags. Same fixtures as Tauri's custom_zones_replace_the_table / run_cap_termination_and_image_family.
let t4 = Provision.gpu("T4")!
precondition(Settings.provisionZones.isEmpty && Settings.provisionSpotTermination == "DELETE"
             && Provision.zones(t4, .all, live: ["us-central1-a"]) == t4.zones, "unset = the GPU's own list")
// A CPU type walks wherever GCP offers it; its small list only without the live one. Tauri pins the same.
let n2 = Provision.gpu("CPU n2-standard")!
precondition(Provision.zones(n2, .africa, live: ["africa-south1-a", "me-west1-a"]) == ["africa-south1-a"])
precondition(Provision.zones(n2, .europe, live: ["europe-west2-a", "us-east1-b"]) == ["europe-west2-a"]
             && Provision.zones(n2, .all) == Provision.cpuZones)
SettingsFile.shared.merge(["provisionSpotTermination": "stop", "provisionProfiles": [["name": "p",
    "externalIP": false, "osLogin": "no", "installGPUDriver": false, "zones": " us-central1-a, europe-west4-b us-west9-z "]]])
precondition(Settings.provisionSpotTermination == "STOP" && Provision.zones(t4, .us) == ["us-central1-a", "us-west9-z"]
             && Provision.zones(t4, .europe) == ["europe-west4-b"] && Provision.gpu("L4")!.zones.first == "us-central1-a")
// A Save with a profile active writes into that profile, which the accessors read first; the flat key
// is left alone. Same fixture as Tauri's provision_profiles_resolve_and_fall_back.
SettingsFile.shared.merge(["provisionImage": "flat", "provisionProfile": "dev",
                           "provisionProfiles": [["name": "prod"], ["name": "dev", "image": "img-a"]]])
let routed = Settings.routeToProfile(["provisionImage": "img-b", "refresh": 5])
precondition(routed["provisionImage"] == nil && routed["refresh"] != nil)
SettingsFile.shared.merge(routed)
precondition(Settings.provisionImage == "img-b" && SettingsFile.shared.string(forKey: "provisionImage") == "flat")
precondition(Settings.provisionBootDiskGB == 100)
SettingsFile.shared.merge(["provisionProfile": "p", "provisionProfiles": [["name": "p",
    "externalIP": false, "osLogin": "no", "installGPUDriver": false, "zones": " us-central1-a, europe-west4-b us-west9-z "]]])
let customZones = Settings.provisionZones, liveZones = ["us-central1-a", "europe-west4-b"]
precondition(Provision.offeredOnly(customZones, offered: liveZones, strict: true) == liveZones)
precondition(Provision.offeredOnly(["us-west9-z"], offered: liveZones, strict: true).isEmpty, "custom: no zone offers it")
precondition(Provision.offeredOnly(["us-west9-z"], offered: liveZones, strict: false) == ["us-west9-z"], "stale static table")
precondition(Provision.offeredOnly(customZones, offered: [], strict: true) == customZones, "live list unavailable")

// Nebius (Nebius.swift), the fixtures of Tauri's nebius.rs tests. Its own create errors end only the
// Nebius regions' part of a walk; its capacity one is retried.
precondition(Provisioner.classify("rpc error: code = ResourceExhausted desc = Not enough resources") == .stockout)
for m in ["Nebius project not found in region eu-west1: add eu-west1=<project id> to nebiusProjects",
          "8×B300 not available in region eu-north1",
          "no SSH public key in ~/.ssh (id_ed25519.pub, id_ecdsa.pub, id_rsa.pub or google_compute_engine.pub)",
          "nebius CLI not installed", "GCPilot creates Nebius boxes as spot only", "Nebius boxes take no Run-for cap"] {
    precondition(Provisioner.classify(m) == .skip, "Nebius: \(m)")
}
// A pinned Nebius region stays; the fallback still judges the GCP zones alone.
precondition(Provision.offeredOnly(["nebius:eu-north1", "us-west9-z"], offered: liveZones, strict: true) == ["nebius:eu-north1"]
             && Provision.offeredOnly(["nebius:eu-north1", "us-west9-z"], offered: liveZones, strict: false)
                == ["nebius:eu-north1", "us-west9-z"])
// The setting, and the Count picker: Nebius's counts and its GPUs only once it is set up.
precondition(Settings.nebiusProjects.isEmpty && Provision.gpu("B300")!.counts.isEmpty && Provision.gpu("H200")!.counts == [8])
SettingsFile.shared.merge(["nebiusProjects": " eu-north1=project-e00a, us-central1=project-e00b;bad =x"])
precondition(Settings.nebiusProjects.map { "\($0.region)=\($0.project)" } == ["eu-north1=project-e00a", "us-central1=project-e00b"])
precondition(Provision.gpu("B300")!.counts == [1, 8] && Provision.gpu("H200")!.counts == [1, 8])
precondition(Settings.shareableKeys.contains("nebiusProjects"), "a team template carries it, as projectIDs")
SettingsFile.shared.merge(["nebiusProjects": ""])
// A list-series reply's shape (api.nebius.cloud, 2026-12-03), two SKUs cut to three points each.
func sku(_ plat: String, _ region: String, _ vals: [String]) -> [String: Any] {
    ["skuId": "sku-x", "region": region, "computeInstance": ["platform": plat], "currency": "usd", "unitTitle": "GPU hour",
     "points": vals.map { ["timestamp": "2026-12-03T09:00:00Z", "value": $0] }]
}
let spots = Nebius.parseSeries(try JSONSerialization.data(withJSONObject: [
    "items": [sku("gpu-b300-sxm", "uk-south1", ["2.4", "3", "0.99"]), sku("gpu-b200-sxm-a", "me-west1", ["1", "2", "3"])]]))
precondition(spots.count == 2 && spots[0].platform == "gpu-b300-sxm" && spots[0].now == 0.99
             && abs(spots[0].avg - 6.39 / 3) < 1e-9 && spots[1].now == 3 && spots[1].avg == 2)
Nebius.prices = (spots, Date())   // fresh: quote reads it, never the network
let px = { (r: String) in [(region: r, project: "project-x")] }
// A regional variant counts; a count Nebius doesn't sell, a region without a project and an Area don't.
let q1 = await Nebius.quote(gpu: "B200", count: 8, scope: .all, projects: px("me-west1"))
let q2 = await Nebius.quote(gpu: "B200", count: 4, scope: .all, projects: px("me-west1"))
let q3 = await Nebius.quote(gpu: "B300", count: 8, scope: .all, projects: px("me-west1"))
let q4 = await Nebius.quote(gpu: "B300", count: 8, scope: .us, projects: px("uk-south1"))
let q5 = await Nebius.quote(gpu: "B300", count: 1, scope: .europe, projects: px("uk-south1"))
let q6 = await Nebius.quote(gpu: "B300", count: 1, scope: .all, projects: [])
precondition(q1.count == 1 && q1[0].region == "nebius:me-west1" && q1[0].now == 24 && q1[0].avg == 16)
precondition(q2.isEmpty && q3.isEmpty && q4.isEmpty && q5.count == 1 && q6.isEmpty)
precondition(Nebius.hourly(platform: "gpu-b300-sxm", region: "nebius:uk-south1", spot: true, gpus: 8) == 7.92
             && Nebius.hourly(platform: "gpu-b300-sxm", region: "nebius:uk-south1", spot: false, gpus: 8) == nil
             && Nebius.hourly(platform: "gpu-b300-sxm", region: "uk-south1", spot: true, gpus: 8) == nil)   // a GCP region
// The listing's shape from the docs (jq paths .metadata.id, .status.state,
// .status.network_interfaces[0].public_ip_address.address) and the Instance proto.
func inst(_ state: String, _ preemptible: Any) -> [String: Any] {
    ["metadata": ["id": "computeinstance-e00abc", "name": "alice-h200-8g-a", "created_at": "2026-12-03T08:00:00Z"],
     "spec": ["resources": ["platform": "gpu-h200-sxm", "preset": "8gpu-128vcpu-1600gb"], "preemptible": preemptible],
     "status": ["state": state, "network_interfaces": [["public_ip_address": ["address": "203.0.113.7/32"]]]]]
}
let nb = Nebius.boxes(try JSONSerialization.data(withJSONObject: [
    "items": [inst("RUNNING", ["on_preemption": "STOP"]), inst("STOPPED", NSNull()), inst("RUNNING", NSNull())]]),
    project: "project-e00x", region: "eu-north1", now: parseRFC3339("2026-12-03T09:00:00Z")!)
precondition(nb.count == 2 && nb[0].region == "nebius:eu-north1" && nb[0].zone == "nebius:eu-north1" && nb[0].ip == "203.0.113.7"
             && nb[0].gpus == 8 && nb[0].accel == "H200" && nb[0].mt == "gpu-h200-sxm" && nb[0].age == 3600
             && nb[0].spot && !nb[1].spot)
let cr = Nebius.createRequest(project: "project-x", name: "alice-h200-8g-a", platform: "gpu-h200-sxm",
                              preset: "8gpu-128vcpu-1600gb", bootGB: 100, user: "alice",
                              key: "ssh-ed25519 AAAA/b+c a\"b")
let crSpec = cr["spec"] as! [String: Any]
let crDisk = (crSpec["boot_disk"] as! [String: Any])["managed_disk"] as! [String: Any]
precondition(JSONSerialization.isValidJSONObject(cr) && (crDisk["spec"] as! [String: Any])["size_gibibytes"] as? Int == 100
             && crSpec["recovery_policy"] as? String == "FAIL"
             && (crSpec["preemptible"] as? [String: String]) == ["on_preemption": "STOP"]
             && ((crSpec["network_interfaces"] as! [[String: Any]])[0]["subnet_id"] == nil))   // the region's default subnet
// The key's quote stays inside its JSON (YAML) string, and its slashes stay plain.
precondition((crSpec["cloud_init_user_data"] as! String).contains(#"ssh_authorized_keys: ["ssh-ed25519 AAAA/b+c a\"b"]"#))
let na = Nebius.sshArgv(id: "computeinstance-e00abc", ip: "203.0.113.7")!
precondition(Array(na.prefix(5)) == ["ssh", "-o", "HostKeyAlias=nebius-computeinstance-e00abc", "-o", "StrictHostKeyChecking=accept-new"]
             && na.last == "203.0.113.7" && Exec.terminalLine(na) != nil)
precondition(Nebius.sshArgv(id: "x", ip: "203.0.113.7;id") == nil && Nebius.sshArgv(id: "x;y", ip: "203.0.113.7") == nil
             && Nebius.sshArgv(id: "", ip: "1.2.3.4") == nil && Exec.terminalLine([]) == nil)
// The key create puts on the box: an id_* key with a one-line .pub, else gcloud's own, which ssh is told to
// use (it tries only the id_* keys unasked). Another name (a signing key) or a .pub of two lines is no key.
// Same steps as Tauri's the_key_is_an_id_key_else_gclouds.
let keyHome = URL(fileURLWithPath: "\(DIR)/keyhome"), keyDir = "\(DIR)/keyhome/.ssh"
let putKey = { (f: String, k: String) in try! Data(k.utf8).write(to: URL(fileURLWithPath: "\(keyDir)/\(f)")) }
try FileManager.default.createDirectory(atPath: keyDir, withIntermediateDirectories: true)
putKey("signing_ed25519.pub", "ssh-ed25519 SIGN")
precondition(Nebius.sshKey(home: keyHome) == nil
             && Nebius.sshArgv(id: "x", ip: "203.0.113.7", home: keyHome).map { !$0.contains("-i") } == true)
putKey("google_compute_engine.pub", "ssh-rsa GCE me\n")
let gceKey = Nebius.sshKey(home: keyHome)
precondition(gceKey?.path == "\(keyDir)/google_compute_engine" && gceKey?.pub == "ssh-rsa GCE me", "\(String(describing: gceKey))")
let keyed = Nebius.sshArgv(id: "computeinstance-e00abc", ip: "203.0.113.7", home: keyHome)!
precondition(Array(keyed.suffix(3)) == ["-i", "\(keyDir)/google_compute_engine", "203.0.113.7"]
             && Exec.terminalLine(keyed) != nil, "\(keyed)")
putKey("id_rsa.pub", "ssh-rsa A\nssh-rsa B")
precondition(Nebius.sshKey(home: keyHome)?.path == "\(keyDir)/google_compute_engine", "two lines: not a key")
putKey("id_ecdsa.pub", "ecdsa-sha2-nistp256 E")
precondition(Nebius.sshKey(home: keyHome)?.pub == "ecdsa-sha2-nistp256 E"
             && !Nebius.sshArgv(id: "x", ip: "203.0.113.7", home: keyHome)!.contains("-i"), "an id_* key needs no -i")
// The CLI's stderr when signed out (0.12.316, 2026-12-09), the link cut, and with no profile yet:
// both read as the sign-in the status pill runs, word for word Tauri's SIGN_IN_NEEDED.
let nebiusSignedOut = "To complete the authentication process, open the following link in your browser: https://auth.nebius.com/oauth2/authorize?client_id=nebius-cli\nError: get auth data on the client: get from wrapped tokener: authorize: get code: context deadline exceeded\n"
precondition(Nebius.cliError(nebiusSignedOut) == Nebius.signInNeeded
             && Nebius.cliError("To configure nebius, run: $ nebius profile create\n") == Nebius.signInNeeded
             && Nebius.signInNeeded == "Nebius sign-in needed — click the status pill to sign in"
             && Nebius.cliError("  Error: not found\n") == "Error: not found" && Nebius.cliError(String(repeating: "x", count: 300)).count == 240)
// The line the pill runs in Terminal passes its allowlist from both install places (Nebius.signInCommand).
precondition(Exec.terminalLine(["/opt/homebrew/bin/nebius", "iam", "whoami"]) != nil
             && Exec.terminalLine(["/opt/a.b/.nebius/bin/nebius", "iam", "whoami"]) != nil, "sign-in line refused")
print("nebius OK (setting, counts, price series, quote, listing, create request, ssh line)")
precondition(Provisioner.modeArgs(spot: true, isCPU: false, term: "STOP", runHours: 24, localSSD: false)
             == ["--provisioning-model=SPOT", "--instance-termination-action=STOP", "--max-run-duration=24h", "--maintenance-policy=TERMINATE"])
precondition(Provisioner.modeArgs(spot: false, isCPU: true, term: "DELETE", runHours: 8, localSSD: false)
             == ["--provisioning-model=STANDARD", "--instance-termination-action=DELETE", "--max-run-duration=8h", "--maintenance-policy=MIGRATE"])
precondition(Provisioner.modeArgs(spot: false, isCPU: false, term: "DELETE", runHours: 0, localSSD: true)
             == ["--provisioning-model=STANDARD", "--maintenance-policy=TERMINATE"], "no cap adds nothing")
// GCP rejects STOP at a cap on a type with local SSDs (a3, a2-ultragpu, a4, a4x) unless they are discarded.
precondition(Provisioner.modeArgs(spot: true, isCPU: false, term: "STOP", runHours: 24, localSSD: true)
             == ["--provisioning-model=SPOT", "--instance-termination-action=STOP", "--max-run-duration=24h",
                 "--discard-local-ssds-at-termination-timestamp=true", "--maintenance-policy=TERMINATE"])
precondition(!Provisioner.modeArgs(spot: true, isCPU: false, term: "DELETE", runHours: 24, localSSD: true)
                .contains { $0.hasPrefix("--discard") } && !Provisioner.modeArgs(spot: true, isCPU: false, term: "STOP", runHours: 0, localSSD: true)
                .contains { $0.hasPrefix("--discard") }, "only STOP at a cap needs it")
precondition(Provisioner.imageArgs("projects/deeplearning-platform-release/global/images/family/common-cu124")
             == ["--image-family=common-cu124", "--image-project=deeplearning-platform-release"])
precondition(Provisioner.imageArgs("projects/my-project/global/images/my-image") == ["--image", "projects/my-project/global/images/my-image"]
             && Provisioner.imageArgs("my-image") == ["--image", "my-image"])
precondition(Provision.from(machineType: "g2-standard-48").map { $0.gpu == "L4" && $0.count == 4 } == true
             && Provision.from(machineType: "n1-standard-8") == nil, "n1-standard-8 hosts a T4 or a V100 alike")
precondition(Provision.from(machineType: "g4-standard-96").map { $0.gpu == "RTX-PRO-6000" && $0.count == 2 } == true
             && Provision.gpu("RTX-PRO-6000")!.vramGB == 96 && Config.display["g4-standard-192"]?.gpus == 4
             && Provision.gpu("GB200")!.vramGB == 186 && Provision.gpu("T4")!.counts == [1, 2, 4])
// A type this build doesn't list is no type at all: a saved request must fail, never buy a stand-in.
precondition(Provision.gpu("CPU e2-standard-8") == nil)
// The advice API answers only spot: on-demand goes by price, as an n1 host's GPUs always did. Tauri pins the same.
precondition(Provisioner.obtainable(nil, mt: "a3-highgpu-8g", spot: false) && !Provisioner.obtainable(nil, mt: "a3-highgpu-8g", spot: true)
             && Provisioner.obtainable(nil, mt: "n1-standard-8", spot: true) && !Provisioner.obtainable(0, mt: "a3-highgpu-8g", spot: true))
// Every name a create sends is one GCE takes, and a swap's never matches the box it replaces. Tauri's machine_names_are_gce_names.
precondition(MeterModel.machineName(id: "alicé", gpu: "H100", count: 8, suffix: "run.") == "alic-h100-8g-run"
             && MeterModel.machineName(id: "42bob", gpu: "CPU n2-standard", count: 8, suffix: "x") == "g42bob-cpu-n2-standard-8c-x"
             && MeterModel.machineName(id: String(repeating: "a", count: 70), gpu: "H100", count: 8, suffix: "x").count <= 63)
precondition(MeterModel.machineName(id: "alice", gpu: "H100", count: 8, suffix: "swap-us-central1")
             != MeterModel.machineName(id: "alice", gpu: "H100", count: 8, suffix: "swap-us-east4"))
precondition(gceChars(" Alice.Smith ") == "alice-smith"
             && MeterModel.machineName(id: gceChars("Alice.Smith"), gpu: "H100", count: 8, suffix: "x").contains("alice-smith"))
// A user with digits is a user, not a GPU shape; a short SkyPilot hash is still noise. Tauri's user_of_cases.
precondition(userOf("bob2-h100-8g-train") == "bob2" && userOf("sky-3f9a-alice-head") == "alice"
             && userOf("alice-h100-8g-run") == "alice" && userOf("sky-h100x8-abc123def456-worker") == "sky")
// Each project once; a manual price drops only its own bad entry; a pasted key is no path. Tauri pins the same.
SettingsFile.shared.merge(["projectIDs": "a, b a",
                           "priceOverridesSpot": ["us-central1": ["a3-highgpu-8g": 12.5, "a2-highgpu-1g": "3.1"]]])
precondition(Settings.projectIDs == ["a", "b"] && Settings.priceOverride(mt: "a3-highgpu-8g", region: "us-central1", spot: true) == 12.5
             && Settings.priceOverride(mt: "a2-highgpu-1g", region: "us-central1", spot: true) == nil)
SettingsFile.shared.merge(["projectIDs": "a,\u{a0}b\r\nc"])   // a pasted no-break space, a CRLF hand-edit
precondition(Settings.projectIDs == ["a", "b", "c"], "\(Settings.projectIDs)")
SettingsFile.shared.merge(["projectIDs": "", "priceOverridesSpot": [String: Any]()])
// A pasted key is dropped from any field (Save, Load…); a "{" start and >1 KB only from saKeyPath.
let pem = "-----BEGIN " + "PRIVATE KEY-----"   // split, so secret scanners don't flag the fixture
precondition(Settings.holdsKey("saKeyPath", #" {"type": "service_account""#) && Settings.holdsKey("saKeyPath", #"x "private_key": y"#)
             && Settings.holdsKey("saKeyPath", pem + "MIIE")
             && Settings.holdsKey("saKeyPath", String(repeating: "ewog", count: 300))
             && !Settings.holdsKey("saKeyPath", "/opt/keys/sa.json"))
precondition(Settings.holdsKey("provisionServiceAccount", #"{"private_key": "x"}"#)
             && Settings.holdsKey("provisionProfiles", [["name": "p", "serviceAccount": pem + "\nMIIE"]])
             && !Settings.holdsKey("provisionSubnet", "{region}-gpu")
             && !Settings.holdsKey("projectIDs", String(repeating: "my-project,", count: 120)))
// Open in Terminal and Sign in: each word single-quoted for Terminal's shell, so a gcloud under a folder with a
// space stays one word; a quote or ; is refused, as the line reaches AppleScript. Tauri pins the same.
precondition(Exec.terminalLine(["/opt/my sdk/bin/gcloud", "auth", "login"]) == "'/opt/my sdk/bin/gcloud' 'auth' 'login'"
             && Exec.terminalLine(["gcloud", "compute", "ssh", "a;b"]) == nil && Exec.terminalLine(["it's"]) == nil)
print("catalog OK (custom zones, live-zone limit, run-time cap, image family, L4/T4/V100)")

// The instance list follows nextPageToken to the end (500 boxes a page).
do {
    var asked: [String?] = []
    let pages = try await GCPClient.allPages { t in
        asked.append(t)
        return try JSONSerialization.data(withJSONObject: ["": ["nextPageToken": "p2"], "p2": ["nextPageToken": "p3"]][t ?? ""] ?? [:])
    }
    precondition(pages.count == 3 && asked == [nil, "p2", "p3"], "\(asked)")
    let stuck = try await GCPClient.allPages { _ in Data(#"{"nextPageToken":"same"}"#.utf8) }
    precondition(stuck.count == 2, "a repeated token must end the walk")
}
// A legacy preemptible VM is spot-priced; a box without an external IP shows its internal one. Same
// fixture as Tauri's collect_running_a3_spot.
var listed: [GCPClient.Box] = []
GCPClient.collect(try JSONSerialization.data(withJSONObject: ["items": ["zones/us-west1-a": ["instances": [[
    "name": "cpubox", "status": "RUNNING", "machineType": ".../machineTypes/n2-standard-8", "zone": ".../zones/us-west1-a",
    "id": "42", "scheduling": ["preemptible": true], "networkInterfaces": [["networkIP": "10.0.0.5"]]]]]]]),
    project: "demo-project", into: &listed)
precondition(listed.count == 1 && listed[0].spot && listed[0].ip == "10.0.0.5" && !listed[0].capped, "\(listed)")
// A box with a run-time cap reads capped (checkCheaper never swaps it: its replacement would run uncapped).
var cappedListed: [GCPClient.Box] = []
GCPClient.collect(try JSONSerialization.data(withJSONObject: ["items": ["zones/us-east4-b": ["instances": [
    ["name": "a", "status": "RUNNING", "machineType": ".../machineTypes/a3-highgpu-8g", "zone": ".../zones/us-east4-b", "id": "7",
     "scheduling": ["provisioningModel": "SPOT", "maxRunDuration": ["seconds": "86400"]]],
    ["name": "b", "status": "RUNNING", "machineType": ".../machineTypes/a3-highgpu-8g", "zone": ".../zones/us-east4-b", "id": "8",
     "scheduling": ["provisioningModel": "SPOT", "terminationTime": "2026-12-10T10:00:00Z"]]]]]]),
    project: "demo-project", into: &cappedListed)
precondition(cappedListed.count == 2 && cappedListed.allSatisfy(\.capped), "\(cappedListed)")
// Zones offering a type, from an aggregated list's item keys (an acceleratorTypes entry's own zone is a URL;
// a zone without the type comes back empty or with a warning).
let zonePage = try JSONSerialization.data(withJSONObject: ["items": [
    "zones/us-central1-a": ["acceleratorTypes": [["zone": "https://www.googleapis.com/compute/v1/projects/p/zones/us-central1-a"]]],
    "zones/us-east4-b": ["acceleratorTypes": [["zone": "us-east4-b"]]],
    "zones/europe-west4-a": [String: Any](), "zones/asia-east1-a": ["warning": ["code": "NO_RESULTS_ON_PAGE"]]]])
precondition(GCPClient.offeredZones([zonePage], collection: "acceleratorTypes") == ["us-central1-a", "us-east4-b"])
print("listing OK (every page of the aggregated instance list; zones offering a type)")

// Spend history: torn-down CPU-only and n1+attached-GPU boxes and a running g2 box count once the
// catalogs price them; a box neither priced nor GPU stays out. Same fixture as Tauri's
// priced_cpu_and_attached_gpu_boxes_count.
let spendNow = Date()
func ev(_ name: String, _ insert: Bool, _ h: Double, _ mt: String, _ accel: String, _ gpus: Int) -> AuditEvent {
    AuditEvent(name: name, insert: insert, time: spendNow.addingTimeInterval(-h * 3600), mt: mt,
               region: "us-central1", spot: false, accel: accel, gpus: gpus, zone: "us-central1-a")
}
let spendEvents = [ev("bob-t4", true, 3, "n1-standard-8", "T4", 1), ev("bob-t4", false, 2, "", "", 0),
                   ev("bob-cpu", true, 3, "n2-standard-8", "", 0), ev("bob-cpu", false, 1, "", "", 0),
                   ev("bob-odd", true, 3, "x9-custom-4", "", 0), ev("bob-odd", false, 1, "", "", 0)]
let carolL4 = GCPClient.Box(id: "c", name: "carol-l4", mt: "g2-standard-4", region: "us-central1", zone: "us-central1-a",
                            spot: false, gpus: 1, project: "demo-project", ip: "", age: 3600, accel: "L4")
let spendRate: (String, String, Bool, (name: String, count: Int)) -> Double = { mt, _, _, a in
    switch (mt, a.name, a.count) {
    case ("n1-standard-8", "T4", 1): return 0.73   // an n1 host prices only together with its GPU
    case ("n2-standard-8", _, _): return 0.39
    case ("g2-standard-4", _, _): return 0.71
    default: return 0
    }
}
let spend = GCPClient.windowedCost(events: spendEvents, all: [carolL4], prefix: "", now: spendNow, priced: true,
                                   gpuOnly: false, rate: spendRate)
precondition(abs(spend.day - (0.73 + 2 * 0.39 + 0.71)) < 1e-6, "day = \(spend.day)")
precondition(spend.costIntervals.count == 3 && spend.costIntervals.reduce(0) { $0 + $1.gpus } == 2,
             "T4 + L4 GPUs; the CPU box has none; the unpriced non-GPU box is left out")
precondition(spend.spendBoard[.week]?.map(\.user) == ["bob", "carol"])
// gpuOnly: CPU-only boxes leave the windows and the board, torn down (bob-cpu) or running (carol-cpu,
// whose audit insert must not then read as a dead box billed until now). Tauri pins the same.
let carolCPU = GCPClient.Box(id: "d", name: "carol-cpu", mt: "n2-standard-8", region: "us-central1", zone: "us-central1-a",
                             spot: false, gpus: 0, project: "demo-project", ip: "", age: 3600, accel: "")
let gpuOnlySpend = GCPClient.windowedCost(events: spendEvents + [ev("carol-cpu", true, 5, "n2-standard-8", "", 0)],
                                          all: [carolL4, carolCPU], prefix: "", now: spendNow, priced: true,
                                          gpuOnly: true, rate: spendRate)
precondition(abs(gpuOnlySpend.day - (0.73 + 0.71)) < 1e-6 && gpuOnlySpend.spendBoard[.week]?.map(\.user) == ["bob", "carol"],
             "gpuOnly day = \(gpuOnlySpend.day)")
// Two boxes of one name in two zones (a spot and an on-demand request may share it) are two boxes: spot
// $10/hr for 2h, on-demand $30/hr for 3h. Same fixture as Tauri's same_name_in_two_zones.
func twin(_ insert: Bool, _ h: Double, _ zone: String, _ spot: Bool) -> AuditEvent {
    AuditEvent(name: "alice-h100-8g-box", insert: insert, time: spendNow.addingTimeInterval(-h * 3600),
               mt: insert ? "a3-highgpu-8g" : "", region: "us-central1", spot: spot, gpus: insert ? 8 : 0, zone: zone)
}
let twins = GCPClient.windowedCost(events: [twin(true, 5, "us-central1-a", true), twin(false, 3, "us-central1-a", false),
                                            twin(true, 4, "us-central1-b", false), twin(false, 1, "us-central1-b", false)],
                                   all: [], prefix: "", now: spendNow, priced: true, gpuOnly: false) { _, _, spot, _ in spot ? 10 : 30 }
precondition(abs(twins.day - 110) < 1e-6, "twins day = \(twins.day)")
// …and so is one name in one zone of two projects: dev 5h→3h ago, prod 4h→1h ago, $10/hr. Their events must
// not interleave in one walk (prod's whole run would vanish). Tauri pins the same.
func inProject(_ project: String, _ insert: Bool, _ h: Double) -> AuditEvent {
    AuditEvent(name: "alice-h100-8g-box", insert: insert, time: spendNow.addingTimeInterval(-h * 3600),
               mt: insert ? "a3-highgpu-8g" : "", region: "us-central1", spot: false, gpus: insert ? 8 : 0,
               zone: "us-central1-a", project: project)
}
let twoProjects = GCPClient.windowedCost(events: [inProject("dev", true, 5), inProject("prod", true, 4),
                                                  inProject("dev", false, 3), inProject("prod", false, 1)],
                                         all: [], prefix: "", now: spendNow, priced: true, gpuOnly: false) { _, _, _, _ in 10 }
precondition(abs(twoProjects.day - 50) < 1e-6, "two projects day = \(twoProjects.day)")
// A failed create (a zone out of capacity) logs its request first and a status last: the last ends
// what the first opened, instead of billing the box until now. Same fixture as Tauri's.
func auditEntry(_ status: [String: Any]?) -> [String: Any] {
    var pp: [String: Any] = ["methodName": "v1.compute.instances.insert",
                             "resourceName": "projects/p/zones/us-central1-a/instances/bob-a3",
                             "request": ["machineType": "zones/us-central1-a/machineTypes/a3-highgpu-8g"]]
    pp["status"] = status
    return ["timestamp": "2026-09-30T10:00:00Z", "protoPayload": pp]
}
precondition(Audit.parse(auditEntry(nil))?.insert == true && Audit.parse(auditEntry(nil))?.project == "p"
             && Audit.parse(auditEntry(["code": 8, "message": "ZONE_RESOURCE_POOL_EXHAUSTED"]))?.insert == false,
             "a failed insert must close, not open")
let restart = Audit.parse(["timestamp": "2026-09-30T10:00:00Z", "protoPayload": ["methodName": "v1.compute.instances.start",
                           "resourceName": "projects/p/zones/us-central1-a/instances/bob-a3"]])
precondition(restart?.insert == true && restart?.mt == "", "a restart reopens, at the box's last rate")
precondition(Audit.parse(["timestamp": "2026-09-30T10:00:00Z", "protoPayload": ["methodName": "v1.compute.instances.deleteAccessConfig",
                          "resourceName": "projects/p/zones/us-central1-a/instances/bob-a3"]]) == nil,
             "removing a box's external IP is no end, though the substring filter brings it in")
// Stopped (STOP termination / Run-for cap), started again, then deleted: both runs count, the second at
// the first's rate (a start's entry has no machine type). Same fixture as Tauri's windowed_cost_audit_interval.
let runs = [ev("bob-a3", true, 5, "a3-highgpu-8g", "", 8), ev("bob-a3", false, 4, "", "", 0),
            ev("bob-a3", true, 3, "", "", 0), ev("bob-a3", false, 2, "", "", 0)]
let restarted = GCPClient.windowedCost(events: runs, all: [], prefix: "", now: spendNow, priced: true, gpuOnly: false) { _, _, _, _ in 10 }
precondition(abs(restarted.day - 20) < 1e-6 && restarted.costIntervals.map(\.gpus) == [8, 8], "day = \(restarted.day)")
// A TERMINATE-policy GPU box stopped for host maintenance, restarted by GCP, then deleted: only its two
// running hours bill. Same fixture as Tauri's host_maintenance_stop_and_restart.
func maint(_ m: String, _ h: Double) -> AuditEvent {
    var pp: [String: Any] = ["methodName": "v1.compute.instances." + m,
                             "resourceName": "projects/p/zones/us-central1-a/instances/bob-a3"]
    if m == "insert" {
        pp["request"] = ["machineType": "zones/us-central1-a/machineTypes/a3-highgpu-8g", "scheduling": ["preemptible": true]]
    }
    return Audit.parse(["timestamp": iso8601.string(from: spendNow.addingTimeInterval(-h * 3600)), "protoPayload": pp])!
}
let maintEvents = [maint("insert", 5), maint("terminateOnHostMaintenance", 4), maint("automaticRestart", 3), maint("delete", 2)]
let maintained = GCPClient.windowedCost(events: maintEvents, all: [], prefix: "", now: spendNow, priced: true, gpuOnly: false) { _, _, _, _ in 10 }
precondition(maintEvents[0].spot && abs(maintained.day - 20) < 1e-6, "a preemptible insert is spot; day = \(maintained.day)")
// GCP writes timestamps with and without fractional seconds; both must parse (a plain parser drops the first).
precondition(parseRFC3339("2026-09-30T10:00:00.123Z") != nil && parseRFC3339("2026-09-30T10:00:00Z") != nil)
print("spend OK (CPU-only, n1+T4 and g2 boxes count in the windows and the leaderboard; a failed create is not spend)")
// The usage plot, 200 one-hour steps from the epoch: a box over half of step 5 reads half its rate there, and one
// running until now holds the last step to the right edge. Same fixture as Tauri's selfcheck.mjs.
let plotNow = Date(timeIntervalSince1970: 720_000), at = { Date(timeIntervalSince1970: $0) }
let plot = usageSeries([CostInterval(start: at(18_000), end: at(19_800), rate: 2, gpus: 1),
                        CostInterval(start: at(718_200), end: plotNow, rate: 3, gpus: 1)], hours: 200, gpus: false, now: plotNow)
precondition(plot.map(\.v) == (0...200).map { $0 == 5 ? 1 : $0 >= 199 ? 1.5 : 0 } && plot.last?.t == plotNow,
             "each step is its bucket's mean, and the last holds until now: \(plot.map(\.v))")
print("usage plot OK (bucket means; the last step holds until now)")

// The CUD advisor over the same runs as the windows. A steady on-demand 8×H100 commits its floor; full-window
// spot boxes read "don't commit", priced or not. Same fixture as Tauri's steady_on_demand_recommends_cud.
func runningBox(_ name: String, _ mt: String, _ region: String, _ spot: Bool) -> GCPClient.Box {
    GCPClient.Box(id: name, name: name, mt: mt, region: region, zone: region + "-a", spot: spot, gpus: 8,
                  project: "demo-project", ip: "", age: 60 * 86_400, accel: "")
}
let odRate: (String, String, (name: String, count: Int)) -> Double = { mt, _, _ in
    mt == "a3-highgpu-8g" ? 80 : mt == "a2-highgpu-8g" ? 40 : 0   // whole node; 0 = unpriced
}
let report = GCPClient.advise(events: [], running: [runningBox("trainer-h100", "a3-highgpu-8g", "us-central1", false),
                                                    runningBox("burst-a100", "a2-highgpu-8g", "europe-west4", true),
                                                    runningBox("burst-a100-80", "a2-ultragpu-8g", "us-east5", true)],
                              lookbackDays: 60, floorPct: 7, now: spendNow, rate: odRate)
let top = report.recs[0]
precondition(top.recommend == "Resource CUD 1yr" && top.gpu == "H100" && top.region == "us-central1" && top.confidence == "high"
             && top.onDemandFloorGPUs == 8 && abs(top.monthlySavings - 21608) < 1e-6
             && abs(top.worstCaseLiability - 8 * 10 * 0.63 * 730 * 12) < 1e-3, "\(top)")
precondition(report.recs.contains { $0.gpu == "A100" && $0.region == "europe-west4" && $0.recommend == "none" && $0.confidence == "—" }
             && report.recs.contains { $0.gpu == "A100-80GB" && $0.recommend == "none" } && report.caveats.count == 3)
precondition(report.recs.map(\.gpu) == ["H100", "A100", "A100-80GB"], "equal savings list by (GPU, region), as Tauri")
// A box stopped by GCP for host maintenance and restarted (its start names no machine type) keeps its floor:
// the restart resumes its run, as in the windows, instead of dropping the advisor's every later hour.
let restartedOD = [ev("carol-h100", true, 1440, "a3-highgpu-8g", "", 8), ev("carol-h100", false, 720, "", "", 0),
                   ev("carol-h100", true, 719, "", "", 0), ev("carol-h100", false, 1, "", "", 0)]
let carolReport = GCPClient.advise(events: restartedOD, running: [], lookbackDays: 60, floorPct: 7, now: spendNow, rate: odRate)
precondition(carolReport.recs.first.map { $0.gpu == "H100" && $0.onDemandFloorGPUs == 8 } == true, "\(carolReport.recs)")
print("advisor OK (steady on-demand commits its floor; spot reads don't-commit; a restart keeps the run)")

// One project failing (403 / 404 / API disabled) must not blank the others; every project failing is
// an outage that still carries the code for the auth retry. Same fixture as Tauri's.
let gone: Result<Int, Error> = .failure(AppError("HTTP 404: The resource 'projects/gone' was not found"))
let merged = try GCPClient.mergeProjects([("good", .success(2)), ("gone", gone)])
precondition(merged.ok.map { $0.0 } == ["good"]
             && merged.errors == ["project gone: HTTP 404: The resource 'projects/gone' was not found"])
do {
    _ = try GCPClient.mergeProjects([("p", Result<Int, Error>.failure(AppError("HTTP 403: denied")))])
    preconditionFailure("every project failing must throw")
} catch { precondition(error.localizedDescription == "project p: HTTP 403: denied") }
let emptyProject = try GCPClient.mergeProjects([("empty", Result<Int, Error>.success(0))])
precondition(emptyProject.errors.isEmpty && GCPClient.noProjects.hasPrefix("no projects set"))
print("projects OK (a failing project is named, the others still list)")

// The probe cache must keep a reading on screen LONGER than a re-probe takes (the longest refresh option,
// 60 s, + the probe's kill timeout), or the util cell blanks out while the replacement is in flight.
precondition(MeterModel.probeKeep >= MeterModel.probeTTL + 60 + GPUProbe.timeout, "probe TTLs would blink the util cell")
// One probe's output: nvidia-smi's CSV (MiB), then the box's MEM / DISK / LOAD lines. Tauri's parses_gpu_and_sys.
let probe = GPUProbe.parse("0, 100, 40960, 81920, 350, 65\n===SYS===\nMEM 12.0 64.0\nDISK 40 200\nLOAD 2.0 8")
precondition(probe.gpus.count == 1 && probe.gpus[0].util == 100 && probe.gpus[0].memGB == 40 && probe.gpus[0].memTotalGB == 80
             && probe.gpus[0].powerW == 350 && probe.gpus[0].tempC == 65, "\(probe.gpus)")
precondition(probe.sys?.cpuPct == 25 && probe.sys?.load1 == 2 && probe.sys?.cores == 8 && probe.sys?.memUsedGB == 12
             && probe.sys?.memTotalGB == 64 && probe.sys?.diskUsedGB == 40 && probe.sys?.diskTotalGB == 200)
precondition(GPUProbe.parse("Unable to determine the device handle for GPU0: 0000:04:00.0: Unknown Error\nNo devices were found\n===SYS===\nLOAD 0.1 8").gpuError
             == "No devices were found", "a box whose GPUs fell off the bus must say so")
precondition(GPUProbe.parse("0, 100, 40960, 81920, 350, 65\n===SYS===\nLOAD 2.0 8").gpuError == nil
             && GPUProbe.parse("No devices were found").gpuError == nil, "no GPU error when healthy, or when SSH itself failed")
// A box's GPUs reduced to one %. Tauri's reduce_average_and_max.
let threeGPUs = [10.0, 20, 60].map { GPUStat(id: 0, util: $0) }
precondition(UtilStat.average.reduce(threeGPUs) == 30 && UtilStat.median.reduce(threeGPUs) == 20
             && UtilStat.min.reduce(threeGPUs) == 10 && UtilStat.max.reduce(threeGPUs) == 60 && UtilStat.average.reduce([]) == nil)
// Monitoring's newest point per series: a stale one (older than freshnessWindow) reads nil, never as live,
// and an int64Value (a string) counts. Tauri pins the same.
func monSeries(_ secsAgo: Double, _ value: [String: Any]) -> [String: Any] {
    ["metric": ["labels": ["gpu_uuid": "u0"]], "resource": ["labels": ["instance_id": "42"]],
     "points": [["interval": ["endTime": iso8601.string(from: spendNow.addingTimeInterval(-secsAgo))], "value": value]]]
}
let monPoints = Monitoring.points([monSeries(60, ["doubleValue": 55.0]), monSeries(360, ["doubleValue": 99.0]),
                                   monSeries(60, ["int64Value": "7"])], now: spendNow)
precondition(monPoints.map(\.value) == [55, nil, 7] && monPoints[0].instance == "42" && monPoints[0].uuid == "u0", "\(monPoints)")

// Every plot metric must be either a real Monitoring metric type or flagged localOnly; a new
// metric that forgets the flag would be queried against the Monitoring API and plot nothing.
precondition(PlotMetric.allCases.filter { !$0.localOnly }.map(\.rawValue)
             == ["sm_utilization", "power_consumption", "temperature"],
             "a metric with no Monitoring series would be sent to GCP")

// A window opens at its content size: floor a view whose data hasn't loaded yet, clamp a tall
// one to the screen, so neither opens as a sliver nor off-screen.
precondition(MeterLayout.fitted(content: CGSize(width: 440, height: 47),
                                screen: CGSize(width: 1920, height: 967)).height == 200)
precondition(MeterLayout.fitted(content: CGSize(width: 480, height: 4000),
                                screen: CGSize(width: 1920, height: 967)).height == 907)

// A widget off its screen comes back onto it, moved as little as it takes (AppKit y is the bottom
// edge): the 1920x1080 pt screen's visible frame is (0, 86, 1920, 964) under a menu bar and a Dock.
do {
    let vf = CGRect(x: 0, y: 86, width: 1920, height: 964), right = CGRect(x: 1920, y: 0, width: 1280, height: 800)
    // 110 pt above the top (as the Tauri widget was on 2026-12-10): only y moves, to the top edge.
    precondition(MeterLayout.onScreen(CGRect(x: 1228, y: 994, width: 530, height: 196), areas: [vf]) == CGPoint(x: 1228, y: 854))
    precondition(MeterLayout.onScreen(CGRect(x: 100, y: 300, width: 530, height: 196), areas: [vf]) == CGPoint(x: 100, y: 300))
    precondition(MeterLayout.onScreen(CGRect(x: 1700, y: 20, width: 530, height: 196), areas: [vf]) == CGPoint(x: 1390, y: 86))
    precondition(MeterLayout.onScreen(CGRect(x: 4000, y: 300, width: 530, height: 196), areas: [vf]) == nil)   // top-right
    precondition(MeterLayout.onScreen(CGRect(x: 100, y: 0, width: 530, height: 1200), areas: [vf]) == CGPoint(x: 100, y: -150))
    precondition(MeterLayout.onScreen(CGRect(x: 1750, y: 300, width: 530, height: 196), areas: [vf, right]) == CGPoint(x: 1920, y: 300))
}

// Banner expiry: in-progress messages wait for their outcome, one-off results go away, and the
// sign-in hint outlasts the browser round-trip.
precondition(MeterModel.provisionTTL("closing alice-h200-8g…") == nil)
precondition(MeterModel.provisionTTL("") == nil)
precondition(MeterModel.provisionTTL("closed alice-h200-8g") == 10)
precondition(MeterModel.provisionTTL(MeterModel.signInHint) == 120)

// The stopped-box case: a preempted box is TERMINATED, not deleted, so its boot disk stays ATTACHED and
// bills per GB-month. Attachment alone must not count as "in use", nor a same-named box running in another
// zone (names are per zone). Same fixture as Tauri's a_stopped_boxs_disk_is_idle_but_a_running_ones_is_not.
let zoneURL = "https://www.googleapis.com/compute/v1/projects/p/zones/"
let diskJSON: [[String: Any]] = [
    ["name": "alice-h100-8g-train", "sizeGb": "700",
     "zone": zoneURL + "us-east4-a", "type": zoneURL + "us-east4-a/diskTypes/pd-ssd",
     "users": [zoneURL + "us-east4-a/instances/alice-h100-8g-train"],
     "creationTimestamp": "2026-07-20T06:02:00.000-07:00"],
    ["name": "alice-live", "sizeGb": "100",
     "zone": zoneURL + "us-central1-a", "type": zoneURL + "us-central1-a/diskTypes/pd-balanced",
     "users": [zoneURL + "us-central1-a/instances/alice-live"],
     "creationTimestamp": "2026-09-01T00:00:00.000-07:00"],
    ["name": "orphan", "sizeGb": "10",
     "zone": zoneURL + "us-central1-a", "type": zoneURL + "us-central1-a/diskTypes/pd-standard",
     "creationTimestamp": "2026-09-01T00:00:00.000-07:00"],
    ["name": "alice-live-stopped", "sizeGb": "50",
     "zone": zoneURL + "us-east4-b", "type": zoneURL + "us-east4-b/diskTypes/pd-standard",
     "users": [zoneURL + "us-east4-b/instances/alice-live"],
     "creationTimestamp": "2026-09-01T00:00:00.000-07:00"],
]
let diskNow = ISO8601DateFormatter().date(from: "2026-09-14T13:02:00Z")!
let idle = GCPClient.idleFrom(diskJSON, running: ["us-central1-a/alice-live"], now: diskNow)
precondition(idle.map(\.name) == ["alice-h100-8g-train", "orphan", "alice-live-stopped"],
             "a stopped box's attached disk is idle; a running box's is not")
precondition(idle[0].sizeGB == 700 && idle[0].diskType == "pd-ssd" && idle[0].zone == "us-east4-a")
precondition(idle[0].attachedTo == "alice-h100-8g-train")
precondition(Int(idle[0].ageDays.rounded()) == 56)
print("idle disks OK (stopped box's disk still bills; running box's is not flagged)")

// One instance, one box. A project entered under its id and its number lists its boxes twice, and the
// widget died on the spot (detectEvents keys a Dictionary by row id) while the windows billed it twice.
// Same fixture as Tauri's a_box_listed_twice_counts_once.
func dupBox(_ id: String, _ project: String) -> GCPClient.Box {
    GCPClient.Box(id: id, name: id, mt: "a3-highgpu-1g", region: "us-east4", zone: "us-east4-a", spot: true, gpus: 1,
                  project: project, ip: "", age: 60, accel: "")
}
let deduped = GCPClient.dedupe([dupBox("b1", "p"), dupBox("b2", "p"), dupBox("b1", "123")])
precondition(deduped.map(\.id) == ["b1", "b2"], "a box listed twice must count once")
print("dedupe OK (a box listed twice counts once)")
// A FLEX_START box is DWS, which has no rate here: the catalog read it as spot list, which is not what
// DWS bills, so it shows no price. Same rule as Tauri's a_dws_box_has_no_price.
var dwsBox = dupBox("w", "p"); dwsBox.dws = true
precondition(GCPClient.priced(dwsBox) { (47.87, false) } == (0, true), "a DWS box has no price, never spot list")
precondition(GCPClient.priced(dupBox("s", "p")) { (47.87, false) } == (47.87, false), "a spot box keeps the catalog's price")

// The hardware-utilization alert. "Both" fires only when GPU AND CPU are low, so a box busy on
// CPU is not called waste; a reading the box never reports abstains instead of silencing the
// alert (CPU comes from the SSH probe, which many boxes never answer).
// A FLEX_START box is DWS: billed as spot, shown as DWS, and never swapped (checkCheaper skips dws rows).
var dwsRow = Row(id: "d", name: "alice-h100-8g", label: "8×H100", region: "us-central1", spot: true, hr: 22.6, gpus: 8)
precondition(dwsRow.prov == "spot")
dwsRow.dws = true
precondition(dwsRow.prov == "dws" && dwsRow.spot)

// The ready banner names the hardware: GPU label without " od", else cores from the machine type.
// A banner breaks only at spaces, so a word (a box name) is never split, and a short alert is one line.
let longAlert = "train-run-a1b2c3d4-h100-mega-8g-0001-box7 (8×H100-MEGA): " + Array(repeating: "hardware util GPU 3%", count: 12).joined(separator: " ")
let toastLines = ToastView(text: longAlert).lines
precondition(toastLines.count > 1 && toastLines.joined(separator: " ") == longAlert, "lines break only at spaces")
precondition(toastLines[0].hasPrefix("train-run-a1b2c3d4-h100-mega-8g-0001-box7 "), "the box name stays whole")
precondition(ToastView(text: "data-prep-n2-highmem-32 (32 cores CPU): hardware util CPU 11% (< 30%) for 5 min").lines.count == 1)
// A banner too wide for one line takes the fewest lines its cap allows (907 pt: 60% of a 1512 pt screen),
// as even as the spaces let them be: no other split at a space has a narrower widest line. The swap
// banner was one full line over two words.
let swapText = "Swap: carol-h100x8-a (8×H100) → us-west2 (save $17.14/hr). Creating the cheaper box; the pricier one is deleted once it's up."
let swapLines = ToastView.balanced(swapText, cap: 907), swapWords = swapText.components(separatedBy: " ")
let bestSplit = (1..<swapWords.count).map { k in
    max(ToastView.width(swapWords[..<k].joined(separator: " ")), ToastView.width(swapWords[k...].joined(separator: " ")))
}.min()!
precondition(ToastView.width(swapText) > 907 && swapLines.count == 2 && swapLines.joined(separator: " ") == swapText
             && swapLines.map(ToastView.width).max()! == bestSplit, "two lines as even as the spaces allow: \(swapLines)")
precondition(ToastView.balanced("carol-h100x8-a (8×H100) is ready", cap: 907) == ["carol-h100x8-a (8×H100) is ready"], "fits: one line")
precondition(ToastView.balanced(longAlert, cap: 560).count == ToastView.wrap(longAlert, 560).count, "the fewest lines the cap allows")

func hwRow(_ label: String, _ mt: String, _ gpus: Int) -> Row {
    Row(id: "h", name: "h", label: label, machineType: mt, region: "us-central1", spot: true, hr: 1, gpus: gpus)
}
precondition(hwRow("8×H200", "a3-ultragpu-8g", 8).hardware == "8×H200")
precondition(hwRow("8×H100 od", "a3-highgpu-8g", 8).hardware == "8×H100")
precondition(hwRow("CPU", "n2-highmem-64", 0).hardware == "64 cores CPU")
precondition(hwRow("CPU", "n2-custom-8-32768", 0).hardware == "8 cores CPU")
precondition(hwRow("CPU", "e2-medium", 0).hardware == "CPU")
precondition(hwRow("CPU", "", 0).hardware == "CPU")
precondition(hwRow("8×H100-MEGA", "a3-megagpu-8g", 8).tag == "h (8×H100-MEGA)", "every banner names a box this way")

func utilRow(_ gpu: Double?, _ cpu: Double?) -> Row {
    Row(id: "x", name: "x", label: "1xH100", region: "us-east4", spot: true, hr: 5.5928, gpus: 1,
        gpuStats: gpu.map { [GPUStat(id: 0, util: $0)] } ?? [], cpuPct: cpu)
}
func low(_ gpu: Double?, _ cpu: Double?, _ src: UtilSources) -> Bool? {
    MeterModel.isLow(utilRow(gpu, cpu), stat: .average, sources: src, threshold: 30)
}
precondition(low(0, 90, .both) == false, "a busy CPU keeps an idle GPU quiet")
precondition(low(0, 3, .both) == true, "both idle fires")
precondition(low(0, nil, .both) == true, "a source with no reading abstains")
precondition(low(nil, nil, .both) == nil, "no telemetry is not idle")
precondition(low(0, 90, .gpu) == true && low(0, 90, .cpu) == false, "one source judges alone")
precondition(MeterModel.utilText(utilRow(0, 3), stat: .average, sources: .both) == "GPU 0%, CPU 3%")
print("hardware alert OK (Both = GPU AND CPU low; a missing reading abstains)")

// Menu-bar mode. The gradient is the one the util cells use, pinned to Tauri's utilColor stops.
func rgb255(_ u: Double) -> [Int] { let c = MeterModel.utilRGB(u); return [c.r, c.g, c.b].map { Int(($0 * 255).rounded()) } }
precondition(rgb255(0) == [232, 115, 92] && rgb255(50) == [245, 184, 61] && rgb255(100) == [61, 207, 143],
             "the util gradient drifted from Tauri's stops")
let icon0 = MeterModel.utilRGB(0, red: MeterModel.iconRed)
precondition([icon0.r, icon0.g, icon0.b].map { Int(($0 * 255).rounded()) } == [215, 0, 21],
             "the icon's red drifted from tray.rs util_rgb")
let chip = MeterModel.chip
precondition([chip.side, chip.corner, chip.frame, Double(chip.pins), chip.gap, chip.pinLen, chip.pinW, chip.die, chip.dieCorner]
             == [7.4, 1.2, 1.3, 3, 2.1, 1.9, 1.1, 2.6, 0.4], "the icon's chip drifted from tray.rs CHIP")
// The hover text — the SAME fixture as the Tauri tray test, so both apps print the same lines. A GPU
// box reads its mean GPU util, a CPU-only box its CPU, and a box with neither is skipped from the avg.
var traySnap = Snapshot()
traySnap.rows = [
    Row(id: "a", name: "alice-h100-8g", label: "8×H100", region: "us-east4", spot: true, hr: 47.0232, gpus: 8,
        gpuStats: [GPUStat(id: 0, util: 60), GPUStat(id: 1, util: 62)], cpuPct: 30),
    Row(id: "b", name: "alice-e2-standard-8", label: "CPU", region: "us-central1", spot: false, hr: 0.268, gpus: 0,
        cpuPct: 12),
    Row(id: "c", name: "x-a100", label: "1×A100", region: "us-central1", spot: true, hr: 3.0, gpus: 1),
]
traySnap.hr = 50.29
precondition(MeterModel.trayUtil(traySnap.rows) == 36.5, "U = mean(61, 12)")
// A GPU box counts its GPUs only: its CPU never stands in, not even when the GPUs report nothing.
var gpuNoStats = traySnap.rows[2]; gpuNoStats.cpuPct = 40
precondition(MeterModel.boxUtil(traySnap.rows[0]) == 61 && MeterModel.boxUtil(gpuNoStats) == nil, "GPU box: GPU util, not CPU")
let trayWant = """
GCPilot · 3 boxes · avg 37% · $50.29/hr
alice-h100-8g · 8×H100 · spot · GPU 61% · $47.02/hr
alice-e2-standard-8 · CPU · on-demand · CPU 12% · $0.27/hr
x-a100 · 1×A100 · spot · util — · $3.00/hr
"""
precondition(MeterModel.trayTip(traySnap) == trayWant, "tray tip:\n\(MeterModel.trayTip(traySnap))")
precondition(MeterModel.trayTip(Snapshot(error: "HTTP 504")) == "GCPilot · OFFLINE — HTTP 504")
precondition(MeterModel.trayTip(Snapshot()) == "GCPilot · no boxes running" && MeterModel.trayUtil([]) == nil)
// One box is one project/zone/name: a twin of one name in another zone or project is another box, for the
// "closing…" mark, the detail popover's live row and the network rate. Tauri pins the same.
let twinA = Row(id: "1", name: "alice-h100-8g-x", label: "8×H100", region: "us-central1", spot: true, hr: 1, gpus: 8,
                project: "p", zone: "us-central1-a")
let twinB = Row(id: "2", name: twinA.name, label: "8×H100", region: "us-east4", spot: true, hr: 2, gpus: 8,
                project: "p", zone: "us-east4-b")
precondition(twinA.closeKey == "p/us-central1-a/alice-h100-8g-x" && twinA.closeKey != twinB.closeKey)
precondition(twinA.live(in: [twinB, twinA]).id == "1" && twinB.live(in: [twinA, twinB]).id == "2"
             && twinB.live(in: [twinA]).id == "2", "each twin finds its own row, else keeps itself")
// Network: the newest fresh 1-min rate per instance id (series grouped by resource.label.instance_id), a stale
// series dropped; netText shows only the directions at or above netBusyBps, and the tray tip carries it on
// the box's line. Tauri's net_rates_keep_fresh_drop_stale.
let netNow = Date(), netIso = ISO8601DateFormatter()
let netJSON = Data(("{\"timeSeries\":[{\"resource\":{\"labels\":{\"instance_id\":\"111\"}},\"points\":[{\"interval\":{\"endTime\":\""
    + netIso.string(from: netNow.addingTimeInterval(-150)) + "\"},\"value\":{\"doubleValue\":85200000}}]},"
    + "{\"resource\":{\"labels\":{\"instance_id\":\"222\"}},\"points\":[{\"interval\":{\"endTime\":\""
    + netIso.string(from: netNow.addingTimeInterval(-900)) + "\"},\"value\":{\"doubleValue\":5}}]}]}").utf8)
precondition(Monitoring.netRates(netJSON, now: netNow) == ["111": 85_200_000], "fresh rate kept, stale dropped")
// Twins (one name, two zones) each get their own box's rate, by instance id.
let netTwins = GCPClient.withNet([twinA, twinB], ["1": (rx: 10, tx: 1), "2": (rx: 20, tx: 2)])
precondition(netTwins.map(\.netIn) == [10, 20] && netTwins.map(\.netOut) == [1, 2], "a twin read the other's rate")
var netRow = traySnap.rows[0]
precondition(MeterModel.netText(netRow) == nil, "no reading = nothing shown")
netRow.netIn = 85_200_000; netRow.netOut = 160_000
precondition(MeterModel.netText(netRow) == "↓85 MB/s", "an idle direction stays out")
netRow.netOut = 2_490_000
precondition(MeterModel.netText(netRow) == "↓85 ↑2 MB/s")
var netSnap = traySnap; netSnap.rows[0] = netRow
precondition(MeterModel.trayTip(netSnap).split(separator: "\n")[1].hasSuffix(" · ↓85 ↑2 MB/s"), "tray tip carries the rate")
// The probe's own network sample (two counter reads 1 s apart → bytes/s), and the alert setting
// that counts a box moving data as busy.
let probeNet = GPUProbe.parse("===SYS===\nLOAD 0.5 8\nNET 1000 2000 85201000 2002000\n")
precondition(probeNet.sys?.netIn == 85_200_000 && probeNet.sys?.netOut == 2_000_000, "probe network sample")
var busyNet = utilRow(0, 0); busyNet.netIn = 85_200_000
precondition(MeterModel.isLow(busyNet, stat: .average, sources: .both, threshold: 30) == true
             && MeterModel.isLow(busyNet, stat: .average, sources: .both, threshold: 30, countsNet: true) == false,
             "a box moving data is busy only when network counts")
// An unknown box count is a gray icon with "?", never a number: offline (a signed-out gcloud fails the
// whole pass) or a project that failed to list (the rows are then a lower bound). The hover says why first.
var failedProject = traySnap; failedProject.projectErrors = ["project demo-project: HTTP 403: denied"]
let signedOut = Snapshot(error: "gcloud auth failed — run: gcloud auth login")
precondition(MeterModel.trayBoxes(traySnap) == 3
             && [failedProject, signedOut, Snapshot(error: "HTTP 504")].allSatisfy { MeterModel.trayBoxes($0) == nil }
             && MeterModel.trayTip(failedProject) == "⚠ project demo-project: HTTP 403: denied — box count unknown\n" + trayWant
             && MeterModel.trayTip(signedOut) == "GCPilot · OFFLINE — gcloud auth failed — run: gcloud auth login",
             "an unknown box count must read gray with ?, the hover saying why first")
// The total above the count: whole dollars, half up; none while the count is unknown or zero. Tauri pins the same.
let costAt = { (hr: Double) -> String? in var s = traySnap; s.hr = hr; return MeterModel.trayCost(s) }
precondition([costAt(50.29), costAt(86.72), costAt(86.49), costAt(86.5)] == ["50$", "87$", "86$", "87$"]
             && MeterModel.trayCost(failedProject) == nil && MeterModel.trayCost(Snapshot()) == nil, "tray total")
// SSH probe: a reading holds for 90 s, a failed try (a just-booted box refusing SSH) only 30 s. Tauri pins the same.
let pNow = Date(), ago = { (s: Double) in pNow.addingTimeInterval(-s) }
precondition(MeterModel.probeDue(readAt: nil, failedAt: nil, now: pNow) && !MeterModel.probeDue(readAt: ago(60), failedAt: nil, now: pNow)
             && MeterModel.probeDue(readAt: ago(100), failedAt: nil, now: pNow) && !MeterModel.probeDue(readAt: nil, failedAt: ago(10), now: pNow)
             && MeterModel.probeDue(readAt: nil, failedAt: ago(40), now: pNow) && !MeterModel.probeDue(readAt: ago(100), failedAt: ago(10), now: pNow),
             "probe due")
// A saved alert reads its pricing from its spot flag; one saved with the dropped createdAt still decodes.
let alertJSON = { (spot: Bool) in Data(("{\"name\":\"a\",\"gpu\":\"H100\",\"count\":8,\"spot\":\(spot),\"scope\":\"All areas\","
    + "\"targetPrice\":20,\"action\":\"notify\",\"createdAt\":0,\"kind\":\"target\",\"margin\":0,\"swap\":false,"
    + "\"bootGB\":500,\"status\":\"watching\",\"lastChecked\":0}").utf8) }
let odAlert = try JSONDecoder().decode(PriceAlert.self, from: alertJSON(false))
let spotAlert = try JSONDecoder().decode(PriceAlert.self, from: alertJSON(true))
precondition(odAlert.prov == .onDemand && spotAlert.prov == .spot, "an alert's pricing follows its spot flag")
print("tray OK (gradient stops match Tauri; avg over boxes with a reading; hover text fixture; unknown count = gray ?)")

// One failed pass keeps the last rows; a second is an outage.
precondition(MeterModel.reportOffline(failStreak: 1, alreadyOffline: false) == false, "a blip keeps the rows")
precondition(MeterModel.reportOffline(failStreak: 2, alreadyOffline: false) == true, "a second failure is an outage")
precondition(MeterModel.reportOffline(failStreak: 1, alreadyOffline: true) == true, "nothing to keep = report at once")
precondition(!Snapshot.connecting.offline && Snapshot.failure("HTTP 503").offline, "the launch screen is not an outage")
// Until a windows pass lands, the accrued cells read "…", never a zero nothing computed (Tauri's history_loaded).
let freshLoading = await MainActor.run { MeterModel().historyLoading }
precondition(freshLoading, "a fresh model must report its history as loading")
print("offline OK (one failed pass keeps the last numbers; the second reports)")
// Box events between polls: the first poll only baselines, but a known-empty fleet is baselined too, so a
// first box is ready; one miss is silent, a return resets it, two misses announce it gone, and a poll where a
// project failed to list counts for nothing. Tauri pins the same.
var be = MeterModel.boxEvents(known: nil, misses: [:], current: ["1": "a"], complete: true)
precondition(be.ready.isEmpty && be.gone.isEmpty && be.known == ["1": "a"], "the first poll only baselines")
precondition(MeterModel.boxEvents(known: [:], misses: [:], current: ["1": "a"], complete: true).ready == ["a"], "0 → 1 box is ready")
be = MeterModel.boxEvents(known: ["1": "a"], misses: [:], current: [:], complete: true)
precondition(be.gone.isEmpty && be.known == ["1": "a"] && be.misses == ["1": 1], "one miss is silent")
let partial = MeterModel.boxEvents(known: be.known, misses: be.misses, current: [:], complete: false)
precondition(partial.ready.isEmpty && partial.gone.isEmpty && partial.known == ["1": "a"] && partial.misses == ["1": 1],
             "a poll where a project failed to list is not a second miss")
let back = MeterModel.boxEvents(known: be.known, misses: be.misses, current: ["1": "a"], complete: true)
precondition(back.ready.isEmpty && back.misses.isEmpty, "a box back inside the window never left")
be = MeterModel.boxEvents(known: be.known, misses: be.misses, current: [:], complete: true)
precondition(be.gone == ["a"] && be.known == [:] && be.misses.isEmpty, "a second miss announces it gone")
// The sign-in banner and the widget's Sign in links ask for the same sign-ins: gcloud's for GCP's failure,
// Nebius's for a signed-out CLI, never GCP's for a Nebius project. Tauri's the_sign_in_banner_follows_the_pills_rule.
func signIns(_ error: String?, _ pe: [String] = []) -> (gcp: Bool, nebius: Bool) {
    var s = Snapshot(); s.error = error; s.projectErrors = pe
    return MeterModel.signIns(s)
}
let nebiusOut = "Nebius project p: " + Nebius.signInNeeded
precondition(signIns("gcloud auth failed — run: gcloud auth login") == (true, false), "gcloud signed out")
precondition(signIns(nil, ["GCP: HTTP 401: expired"]) == (true, false), "GCP signed out beside Nebius boxes")
precondition(signIns(nil, [nebiusOut]) == (false, true), "Nebius signed out")
precondition(signIns(nil, ["GCP: HTTP 401: expired", nebiusOut]) == (true, true), "both signed out")
precondition(signIns(nil, ["Nebius project p: HTTP 403 permission denied"]) == (false, false), "a Nebius error is never GCP's")
precondition(signIns(GCPClient.noProjects) == (false, false) && signIns(nil, ["GCP: connection reset"]) == (false, false),
             "no projects, or a network error, is no sign-in")
print("sign-in OK (banner and widget links share one rule)")
// One low-utilization episode, for the alert and auto-close alike: it fires once after its duration, no
// reading carries the timer, a recovery (or a box gone) ends it. Tauri's low_episodes test.
var lowSince: [String: Date] = [:], lowFired: Set<String> = []
func episode(_ low: Bool?, _ t: Double) -> (fire: [String], ended: [String]) {
    MeterModel.lowEpisodes(since: &lowSince, fired: &lowFired, readings: [("a", low)], dur: 60, now: spendNow.addingTimeInterval(t))
}
precondition(episode(true, 0).fire.isEmpty && episode(nil, 30).fire.isEmpty && lowSince["a"] == spendNow, "no reading carries the timer")
precondition(episode(true, 61).fire == ["a"] && episode(true, 120).fire.isEmpty, "fires once")
precondition(episode(false, 121).ended == ["a"] && lowSince.isEmpty && lowFired.isEmpty, "a recovery ends it")
precondition(episode(true, 200).fire.isEmpty
             && MeterModel.lowEpisodes(since: &lowSince, fired: &lowFired, readings: [], dur: 60, now: spendNow).ended.isEmpty
             && lowSince.isEmpty, "a box gone ends it")
// Auto-close counts down before it deletes (times are offsets from one instant, never the clock). At a poll
// a box no longer idle (recovered, gone, or auto-close off) stops its countdown, even when due; between
// polls (idle nil) only the deadline counts. Tauri's an_auto_close_counts_down_and_can_be_cancelled.
func at(_ s: Double) -> Date { spendNow.addingTimeInterval(s) }
let due = ["a": at(MeterModel.autoCloseCountdown), "b": at(MeterModel.autoCloseCountdown)]
precondition(MeterModel.countdownStep(due, idle: ["a", "b"], now: at(60)) == ([], []), "an idle box counts on")
precondition(MeterModel.countdownStep(due, idle: ["a"], now: at(60)) == ([], ["b"]), "a recovered or gone box stops")
precondition(MeterModel.countdownStep(due, idle: nil, now: at(119)) == ([], []), "nothing closes early")
precondition(MeterModel.countdownStep(due, idle: nil, now: at(120)) == (["a", "b"], []), "at 0 the box closes")
precondition(MeterModel.countdownStep(due, idle: [], now: at(120)) == ([], ["a", "b"]), "a box not idle is never closed")
// Cancel restarts the idle time: the next countdown needs another whole duration from the Cancel.
var cdSince = ["a": at(0)], cdFired: Set<String> = ["a"]
MeterModel.restartIdle("a", since: &cdSince, fired: &cdFired, now: at(100))
func idleAgain(_ s: Double) -> [String] {
    MeterModel.lowEpisodes(since: &cdSince, fired: &cdFired, readings: [("a", true)], dur: 60, now: at(s)).fire
}
precondition(idleAgain(159).isEmpty && idleAgain(160) == ["a"], "after Cancel, a whole idle duration again")
precondition(MeterModel.autoCloseText("carol-h100x8-a (8×H100)", threshold: 10, minutes: 30, left: 119.2)
             == "AUTO-CLOSING carol-h100x8-a (8×H100) in 2:00 — idle < 10% for 30 min"
             && MeterModel.autoCloseText("x", threshold: 10, minutes: 30, left: 0) == "AUTO-CLOSING x in 0:00 — idle < 10% for 30 min"
             && MeterModel.autoCloseText("x", threshold: 10.5, minutes: 30) == "AUTO-CLOSING x: idle < 10% for 30 min",
             "the auto-close banner's words (Tauri's auto_close_text)")
// Auto-close and swaps delete only the identifier's own boxes: never a watch-list box, nothing while the
// identifier is empty. Tauri's only_owned_boxes_can_be_closed.
precondition(MeterModel.owns("Alice-h100-8g", "alice") && !MeterModel.owns("bob-h100-8g", "alice")
             && !MeterModel.owns("alice-h100-8g", ""), "a box the identifier doesn't own must never be closed")
// Whole dash-separated parts only: another user's name that merely contains it is not theirs; the "g" only before a digit.
precondition(!MeterModel.owns("malice-h100-8g", "alice") && MeterModel.owns("run123-alice-h100x8", "alice")
             && MeterModel.owns("g42bob-h100-8g-x", "42bob") && !MeterModel.owns("gpu-h100-8g-box", "pu"))
// …followed by the machine's shape or GPU key, as machineName builds names: Alex Chen's box is not Alex's.
// Same cases as Tauri's only_owned_boxes_can_be_closed.
precondition(!MeterModel.owns("alex-chen-h100-8g-box", "alex") && MeterModel.owns("alex-chen-h100-8g-box", "alex-chen")
             && MeterModel.owns("alice-rtx-pro-6000-8g-a", "alice") && MeterModel.owns("alice-cpu-n2-standard-8c-a", "alice")
             && MeterModel.owns("sky-mig-3f9a1c2e-carol-h100x8-u-b8-0d1e2f3a-x7k2", "carol")
             && MeterModel.owns("carol-e2-custom-16-65536", "carol") && !MeterModel.owns("alice-dev", "alice")
             && MeterModel.owns("alice-dev-alice-h100-8g", "alice"), "a box the identifier names but doesn't own")
precondition(isShape("h100") && isShape("h200x8") && isShape("8g") && isShape("e2") && !isShape("bob2") && !isShape(""))

// Exec.run must ALWAYS answer its caller, even when a grandchild holds the pipe's write end (so
// readDataToEndOfFile never returns and terminate() alone can't unstick it).
let execStart = Date()
let hung = await Exec.run("/bin/sh", ["-c", "sleep 30 & echo started; wait"], timeout: 2)
let execTook = Date().timeIntervalSince(execStart)
precondition(execTook < 8, "Exec.run did not return on its deadline (took \(Int(execTook))s)")
precondition(hung.status != 0, "a timed-out call must not report success")
print("exec OK (a hung child still answers the caller in \(String(format: "%.1f", execTook))s)")

// Exec.run must not hold threads while a child runs (three per call starved GCD's pool, and even calls
// whose child had exited reported timeouts).
func liveThreads() -> Int {
    var list: thread_act_array_t?
    var count: mach_msg_type_number_t = 0
    guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
    vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                  vm_size_t(Int(count) * MemoryLayout<thread_t>.size))
    return Int(count)
}
let idleThreads = liveThreads()
async let statuses: [Int32] = withTaskGroup(of: Int32.self) { g in
    for _ in 0..<16 {
        g.addTask { await Exec.run("/bin/sh", ["-c", "perl -e 'select(undef,undef,undef,2)'"], timeout: 20).status }
    }
    var out: [Int32] = []
    for await s in g { out.append(s) }
    return out
}
try await Task.sleep(nanoseconds: 900_000_000)      // sample while all 16 children are still alive
let busyThreads = liveThreads()
let results = await statuses
precondition(results.count == 16 && results.allSatisfy { $0 == 0 }, "concurrent Exec.run calls must all answer")
precondition(busyThreads - idleThreads < 24,        // 3/child was ~48; event-driven measures ~14
             "Exec.run is holding threads again (\(idleThreads) idle -> \(busyThreads) with 16 children)")
print("exec OK (16 concurrent children cost \(busyThreads - idleThreads) threads, not 48)")
EOF
. "$(dirname "$SRC")/../sdkenv.sh"
swiftc "$SRC/GCPClient.swift" "$SRC/Model.swift" "$SRC/Config.swift" "$SRC/Pricing.swift" "$SRC/Billing.swift" "$SRC/BillingCatalog.swift" "$SRC/Updater.swift" "$SRC/Exec.swift" "$SRC/Monitoring.swift" "$SRC/Audit.swift" "$SRC/GPUProbe.swift" "$SRC/Provisioner.swift" "$SRC/Nebius.swift" "$SRC/Transfer.swift" "$SRC/ToastView.swift" main.swift -o check
# Every file, the UI too, for the macOS 13 the app targets (Package.swift), without a single warning.
swiftc -typecheck -warnings-as-errors -target "$(uname -m)-apple-macosx13.0" "$SRC"/*.swift
SELFCHECK_DIR="$DIR" ./check

openssl pkey -in key.pem -pubout -out pub.pem 2>/dev/null
openssl dgst -sha256 -verify pub.pem -signature sig.bin msg.bin
echo "SELF-CHECK PASSED"
