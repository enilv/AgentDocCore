#!/bin/sh
# Run the external QuickStart example against an isolated home, four PDFs and a synthetic English TXT library.
set -eu
cd "$(dirname "$0")/.."

if [ "$#" -eq 0 ]; then
    swift build
    mac=$(swift build --show-bin-path)
else
    mac=$1
fi
test -d "$mac/Modules"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/home"

# Compile the exact public storage recipe in the same consumer module.
awk '
    /^### Opt-in restoration$/ { section = 1 }
    section && /^```swift$/ { code = 1; next }
    code && /^```$/ { done = 1; exit }
    code { print; if (/func openDocumentLibrary/) found = 1 }
    END { if (!done || !found) exit 1 }
' README.md > "$scratch/StorageRecipe.swift"

xcrun --sdk macosx swiftc -swift-version 6 -parse-as-library \
    -target "$(uname -m)-apple-macosx26.0" -I "$mac/Modules" \
    Examples/QuickStart.swift scripts/QuickStartRegression.swift "$scratch/StorageRecipe.swift" \
    "$mac"/AgentDocCore.build/*.swift.o -o "$scratch/quick-start"

output=$(CFFIXED_USER_HOME="$scratch/home" HOME="$scratch/home" \
    "$scratch/quick-start" "$scratch")
printf '%s\n' "$output"
printf '%s\n' "$output" | grep -q '^다음 단계: OCR로'
printf '%s\n' "$output" | grep -q '^Answer: .*2년'
printf '%s\n' "$output" | grep -q '^Evidence: warranty-text · p\.1$'
printf '%s\n' "$output" | grep -Fxq 'All four PDFs preserved during the run; no imported copies left.'
printf '%s\n' "$output" | grep -Fxq 'Candidates: 2 documents · Answer withheld · 0 citations'
printf '%s\n' "$output" | grep -Fxq 'Evidence: 세탁기 보증서 · p.1'
printf '%s\n' "$output" | grep -Fxq 'Quartz Manual: The warranty duration for Quartz R2 is 7 years.'
printf '%s\n' "$output" | grep -Fxq 'Regional Notes: Answer withheld · 0 citations'

test "$(printf '%s\n' "$output" | grep -c '^Related passage only: Quartz Manual')" -eq 1
printf '%s\n' "$output" | grep -Fxq '관련 문단의 원본을 확인할 수 없습니다. 문서를 확인한 뒤 다시 검색하세요.'

for phase in save restore empty; do
    CFFIXED_USER_HOME="$scratch/home" HOME="$scratch/home" \
        "$scratch/quick-start" "$scratch" "$phase"
done
