#!/usr/bin/env bash
# Bump Fugue's marketing version (CFBundleShortVersionString).
# Single source of truth: apps/macos/Sources/FugueFoundation/FugueVersion.swift.
# Note: Sparkle compares CFBundleVersion (the build number, scripts/build-number.sh).
#
# Usage: bash scripts/bump-version.sh <MAJOR.MINOR.PATCH>
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "usage: $0 <MAJOR.MINOR.PATCH>" >&2
  exit 2
fi
NEW="$1"
if ! [[ "${NEW}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: version must be MAJOR.MINOR.PATCH (got ${NEW})" >&2
  exit 2
fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION_FILE="${REPO_ROOT}/apps/macos/Sources/FugueFoundation/FugueVersion.swift"
CUR="$(grep -Eo 'shortVersion = "[^"]+"' "${VERSION_FILE}" | head -n1 | sed -E 's/shortVersion = "([^"]+)"/\1/')"

if [[ "${CUR}" == "${NEW}" ]]; then
  echo "version already ${NEW} — nothing to do"
  exit 0
fi

echo "==> bumping ${CUR} -> ${NEW}"
sed -i '' -E "s/(shortVersion = \")[^\"]+(\")/\1${NEW}\2/" "${VERSION_FILE}"

VERIFY="$(grep -Eo 'shortVersion = "[^"]+"' "${VERSION_FILE}" | head -n1 | sed -E 's/shortVersion = "([^"]+)"/\1/')"
if [[ "${VERIFY}" != "${NEW}" ]]; then
  echo "ERROR: post-bump verify failed — got '${VERIFY}'" >&2
  exit 1
fi

echo "OK: updated ${VERSION_FILE} to ${NEW}"
echo "Next steps:"
echo "  git diff apps/macos/Sources/FugueFoundation/FugueVersion.swift"
echo "  git add apps/macos/Sources/FugueFoundation/FugueVersion.swift && git commit -m 'chore(version): ${NEW}'"
