#!/bin/sh
# Xcode 26 / macOS 26. Writes the synthetic rendered answer only.
set -eu
cd "$(dirname "$0")/.."
[ "$#" -eq 1 ] || { echo "Usage: sh scripts/capture-quick-start-preview.sh /new/output.png" >&2; exit 64; }
scratch="$(mktemp -d)"
trap 'rm -f "$scratch/QuickStartPreview"; rmdir "$scratch"' EXIT
swift build
bin="$(swift build --show-bin-path)"
swiftc -swift-version 6 -parse-as-library -I "$bin/Modules" \
    Examples/QuickStartApp/ContentView.swift Examples/QuickStartPreview.swift \
    "$bin"/AgentDocCore.build/*.swift.o -o "$scratch/QuickStartPreview"
"$scratch/QuickStartPreview" "$1"
