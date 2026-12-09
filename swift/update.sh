#!/bin/bash
# In-app self-update, invoked DETACHED by GCPilot ("Update" in the update popup): fast-forward the
# install clone to origin/main (the exact ref the version check compares against), then rebuild +
# reinstall via install.sh, which relaunches the app. Writes phase names to the progress file ($1);
# on failure writes "ERROR: …" and leaves the running app untouched (install.sh stages the new
# bundle before it kills/replaces anything).
set -uo pipefail
cd "$(dirname "$0")"                     # swift/
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"   # GUI-launched apps inherit a minimal PATH
PROG="${1:-/dev/null}"
LOG="${TMPDIR:-/tmp}/gcpilot_update.log"
: > "$LOG"
fail() { printf 'ERROR: %s' "$1" > "$PROG"; exit 1; }

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || (cd .. && pwd -P))"
printf '%s' pulling > "$PROG"
# Fast-forward to origin/main specifically — independent of which branch/upstream the clone is on
# (a bare `pull` needs tracking config this clone may not have). --ff-only never discards local
# commits; it aborts (fail-safe, before any build) on divergence or a dirty tree. Bounded fetch so
# a dead network can't hang the update forever.
git -C "$ROOT" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 fetch --quiet origin >>"$LOG" 2>&1 \
  || fail "git fetch failed — see $LOG"
# Install only what a listed key signed: the newest origin/main commit must carry a good SSH signature
# from a key in allowed_signers — the copy in THIS (already installed) checkout, never the incoming one,
# so a push cannot vouch for itself. Only an SSH signature counts: gpg.program=false fails an OpenPGP or
# X.509 one, which the user's own gpg would pass for any key in their keyring. TIP pins the commit that
# was checked as the one merged.
SIGNERS="$ROOT/allowed_signers"
[ -f "$SIGNERS" ] || fail "no allowed_signers in $ROOT — not installing an unchecked origin/main"
TIP="$(git -C "$ROOT" rev-parse --verify --quiet 'origin/main^{commit}')" || fail "no origin/main after the fetch — see $LOG"
git -C "$ROOT" -c gpg.ssh.allowedSignersFile="$SIGNERS" -c gpg.program=false -c gpg.x509.program=false \
  verify-commit "$TIP" >>"$LOG" 2>&1 \
  || fail "origin/main is not signed by a key in allowed_signers — not installing it (see $LOG)"
git -C "$ROOT" merge --ff-only "$TIP" >>"$LOG" 2>&1 \
  || fail "can't fast-forward to origin/main (local changes or a diverged branch?) — update manually: git pull in $ROOT"
UPDATE_PROGRESS="$PROG" bash install.sh >>"$LOG" 2>&1 || fail "build/install failed — see $LOG"
# install.sh writes the final "done" and relaunches the app; nothing more to do here.
