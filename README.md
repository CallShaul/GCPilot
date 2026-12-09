# GCPilot

**Stop paying for idle GPUs.** GCPilot is a desktop widget that shows what every GPU box on GCP and
Nebius costs right now, and can close the idle ones for you.

[![Latest release](https://img.shields.io/github/v/release/CallShaul/GCPilot)](https://github.com/CallShaul/GCPilot/releases/latest)
[![Platforms: macOS 13+ and Windows 11](https://img.shields.io/badge/platforms-macOS%2013%2B%20%7C%20Windows%2011-blue)](#install)
[![License: Apache 2.0](https://img.shields.io/github/license/CallShaul/GCPilot)](LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/CallShaul/GCPilot?style=social)](https://github.com/CallShaul/GCPilot/stargazers)

<p align="center"><img src="docs/screenshots/widget-67f49efd.png" width="440"></p>

- **See what every box costs, live:** <span>$</span>/hr, GPU and CPU use, and network traffic, for
  GCP and Nebius boxes side by side.
- **Close idle boxes:** low-utilization alerts, with opt-in auto-close and Slack.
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

GCPilot needs the [gcloud CLI](https://cloud.google.com/sdk/docs/install), signed in with
`gcloud auth login`, and its beta component (`gcloud components install beta`) for Add machine's
availability, preemption and newer-GPU quota columns.

On an Intel Mac, or for updates in one click, [build from source](docs/setup.md#build-from-source).

## First run

1. The first launch opens Settings: enter your identifier, the user part of your box names
   (`alice` for `alice-h100-8g-train`).
2. In Settings › Connection, set `projectIDs`: the GCP projects to scan.

The widget then shows your boxes. To create boxes, see exact billing or add Nebius, read
[Setup](docs/setup.md).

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
