#!/bin/bash
# Build "GCPilot (Tauri).app" and install it to /Applications (~/Applications without admin rights), then
# (re)launch it.
# Mirrors swift/install.sh. Also records this clone's repo root in the shared settings file so the
# in-app updater (git path) and team-settings features resolve. Builds only the .app bundle
# (skips the flaky DMG step). When run as part of an in-app self-update, echoes phase names to
# $UPDATE_PROGRESS so the popup can show progress.
set -euo pipefail
cd "$(dirname "$0")"                      # tauri/
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"   # cargo lives in ~/.cargo/bin; a GUI-launched self-update inherits a minimal PATH

progress() { [ -n "${UPDATE_PROGRESS:-}" ] && printf '%s' "$1" > "$UPDATE_PROGRESS" || true; echo "$1"; }

APPS=/Applications; [ -w "$APPS" ] || { APPS="$HOME/Applications"; mkdir -p "$APPS"; }   # a standard user can't write /Applications
DEST="$APPS/GCPilot (Tauri).app"
SRC="src-tauri/target/release/bundle/macos/GCPilot.app"
BIN="$DEST/Contents/MacOS/gcpilot"       # anchored to the install dir so the kill can't hit a repo/dev build

progress building
cargo tauri --version >/dev/null 2>&1 || cargo install tauri-cli --version "^2.0" --locked   # as setup.sh
cargo tauri build --bundles app

# Record the repo root in the shared settings file (~/.config/gcpilot/gcpilot-settings.json, the
# one both apps read) so the updater's local-git path and team-settings file resolve. Only that key
# changes; written like the app writes it (sorted, temp file + rename, dir 0700 / file 0600).
# Non-fatal (like swift/install.sh's repoPath write) — a settings hiccup must not abort an
# otherwise-successful update.
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || (cd .. && pwd -P))"
{
  python3 - "$HOME/.config/gcpilot/gcpilot-settings.json" "$REPO_ROOT" <<'PY'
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
} || true

# Install atomically: stage next to the target while the old app runs, so a failed copy never
# destroys the working install. Then kill the old instance, swap in (fast mv), and relaunch fresh.
progress installing
rm -rf "$DEST.new"
cp -R "$SRC" "$DEST.new"
# Distinct display name so it doesn't collide with the Swift "GCPilot" in Launchpad.
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName GCPilot (Tauri)" "$DEST.new/Contents/Info.plist" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string 'GCPilot (Tauri)'" "$DEST.new/Contents/Info.plist"
# Fixed-string match on the installed binary path (parens aren't regex-safe).
for pid in $(ps ax -o pid,command | grep -F "$BIN" | grep -vF grep | awk '{print $1}'); do kill "$pid" 2>/dev/null || true; done
for _ in $(seq 1 50); do ps ax -o command | grep -F "$BIN" | grep -vqF grep || break; sleep 0.1; done   # wait for the old instance to exit
rm -rf "$DEST"
mv "$DEST.new" "$DEST"
open -n "$DEST"   # -n: force a fresh instance, don't reactivate a stale registration
progress done
echo "installed $DEST and launched"
