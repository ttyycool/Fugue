#!/bin/sh
# Prints this checkout's build number (CFBundleVersion): 1100 + the number of commits.
# Used by scripts/build.sh and scripts/make-dmg.sh.
#
# The number only ever goes up: an installed app offers only a higher one as an update, and the
# apps and their server compare it to see which is older. This repository's history began when
# builds had already passed 1100, so the commits are counted on from there. Never lower the base.
#
# FUGUE_BUILD_NUMBER, when set, is taken as it is. Without git history nothing is printed, and
# the caller keeps its own default.
set -eu
base=1100
if [ -n "${FUGUE_BUILD_NUMBER:-}" ]; then
    printf '%s\n' "$FUGUE_BUILD_NUMBER"
    exit 0
fi
cd "$(dirname -- "$0")/.."
commits=$(git rev-list --count HEAD 2>/dev/null) || exit 0
if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = true ]; then
    printf '%s\n' "warning: this clone has only part of the history, so its build number is too low;" \
        "run 'git fetch --unshallow', or set FUGUE_BUILD_NUMBER." >&2
fi
printf '%s\n' "$((base + commits))"
