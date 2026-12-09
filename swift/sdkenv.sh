#!/bin/bash
# Pick an SDK whose SwiftUI still compiles here. Source this before any swift/swiftc call.
#
# Command Line Tools 27.0 declares SwiftUI's @State (and friends) as MACROS but ships no
# SwiftUIMacros plugin, so every view fails with "plugin for module 'SwiftUIMacros' not found" —
# a toolchain gap, not a code problem. Installing Xcode fixes it properly; until then, fall back
# to the newest installed SDK that still declares @State as a plain property wrapper.
_plugin="$(dirname "$(xcrun -f swift)")/../lib/swift/host/plugins/libSwiftUIMacros.dylib"
if [ ! -f "$_plugin" ]; then
  for _sdk in $(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk 2>/dev/null | sort -Vr); do
    _iface="$_sdk/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules/SwiftUICore.swiftmodule/arm64e-apple-macos.swiftinterface"
    # ponytail: keyed on @State, the macro this app actually uses — widen the pattern if a future
    # SDK macro-izes another one we rely on.
    if [ -f "$_iface" ] && ! grep -q StateMacro "$_iface"; then
      export SDKROOT="$_sdk"
      echo "SwiftUIMacros plugin missing — building against $(basename "$_sdk")"
      break
    fi
  done
fi
