#!/bin/sh
# Run after a debug swift build. Only synthetic files in a fresh scratch root.
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d "$PWD/.build/removal-run.XXXXXXXX")
target="$(uname -m)-apple-macosx26.0"
build=.build/debug/AgentDocCore.build
cache="$PWD/.build/public-modules"
# Build the storage boundary and module interface together. Keep the existing
# debug build intact and reuse its unchanged search and extraction objects.
find "$PWD/Sources/AgentDocCore" -name '*.swift' | sort > "$scratch/sources"
sdk=$(xcrun --show-sdk-path)
compile_storage() {
    swiftc -frontend "$@" -filelist "$scratch/sources" -sdk "$sdk" -target "$target" \
        -module-cache-path "$cache" -swift-version 6 -module-name AgentDocCore \
        -enable-testing -parse-as-library -D SWIFT_PACKAGE -D DEBUG
}
compile_storage -emit-module -o "$scratch/AgentDocCore.swiftmodule"
set --
for obj in "$build"/*.swift.o; do
    case "${obj##*/}" in
        AgentDocLibrary.swift.o|DocumentQuestionService.swift.o|DocumentImportService.swift.o|OriginalPDFService.swift.o|OriginalTextService.swift.o|RelatedCandidateInspection.swift.o|ExplicitDocumentScope.swift.o|PersistentDocumentStore.swift.o|InMemoryDocumentLibrary.swift.o|SQLiteDocumentSearchIndex.swift.o) continue ;;
    esac
    set -- "$@" "$obj"
done
for name in AgentDocLibrary DocumentQuestionService DocumentImportService OriginalPDFService OriginalTextService RelatedCandidateInspection ExplicitDocumentScope PersistentDocumentStore InMemoryDocumentLibrary SQLiteDocumentSearchIndex; do
    compile_storage -c -primary-file "$(grep "/$name.swift$" "$scratch/sources")" -o "$scratch/$name.o"
    set -- "$@" "$scratch/$name.o"
done
swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
    -target "$target" -I "$scratch" scripts/RemovalIsolation.swift "$@" -o "$scratch/check"
TMPDIR="$scratch" CFFIXED_USER_HOME="$scratch" HOME="$scratch" "$scratch/check"

restart=$(mktemp -d "$PWD/.build/restart-run.XXXXXXXX")
swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
    -target "$target" -I "$scratch" scripts/RestartIsolation.swift "$@" -o "$restart/check"
for phase in seed reopen; do
    TMPDIR="$restart" CFFIXED_USER_HOME="$restart" HOME="$restart" "$restart/check" "$phase"
done

warnings=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
    -target "$target" -I "$scratch" scripts/SearchWarnings.swift "$@" -o "$warnings/check"
TMPDIR="$warnings" CFFIXED_USER_HOME="$warnings" HOME="$warnings" "$warnings/check"

persistent=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
    -target "$target" -I "$scratch" scripts/PersistenceIsolation.swift "$@" -o "$persistent/check"
for phase in seed swap postindex damage kills restore empty; do
    TMPDIR="$persistent" CFFIXED_USER_HOME="$persistent" HOME="$persistent" "$persistent/check" "$phase"
done

for mode in walControl walRecover; do
    torn=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
    for phase in walSeed walTear "$mode"; do
        TMPDIR="$torn" CFFIXED_USER_HOME="$torn" HOME="$torn" "$persistent/check" "$phase"
    done
    if [ "$mode" = walRecover ]; then
        TMPDIR="$torn" CFFIXED_USER_HOME="$torn" HOME="$torn" "$persistent/check" walRecheck
    fi
done

catalog=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
    -target "$target" -I "$scratch" scripts/CatalogPreflight.swift "$@" -o "$catalog/check"
for phase in seed conflict matching damage tombstone recover reopen; do
    TMPDIR="$catalog" CFFIXED_USER_HOME="$catalog" HOME="$catalog" "$catalog/check" "$phase"
done

for mode in cancelDelete overlapDelete; do
    overlap=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
    for phase in deleteSeed "$mode" deleteRetry deleteRetry; do
        TMPDIR="$overlap" CFFIXED_USER_HOME="$overlap" HOME="$overlap" "$catalog/check" "$phase"
    done
done

for mode in cancelReplace overlapReplace; do
    swapHome=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
    for phase in deleteSeed "$mode" replaceRetry; do
        TMPDIR="$swapHome" CFFIXED_USER_HOME="$swapHome" HOME="$swapHome" "$catalog/check" "$phase"
    done
done

receipts=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for phase in deleteSeed recordSwap recordRepair replaceRetry; do
    TMPDIR="$receipts" CFFIXED_USER_HOME="$receipts" HOME="$receipts" "$catalog/check" "$phase"
done

rebuild=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for phase in raceSeed race raceMarker raceRecover; do
    TMPDIR="$rebuild" CFFIXED_USER_HOME="$rebuild" HOME="$rebuild" "$catalog/check" "$phase"
done

pages=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
    -target "$target" -I "$scratch" scripts/PageBinding.swift "$@" -o "$pages/check"
intentHome=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
TMPDIR="$intentHome" CFFIXED_USER_HOME="$intentHome" HOME="$intentHome" "$pages/check" tableIntent
for phase in seed context change fault failedRemoval reopen retire stale memory interrupted; do
    TMPDIR="$pages" CFFIXED_USER_HOME="$pages" HOME="$pages" "$pages/check" "$phase"
