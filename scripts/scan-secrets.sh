#!/bin/sh
# scan-secrets.sh — personal-data / secret gate for AgentDocCore.
#
# This package is open source. Nothing personal may enter the tree or the
# history: no emails, absolute home paths, ad identifiers, API keys,
# private keys, team/bundle IDs, signing material, or personal fixtures.
#
# Usage:
#   scripts/scan-secrets.sh            scan the whole working tree
#   scripts/scan-secrets.sh --staged   scan only git-staged files
#
# Exit 0 = clean. Exit 1 = findings (values redacted). Exit 2 = usage/setup error.
#
# What is scanned, exactly:
#   - --staged scans the staged blob of each file, not the working-tree
#     copy: staging a secret and then cleaning the file without
#     re-staging must not pass, and a dirty working tree must not fail
#     a clean index. A staged symlink's blob is its target path, so an
#     absolute home path in the target is caught the same way. Renames,
#     copies, and typechanges are listed too: renaming a clean file to
#     a forbidden name, or replacing it with a symlink, changes what
#     would be committed just as surely as editing its content.
#   - File names themselves are pattern-scanned, not just content: a
#     personal fixture named after its owner, or a key pasted into a
#     name, is personal data in the tree and in the history even when
#     the file's content is clean. There is no scan-allow exemption
#     for a name; rename the file.
#   - Tree mode scans regular files and checks symlink targets against
#     the patterns without following them (following one could read a
#     file outside the tree into the log).
#   - File names with spaces or non-ASCII characters are scanned, not
#     split or quoted away. (A newline inside a file name is the one
#     unsupported case; git quotes such names and the scan then fails
#     loudly instead of skipping the file.)
#   - Forbidden file names match case-insensitively, so CERT.P12 and
#     .ENV are caught on a case-insensitive filesystem too.
#   - Binary files (content containing a NUL byte) must not be
#     committed at all: a personal PDF, image, or database fixture
#     cannot be pattern-scanned reliably, and grep's binary skip used
#     to pass one silently, email and all. Fixtures are generated in
#     code instead. An allowlisted binary (below) is still scanned:
#     its printable text is extracted and checked against the
#     patterns, with NUL bytes stripped first so UTF-16 text (common
#     in PDF metadata) is checked as the ASCII it encodes. Stripping
#     can join neighbouring fields into a credential-shaped string;
#     that false positive is accepted, the gate fails closed.
#   - A file that cannot be read or listed fails the scan; it is never
#     silently skipped.
#   - Tree mode alone skips .DS_Store: Finder recreates it, it is
#     gitignored, and failing on it would train ignoring the gate.
#     Force-adding one is still caught, as a binary, in staged mode.
#
# Allowlist (explicit, with reasons):
#   - This script itself: it contains the detection patterns as literals,
#     so scanning it would always self-match.
#   - BINARY_ALLOWLIST below: exact repo-relative paths of binary
#     files that are known synthetic, each with a reason in a comment
#     beside it. Allowlisting permits the file, never its content:
#     the extracted-text pattern scan still applies.
#   - Lines containing the marker "scan-allow:" followed by a reason —
#     for documentation that must describe a pattern, e.g.
#     "scan-allow: describes the email pattern, not a real address".
#     A bare marker with no reason does not exempt the line.
#   Everything else is scanned, including docs.

set -u
set -f  # no glob expansion: forbidden-name patterns must stay literal

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT" || exit 2

MODE="${1:-tree}"
case "$MODE" in
    tree|--staged) ;;
    *) echo "usage: $0 [--staged]" >&2; exit 2 ;;
esac

