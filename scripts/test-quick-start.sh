#!/bin/sh
# Run the external QuickStart example against an isolated home and two PDFs.
set -eu
cd "$(dirname "$0")/.."

mac=${1:-$(swift build --show-bin-path)}
test -d "$mac/Modules"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/home"

xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -target "$(uname -m)-apple-macosx26.0" -I "$mac/Modules" \
    Examples/QuickStart.swift scripts/QuickStartRegression.swift \
    "$mac"/AgentDocCore.build/*.swift.o -o "$scratch/quick-start"

output=$(CFFIXED_USER_HOME="$scratch/home" HOME="$scratch/home" \
    "$scratch/quick-start" "$scratch")
printf '%s\n' "$output"
printf '%s\n' "$output" | grep -q '^다음 단계: OCR로'
printf '%s\n' "$output" | grep -q '^Answer: .*2년'
printf '%s\n' "$output" | grep -q '^Evidence: warranty-text · p\.1$'
printf '%s\n' "$output" | grep -q '^Both source PDFs preserved; no imported copies left\.$'
