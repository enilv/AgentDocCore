#!/bin/sh
# Compile the copy-in example against the local package, without a host project.
set -eu
cd "$(dirname "$0")/.."
out="$PWD/.build/AgentDocSimulator"
arch=$(uname -m)
swift build
mac=$(swift build --show-bin-path)
sh scripts/test-quick-start.sh "$mac"
# Compile the actual Markdown block as an external client. Fail if the
# heading or code fence changes instead of checking an empty sample.
sample="$out/ReadmeQuickStart.swift"
mkdir -p "$out"
awk '
    /^\*\*3\. Use it\.\*\*/ { section = 1 }
    section && /^```swift$/ { code = 1; print "import AgentDocCore\n@MainActor func sample() async throws {"; next }
    code && /^```$/ { print "}"; done = 1; exit }
    code { print; if ($0 ~ /[^[:space:]]/) content = 1 }
    END { if (!done || !content) exit 1 }
' README.md > "$sample"
xcrun --sdk macosx swiftc -swift-version 6 -typecheck -target "$arch-apple-macosx26.0" \
    -I "$mac/Modules" "$sample"

xcodebuild -scheme AgentDocCore -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$out" -quiet build
sim="$out/Build/Products/Debug-iphonesimulator"

build_example() {
    sdk=$1
    target=$2
    modules=$3
    shift 3
    binary="$out/QuickStartApp-$sdk"
    xcrun --sdk "$sdk" swiftc -swift-version 6 -parse-as-library \
        -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" -target "$target" \
        -I "$modules" Examples/QuickStartApp/QuickStartApp.swift Examples/QuickStartApp/ContentView.swift Examples/QuickStart.swift \
        "$@" -o "$binary"
    xcrun vtool -show-build "$binary"
}

build_example iphonesimulator "$arch-apple-ios26.0-simulator" "$sim" -profile-generate "$sim/AgentDocCore.o"
build_example macosx "$arch-apple-macosx26.0" "$mac/Modules" "$mac"/AgentDocCore.build/*.swift.o