# Content patterns (extended regex). Keep these specific enough to avoid
# flagging ordinary prose: each one matches a credential-shaped value,
# not just a keyword.
PATTERNS='[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
PATTERNS="$PATTERNS|/Users/[A-Za-z0-9._-]+/"
PATTERNS="$PATTERNS|ca-app-pub-[0-9]+"
PATTERNS="$PATTERNS|sk-[A-Za-z0-9_-]{20,}"
PATTERNS="$PATTERNS|AKIA[0-9A-Z]{16}"
PATTERNS="$PATTERNS|ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}"
PATTERNS="$PATTERNS|xox[baprs]-[A-Za-z0-9-]{10,}"
PATTERNS="$PATTERNS|AIza[A-Za-z0-9_-]{30,}"
PATTERNS="$PATTERNS|BEGIN [A-Z ]*PRIVATE KEY"
PATTERNS="$PATTERNS|DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*[A-Z0-9]{10}"
PATTERNS="$PATTERNS|PRODUCT_BUNDLE_IDENTIFIER[[:space:]]*=[[:space:]]*[A-Za-z0-9.-]+"
PATTERNS="$PATTERNS|(api[_-]?key|secret|token|password)[[:space:]]*[:=][[:space:]]*[\"'\`][A-Za-z0-9_./+-]{16,}[\"'\`]"

# File names that must never be committed, whatever their content.
# This mirrors the secret-bearing .gitignore entries: gitignore alone
# does not stop a force-add, so the gate must refuse the same names.
FORBIDDEN_NAMES='*.p8 *.p12 *.pem *.key *.mobileprovision *.provisionprofile .env .env.* *.storekit *.entitlements *.xcconfig exportoptions*.plist *secret* credentials* id_rsa*'

# Binary files allowed by exact repo-relative path, one per line, each
# known synthetic. The demo screenshot contains only the bundled fictional warranty.
BINARY_ALLOWLIST='Examples/QuickStartApp/preview.png'

fail=0

report() {
    echo "SCAN FAIL: $1" >&2
    fail=1
}

# A name is committed and published exactly like content, so it is
# scanned against the same patterns. No scan-allow exemption: a marker
# in a name would be part of the published name, so rename instead.
scan_name() {
    if printf '%s\n' "$1" | grep -qE "$PATTERNS"; then
        report "personal data or secret in file name (redacted)"
        return 1
    fi
}

LIST=$(mktemp) || exit 2
BLOB=$(mktemp) || exit 2
HITS=$(mktemp) || exit 2
KEPT=$(mktemp) || exit 2
EXTRACT=$(mktemp) || exit 2
trap 'rm -f "$LIST" "$BLOB" "$HITS" "$KEPT" "$EXTRACT"' 0 INT TERM

# --- collect candidate files -------------------------------------------
# One path per line, read back with IFS= so spaces and non-ASCII names
# survive. core.quotePath=false keeps git from octal-quoting them.
if [ "$MODE" = "--staged" ]; then
    if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        echo "scan-secrets: --staged needs a git work tree" >&2
        exit 2
    fi
    if ! git -c core.quotePath=false diff --cached --name-only \
            --diff-filter=ACMRT > "$LIST"; then
        echo "scan-secrets: cannot list staged files" >&2
        exit 2
    fi
else
    if ! find . \
            -path './.git' -prune -o \
            -path './.build' -prune -o \
            -path './.swiftpm' -prune -o \
            \( -type f -o -type l \) -print > "$LIST"; then
        echo "scan-secrets: cannot list the working tree" >&2
        exit 2
    fi
fi

