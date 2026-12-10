# GCPilot

**Stop paying for idle GPUs.** GCPilot is a desktop widget that shows what every GPU (or CPU) box on
GCP and Nebius costs right now, and can close the idle ones for you.

[![Latest release](https://img.shields.io/github/v/release/CallShaul/GCPilot)](https://github.com/CallShaul/GCPilot/releases/latest)
[![Platforms: macOS 13+ and Windows 11](https://img.shields.io/badge/platforms-macOS%2013%2B%20%7C%20Windows%2011-blue)](#install)
[![License: Apache 2.0](https://img.shields.io/github/license/CallShaul/GCPilot)](LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/CallShaul/GCPilot?style=social)](https://github.com/CallShaul/GCPilot/stargazers)

**Menu-bar / tray icon:** the oval's colour is your boxes' average utilization, and the number is
the boxes billing now ([every state](docs/features.md#tray-icon)).

<img src="docs/screenshots/menu-bar-icon-ba431464.png" width="768">

<p align="center"><img src="docs/screenshots/widget-a65efbf4.png" width="440"></p>

- **See what every box costs, live:** <span>$</span>/hr, GPU and CPU use, and network traffic, for
  GCP and Nebius boxes side by side.
- **Close idle boxes:** low-utilization alerts, with opt-in auto-close and Slack.
- **Watch data transfer costs:** this month's paid transfer (to the internet, Nebius included, and
  between regions), first estimated from live traffic, then validated by your billing export.
- **Create boxes for less:** live prices and availability per region, and price alerts that create
  the box, or swap it to a cheaper region.
- **Two apps, one settings file:** a native Swift app for macOS and a Tauri app for macOS and
  Windows 11.

## Install

Download the newest build from [Releases](https://github.com/CallShaul/GCPilot/releases/latest):

- **macOS 13 or newer, Apple silicon:** open `GCPilot_<version>_arm64.dmg` and drag GCPilot to
  Applications. The app is not notarized by Apple, so macOS blocks its first open: then open System
  Settings › Privacy & Security and click **Open Anyway**.
- **Windows 11:** run `GCPilot_<version>_x64-setup.exe`. It is not code-signed, so SmartScreen may
  stop it: click **More info**, then **Run anyway**.

Then connect it to your clouds: [Set up GCP and Nebius](#set-up-gcp-and-nebius).

On an Intel Mac, or for updates in one click, [build from source](docs/setup.md#build-from-source).

## Set up GCP and Nebius

GCPilot reaches each cloud through that cloud's own command-line tool: the gcloud CLI for GCP, and
the Nebius CLI for Nebius. Set up either cloud, or both. Click a heading to open its steps.

<details>
<summary><b>GCP on macOS</b></summary>

1. Install the gcloud CLI with [Homebrew](https://brew.sh), or with
   [Google's installer](https://cloud.google.com/sdk/docs/install):

   ```bash
   brew install --cask gcloud-cli
   ```

2. Sign in, and add the beta component (Add machine reads availability, preemption and newer-GPU
   quota with it):

   ```bash
   gcloud auth login
   gcloud components install beta
   ```

3. Open GCPilot. Its first launch opens Settings: type your identifier, the user part of your box
   names (`alice` for `alice-h100-8g-train`). Leave it empty to see every box.
4. Click the **Connection** tab. Under **GCP connection**, type the IDs of the projects to scan,
   separated by commas (`gcloud projects list` shows them). Click **Save**.

The widget then shows your boxes. To open Settings again, click GCPilot's menu-bar icon, then
**Settings…**.

- Your Google account needs read roles on those projects: Compute Viewer to list boxes, Monitoring
  Viewer for GPU use, and Logs Viewer for spend ([every role](docs/setup.md#permissions)).
- Optional, on the same tab: the **Cloud Billing export** for exact spend, and a **Provisioning**
  project and boot image to create boxes ([details](docs/setup.md#connect-your-gcp-organization)).

</details>

<details>
<summary><b>GCP on Windows 11</b></summary>

1. Install the gcloud CLI. In PowerShell:

   ```powershell
   winget install -e --id Google.CloudSDK
   ```

   Or run [Google's installer](https://cloud.google.com/sdk/docs/install).
2. Open a new PowerShell window, so that it finds `gcloud`. Sign in, and add the beta component
   (Add machine reads availability, preemption and newer-GPU quota with it):

   ```powershell
   gcloud auth login
   gcloud components install beta
   ```

3. Open GCPilot. Its first launch opens Settings: type your identifier, the user part of your box
   names (`alice` for `alice-h100-8g-train`). Leave it empty to see every box.
4. Click the **Connection** tab. Under **GCP connection**, type the IDs of the projects to scan,
   separated by commas (`gcloud projects list` shows them). Click **Save**.

The widget then shows your boxes. To open Settings again, click GCPilot's icon in the taskbar's
notification area (Windows 11 can hide it under the **^** arrow), then **Settings…**.

- Your Google account needs read roles on those projects: Compute Viewer to list boxes, Monitoring
  Viewer for GPU use, and Logs Viewer for spend ([every role](docs/setup.md#permissions)).
- Optional, on the same tab: the **Cloud Billing export** for exact spend, and a **Provisioning**
  project and boot image to create boxes ([details](docs/setup.md#connect-your-gcp-organization)).

</details>

<details>
<summary><b>Nebius on macOS</b></summary>

With your Nebius projects set, GCPilot lists, prices, creates and closes Nebius spot GPU boxes. It
needs no GCP project and no gcloud: set up Nebius alone, or beside GCP.

1. Install the Nebius CLI:

   ```bash
   brew install --cask nebius
   ```

   Or run [Nebius's installer](https://docs.nebius.com/cli/install), then open a new Terminal
   window:

   ```bash
   curl -sSL https://artifacts.nebius.cloud/cli/install.sh | bash
   ```

2. Find your project IDs. In the [Nebius console](https://console.nebius.com), open the list of
   projects, and copy the ID (`project-e00…`) of each project you use. A project is in one region:
   Nebius names its default projects `default-project-<region>`, for example
   `default-project-eu-north1`.
3. Open GCPilot. Its first launch opens Settings: type your identifier, the user part of your box
   names (`alice` for `alice-h100-1g-train`). Leave it empty to see every box. Later, open Settings
   from GCPilot's menu-bar icon, then **Settings…**.
4. Click the **Connection** tab. Under **Nebius connection**, type one `region=project-id` entry per
   project, separated by commas (`eu-north1=project-e00example, us-central1=project-u00example`).
   Click **Save**.
5. Sign in. Until the CLI is signed in, the status pill reads `OFFLINE` with Nebius alone, or
   `1 PROJECT FAILED` (one for each Nebius project) beside GCP. Its hover says
   `Nebius sign-in needed`. Click the pill, or **Sign in to Nebius →** under it: Terminal runs
   `nebius iam whoami`, which opens Nebius's sign-in page in your browser. The first time, macOS can
   ask you to let GCPilot control Terminal. When the CLI has no profile yet, GCPilot makes one first.
   A sign-in lasts 12 hours, then the pill asks again.
6. To create Nebius boxes, you need:
   - a Nebius group that can create instances, such as editors or admins (viewers can only list
     and price);
   - an SSH key in `~/.ssh`. To make one: `ssh-keygen -t ed25519`.

   Then, in Add machine, tick a `nebius:<region>` row.

</details>

<details>
<summary><b>Nebius on Windows 11</b></summary>

With your Nebius projects set, GCPilot lists, prices, creates and closes Nebius spot GPU boxes. It
needs no GCP project and no gcloud: set up Nebius alone, or beside GCP. Nebius has no Windows CLI,
so GCPilot runs its Linux CLI in WSL (Windows Subsystem for Linux). These steps have not run on a
Windows machine yet: if a step fails, please open an issue.

1. Install WSL. Open PowerShell with **Run as administrator**, then:

   ```powershell
   wsl --install
   ```

   Restart Windows if it asks. Ubuntu then opens (else, open **Ubuntu** from the Start menu) and
   asks for a new Linux user name and password.
2. In the Ubuntu window, install the Nebius CLI:

   ```bash
   curl -sSL https://artifacts.nebius.cloud/cli/install.sh | bash
   ```

   GCPilot finds it there (`~/.nebius/bin/nebius` in WSL). It needs nothing on the Windows `PATH`.
3. Find your project IDs. In the [Nebius console](https://console.nebius.com), open the list of
   projects, and copy the ID (`project-e00…`) of each project you use. A project is in one region:
   Nebius names its default projects `default-project-<region>`, for example
   `default-project-eu-north1`.
4. Open GCPilot. Its first launch opens Settings: type your identifier, the user part of your box
   names (`alice` for `alice-h100-1g-train`). Leave it empty to see every box. Later, open Settings
   from GCPilot's icon in the taskbar's notification area, then **Settings…**.
5. Click the **Connection** tab. Under **Nebius connection**, type one `region=project-id` entry per
   project, separated by commas (`eu-north1=project-e00example, us-central1=project-u00example`).
   Click **Save**.
6. Sign in. Until the CLI is signed in, the status pill reads `OFFLINE` with Nebius alone, or
   `1 PROJECT FAILED` (one for each Nebius project) beside GCP. Its hover says
   `Nebius sign-in needed`. Click the pill, or **Sign in to Nebius →** under it: GCPilot opens
   Nebius's sign-in page in your browser. When the CLI has no profile yet, GCPilot makes one first.
   A sign-in lasts 12 hours, then the pill asks again.
7. To create Nebius boxes, you need:
   - a Nebius group that can create instances, such as editors or admins (viewers can only list
     and price);
   - an SSH key in `C:\Users\<you>\.ssh`. To make one, in PowerShell: `ssh-keygen -t ed25519`.

   Then, in Add machine, tick a `nebius:<region>` row.

</details>

More on each setting: [Setup](docs/setup.md).

## Screenshots

The Mac app with a sample fleet (made-up boxes, prices and availability). The Tauri app looks the
same.

<table>
<tr>
<td valign="top"><b>Machine details</b><br><img src="docs/screenshots/machine-details-1bfbc385.png" width="316"></td>
<td valign="top"><b>Settings</b><br><img src="docs/screenshots/settings-d0024da2.png" width="420"></td>
</tr>
<tr>
<td valign="top"><b>Add machine</b><br><img src="docs/screenshots/add-machine-c508b3eb.png" width="380"></td>
<td valign="top"><b>Create price alert</b><br><img src="docs/screenshots/price-alert-aeb4d066.png" width="380"></td>
</tr>
</table>

**Notifications:**

- **Box ready**<br><img src="docs/screenshots/toast-ready-fbc5812f.png" width="445">
- **Cheaper box found** (**Request** swaps)<br><img src="docs/screenshots/toast-cheaper-8511b179.png" width="893">
- **Price alert** hit<br><img src="docs/screenshots/toast-price-7bde0e30.png" width="622">
- **Swap started / done**<br><img src="docs/screenshots/toast-swap-19246408.png" width="678"><br><img src="docs/screenshots/toast-swapped-bace90a3.png" width="774">
- **Box gone** (closed, auto-closed, preempted or at its run cap)<br><img src="docs/screenshots/toast-gone-7cd0e45e.png" width="611">
- **Low utilization**<br><img src="docs/screenshots/toast-alert-6651832b.png" width="767">
- **Auto-closing** an idle box: a 2:00 countdown with **Cancel** first, then the delete<br><img src="docs/screenshots/toast-countdown-ebef5fbf.png" width="735"><br><img src="docs/screenshots/toast-autoclose-a58f6f71.png" width="655">
- **Sign-in ran out** (gcloud or the Nebius CLI): a banner with **Sign in** opens once and closes
  itself after 30 s. The widget reads OFFLINE, and one click on **Sign in to … →** runs the sign-in.
  With both clouds set, the other cloud's boxes stay, the pill reads 1 PROJECT FAILED, and a click on
  the pill runs it.<br><img src="docs/screenshots/toast-signin-gcp-8ffa6a8d.png" width="735"><br><img src="docs/screenshots/toast-signin-nebius-9edff7dc.png" width="759"><br><img src="docs/screenshots/signin-gcp-fa88985e.png" width="440"><br><img src="docs/screenshots/signin-nebius-2e75b883.png" width="440">

## Docs

- [Features](docs/features.md): every window, alert and notification, with screenshots.
- [Setup](docs/setup.md): build from source, connect GCP, the IAM roles each feature needs, the
  settings file, Nebius.
- [`swift/`](swift/README.md): the native macOS app (Swift/SwiftUI), the mature build.
- [`tauri/`](tauri/README.md): the Tauri v2 app (Rust + HTML/JS, one codebase) for macOS and
  Windows 11.

## Credits and license

Made by Shaul Shvimmer ([@CallShaul](https://github.com/CallShaul)). [Apache License 2.0](LICENSE).
Forks keep the [NOTICE](NOTICE) file. Pull requests are welcome.

⚠️ Use at your own risk. GCPilot creates and deletes billable cloud VMs, including automatically: idle
auto-close, price alerts that create boxes, and region swaps. Try it on a test project first and keep an
eye on your cloud bill. Provided "as is", without warranty of any kind, under the Apache License 2.0.
