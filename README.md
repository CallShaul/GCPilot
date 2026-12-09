# GCPilot

A desktop widget for GPU boxes on GCP and Nebius: live spend and utilization, create and close.

<p align="center"><img src="docs/screenshots/widget-67f49efd.png" width="440"></p>

- **Watch every box live:** cost per hour, GPU and CPU use, and network traffic.
- **Create and close boxes,** with live prices and availability per region.
- **Get alerts** for idle boxes and price drops, with optional idle auto-close and Slack.
- **GCP, plus Nebius if you want it:** Nebius AI Cloud spot boxes show beside your GCP boxes.
- **Two apps:** a native Swift/SwiftUI app for macOS ([`swift/`](swift/), the mature build) and a
  Tauri v2 app (Rust + HTML/JS, one codebase) for macOS and Windows 11 ([`tauri/`](tauri/)).

## Install

You build GCPilot on your own machine. Both apps need the
[gcloud CLI](https://cloud.google.com/sdk/docs/install), signed in with `gcloud auth login`, and its
beta component (`gcloud components install beta`) for Add machine's availability, preemption and
newer-GPU quota columns.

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
and build again: the in-app Update needs macOS. For the team template, set
`"repoPath": "C:/dev/GCPilot"` in `%APPDATA%\GCPilot\gcpilot-settings.json` (see [Settings](#settings)).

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

<details>
<summary><b>More provisioning settings</b>: GB200, GPU drivers, service accounts, zones, disks, extra flags, subnets</summary>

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

</details>

<details>
<summary><b>Permissions</b>: which account does what, and the IAM role each feature needs</summary>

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
| Billing-exact spend | BigQuery Job User (`roles/bigquery.jobUser`) on `billingProject` (empty = the table's project), BigQuery Data Viewer (`roles/bigquery.dataViewer`) on the export dataset |
| Create and close boxes, idle auto-close, swaps | Compute Instance Admin (v1) (`roles/compute.instanceAdmin.v1`) on the provisioning project (and on any scanned project whose boxes you close), and Service Account User (`roles/iam.serviceAccountUser`) on the box's service account (the default compute one when `provisionServiceAccount` is empty). The box gets the `cloud-platform` scope, so its service account's roles are all that limit it |
| A subnet in a shared-VPC host (`provisionSubnetProject`) | Compute Network User (`roles/compute.networkUser`) on the host project |
| A `gs://` startup script (`provisionStartupScript`) | Storage Object Viewer (`roles/storage.objectViewer`) on its bucket, for the box's service account; with External IP off, Private Google Access (gs://) or Cloud NAT (https://) on the box's subnet |
| A boot image from another project | Compute Image User (`roles/compute.imageUser`) on that project |
| SSH: live GPU/CPU/RAM on the widget and in Machine details, Copy SSH, Open in Terminal | Compute OS Login (`roles/compute.osLogin`) and Service Account User on the box's service account, plus IAP-secured Tunnel User (`roles/iap.tunnelResourceAccessor`) when SSH goes through IAP (`provisionSSHVia` `iap`, or `auto` on a box without an external IP). The widget SSHes your own boxes (see Alerts) and the watch list's every ~90 s (Settings › SSH probe turns that off; it is off while the identifier is empty). On a box or project without OS Login (whatever `provisionOSLogin` set on the boxes this app made), gcloud writes your SSH key into the project or box metadata instead, which needs Compute Instance Admin (v1). SSH also needs a VPC firewall rule allowing ingress tcp:22 to the box: from 35.235.240.0/20 for IAP, else from your own network. Only an auto-created `default` network has one; target yours with `provisionNetworkTags` |

</details>

## Features

Click a line for the details.

<details>
<summary><b>Widget</b>: total <span>$</span>/hr and GPUs; per box uptime, GPU/CPU %, <span>$</span>/hr and network in/out</summary>

- Titled GPU Cloud Pilot, with G, C and Pilot bright and the other letters faint, so it reads
  GCPilot. Beside a long status pill the title shrinks, down to 70%, and nothing in its header wraps.
- The NET MB/s column turns blue at 1 MB/s or more. It is live from the SSH probe's 1-s sample,
  refreshed about every 90 s, else from Cloud Monitoring, 2-3 min behind. Settings › "Count network
  traffic as activity" (on by default) keeps such a box out of the idle alert.
- It also shows boxes being created, and idle disks.
- Optional spend windows and per-user leaderboard, from the audit logs: a box stops counting at a
  stop or preemption and again from a restart.
- A status pill reads GCP LIVE, STALE (the last refresh did not finish), GCP OFFLINE, NO PROJECTS,
  BILLING FAILED or COST PARTIAL (the audit history of a scanned project was denied or cut short, so
  totals can undercount, whether or not a box of yours runs there now).

</details>

<details>
<summary><b>Tray icon</b>: hover for machines, click for the menu, double-click to show or hide the widget</summary>

Always there. It remembers the mode and Keep on top. Its colours and numbers are explained under
[Screenshots](#screenshots).

</details>

<details>
<summary><b>Add machine</b>: 11 GPU types or a CPU family, spot or on-demand, priced per region</summary>

- GPUs: H100, H100-MEGA, H200, A100, A100-80, B200, GB200 (Arm64: it needs an arm64 boot image), L4,
  RTX PRO 6000, T4 and V100.
- An Area: all, US, international, Americas, Europe, Asia-Pacific, Middle East or Africa.
- Per region: price, obtainability (spot) and preemption. An optional run-time cap.
- With no region ticked, a create walks the price table's regions in its order (best availability,
  then cheapest), not US first. Pick an Area or set `provisionZones` to keep creates in-region.
- A create first looks its box's name up (a request resumed after the app quit, or retried, may have
  made its box already), and again when gcloud loses its connection mid-create. A box that exists
  counts as created. When the lookup fails too, the request stops instead of trying the next zone,
  so it never makes a second box.

</details>

<details>
<summary><b>Price alerts</b>: notify, or create the box, when a shape reaches a target $/hr; or swap to a cheaper region</summary>

- The cheaper-region watch covers your own boxes (see Alerts) in the provisioning project. A swap
  builds the replacement from the active provisioning profile (project, image, service account,
  network), not from the old box.
- A box GCP runs as flex-start (DWS) shows as `dws` and is never swapped, nor is a box with a
  run-time cap (its replacement would run without the cap).
- Closing a box cancels a swap still waiting to replace it.

</details>

<details>
<summary><b>Machine details</b>: per-GPU use, power, temperature and memory; history plots; close</summary>

Also CPU/RAM/disk, a note, copy name/IP/SSH and open a terminal. When a box answers SSH but
`nvidia-smi` lists no GPU, it shows "GPUs not responding" with nvidia-smi's message in red, not 0%
and dashes.

</details>

<details>
<summary><b>Alerts</b>: low utilization (GPU/CPU), opt-in idle auto-close, a Slack webhook</summary>

- Auto-close, swaps and the cheaper-box watch cover only your own boxes: names that have your
  identifier as dash-separated part(s) followed by the machine's shape, as Add machine names them.
  `alice` owns `alice-h100-8g-train`, `alice-rtx-pro-6000-8g-x` and `sky-mig-3f9a-alice-h100x8-…`,
  not `malice-…`, `alice2-…`, `alice-dev` or `alice-chen-h100-8g-…` (which is `alice-chen`'s). Never
  watch-list boxes, and nothing while the identifier is empty.
- The SSH probe reaches your own boxes and the watch list's only.
- Auto-close uses the low-utilization rule (GPU and/or CPU, with network traffic counting as
  activity when that setting is on) and needs an unbroken idle stretch: a poll with no reading
  starts the count again.

</details>

<details>
<summary><b>Leaderboard</b>: how a box is credited to a user by its name</summary>

The per-user leaderboard and Team GPU usage credit a box to a user by its name: the first
dash-separated part that isn't a GPU shape (`h100`, `8g`), a run hash, a number or an infra word
(`sky`, `worker`, …). So name boxes `<user>-…` (`alice-h100-8g-train` → `alice`). Add machine names
them `<identifier>-<type>-<count>g-<suffix>` (`<count>c`, its vCPUs, for a CPU type); with an empty
identifier that is `gpu-…`, credited to `gpu`. The identifier is kept as GCE spells names (lowercase
letters, digits and `-`: `Alice.Smith` → `alice-smith`), so it matches the boxes made from it.
**GPU boxes only** (Settings) keeps running CPU-only VMs (GKE nodes, servers) out of the widget, Team
GPU usage and the leaderboard.

</details>

<details>
<summary><b>Windows and Settings</b>: closing, Refresh, and the two Settings tabs</summary>

A double-click anywhere in a window or popup closes it, except in a field you type in. Right-click a
box's details window for **Refresh**. Settings has a Connection tab (how the app reaches GCP) and a
Settings tab (the rest).

</details>

<details>
<summary><b>Updates</b>: one click, and only from a commit signed by a listed key</summary>

Once a day (and from Settings › Check for updates) the app compares its version with the one on
`origin/main` of the clone it was installed from, and offers **Update**, which fast-forwards the
clone and reinstalls. It installs only when the newest `origin/main` commit has a good SSH signature
from a key in [`allowed_signers`](allowed_signers), read from the copy already installed, so a push
cannot vouch for itself. An OpenPGP or X.509 signature never counts, whatever your own gpg says of
it, and a checkout without `allowed_signers` installs nothing; `test_update_signature.sh` tests
this. To publish, sign your commits (`git config gpg.format ssh`, `user.signingkey`,
`commit.gpgsign true`); a new signer's key is added to `allowed_signers` in a commit signed by a key
already listed.

</details>

## Screenshots

The Mac app with a sample fleet (made-up boxes and availability; prices are live catalog quotes).
The Tauri app looks the same.

<table>
<tr>
<td valign="top"><b>Machine details</b><br><img src="docs/screenshots/machine-details-1bfbc385.png" width="316"></td>
<td valign="top"><b>Settings</b><br><img src="docs/screenshots/settings-d0024da2.png" width="420"></td>
</tr>
<tr>
<td valign="top"><b>Add machine</b><br><img src="docs/screenshots/add-machine.png" width="380"></td>
<td valign="top"><b>Create price alert</b><br><img src="docs/screenshots/price-alert.png" width="380"></td>
</tr>
</table>

<details>
<summary><b>Menu-bar / tray icon</b>: what its colours and numbers mean</summary>

A white chip on an oval. The oval's colour: your boxes' average utilization, red → amber → green.
Blue: no boxes running. Gray with ?: the box count is unknown (offline, signed out, or a project
failed to list). Gray with a number: no reading yet. Number: boxes billing now; above it, their
total <span>$</span>/hr in whole dollars (87<span>$</span> for <span>$</span>86.72/hr; not on
Windows' square tray icon, where the hover has it). Orange number at the bottom-left: create
requests still trying to get a box.

<img src="docs/screenshots/menu-bar-icon-62e2c1c9.png" width="768">

Hover lists every machine:

```
GCPilot · 3 boxes · avg 66% · $73.18/hr
alice-h100-8g-train · 8×H100 · spot · GPU 92% · $47.02/hr
alice-h200-8g-eval · 8×H200 · spot · GPU 40% · $25.62/hr
alice-e2-standard-16 · CPU · on-demand · CPU 67% · $0.54/hr
```

</details>

<details>
<summary><b>Notifications</b>: box ready, cheaper box, price alert, swap, box gone, low utilization, auto-close</summary>

Each toast has a copy button. Every toast about a box names its hardware after its name: `(8×H100)`,
or `(64 cores CPU)` for a CPU box.

- **Box ready**<br><img src="docs/screenshots/toast-ready-36d5b6eb.png" width="445">
- **Cheaper box found** (**Request** swaps)<br><img src="docs/screenshots/toast-cheaper-1624ef85.png" width="893">
- **Price alert** hit<br><img src="docs/screenshots/toast-price-a40c7160.png" width="613">
- **Swap started / done**<br><img src="docs/screenshots/toast-swap-9cbc8452.png" width="1014"><br><img src="docs/screenshots/toast-swapped-4d5999da.png" width="773">
- **Box gone** (closed, auto-closed, preempted or at its run cap)<br><img src="docs/screenshots/toast-gone-56f03078.png" width="612">
- **Low utilization**<br><img src="docs/screenshots/toast-alert-1aee3533.png" width="767">
- **Auto-closing** an idle box<br><img src="docs/screenshots/toast-autoclose-d39ec5a1.png" width="655">

</details>

## Settings

Both apps read and write one JSON file, so a change made in one shows up in the other:

- macOS (both apps): `~/.config/gcpilot/gcpilot-settings.json`
- Windows: `%APPDATA%\GCPilot\gcpilot-settings.json`

Use the Settings window, or copy [`gcpilot-settings.example.json`](gcpilot-settings.example.json)
there and fill it in.

<details>
<summary><b>The example file, the team template, Windows paths and where secrets are kept</b></summary>

- Copy the example before you run `install.sh`, or run `install.sh` again after: copying replaces
  the whole file, and `install.sh` is what records the repo path as `repoPath`.
- The example lists every other key, with its default or a placeholder, except `nameFilter`, which
  the first launch asks for.
- A `gcpilot-settings.json` at the repo root (gitignored) is a team template: it fills in the org
  name, projects, provisioning, billing and pricing keys your file lacks. A key that is in your file,
  even empty, wins, so delete a key from the copied example to take the team template's value.
- On Windows, set `repoPath` in `%APPDATA%\GCPilot\gcpilot-settings.json` by hand (`setup.ps1` does
  not record it), with forward slashes (`"repoPath": "C:/dev/GCPilot"`) or every backslash doubled:
  JSON reads a single `\` as an escape, and a file that won't parse leaves the app on its defaults.
- The Tauri app keeps its price alerts and pending creates in its own data folder (`alerts.json` and
  `pending.json` in `~/Library/Application Support/GCPilot` or `%APPDATA%\GCPilot`). Each is saved
  whole or not at all, and a file that does not parse is kept as `<file>.bad` before the app starts
  empty.
- The Slack webhook is a secret, so it is kept in the OS keychain (service `GCPilot`, account
  `slackWebhook`), never in the file.

</details>

## Nebius (optional)

GCPilot can also price, list, create and close spot GPU boxes on Nebius AI Cloud, beside GCP. It is
off until `nebiusProjects` is set.

1. Install the [Nebius CLI](https://docs.nebius.com/cli/install) and sign in
   ([configure](https://docs.nebius.com/cli/configure)).
2. Set `nebiusProjects` in the settings file (the Settings window has no field for it yet): one
   `region=project-id` entry per Nebius region, comma or space separated, e.g.
   `"eu-north1=project-e00example, us-central1=project-e00example2"`.

<details>
<summary><b>How it works</b>: sign-in, permissions, prices, GPUs, creating, preemption, SSH</summary>

- **Tested:** both apps have run every step on a Nebius account (2026-12-09): Google sign-in,
  prices, the box list, and the create, GPU probe over SSH and close of a 1×H100 spot box. A new box
  answered SSH about 40 s after its create returned, so its first GPU reading comes on a later
  refresh.
- **Sign-in:** GCPilot runs the Nebius CLI as it runs gcloud, with `--no-browser`. A Nebius access
  token lasts 12 hours (Nebius docs). When the CLI needs a new sign-in, the widget shows
  `Nebius sign-in needed — run: nebius iam whoami`, and that command opens the sign-in page.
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

</details>

## Build

- **Swift:** `cd swift && ./install.sh` (builds, installs to `/Applications`, or `~/Applications`
  without admin rights, launches).
- **Tauri:** `cd tauri && ./setup.sh dev` (macOS) or
  `powershell -ExecutionPolicy Bypass -File .\setup.ps1 dev` (Windows); `build` for a release bundle.

Details in each folder's README. Tests: `test_update_signature.sh` (signed updates only) and
`test_markdown_dollars.sh` (no `$` pair that GitHub would show as a formula) each print ALL PASS.

## Credits and license

Made by Shaul Shvimmer ([@CallShaul](https://github.com/CallShaul)). [Apache License 2.0](LICENSE).
Forks keep the [NOTICE](NOTICE) file. Pull requests are welcome.
