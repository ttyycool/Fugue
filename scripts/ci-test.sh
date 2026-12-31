#!/bin/sh
# Runs the whole `swift test` suite for CI. Tests that would need the foreground run through
# their handlers instead (FUGUE_BACKGROUND_FIXTURE=1), so no window is brought to the front.
#
# Usage: sh scripts/ci-test.sh [extra `swift test` arguments, e.g. --filter "ClassA|ClassB"]
# FUGUE_SKIP_TESTS=1 skips the run and says so, for a caller that wraps this script in a
# larger job and must be able to go on without it.
# FUGUE_TEST_SKIP_FILE=<path> skips the tests that file lists (one `Class/testName` per line,
# `#` comments), for a machine where some are known to fail.
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_dir"
if [ "${FUGUE_SKIP_TESTS:-}" = 1 ]; then
    printf 'FUGUE_SKIP_TESTS=1: the unit suite was NOT run.\n' >&2
    exit 0
fi
# The test target links libghostty-vt.a. Build it when it is missing or was built from another
# revision, patch or feature set (the signature build-ghostty.sh writes; build.sh checks the same).
ghostty_revision=$(sed -n 's/^ghostty_revision=//p' scripts/build-ghostty.sh)
vt_features=$(sed -n "s/^vt_features='\(.*\)'$/\1/p" scripts/build-ghostty.sh)
expected_signature=$(printf '%s\n' "$ghostty_revision" "$(shasum -a 256 scripts/patches/ghostty-readline-resize.patch | cut -d ' ' -f 1)" "vt-features=$vt_features")
actual_signature=$(test ! -f .cache/ghostty-vt/fugue-build-signature || cat .cache/ghostty-vt/fugue-build-signature)
if [ ! -f .cache/ghostty-vt/lib/libghostty-vt.a ] || [ "$expected_signature" != "$actual_signature" ]; then
    sh scripts/build-ghostty.sh
fi
skipped=0
if [ -n "${FUGUE_TEST_SKIP_FILE:-}" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in ''|'#'*) continue ;; esac
        # A test's specifier is Module.Class/testName; anchor both ends of the listed part.
        set -- "$@" --skip "\\.$line\$"
        skipped=$((skipped + 1))
    done < "$FUGUE_TEST_SKIP_FILE"
    printf 'Skipping %s tests listed in %s\n' "$skipped" "$FUGUE_TEST_SKIP_FILE"
fi
log=$(mktemp "${TMPDIR:-/tmp}/fugue-swift-test.XXXXXX")
trap 'rm -f "$log"' EXIT
status=0
(cd apps/macos && FUGUE_BACKGROUND_FIXTURE=1 swift test "$@") > "$log" 2>&1 || status=$?
# The full log is tens of thousands of lines; print failures and the totals, and the tail on failure.
grep -E 'error: -\[|: error: ' "$log" || true
grep -E '^[[:space:]]*Executed [0-9]+ tests' "$log" | tail -n 1 || true
if [ "$status" -ne 0 ]; then
    printf '\n--- last 60 lines of the test log ---\n' >&2
    tail -n 60 "$log" >&2
    printf '\nswift test failed (exit %s)\n' "$status" >&2
    exit "$status"
fi
printf 'swift test passed\n'