# Report pattern hits in $1 (a file holding the content to scan) under
# the display name $2; $3 is the repo-relative path, for the binary
# allowlist. grep exit >1 means the content could not be scanned at
# all, which is a failure, not a pass.
scan_content() {
    if [ ! -r "$1" ]; then
        report "cannot scan $2"
        return
    fi
    # Binary content contains a NUL byte. It is rejected outright
    # unless allowlisted by exact path, and either way its printable
    # text is extracted and pattern-scanned: grep -I used to skip
    # such files silently.
    if ! LC_ALL=C tr -d '\000' < "$1" | cmp -s - "$1"; then
        allowed=0
        old_ifs=$IFS
        IFS='
'
        for p in $BINARY_ALLOWLIST; do
            [ "$p" = "$3" ] && allowed=1
        done
        IFS=$old_ifs
        if [ "$allowed" -eq 0 ]; then
            report "binary file must not be committed: $2 (generate fixtures in code, or allowlist the exact path in BINARY_ALLOWLIST with a reason)"
        fi
        if ! LC_ALL=C tr -d '\000' < "$1" | LC_ALL=C tr -c '[:print:]\n\t' '\n' > "$EXTRACT"; then
            report "cannot scan $2"
            return
        fi
        grep -nE "$PATTERNS" -- "$EXTRACT" > "$HITS" 2>/dev/null
        rc=$?
        if [ "$rc" -gt 1 ]; then
            report "cannot scan $2"
            return
        fi
        grep -v 'scan-allow:[[:space:]]*[^[:space:]]' "$HITS" > "$KEPT" || true
        if [ -s "$KEPT" ]; then
            while IFS= read -r line; do
                echo "SCAN FAIL: $2 (binary, extracted text):${line%%:*} (redacted)" >&2
            done < "$KEPT"
            fail=1
        fi
        return
    fi
    # -a: content without NUL is scanned even if other control bytes
    # would make grep call it binary and skip it.
    grep -anE "$PATTERNS" -- "$1" > "$HITS" 2>/dev/null
    rc=$?
    if [ "$rc" -gt 1 ]; then
        report "cannot scan $2"
        return
    fi
    # A scan-allow marker exempts its line only with a reason after it.
    grep -v 'scan-allow:[[:space:]]*[^[:space:]]' "$HITS" > "$KEPT" || true
    if [ -s "$KEPT" ]; then
        while IFS= read -r line; do
            echo "SCAN FAIL: $2:${line%%:*} (redacted)" >&2
        done < "$KEPT"
        fail=1
    fi
}

while IFS= read -r f; do
    f=${f#./}
    [ -n "$f" ] || continue

    # Allowlist: this script contains the patterns themselves, and its
    # own name matches the *secret* forbidden pattern above.
    [ "$f" = "scripts/scan-secrets.sh" ] && continue

    scan_name "$f" || continue

    # --- forbidden file names (case-insensitive) -----------------------
    base=$(basename "./$f")
    lower=$(printf '%s' "$base" | LC_ALL=C tr '[:upper:]' '[:lower:]')
    for pat in $FORBIDDEN_NAMES; do
        case "$lower" in
            $pat) report "forbidden file in tree: $f (matches $pat)" ;;
        esac
    done


    # Tree mode only: Finder metadata, gitignored, never committed.
    if [ "$MODE" = "tree" ] && [ "$base" = ".DS_Store" ]; then
        continue
    fi

    # --- content ---------------------------------------------------------
    if [ "$MODE" = "--staged" ]; then
        entry=$(git ls-files -s -- "$f")
        if [ -z "$entry" ]; then
            report "staged file not in index: $f"
            continue
        fi
        mode=${entry%% *}
        rest=${entry#* }
        oid=${rest%% *}
        if [ "$mode" = "160000" ]; then
            report "submodule entries are not scanned and must not be committed: $f"
            continue
        fi
        if ! git cat-file blob "$oid" > "$BLOB"; then
            report "cannot read staged content: $f"
            continue
        fi
        scan_content "$BLOB" "$f" "$f"
    elif [ -L "$f" ]; then
        target=$(readlink "./$f") || {
            report "cannot read symlink: $f"
            continue
        }
        printf '%s\n' "$target" > "$BLOB"
        scan_content "$BLOB" "$f (symlink target)" "$f"
    elif [ -f "$f" ]; then
        scan_content "$f" "$f" "$f"
    else
        report "cannot scan (not a regular file): $f"
    fi
done < "$LIST"

if [ "$fail" -ne 0 ]; then
    echo "scan-secrets: findings above. Remove the personal data or secret," >&2
    echo "or, for documentation that only describes a pattern, mark the line" >&2
    echo "with 'scan-allow: <reason>'. Never allowlist a real value." >&2
    exit 1
fi

echo "scan-secrets: clean ($MODE)"
exit 0
