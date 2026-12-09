#!/bin/bash
# Build a double-clickable GCPilot.app around the release binary.
# LSUIElement = accessory app (floating widget, no Dock icon). Version is read from
# Config.swift so the bundle and the in-app label stay in sync.
set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(sed -n 's/.*static let version = "\([^"]*\)".*/\1/p' Sources/GCPilot/Config.swift | head -1)
VERSION=${VERSION:-0.0.0}

# Swift ships with Xcode / the Command Line Tools but may not be on PATH (e.g. when the
# script is run outside a configured shell). Resolve it via xcrun; guide the user if absent.
if ! command -v swift >/dev/null 2>&1; then
  SWIFT_BIN=$(xcrun --find swift 2>/dev/null || true)
  if [ -x "$SWIFT_BIN" ]; then
    export PATH="$(dirname "$SWIFT_BIN"):$PATH"
  else
    echo "error: 'swift' not found. Install Apple's command line tools, then re-run:" >&2
    echo "  xcode-select --install" >&2
    exit 1
  fi
fi

# shellcheck source=sdkenv.sh
. ./sdkenv.sh   # the cd above already put us in swift/
swift build -c release
APP="GCPilot.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/GCPilot "$APP/Contents/MacOS/GCPilot"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>GCPilot</string>
  <key>CFBundleDisplayName</key><string>GCPilot</string>
  <key>CFBundleExecutable</key><string>GCPilot</string>
  <key>CFBundleIdentifier</key><string>io.github.callshaul.GCPilot</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

echo "built $(pwd)/$APP (v$VERSION)"
