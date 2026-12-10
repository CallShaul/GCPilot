# GCPilot for Windows 11 and macOS

A Tauri v2 port of the Mac app in [`../swift/`](../swift/), so one codebase runs on **Windows 11
and macOS**. The Rust code follows the Swift logic closely (gcloud / REST / JWT auth, SkyPilot +
Cloud Billing pricing, audit-log cost reconstruction, gcloud provisioning). The frontend is plain
HTML/CSS/JS: **no Node or bundler, only Rust to build.**

The widget, tray icon, Add machine, price alerts, machine details, alerts, Slack, Team GPU usage,
the commitment advisor, the BigQuery billing export, launch at login and updates work as in the Mac
app (see its README). Both apps read and write the same settings file with the same keys; see
[Settings file](../docs/setup.md#settings-file). Settings' **Load…** imports the shareable keys from a JSON file, as in the Mac
app; its **Save to Downloads** writes them to `gcpilot-settings.json` in your Downloads folder (the
Mac app asks where).

## Prerequisites

- **Rust** (stable): <https://rustup.rs> (`winget install Rustlang.Rustup` on Windows).
- Windows: Microsoft C++ Build Tools with the "Desktop development with C++" workload, which Rust's
  MSVC toolchain needs to link (e.g. `winget install Microsoft.VisualStudio.2022.BuildTools --override
  "--passive --wait --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"`).
- **gcloud CLI** on `PATH`, logged in (`gcloud auth login`). Creating, closing and SSH always go
  through it; the API reads can use a service-account key instead (see Authentication). Add
  machine's availability, preemption and newer-GPU quota columns need its beta component:
  `gcloud components install beta` (with a package-manager install of gcloud, its matching beta
  package). Without it those columns read `—`.
- Windows 11 ships the WebView2 runtime. macOS also needs the Xcode command line tools
  (`xcode-select --install`).

The setup scripts and `install.sh` install the Tauri CLI (`cargo install tauri-cli`) when it is
missing.

## Build and run

```bash
git clone https://github.com/CallShaul/GCPilot.git
cd GCPilot/tauri
```

**macOS**

```bash
./install.sh         # build "GCPilot (Tauri).app", install it to /Applications (~/Applications without admin rights), launch it
./setup.sh dev       # or run a dev build
./setup.sh build     # or build a release bundle
```

`install.sh` also records the clone as `repoPath` in the settings file, which the in-app **Update**
uses (it runs `update.sh`: fast-forward to `origin/main`, then `install.sh`).

**Windows (PowerShell)**

```powershell
powershell -ExecutionPolicy Bypass -File .\setup.ps1 dev      # run a dev build
powershell -ExecutionPolicy Bypass -File .\setup.ps1 build    # build the NSIS installer and gcpilot.exe
```

Windows' default execution policy (Restricted) refuses a plain `./setup.ps1`; the `-ExecutionPolicy
Bypass` above applies to that one run (or allow local scripts once with
`Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`). To install, run the
`GCPilot_<version>_x64-setup.exe` that `build` leaves in `src-tauri\target\release\bundle\nsis\`.

The in-app Update rebuilds only on macOS (it runs `update.sh`). On Windows, update with `git pull`
and a new build; there, the in-app Update opens the download page, as it does in a downloaded app. `setup.ps1` does not record `repoPath`, so for the team template
(`<repoPath>\gcpilot-settings.json`) set `repoPath` in `%APPDATA%\GCPilot\gcpilot-settings.json`
by hand, with forward slashes (`"repoPath": "C:/dev/GCPilot"`) or every backslash doubled.

Release artifacts land in `src-tauri/target/release/bundle/`. The icon set is committed; after
changing `src-tauri/icons/logo.png`, run `cargo tauri icon src-tauri/icons/logo.png`, delete the
`icons/android` and `icons/ios` it also writes, and commit the rest.

## Platform notes

- **Tray icon**: the badge's count sits beside the oval on macOS, with the boxes' total $/hr in whole dollars above it (`87$` for
  $86.72/hr; none while the count is "?" or 0), and under the oval in Windows' square icon, which has no
  room for the total (the hover has it), black on a light bar and white on a dark one, repainted when the theme changes. While the
  count is unknown (offline, signed out, or a project failed to list) the oval is gray and the count
  is "?", and the hover's first line says why. An orange number at the bottom-left counts the create
  requests still trying to get a box (failed ones don't count; none at 0): left of the oval on macOS,
  in the band under it on Windows. Rust has no font, so the digits, "?" and "$" are drawn
  with a built-in stroke font, and the white chip on the oval from the Swift app's numbers (`tray.rs`).
- **Tray hover** is a small borderless window (`traytip.html`), not the native tooltip, which
  Windows caps at 128 characters. It sits below the macOS menu bar and above the Windows taskbar.
- **Tray clicks**: a right click opens the menu at once, a left click after 500 ms, since a
  double-click shows or hides the widget.
- **Network**: the REST calls use the OS proxy settings and trust store, as the Mac app's do, so a
  company proxy or TLS inspection (a company root CA) works.

## Authentication

The API reads use the first of: a service-account key in the OS keychain (service `GCPilot`,
account `saKey`; the Mac app's README shows how to store one on macOS), else one file (`saKeyPath`
when set, else `$GCP_SA_KEY`, else `~/.config/gcpilot/sa-key.json`); else your gcloud login. Keys
get read-only scopes, plus BigQuery for the billing-export query.
On Windows, keep the key in a file: set `saKeyPath` (or put it at
`%USERPROFILE%\.config\gcpilot\sa-key.json`). Credential Manager holds at most 2560 bytes (1280
characters, stored as UTF-16), less than a service-account key.
When a poll fails on auth, the widget's **Sign in to GCP →** opens `gcloud auth login` in a
terminal. The IAM roles each feature needs are in [Permissions](../docs/setup.md#permissions).

## Storage

- Settings: the shared file (`~/.config/gcpilot/gcpilot-settings.json` on macOS,
  `%APPDATA%\GCPilot\gcpilot-settings.json` on Windows). The app re-reads it when the other app
  writes it, and each save writes only the keys it changed.
- The Slack webhook: the OS keychain (service `GCPilot`, account `slackWebhook`).
- App state, in `~/Library/Application Support/GCPilot/` or `%APPDATA%\GCPilot\`: `settings.json`
  (widget width, notes, the dismissed update), `pending.json` (creates in progress, resumed after a
  restart), `alerts.json` (price alerts) and the cached price catalog.

## Layout

```
tauri/
├─ install.sh, update.sh    # macOS install / in-app update
├─ setup.sh, setup.ps1      # build scripts (macOS / Windows)
├─ src/                     # frontend, one html/js/css set per window (shared: common.js, base.css,
│                           #   provision-form.js) — no build step
└─ src-tauri/
   ├─ Cargo.toml, tauri.conf.json, build.rs, capabilities/
   ├─ icons/                # logo.png source and the set cargo tauri icon made from it
   └─ src/
      ├─ model.rs           # shared types (Snapshot, Row, …)
      ├─ config.rs          # constants, display map, GPU / zone catalog
      ├─ settings.rs        # the shared settings file, keychain, profiles
      ├─ auth.rs            # gcloud token, service-account JWT, exec, tool discovery
      ├─ gcp.rs             # Compute list, offered zones, Monitoring, audit logs, idle disks
      ├─ client.rs          # poll orchestration, rates, caches
      ├─ pricing.rs         # SkyPilot catalog (money-critical)
      ├─ billing.rs         # BigQuery billing export (money-critical)
      ├─ billing_catalog.rs # Cloud Billing SKUs (money-critical)
      ├─ transfer.rs        # data transfer: the estimate, then the bill (money-critical)
      ├─ windows.rs         # accrued-cost windows and leaderboard
      ├─ provisioning.rs    # gcloud create / delete, capacity advice, quotas
      ├─ pending.rs         # creates in progress
      ├─ alerts.rs          # price alerts
      ├─ advisor.rs         # commitment advisor
      ├─ gpuprobe.rs        # nvidia-smi and box stats over gcloud ssh
      ├─ tray.rs            # tray badge and hover text
      ├─ updater.rs         # version check
      └─ lib.rs, main.rs    # windows, tray, poll loop, commands
```

Tests: `cd src-tauri && cargo test`, and `node src/selfcheck.mjs` for the frontend's region ranking and
usage-plot steps.
