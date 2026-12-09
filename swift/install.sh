#!/bin/bash
# Build GCPilot.app and install it to /Applications (~/Applications without admin rights), then (re)launch it.
set -euo pipefail
cd "$(dirname "$0")"

# When run as part of an in-app self-update, echo phase names to $UPDATE_PROGRESS so the
# update popup can show progress. No-op for a normal manual install.
progress() { [ -n "${UPDATE_PROGRESS:-}" ] && printf '%s' "$1" > "$UPDATE_PROGRESS" || true; echo "$1"; }
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"   # GUI-launched self-update inherits a minimal PATH

progress building
bash make_app.sh
APPS=/Applications; [ -w "$APPS" ] || { APPS="$HOME/Applications"; mkdir -p "$APPS"; }   # a standard user can't write /Applications
DEST="$APPS/GCPilot.app"

# Record this clone's REPO ROOT (not this swift/ subdirectory - Updater.gitContents() checks
# for a .git dir here, and Settings.migrate() reads the team template
# <repoPath>/gcpilot-settings.json, which only exists at the root) in the settings file both apps
# share, so "Check for updates" can read origin/main via git (works for a private fork) and the team's
# provisioning profile loads. Only that key changes, written as the apps write it (temp file + rename,
# so a running app never reads half a file; dir 0700 / file 0600), as tauri/install.sh does.
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || (cd .. && pwd -P))"   # a source ZIP is no git clone
SETTINGS="$HOME/.config/gcpilot/gcpilot-settings.json"
python3 - "$SETTINGS" "$REPO_ROOT" <<'PY' || echo "warning: could not record repoPath in $SETTINGS (not a JSON object?)"
import json, sys, os
path, repo = os.path.realpath(sys.argv[1]), sys.argv[2]   # a symlinked file (dotfiles) is written through, not replaced
os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
os.chmod(os.path.dirname(sys.argv[1]), 0o700)   # an existing ~/.config/gcpilot too; never a symlink target's dir (a dotfiles repo)
text = open(path).read() if os.path.exists(path) else ""
d = json.loads(text) if text.strip() else {}   # empty = {} as in both apps; unparseable → abort, never clobber
d["repoPath"] = repo
tmp = "%s.%d.tmp" % (path, os.getpid())
with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
    json.dump(d, f, indent=2, sort_keys=True)
os.replace(tmp, path)
PY

# Install atomically: stage the new bundle NEXT TO the target while the old app is still running,
# so a failed copy never destroys the working install. Only once it's staged do we kill the old
# instance, swap it in (fast mv on the same volume), and relaunch a fresh process.
progress installing
BIN="$DEST/Contents/MacOS/GCPilot"   # anchored to the install dir so pkill can't hit a repo/dev build
rm -rf "$DEST.new"
cp -R GCPilot.app "$DEST.new"
# Don't leave the build copy in the repo — Spotlight/Launchpad would index it as a duplicate "GCPilot".
rm -rf GCPilot.app
pkill -f "$BIN" 2>/dev/null || true
for _ in $(seq 1 50); do pgrep -f "$BIN" >/dev/null 2>&1 || break; sleep 0.1; done   # wait for the old instance to exit
rm -rf "$DEST"
mv "$DEST.new" "$DEST"
open -n "$DEST"   # -n: force a fresh instance, don't reactivate a stale registration
progress done
echo "installed $DEST and launched"
