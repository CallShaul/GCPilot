# GCPilot for macOS

A floating macOS widget that shows your Google Cloud **GPU boxes, spend and utilization** live,
and creates and closes boxes from the desktop.

A SwiftUI + AppKit app, built with Swift Package Manager, no third-party dependencies.

---

## Install

```bash
git clone https://github.com/CallShaul/GCPilot.git ~/GCPilot
cd ~/GCPilot/swift
./install.sh          # builds GCPilot.app, installs it to /Applications (~/Applications without admin rights), launches it
```

`install.sh` also records the clone as `repoPath` in the settings file, for updates and the team
template. To update: Settings › Updates › **Update now**, or `git pull && ./install.sh`.

Other ways to run, from this folder:
- `bash make_app.sh`: build `GCPilot.app` here without installing it.
- `swift build && .build/debug/GCPilot`: run the bare binary (dev).

### Requirements
- macOS 13 (Ventura) or newer.
- **Xcode command line tools** (`xcode-select --install`), which provide `swift`.
- **gcloud CLI**, logged in (`gcloud auth login`). Creating, closing and SSH always go through it.
  Add machine's availability, preemption and newer-GPU quota columns need its beta component:
  `gcloud components install beta` (with a package-manager install of gcloud, its matching beta
  package). Without it those columns read `—`.
- Optional: a **service-account key** for the read-only API calls (see Authentication).
- **SkyPilot is not required.** The app downloads and caches the public SkyPilot price catalog.

---

## The widget

