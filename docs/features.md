# Features

[Back to the README](../README.md) · [Setup](setup.md)

The Mac app with a sample fleet (made-up boxes, prices and availability). The Tauri app looks the
same.

<table>
<tr>
<td valign="top"><b>Machine details</b><br><img src="screenshots/machine-details-1bfbc385.png" width="316"></td>
<td valign="top"><b>Settings</b><br><img src="screenshots/settings-d0024da2.png" width="420"></td>
</tr>
<tr>
<td valign="top"><b>Add machine</b><br><img src="screenshots/add-machine-c508b3eb.png" width="380"></td>
<td valign="top"><b>Create price alert</b><br><img src="screenshots/price-alert-aeb4d066.png" width="380"></td>
</tr>
</table>

- [Widget](#widget)
- [Tray icon](#tray-icon)
- [Add machine](#add-machine)
- [Price alerts](#price-alerts)
- [Machine details](#machine-details)
- [Alerts](#alerts)
- [Notifications](#notifications)
- [Leaderboard](#leaderboard)
- [Windows and Settings](#windows-and-settings)
- [Updates](#updates)

## Widget

Total <span>$</span>/hr and GPUs; per box uptime, GPU/CPU %, <span>$</span>/hr and network in/out.

- Titled GPU Cloud Pilot, with G, C and Pilot bright and the other letters faint, so it reads
  GCPilot. Beside a long status pill the title shrinks, down to 70%, and nothing in its header wraps.
- The NET MB/s column turns blue at 1 MB/s or more. It is live from the SSH probe's 1-s sample,
  refreshed about every 90 s, else from Cloud Monitoring, 2-3 min behind. Settings › "Count network
  traffic as activity" (on by default) keeps such a box out of the idle alert.
- It also shows boxes being created, idle disks and your price alerts.
- Data transfer: one line shows the paid data transfer of Google's billing month in every scanned
  project, for example `⇅ Transfer Dec: $110.88 validated + ~$5.55 estimated`. With no project set,
  the line does not show.
  - First it estimates: Google's live traffic counters (Cloud Monitoring) times Google's list prices,
    every 10 minutes. It counts traffic to the internet (other clouds, such as Nebius, included)
    from buckets and boxes, and box traffic between regions. An estimate starts with `~`.
  - Then it validates: with the billing export set, the billed cost of each transfer line replaces
    the estimate up to the newest bill line (a few hours to a day behind), and the estimate covers
    only the time after it. Traffic between zones, and a box that reads a bucket in another region,
    show only once validated.
  - The line turns amber, and the estimate reads `+` (at least that much), when a project's
    counters could not be read or some traffic has no list price. Hover for the GiB and dollars of
    each kind.
- Optional spend windows and per-user leaderboard, from the audit logs: a box stops counting at a
  stop or preemption and again from a restart.
- A status pill reads LIVE, STALE (the last refresh did not finish), OFFLINE (no project of either
  cloud answered), N PROJECTS FAILED (the other projects' boxes still show), NO PROJECTS, BILLING
  FAILED or COST PARTIAL (the audit history of a scanned project was denied or cut short, so totals
  can undercount, whether or not a box of yours runs there now). GCP and Nebius count the same: when
  all of GCP fails (a gcloud sign-in that ran out), the Nebius boxes still show, with `GCP: <reason>`
  as one failed project, and a click on the pill runs the sign-in that failed.

## Tray icon

Hover for machines, click for the menu, double-click to show or hide the widget. Always there. It
remembers the mode and Keep on top. Show Widget puts the widget back where it was, moved fully onto
the screen when a part of it would be off it, and a widget that grows keeps its top edge in place.

A white chip on an oval, with a thin white edge that keeps it visible on a coloured menu bar. The
oval's colour: your boxes' average utilization, red → amber → green.
Blue: no boxes running. Gray with ?: the box count is unknown (offline, signed out, or a project
failed to list). Gray with a number: no reading yet. Number: boxes billing now; above it, their
total <span>$</span>/hr in whole dollars (87<span>$</span> for <span>$</span>86.72/hr; not on
Windows' square tray icon, where the hover has it). Orange number at the bottom-left: create
requests still trying to get a box.

<img src="screenshots/menu-bar-icon-ba431464.png" width="768">

Hover lists every machine:

```
GCPilot · 3 boxes · avg 66% · $73.18/hr
alice-h200-8g-eval · 8×H200 · spot · GPU 40% · $47.02/hr
alice-h100-8g-train · 8×H100 · spot · GPU 92% · $25.62/hr
alice-e2-standard-16 · CPU · on-demand · CPU 67% · $0.54/hr
```

## Add machine

11 GPU types or a CPU family, spot or on-demand, priced per region.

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

## Price alerts

Notify, or create the box, when a shape reaches a target <span>$</span>/hr; or swap to a cheaper
region.

- The cheaper-region watch covers your own boxes (see [Alerts](#alerts)) in the provisioning
  project. A swap builds the replacement from the active provisioning profile (project, image,
  service account, network), not from the old box.
- A box GCP runs as flex-start (DWS) shows as `dws` and is never swapped, nor is a box with a
  run-time cap (its replacement would run without the cap).
- Closing a box cancels a swap still waiting to replace it.

## Machine details

Per-GPU use, power, temperature and memory; history plots; close. Also CPU/RAM/disk, a note, copy
name/IP/SSH and open a terminal. When a box answers SSH but `nvidia-smi` lists no GPU, it shows
"GPUs not responding" with nvidia-smi's message in red, not 0% and dashes.

## Alerts

Low utilization (GPU/CPU), opt-in idle auto-close, a Slack webhook.

- Auto-close, swaps and the cheaper-box watch cover only your own boxes: names that have your
  identifier as dash-separated part(s) followed by the machine's shape, as Add machine names them.
  `alice` owns `alice-h100-8g-train`, `alice-rtx-pro-6000-8g-x` and `sky-mig-3f9a-alice-h100x8-…`,
  not `malice-…`, `alice2-…`, `alice-dev` or `alice-chen-h100-8g-…` (which is `alice-chen`'s). Never
  watch-list boxes, and nothing while the identifier is empty.
- The SSH probe reaches your own boxes and the watch list's only.
- Auto-close uses the low-utilization rule (GPU and/or CPU, with network traffic counting as
  activity when that setting is on) and needs an unbroken idle stretch: a poll with no reading
  starts the count again.
- Auto-close counts down before it deletes. When a box has been idle for the set time, a red banner
  shows `AUTO-CLOSING <box> in 2:00 — idle < 10% for 30 min`, its time left ticking, with **Cancel**.
  At 0:00 the box is deleted as before: the same delete, the red
  `AUTO-CLOSING <box>: idle < 10% for 30 min` banner, its sound and the Slack post. **Cancel** deletes
  nothing, and the box's idle time starts again from zero. The countdown also stops, and nothing is
  deleted, when the box goes above the threshold, is no longer listed, or auto-close is switched off
  or its threshold or duration changes.

## Notifications

Box ready, cheaper box, price alert, swap, box gone, low utilization, auto-close, sign-in. Each toast
has a copy button. Every toast about a box names its hardware after its name: `(8×H100)`, or
`(64 cores CPU)` for a CPU box. A toast's text is one line when it fits; else two lines of about the
same length, and the toast is only as wide as its longer line (more lines only when two cannot hold
the text). Lines break only at spaces, and a toast's text is at most 60% of the screen wide (1000 pt
at most). Green is good news (box ready, cheaper box, price alert, swap), orange is box gone, low
utilization and a sign-in that ran out, red is auto-close. Box ready and box gone close after 8 s. Low
utilization, a price alert, a swap, the auto-close delete and a sign-in close after 30 s. A cheaper-box
offer and a countdown stay until you act.

- **Box ready**<br><img src="screenshots/toast-ready-fbc5812f.png" width="445">
- **Cheaper box found** (**Request** swaps)<br><img src="screenshots/toast-cheaper-8511b179.png" width="893">
- **Price alert** hit<br><img src="screenshots/toast-price-7bde0e30.png" width="622">
- **Swap started / done**<br><img src="screenshots/toast-swap-19246408.png" width="678"><br><img src="screenshots/toast-swapped-bace90a3.png" width="774">
- **Box gone** (closed, auto-closed, preempted or at its run cap)<br><img src="screenshots/toast-gone-7cd0e45e.png" width="611">
- **Low utilization**<br><img src="screenshots/toast-alert-6651832b.png" width="767">
- **Auto-closing** an idle box: a 2:00 countdown with **Cancel** first, then the delete<br><img src="screenshots/toast-countdown-ebef5fbf.png" width="735"><br><img src="screenshots/toast-autoclose-a58f6f71.png" width="655">
- **Sign-in ran out** (gcloud or the Nebius CLI): a banner with **Sign in** opens once and closes
  itself after 30 s. The widget reads OFFLINE, and one click on **Sign in to … →** runs the sign-in.
  With both clouds set, the other cloud's boxes stay, the pill reads 1 PROJECT FAILED, and a click on
  the pill runs it.<br><img src="screenshots/toast-signin-gcp-8ffa6a8d.png" width="735"><br><img src="screenshots/toast-signin-nebius-9edff7dc.png" width="759"><br><img src="screenshots/signin-gcp-fa88985e.png" width="440"><br><img src="screenshots/signin-nebius-2e75b883.png" width="440">

## Leaderboard

The per-user leaderboard and Team GPU usage credit a box to a user by its name: the first
dash-separated part that isn't a GPU shape (`h100`, `8g`), a run hash, a number or an infra word
(`sky`, `worker`, …). So name boxes `<user>-…` (`alice-h100-8g-train` → `alice`). Add machine names
them `<identifier>-<type>-<count>g-<suffix>` (`<count>c`, its vCPUs, for a CPU type); with an empty
identifier that is `gpu-…`, credited to `gpu`. The identifier is kept as GCE spells names (lowercase
letters, digits and `-`: `Alice.Smith` → `alice-smith`), so it matches the boxes made from it.
**GPU boxes only** (Settings) keeps running CPU-only VMs (GKE nodes, servers) out of the widget, Team
GPU usage and the leaderboard.

## Windows and Settings

A double-click anywhere in a window or popup closes it, except in a field you type in. Right-click a
box's details window for **Refresh**. Settings has a Connection tab (how the app reaches GCP) and a
Settings tab (the rest).

## Updates

Once a day (and from Settings › Check for updates) the app compares its version with the one on
`main`, and offers **Update** when a newer one exists.

- **A downloaded app** reads the version on GitHub, and its **Update** opens the newest release's
  download page. A release is built for each new version on `main`; until that build ends, the page
  still shows the version before. A download is not checked against `allowed_signers`: it is the
  file GitHub serves.
- **A source install on a Mac** reads `origin/main` of the clone it was installed from, and its
  **Update** fast-forwards the clone and reinstalls. It installs only when the newest `origin/main`
  commit has a good SSH signature from a key in [`allowed_signers`](../allowed_signers), read from
  the copy already installed, so a push cannot vouch for itself. An OpenPGP or X.509 signature
  never counts, whatever your own gpg says of it, and a checkout without `allowed_signers` installs
  nothing; `test_update_signature.sh` tests this. To publish, sign your commits
  (`git config gpg.format ssh`, `user.signingkey`, `commit.gpgsign true`); a new signer's key is
  added to `allowed_signers` in a commit signed by a key already listed.
- **A source build on Windows** updates by hand (see [Build from source](setup.md#build-from-source));
  its **Update** opens the download page.
