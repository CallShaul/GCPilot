# Setup

[Back to the README](../README.md) · [Features](features.md)

- [Build from source](#build-from-source)
- [Connect your GCP organization](#connect-your-gcp-organization)
- [More provisioning settings](#more-provisioning-settings)
- [Permissions](#permissions)
- [Settings file](#settings-file)
- [Nebius](#nebius)

## Build from source

Build from source for an Intel Mac, or for one-click updates: a source install's **Update** pulls
the new version, checks its signature and reinstalls it (see [Updates](features.md#updates)). For
GCP, both apps need the [gcloud CLI](https://cloud.google.com/sdk/docs/install), signed in with
`gcloud auth login`, and its beta component (`gcloud components install beta`) for Add machine's
availability, preemption and newer-GPU quota columns. For Nebius, they need the Nebius CLI
([Nebius](#nebius)).

**macOS 13 (Ventura) or newer**

```bash
xcode-select --install          # once: the Xcode command line tools
git clone https://github.com/CallShaul/GCPilot.git ~/GCPilot
cd ~/GCPilot/swift && ./install.sh
```

`install.sh` builds `GCPilot.app`, installs it to `/Applications` (`~/Applications` without admin
rights), records the clone as `repoPath` and launches the app. To update: Settings › Updates ›
**Update now**. For the Tauri app on a Mac instead, install [Rust](https://rustup.rs) and run
`cd ~/GCPilot/tauri && ./install.sh`.

**Windows 11** (PowerShell)

```powershell
winget install --id Git.Git -e
# the C++ build tools that Rust needs to link:
winget install Microsoft.VisualStudio.2022.BuildTools --override "--passive --wait --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"
winget install Rustlang.Rustup
```

Then, in a new PowerShell window (so the new tools are on `PATH`):

```powershell
git clone https://github.com/CallShaul/GCPilot.git C:\dev\GCPilot
cd C:\dev\GCPilot\tauri
powershell -ExecutionPolicy Bypass -File .\setup.ps1 build
```

Run the `GCPilot_<version>_x64-setup.exe` that the build leaves in
`C:\dev\GCPilot\tauri\src-tauri\target\release\bundle\nsis\`. The first build also installs the
Tauri CLI, and Windows 11 already has the WebView2 runtime. To update, run `git pull` in the clone
and build again: on Windows, the in-app Update opens the download page. For the team template, set
`"repoPath": "C:/dev/GCPilot"` in `%APPDATA%\GCPilot\gcpilot-settings.json` (see
[Settings file](#settings-file)).

**For development**

- **Swift:** `cd swift && ./install.sh` (builds, installs to `/Applications`, or `~/Applications`
  without admin rights, launches).
- **Tauri:** `cd tauri && ./setup.sh dev` (macOS) or
  `powershell -ExecutionPolicy Bypass -File .\setup.ps1 dev` (Windows); `build` for a release bundle.
- **A release:** each new version on `main` (`static let version` in
  `swift/Sources/GCPilot/Config.swift`) gets a GitHub release with the `.dmg` and the Windows
  installer, built by [`.github/workflows/release.yml`](../.github/workflows/release.yml); the
  `.dmg` comes from `swift/make_dmg.sh`.

Details in each folder's README ([`swift/`](../swift/README.md), [`tauri/`](../tauri/README.md)).
Tests: `test_update_signature.sh` (signed updates only), `test_markdown_dollars.sh` (no `$` pair
that GitHub would show as a formula), `test_readme_pictures.sh` (the README shows every
screenshot) and `test_windows_scripts.sh` (Windows scripts are ASCII only, as Windows PowerShell
5.1 needs) each print ALL PASS.

## Connect your GCP organization

1. Sign in with `gcloud auth login`. The API reads can use a service-account key instead (the
   keychain item service `GCPilot`, account `saKey`, or `saKeyPath`).
2. In Settings › Connection, set `projectIDs`: the projects to scan.
3. To create boxes, set `provisionImage`, and `provisionProject` unless the first scanned project is
   the one to create in. A public image that works out of the box on GPU boxes is
   `projects/deeplearning-platform-release/global/images/family/common-cu129-ubuntu-2204-nvidia-580`
   (a Deep Learning VM image, NVIDIA driver preinstalled);
   `projects/ubuntu-os-cloud/global/images/family/ubuntu-2204-lts` suits CPU-only boxes.
4. For billing-exact spend, set `billingEnabled` and `billingTable` to your BigQuery billing export
   (the detailed usage-cost one). Only its Compute Engine rows of the scanned projects count, in US
   dollars.

## More provisioning settings

- GB200 (A4X) is Arm64: put an arm64 image, e.g.
  `projects/ubuntu-os-accelerator-images/global/images/family/ubuntu-accelerator-2204-arm64-with-nvidia-580`
  (NVIDIA driver preinstalled), in a second provisioning profile and pick it in Add machine's
  Environment picker.
- `provisionInstallGPUDriver` only adds the `install-nvidia-driver=True` metadata, which only Deep
  Learning VM images act on: a stock image gets no driver.
- Boxes are created with `--scopes=cloud-platform`, so what a box can do is what its service
  account's IAM roles allow. The default compute one (`provisionServiceAccount` empty) often still
  holds project Editor, so set `provisionServiceAccount` to a least-privilege account.
- The other provisioning keys are optional:
  - `provisionZones`: the only zones a create tries. Empty = the GPU type's own list, and for a CPU
    type wherever GCP offers its machine type.
  - `provisionSpotTermination`: `DELETE` (the default) or `STOP`, what GCP does to a preempted spot
    box or one at its Run-for cap.
  - `provisionBootDiskGB`: the boot disk Add machine starts from, 100 GB unless set.
  - `provisionBootDiskType` (e.g. `pd-balanced`): empty = `pd-ssd`. H200, B200, GB200 and RTX PRO
    6000 boxes always get the `hyperdisk-balanced` GCP requires.
  - `provisionCreateFlags`: extra `gcloud compute instances create` flags, whitespace-separated, for
    what an org policy or a reservation needs, e.g. `--shielded-secure-boot`,
    `--boot-disk-kms-key=…` or `--reservation-affinity=specific --reservation=…`. Each is `--flag` or
    `--flag=value`, never one that reads a local file (as every `…-file` flag does), nor `--account`,
    `--configuration`, `--impersonate-service-account`, `--project`, `--billing-project` or
    `--zone`: a create with one fails and names it. Settings shows the value read-only.
- A subnet exists in one region: name subnets per region and put `{region}` in `provisionSubnet`
  (`gpu-{region}` is `gpu-us-east4` in `us-east4-b`), or keep creates to its region with
  `provisionZones`.

## Permissions

The REST reads (listing, metrics, logs, BigQuery) use the service-account key when one is set, else
your gcloud login. Everything done through gcloud (create, close, SSH, the idle-disk list, zone,
capacity and quota checks) runs as gcloud's active account.

| Feature | Role |
|---|---|
| List boxes and idle disks; zone, capacity, preemption and quota checks in Add machine | Compute Viewer (`roles/compute.viewer`) on the scanned and provisioning projects |
| Spot quota of H100, H100-MEGA, H200 and B200 in Add machine (`gcloud beta quotas`) | Cloud Quotas Viewer (`roles/cloudquotas.viewer`) on the provisioning project, with the Cloud Quotas API (`cloudquotas.googleapis.com`) enabled on it |
| GPU utilization, power and temperature, history plots | Monitoring Viewer (`roles/monitoring.viewer`) on the scanned projects |
| Spend windows, leaderboard, usage plot, commitment advisor (Admin Activity and System Event audit logs) | Logs Viewer (`roles/logging.viewer`) on the scanned projects |
| Live GPU prices (`useBillingCatalog`) | No role (the catalog is public). The Cloud Billing API (`cloudbilling.googleapis.com`) must be enabled: on the service-account key's project when a key is set. Otherwise the app keeps the SkyPilot prices |
| Data-transfer estimate | Monitoring Viewer on the scanned projects (as for GPU utilization), and the Cloud Billing API enabled, as for live GPU prices (the transfer prices come from the Cloud Storage price list). Its validation uses the billing export's roles (next row) |
| Billing-exact spend | BigQuery Job User (`roles/bigquery.jobUser`) on `billingProject` (empty = the table's project), BigQuery Data Viewer (`roles/bigquery.dataViewer`) on the export dataset |
| Create and close boxes, idle auto-close, swaps | Compute Instance Admin (v1) (`roles/compute.instanceAdmin.v1`) on the provisioning project (and on any scanned project whose boxes you close), and Service Account User (`roles/iam.serviceAccountUser`) on the box's service account (the default compute one when `provisionServiceAccount` is empty). The box gets the `cloud-platform` scope, so its service account's roles are all that limit it |
| A subnet in a shared-VPC host (`provisionSubnetProject`) | Compute Network User (`roles/compute.networkUser`) on the host project |
| A `gs://` startup script (`provisionStartupScript`) | Storage Object Viewer (`roles/storage.objectViewer`) on its bucket, for the box's service account; with External IP off, Private Google Access (gs://) or Cloud NAT (https://) on the box's subnet |
| A boot image from another project | Compute Image User (`roles/compute.imageUser`) on that project |
| SSH: live GPU/CPU/RAM on the widget and in Machine details, Copy SSH, Open in Terminal | Compute OS Login (`roles/compute.osLogin`) and Service Account User on the box's service account, plus IAP-secured Tunnel User (`roles/iap.tunnelResourceAccessor`) when SSH goes through IAP (`provisionSSHVia` `iap`, or `auto` on a box without an external IP). The widget SSHes your own boxes (see [Alerts](features.md#alerts)) and the watch list's every ~90 s (Settings › SSH probe turns that off; it is off while the identifier is empty). On a box or project without OS Login (whatever `provisionOSLogin` set on the boxes this app made), gcloud writes your SSH key into the project or box metadata instead, which needs Compute Instance Admin (v1). SSH also needs a VPC firewall rule allowing ingress tcp:22 to the box: from 35.235.240.0/20 for IAP, else from your own network. Only an auto-created `default` network has one; target yours with `provisionNetworkTags` |

## Settings file

Both apps read and write one JSON file, so a change made in one shows up in the other:

- macOS (both apps): `~/.config/gcpilot/gcpilot-settings.json`
- Windows: `%APPDATA%\GCPilot\gcpilot-settings.json`

Use the Settings window, or copy [`gcpilot-settings.example.json`](../gcpilot-settings.example.json)
there and fill it in.

- If you build from source, copy the example before you run `install.sh`, or run `install.sh` again
  after: copying replaces the whole file, and `install.sh` is what records the repo path as
  `repoPath`.
- The example lists every other key, with its default or a placeholder, except `nameFilter`, which
  the first launch asks for.
- In a source install, a `gcpilot-settings.json` at the repo root (gitignored) is a team template:
  it fills in the org name, projects, provisioning, billing and pricing keys your file lacks. A key
  that is in your file, even empty, wins, so delete a key from the copied example to take the team
  template's value.
- For a source build on Windows, set `repoPath` in `%APPDATA%\GCPilot\gcpilot-settings.json` by hand (`setup.ps1` does
  not record it), with forward slashes (`"repoPath": "C:/dev/GCPilot"`) or every backslash doubled:
  JSON reads a single `\` as an escape, and a file that won't parse leaves the app on its defaults.
- The Tauri app keeps its price alerts and pending creates in its own data folder (`alerts.json` and
  `pending.json` in `~/Library/Application Support/GCPilot` or `%APPDATA%\GCPilot`). Each is saved
  whole or not at all, and a file that does not parse is kept as `<file>.bad` before the app starts
  empty.
- The Slack webhook is a secret, so it is kept in the OS keychain (service `GCPilot`, account
  `slackWebhook`), never in the file.

## Nebius

GCPilot prices, lists, creates and closes spot GPU boxes on Nebius AI Cloud, alone or beside GCP.
With Nebius projects only, it needs no GCP project and no gcloud. It is off until `nebiusProjects`
is set.

Step by step, for macOS and Windows 11: [Set up GCP and Nebius](../README.md#set-up-gcp-and-nebius).
In short:

1. Install the [Nebius CLI](https://docs.nebius.com/cli/install): `brew install --cask nebius` on
   macOS. Nebius has no Windows build, so on Windows 11 install WSL first (`wsl --install` in an
   administrator PowerShell, then restart), and run the installer inside WSL:
   `curl -sSL https://artifacts.nebius.cloud/cli/install.sh | bash`. The Windows app runs that CLI
   through WSL (`~/.nebius/bin/nebius`).
2. In Settings › Connection, under **Nebius connection**, type one `region=project-id` entry per
   Nebius region, comma or space separated, e.g.
   `eu-north1=project-e00example, us-central1=project-e00example2`. The settings file keeps it as
   `nebiusProjects`.
3. Sign in: click the status pill when its hover shows `Nebius sign-in needed` (with Nebius alone,
   also **Sign in to Nebius →** under it). The Tauri app opens
   Nebius's sign-in page in your browser. The Mac app opens Terminal to run `nebius iam whoami`,
   which opens that page. Both apps make a Nebius profile first when there is none.

How it works:

- **Tested:** both apps have run every step on a Nebius account on macOS (2026-12-09): Google
  sign-in, prices, the box list, and the create, GPU probe over SSH and close of a 1×H100 spot box. A
  new box answered SSH about 40 s after its create returned, so its first GPU reading comes on a later
  refresh. The Windows path through WSL has not run on a Windows machine yet.
- **Sign-in:** GCPilot runs the Nebius CLI as it runs gcloud, with `--no-browser`. A Nebius access
  token lasts 12 hours (Nebius docs). When the CLI needs a new sign-in, the status pill reads
  `OFFLINE` with Nebius alone, or `N PROJECT(S) FAILED` beside GCP. Its hover names the Nebius
  project with `Nebius sign-in needed`, and a click on the pill signs in (the Mac app through
  Terminal). On Windows, the browser hands the
  sign-in back to the CLI on `127.0.0.1`, which reaches it inside WSL through WSL's localhost
  forwarding (on by default in WSL 2).
- **Projects and permissions:** a Nebius project lives in one region. A member of the tenant's
  viewers group can list and price only: creating a box needs a group that may create instances,
  such as editors or admins.
- **Prices:** spot prices come from Nebius's public price API (no sign-in needed), per GPU-hour times
  the GPU count, read again every 15 minutes. A box GCPilot creates takes the spot price as it
  changes, with no upper limit (`follows_spot_price`), and its row shows the new price within 15
  minutes. The spend windows price a running Nebius box's whole run at its current price. The
  Add-machine and price-alert tables list each of your Nebius regions as `nebius:<region>` beside
  GCP's regions, with its 7-day average price in place of GCP's availability, preemption and quota
  columns. Nebius publishes no on-demand prices, so on-demand tables show GCP only.
- **GPUs:** H100, H200, B200, B300 (Nebius only) and RTX PRO 6000, 1 or 8 per box.
- **Boxes:** the running instances of those projects show on the widget, priced, and count in the
  spend windows while they run. Nebius has no audit-log history here, so a deleted Nebius box drops
  out of the windows.
- **Create:** tick a `nebius:` region in Add machine (with nothing ticked, a create walks GCP regions
  only), or let a price alert that creates pick one; an alert takes a Nebius region on its price
  alone, with no capacity check. The box gets Nebius's GPU image (`ubuntu24.04-cuda13.0`), a boot
  disk of the chosen size, a public IP in the region's default subnet (Nebius makes it when missing),
  and your `~/.ssh/id_ed25519.pub` (else `id_ecdsa.pub`, `id_rsa.pub`, or gcloud's
  `google_compute_engine.pub`, which ssh then gets with `-i`) for your login name. Nebius boxes take
  no run-time cap, so a create with one skips Nebius regions.
- **Preemption:** Nebius stops a preempted spot box; it never deletes it. A stopped box leaves the
  widget, but its boot disk keeps billing until you delete the box in the Nebius console or with
  `nebius compute instance delete`.
- **Close, SSH and the GPU probe:** Close deletes the box with its boot disk. Copy SSH, Open in
  Terminal and the live GPU probe use plain `ssh` to the box's public IP, with its host key kept
  under the instance id, since Nebius gives released IPs to other boxes.
