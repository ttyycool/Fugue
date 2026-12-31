#!/usr/bin/env bash
# Regenerate the pre-baked DMG Finder layout: apps/macos/Resources/dmg/DS_Store.
#
# Uses scripts/make-dmg-dsstore.py against a freshly mounted temporary HFS+
# volume so the embedded Alias v2 record and macOS NSURL bookmark point to
# /Volumes/Fugue/.background/background.jpg — with zero Finder AppleScript
# dependency (works even when macOS Automation TCC blocks Finder scripting).
#
# Usage: bash scripts/make-dmg-dsstore.sh
set -euo pipefail

if [ -n "${ZSH_VERSION:-}" ]; then setopt nonomatch 2>/dev/null || true; fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

VOL_NAME="Fugue"
OUT="apps/macos/Resources/dmg/DS_Store"

STAGE="$(mktemp -d)"
DMG_RW_DIR="$(mktemp -d)"
MOUNT_POINT=""
cleanup() {
  if [[ -n "${MOUNT_POINT}" && -d "${MOUNT_POINT}" ]]; then
    hdiutil detach "${MOUNT_POINT}" -force -quiet 2>/dev/null || true
  fi
  rm -rf "${STAGE}" "${DMG_RW_DIR}"
}
trap cleanup EXIT

mkdir -p "${STAGE}/Fugue.app"
ln -s /Applications "${STAGE}/Applications"
mkdir -p "${STAGE}/.background"
echo "==> rendering DMG background (for alias + bookmark generation)"
swift "${REPO_ROOT}/scripts/dmg-background.swift" "${STAGE}/.background/background.jpg"
chflags hidden "${STAGE}/.background"

DMG_RW="${DMG_RW_DIR}/rw.dmg"
PAYLOAD_KB=$(du -sk "${STAGE}" | awk '{print $1}')
SIZE_KB=$((PAYLOAD_KB + 4096))
hdiutil create -volname "${VOL_NAME}" -srcfolder "${STAGE}" \
  -format UDRW -fs HFS+ -size "${SIZE_KB}k" -ov "${DMG_RW}" >/dev/null

for stale in /Volumes/"${VOL_NAME}"*; do
  [[ -d "${stale}" ]] || continue
  hdiutil detach "${stale}" -force -quiet 2>/dev/null || true
done

echo "==> mounting temp volume + authoring headless DS_Store"
MOUNT_INFO="$(hdiutil attach -readwrite -noautoopen -nobrowse "${DMG_RW}")"
MOUNT_POINT="$(echo "${MOUNT_INFO}" | tail -n1 | awk -F'\t' '{print $NF}')"
VOL_REAL="$(basename "${MOUNT_POINT}")"
if [[ "${VOL_REAL}" != "${VOL_NAME}" ]]; then
  echo "ERROR: volume mounted as '${VOL_REAL}', expected '${VOL_NAME}'." >&2
  exit 1
fi

python3 "${REPO_ROOT}/scripts/make-dmg-dsstore.py" "${MOUNT_POINT}" "${VOL_NAME}" "${REPO_ROOT}/${OUT}"

hdiutil detach "${MOUNT_POINT}" -quiet
MOUNT_POINT=""
echo "Ready: ${REPO_ROOT}/${OUT}"