- **Burn rate** (`$X/hr`, the sum of every counted box's rate) and **GPU count**.
- **Status pill**: `LIVE` · `OFFLINE` (no project of either cloud answered) · `STALE` (a poll has not
  come back) · `N PROJECTS FAILED` (the other projects are still shown; all of GCP down beside Nebius
  is one, `GCP: <reason>`) · `BILLING FAILED` (the BigQuery
  query failed, so the windows show GPU-hours) · `COST PARTIAL` (audit logs denied for a project) ·
  `NO PROJECTS`.
- **Rows**: name · uptime · GPU or CPU % · $/hr (`?/hr` when nothing prices it). `✎` marks a box
  with a note. Long lists collapse to "+N more". Click a row for its details.
- **Boxes being created**: a create walks its zones until one lands (spot keeps retrying, 30 s
  between passes). ✕ cancels it (after a confirm). It is saved, so it resumes after a restart.
- **Idle disks** (`💾 N idle disks`): disks that bill with nothing running on them.
- **Accrued spend** (DAY / WEEK / MONTH / 6MO / YEAR) and a per-user **leaderboard**: off by
  default, turned on in Settings › Widget sections.

### Machine details
Click a box. **MACHINE**: type, region, uptime, IP and a note. **CPU & RAM**: box CPU (with the raw
load average and core count), RAM and disk, live over SSH, since GCP publishes no CPU or RAM metric
for these boxes. **GPUS**: per-GPU utilization, memory, power and temperature, live from
`nvidia-smi` over SSH with Cloud Monitoring as the fallback, and a history plot (GPU / PWR / TMP /
CPU / RAM; CPU and RAM come from GCPilot's own SSH samples, kept 6h). **ACTIONS**: Copy SSH, Open
(in Terminal), Unwatch (for watch-list boxes), and **Close machine** (confirmed).

### Menu
Right-click the widget or click the menu-bar icon: Hide / Show Widget · Keep on top of other
windows (while shown) · Add machine · Create price alert · Team GPU usage · Commitment advisor ·
Refresh now · Settings · Exit.

### Menu-bar icon
- Always there; **Hide Widget** leaves it as the whole UI, and **Show Widget** brings the widget
  back where it was, moved inside the screen when any part of it would be off it. Both that choice and Keep on top are remembered. Polling, alerts, toasts and
  auto-close run the same either way. If the menu bar hides the icon (notch overflow, or GCPilot
  switched off in System Settings › Menu Bar), open GCPilot.app again to bring the widget back.
- **Icon**: a white chip on an oval coloured by your boxes' average utilization,
  red (idle) → amber → green (busy). A GPU box counts its mean GPU util, a CPU-only box its CPU %,
  and a box with no reading is skipped. Blue: no boxes running. Gray with ?: the box count is
  unknown (offline, signed out, or a project failed to list). Gray with a number: no reading yet.
  The small number at its bottom-right is how many boxes are billing now, and the one at its
  top-right their total $/hr in whole dollars (`87$` for $86.72/hr, `86$` for $86.49; none while the
  count is "?" or 0). The orange one at its bottom-left is how many create requests are still trying
  to get a box (failed ones don't count; none at 0).
- **Hover**: one line per box, e.g. `GCPilot · 3 boxes · avg 37% · $50.29/hr`, then
  `alice-h100-8g · 8×H100 · spot · GPU 61% · $47.02/hr` (`util —` with no reading). When the count
  is unknown the first line says why: `GCPilot · OFFLINE — <error>` (signed out included), or
  `⚠ project <id>: <reason> — box count unknown`, one per project that failed to list. The Tauri app
  prints the same text; `selfcheck.sh` pins the shared fixture.
- **Click**: a right click opens the menu at once; a left click opens it after the double-click
  interval, since a **double-click** shows or hides the widget. Double-clicking the widget hides it.

---

## Features

### Monitoring and cost
- Live per-box rate from the **SkyPilot price catalog** (per region, spot and on-demand),
  downloaded and cached. Optional live GPU prices from the **Cloud Billing Catalog**. **Manual
  overrides** win over both.
- Accrued windows reconstructed from **Cloud Logging audit** history, or **billing-exact** from a
  **BigQuery billing export**. If that query fails, the windows show GPU-hours, never estimated
  dollars, and the pill reads `BILLING FAILED`.
- Per-user **leaderboard** over weekly / monthly / 6-month / yearly windows.

### Machines
- **Add machine**: H100 (1/2/4/8), H100-MEGA (8), H200 (8), A100 (1/2/4/8/16), A100-80 (1/2/4/8),
  B200 (8), GB200 (4; Arm64, so it needs an arm64 boot image), L4 (1/2/4/8, on g2), RTX PRO 6000
  (1/2/4/8, on g4), T4 (1/2/4) and V100 (1/2/4/8) on n1 hosts, or an n2-standard / n2-highmem /
  e2-standard CPU box. Spot or
  on-demand; Area (all / US / international / Americas / Europe / Asia-Pacific / Middle East / Africa); boot
  disk 20–4000 GB (starting at `provisionBootDiskGB`, 100 unless set); name
  `<identifier>-<type>-<count>g-<suffix>` (`<count>c` for a CPU type's vCPUs). With two or more
  provisioning profiles, an Environment picker chooses one.
- **Price by region**: per region the $/hr, obtainability now, (spot) 30-day preemption and GPU
  quota left (obtainability is spot only: GCP's capacity advice takes no on-demand). Tick regions to
  try only their zones, in the table's order (best availability, then cheapest), or use **All** /
  **Cheapest**. None ticked walks every region in the table, in that same order, so not US first;
  to keep creates in your part of the world, pick an Area or set `provisionZones`.
- **Zones**: the GPU type's own list, or `provisionZones` when set, limited to the zones GCP's live
  machine-type list offers the box in (an n1 host's: the accelerator list). A CPU type goes wherever
  GCP offers its machine type; a built-in list of 11 zones stands in only when that check fails.
- **Run for** (default **no cap**): a cap adds `--max-run-duration` and the Spot termination action
  (DELETE or STOP), so GCP ends the box at it. STOP on a type with local SSDs (A3, A2 Ultra, A4,
  A4X) also discards them at the cap, which GCP requires.
- **Close** a box from its details (confirmed).
- **Idle auto-close** (opt-in): deletes a box that stays below a GPU % for a set time. ⚠︎ Deletes
  the box. Only boxes whose name has your identifier as a dash-separated part, never watch-list
  boxes; off while the identifier is empty (swaps and the cheaper watch likewise).

### Alerts
- **Low utilization**: banner + sound when a box stays below your threshold for a set time. It
  judges GPU, CPU or both (both = only when GPU AND CPU are low), combining a box's GPUs by
  min / average / median / max.
- **Preemption / box-ready** banners, held while a project fails to list (its boxes aren't gone).
- **Slack**: an Incoming Webhook gets low-util, auto-close and preemption / ready events. "Send test
  message" included.
- **Price alerts** (menu › Create price alert): watch a GPU shape, spot or on-demand, for a target
  $/hr in an obtainable region, then notify or create the box. The target follows prices until you
  type one. On-demand and T4/V100 alerts fire on price alone, since GCP's capacity advice covers
  spot only and can't see attached GPUs. Or watch your own boxes (those your identifier owns, in the
  provisioning project) for a region at least $X/hr cheaper, and optionally swap: the cheaper box is
  created from the active provisioning profile (not copied from the old box), and the pricier one
  deleted once it is up.

### Team and planning
- **Team GPU usage**: every box in the scanned projects, grouped by user, with utilization. The
  user is read from the box name (see [Leaderboard](../docs/features.md#leaderboard)): name boxes
  `<user>-…`.
- **Commitment (CUD) advisor**: advisory-only guidance from your observed usage. It never buys
  anything, and shows the worst-case term liability.

### App
- **Launch at login** (a macOS login item).
- **Check for updates** compares `origin/main`'s version with yours; **Update now** pulls, rebuilds
  and relaunches a source install, and opens the download page of a downloaded app.
- **Keep on top**: float above all Spaces and full-screen apps, or act as a normal window.
- Resizable width, saved at every resize step and kept after a restart; the height fits the content.

---

## Settings

Right-click → **Settings…** (or ⌘,). The first run opens it for your identifier. Settings live in
the file both apps share (see [Settings file](../docs/setup.md#settings-file)); the Slack webhook
is in the login keychain.

| Tab | Section | What it does |
|---|---|---|
| Settings | **Machine name identifier** | Username substring that marks your boxes (anywhere, case-insensitive), kept as GCE spells names (`Alice.Smith` → `alice-smith`). Empty = every box. **GPU boxes only** hides running CPU-only VMs. |
| Settings | **Watch list** | Extra boxes to always show: an IP or part of a name. |
| Settings | **Refresh interval**, **Startup**, **Widget appearance**, **Updates** | Poll every 10/30/60 s, launch at login, opacity, update check. |
| Settings | **Hardware-utilization alert**, **Idle auto-close** | Readings, aggregation, threshold, duration. |
| Settings | **SSH probe** | Whether the widget SSHes each shown box every ~90 s for live GPU/CPU (on by default; off while the identifier is empty). |
| Settings | **Widget sections**, **Leaderboard**, **Notifications**, **Slack alerts** | Spend panels, banners, webhook. |
| Settings | **Manual pricing** | Your own `$/hr` per region and machine type, spot and on-demand separately; the Cloud Billing Catalog toggle. |
| Connection | **GCP connection** | Org name, projects to scan, optional service-account key file path (a key in the keychain wins over it). |
| Connection | **Cloud Billing export (BigQuery)** | Enable, table id (`project.dataset.table`), query project. |
| Connection | **Provisioning** | Project and boot image (required to create), service account, startup script, metadata, network / subnet / subnet project, labels, tags, zones, spot termination, SSH via, external IP, OS Login, GPU driver (Deep Learning VM images only), and the extra create flags, read-only (set in the settings file). With a profile active, the fields are that profile's and Save writes them to it. |

**Save to file…** / **Load…** export and import the shareable keys (projects, provisioning, billing,
pricing), never your identifier, webhook or alert settings.

---

## How the numbers are computed

- **Live $/hr**: each running box's rate: manual override → SkyPilot catalog (machine row, plus the
  GPU row for g2 and n1 boxes) → unpriced (`?`).
- **Accrued windows / leaderboard**: audit-log create/delete intervals of torn-down boxes plus
  current uptime, priced the same way; or the BigQuery billing export (`cost + credits` over
  `currency_conversion_rate`, so US dollars; Compute Engine rows of the scanned projects;
  partition-pruned) when it is on.
- **Utilization**: Cloud Monitoring `gpu/sm_utilization` per GPU. Machine details prefer live
  `nvidia-smi` over SSH (the only source of GPU memory). Box CPU and RAM come only from that SSH
  probe, which also runs on every shown box every ~90 s unless Settings › SSH probe is off or the
  identifier is empty.

---

## Authentication

The API reads use the first of:
1. **A service-account key**: the keychain item (service `GCPilot`, account `saKey`), else one
   file: the path in Settings when set, else `$GCP_SA_KEY`, else `~/.config/gcpilot/sa-key.json`.
   Read scopes only, plus BigQuery for the billing query.
2. **Your gcloud login** (`gcloud auth print-access-token`).

To put a key in the keychain without it ever being a command-line argument (which `ps` shows to
any local user) or on the clipboard (which Universal Clipboard and clipboard managers copy), hand
it to `security` on stdin, hex-encoded; then check the keychain holds it and delete the file:

```bash
python3 -c 'import json;k=json.load(open("key.json"));c="add-generic-password -U -s GCPilot -a saKey -X "+json.dumps({f:k[f] for f in ("client_email","private_key","token_uri") if f in k},separators=(",",":")).encode().hex();assert len(c)<4095,"key too long for security -i: keep it in a file";print(c)' | security -i
security find-generic-password -s GCPilot -a saKey -w | python3 -c 'import json,sys;assert json.load(sys.stdin)["private_key"]==json.load(open("key.json"))["private_key"]' && rm key.json
```

`security -i` splits a line longer than 4095 bytes into two commands, so only the three fields the
app reads go in (a 2048-bit key, what GCP issues, makes a ~3.8 KB line); a longer one is refused,
and then a `0600` key file whose path you set in Settings is the way. `-U` replaces a key stored
before. The second line deletes the file only once the keychain returns the same key.

Creating, closing, SSH and the capacity checks run the gcloud CLI as its active account. The IAM
roles each feature needs are in [Permissions](../docs/setup.md#permissions).

---

## Security

- **No keys or secrets in the code.** Auth is your gcloud login or a key you supply.
- The Slack webhook is kept in the login keychain; the settings file is written `0600` in a `0700`
  directory.
- The BigQuery table id and project ids are **injection-guarded** before they reach SQL.
- Machine names are sanitized to GCE's naming rule, and background gcloud calls take an argument
  list, not a shell string. Open in Terminal and Sign in quote each word, and refuse a word with a
  quote, `;`, `$` or backslash in it.
- A service-account key pasted into any field never reaches the settings file: Save, Load… and the
  team template all drop it, and Save to file… never exports one.
- Extra create flags (`provisionCreateFlags`, shown read-only in Settings) take `--flag` or
  `--flag=value` only, never one that reads a local file (every `…-file` flag, such as
  `--metadata-from-file`) or changes the account, configuration, impersonated service account,
  project, billing project or zone. A create with one fails and names the flag.
- Destructive actions (close, auto-close) are **confirmed** or **opt-in**.

---

## Development

```bash
swift build            # compile
bash selfcheck.sh      # self-checks (must end in SELF-CHECK PASSED)
```

`selfcheck.sh` compiles the non-UI files and runs assertion demos against a temp settings file
(`$GCPILOT_SETTINGS`), never the real one, then typechecks every file, the UI too, for macOS 13 with
warnings as errors. Keep its file list current when you add a non-UI source file. `sdkenv.sh` picks a
working SDK when the command line tools lack the SwiftUI macro plugin.