done

links=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for phase in linksSeed linksRemove linksReopen linksGuard linksRefuse; do
    TMPDIR="$links" CFFIXED_USER_HOME="$links" HOME="$links" "$pages/check" "$phase"
done

twins=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for phase in twins twinReopen; do
    TMPDIR="$twins" CFFIXED_USER_HOME="$twins" HOME="$twins" "$pages/check" "$phase"
done

layout=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for phase in layoutSeed layoutReject layoutRejectText layoutRestore layoutNew layoutReopen; do
    TMPDIR="$layout" CFFIXED_USER_HOME="$layout" HOME="$layout" "$pages/check" "$phase"
done

repeated=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
TMPDIR="$repeated" CFFIXED_USER_HOME="$repeated" HOME="$repeated" "$pages/check" repeatTables

for mode in permissionLive permissionCancel; do
    permissions=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
    for phase in "$mode" permissionRetry permissionReopen; do
        if [ "$mode" = permissionLive ] && [ "$phase" = permissionRetry ]; then continue; fi
        TMPDIR="$permissions" CFFIXED_USER_HOME="$permissions" HOME="$permissions" "$pages/check" "$phase"
    done
done

longPages=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for phase in cancel retryLong cancelOpen verifyLong; do
    TMPDIR="$longPages" CFFIXED_USER_HOME="$longPages" HOME="$longPages" "$pages/check" "$phase"
done

copies=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
    -target "$target" -I "$scratch" scripts/CopyIdentity.swift "$@" -o "$copies/check"
for phase in seed fail retry recover legacy; do
    TMPDIR="$copies" CFFIXED_USER_HOME="$copies" HOME="$copies" "$copies/check" "$phase"
done

interruptedCopy=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for phase in seed staged interruptedCleanup recoveredCopy; do
    TMPDIR="$interruptedCopy" CFFIXED_USER_HOME="$interruptedCopy" HOME="$interruptedCopy" "$copies/check" "$phase"
done

owners=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
    -target "$target" -I "$scratch" scripts/IndexOwnership.swift "$@" -o "$owners/check"
for phase in orphanLog emptyMain lateLog; do
    logHome=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
    TMPDIR="$logHome" CFFIXED_USER_HOME="$logHome" HOME="$logHome" "$owners/check" "$phase"
done
for phase in seed foreign alternateFTS extendedReceipt older session context stale suffix location duplicate swap recovered; do
    TMPDIR="$owners" CFFIXED_USER_HOME="$owners" HOME="$owners" "$owners/check" "$phase"
done

rollback=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
    -target "$target" -I "$scratch" scripts/RemovalOwnership.swift "$@" -o "$rollback/check"
for phase in seed batchRollback drift reverse swap revision double intent mismatch reopen retry; do
    TMPDIR="$rollback" CFFIXED_USER_HOME="$rollback" HOME="$rollback" "$rollback/check" "$phase"
done

race=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
    -target "$target" -I "$scratch" scripts/VersionRace.swift "$@" -o "$race/check"
deletion=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for phase in deletionIntent deletionRecovered; do
    TMPDIR="$deletion" CFFIXED_USER_HOME="$deletion" HOME="$deletion" "$race/check" "$phase"
done
inspection=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
TMPDIR="$inspection" CFFIXED_USER_HOME="$inspection" HOME="$inspection" "$race/check" inspectionIntent
for phase in crossRead crossIntent; do
    crossRead=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
    TMPDIR="$crossRead" CFFIXED_USER_HOME="$crossRead" HOME="$crossRead" "$race/check" "$phase"
done
midRead=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
TMPDIR="$midRead" CFFIXED_USER_HOME="$midRead" HOME="$midRead" "$race/check" midRead
emptyRace=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for iteration in 1 2; do
    TMPDIR="$emptyRace" CFFIXED_USER_HOME="$emptyRace" HOME="$emptyRace" "$race/check" emptyRace
done
for phase in seed restore final; do
    TMPDIR="$race" CFFIXED_USER_HOME="$race" HOME="$race" "$race/check" "$phase"
done

edition=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for phase in edition retired; do
    TMPDIR="$edition" CFFIXED_USER_HOME="$edition" HOME="$edition" "$race/check" "$phase"
done

batch=$(mktemp -d "$PWD/.build/persistent-home.XXXXXXXX")
for phase in batch recheck; do
    TMPDIR="$batch" CFFIXED_USER_HOME="$batch" HOME="$batch" "$race/check" "$phase"
done

if [ "${AGENTDOC_LOAD_PROBE:-0}" = 1 ]; then
    load=$(mktemp -d "$PWD/.build/load-home.XXXXXXXX")
    swiftc -module-cache-path "$cache" -swift-version 6 -parse-as-library \
        -target "$target" -I "$scratch" scripts/PersistenceLoad.swift "$@" -o "$load/check"
    bulk=$(mktemp -d "$PWD/.build/load-home.XXXXXXXX")
    for phase in bulk verify; do
        TMPDIR="$bulk" CFFIXED_USER_HOME="$bulk" HOME="$bulk" "$load/check" "$phase"
    done
    for phase in seed first repeat1 repeat2; do
        TMPDIR="$load" CFFIXED_USER_HOME="$load" HOME="$load" "$load/check" "$phase"
    done
fi
