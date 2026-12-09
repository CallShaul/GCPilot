#!/bin/bash
# Build GCPilot.app and pack it into GCPilot_<version>_<arch>.dmg, the macOS download of a GitHub
# release (.github/workflows/release.yml runs this). The app is ad-hoc signed, not notarized, so
# macOS asks the user to allow its first open (README, Install).
# shortcut: the build machine's arch only (the release runner's is arm64), so Intel Macs build from
# source; build a universal binary (swift build --arch arm64 --arch x86_64) when Intel downloads are wanted.
set -euo pipefail
cd "$(dirname "$0")"

./make_app.sh
VERSION=$(sed -n 's/.*static let version = "\([^"]*\)".*/\1/p' Sources/GCPilot/Config.swift | head -1)

# Seal the whole bundle: macOS calls a downloaded app whose bundle is unsigned "damaged" and offers
# only Move to Trash, while an ad-hoc signed one gets Open Anyway.
codesign --force --sign - GCPilot.app
codesign --verify --strict --verbose=2 GCPilot.app

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R GCPilot.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"   # the drag target in the opened .dmg
DMG="GCPilot_${VERSION}_$(uname -m).dmg"
hdiutil create -volname "GCPilot $VERSION" -srcfolder "$STAGE" -format UDZO -ov "$DMG"
hdiutil verify "$DMG"
echo "built $(pwd)/$DMG"
