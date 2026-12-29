#!/usr/bin/env bash
# Build a distributable ULMO (LZMA) .dmg from dist/Fugue.app (headless CI safe).
# When Fugue.app embeds Fugue Agents, the DMG also carries "Fugue Agents.app", the launcher
# build.sh bundles in Fugue.app (Contents/Helpers/Fugue Agents Launcher.app): both are dragged into
# Applications, and the launcher opens the Fugue Agents inside Fugue.app. An app built before the
# rename (Fugue Deck: "Fugue Deck Launcher.app", "Fugue Deck.app") still gets its launcher, under
# its old name.
#
# Usage: bash scripts/make-dmg.sh [short_version] [build_number]
# Output: dist/Fugue-<short_version>-<build_number>.dmg
set -euo pipefail

if [ -n "${ZSH_VERSION:-}" ]; then setopt nonomatch 2>/dev/null || true; fi

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

VERSION_FILE="Sources/FugueFoundation/FugueVersion.swift"
DEFAULT_VERSION="${FUGUE_APP_VERSION:-$(grep -Eo 'shortVersion = "[^"]+"' "${VERSION_FILE}" | head -n1 | sed -E 's/shortVersion = "([^"]+)"/\1/')}"
VERSION="${1:-${DEFAULT_VERSION}}"
if [[ -z "${VERSION}" ]]; then
  echo "ERROR: failed to determine short version from ${VERSION_FILE}" >&2
  exit 1
fi
BUILD_NUMBER="${2:-${FUGUE_BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}}"
if [[ -z "${BUILD_NUMBER}" ]]; then
  echo "ERROR: failed to determine build number" >&2
  exit 1
fi

APP="dist/Fugue.app"
DMG_FINAL="dist/Fugue-${VERSION}-${BUILD_NUMBER}.dmg"
VOL_NAME="Fugue"
DS_STORE_TEMPLATE="Resources/dmg/DS_Store"

if [[ ! -d "${APP}" ]]; then
  echo "ERROR: ${APP} not found. Run sh scripts/build.sh first." >&2
  exit 1
fi

if [[ ! -f "${REPO_ROOT}/scripts/make-dmg-dsstore.py" && ! -f "${REPO_ROOT}/${DS_STORE_TEMPLATE}" ]]; then
  echo "ERROR: neither scripts/make-dmg-dsstore.py nor ${DS_STORE_TEMPLATE} found." >&2
  exit 1
fi

STAGE="$(mktemp -d)"
DMG_RW_DIR="$(mktemp -d)"
trap 'rm -rf "${STAGE}" "${DMG_RW_DIR}"' EXIT
cp -R "${APP}" "${STAGE}/"
# Verify permanent server/holder paths and relative compat symlinks survived `cp -R` into the DMG stage.
if [[ -d "${STAGE}/Fugue.app/Contents/Helpers/Fugue Server.app" ]]; then
  # shellcheck source=scripts/bundle-layout.sh
  . "${REPO_ROOT}/scripts/bundle-layout.sh"
  verify_bundle_paths "${STAGE}/Fugue.app" Fugue true
fi
ln -s /Applications "${STAGE}/Applications"
DECK_LAYOUT=()
DECK_NAME=""
for name in "Fugue Agents" "Fugue Deck"; do
  if [[ -d "${APP}/Contents/Helpers/${name} Launcher.app" && -d "${APP}/Contents/Applications/${name}.app" ]]; then
    DECK_NAME="${name}"
    break
  fi
done
if [[ -n "${DECK_NAME}" ]]; then
  cp -R "${APP}/Contents/Helpers/${DECK_NAME} Launcher.app" "${STAGE}/${DECK_NAME}.app"
  codesign --verify --strict "${STAGE}/${DECK_NAME}.app"
  DECK_LAYOUT=(--with-deck --deck-name "${DECK_NAME}.app")
  echo "==> including the ${DECK_NAME} launcher"
fi

# Volume icon (drop 512px chunks unused on mounted DMG volumes).
ICON_SRC="${APP}/Contents/Resources/AppIcon.icns"
if [[ ! -f "${ICON_SRC}" && -f "Resources/AppIcon.icns" ]]; then
  ICON_SRC="Resources/AppIcon.icns"
fi
if [[ -f "${ICON_SRC}" ]]; then
  if command -v python3 >/dev/null 2>&1 && python3 - "${ICON_SRC}" "${STAGE}/.VolumeIcon.icns" <<'PY'
import struct, sys
src, dst = sys.argv[1], sys.argv[2]
data = open(src, "rb").read()
if len(data) < 8 or data[:4] != b"icns":
    sys.exit(1)
drop = {b"ic09", b"ic14"}
chunks = []
off = 8
while off < len(data):
    if off + 8 > len(data):
        sys.exit(1)
    kind = data[off:off + 4]
    length = struct.unpack(">I", data[off + 4:off + 8])[0]
    if length < 8 or off + length > len(data):
        sys.exit(1)
    if kind not in drop:
        chunks.append(data[off:off + length])
    off += length
if not chunks:
    sys.exit(1)
payload = b"".join(chunks)
with open(dst, "wb") as f:
    f.write(b"icns" + struct.pack(">I", len(payload) + 8) + payload)
PY
  then
    :
  else
    cp "${ICON_SRC}" "${STAGE}/.VolumeIcon.icns"
  fi
fi

mkdir -p "${STAGE}/.background"
echo "==> rendering DMG background (720x480 @2x JPEG)"
swift "${REPO_ROOT}/scripts/dmg-background.swift" "${STAGE}/.background/background.jpg" ${DECK_LAYOUT[@]+"${DECK_LAYOUT[0]}"}
chflags hidden "${STAGE}/.background"

DMG_RW="${DMG_RW_DIR}/rw.dmg"
rm -f "${DMG_FINAL}"

PAYLOAD_KB=$(du -sk "${STAGE}" | awk '{print $1}')
SIZE_KB=$((PAYLOAD_KB + 4096))
hdiutil create \
  -volname "${VOL_NAME}" \
  -srcfolder "${STAGE}" \
  -format UDRW \
  -fs HFS+ \
  -size "${SIZE_KB}k" \
  -ov \
  "${DMG_RW}" >/dev/null

for stale in /Volumes/"${VOL_NAME}"*; do
  [[ -d "${stale}" ]] || continue
  echo "==> detaching stale volume: ${stale}"
  hdiutil detach "${stale}" -force -quiet 2>/dev/null || true
done

echo "==> mounting RW dmg + applying layout"
MOUNT_INFO="$(hdiutil attach -readwrite -noautoopen -nobrowse "${DMG_RW}")"
MOUNT_POINT="$(echo "${MOUNT_INFO}" | tail -n1 | awk -F'\t' '{print $NF}')"
VOL_REAL="$(basename "${MOUNT_POINT}")"

if [[ "${VOL_REAL}" != "${VOL_NAME}" ]]; then
  echo "ERROR: volume mounted as '${VOL_REAL}', expected '${VOL_NAME}'." >&2
  hdiutil detach "${MOUNT_POINT}" -force -quiet 2>/dev/null || true
  exit 1
fi

if [[ -f "${MOUNT_POINT}/.VolumeIcon.icns" ]]; then
  SETFILE="$(command -v SetFile || xcrun --find SetFile 2>/dev/null || true)"
  if [[ -n "${SETFILE}" ]]; then
    "${SETFILE}" -a C "${MOUNT_POINT}"
  fi
fi

if command -v python3 >/dev/null 2>&1 && [[ -f "${REPO_ROOT}/scripts/make-dmg-dsstore.py" ]]; then
  # Author a fresh .DS_Store bound directly to this volume's UUID/CNIDs (headless, zero Finder/AppleScript).
  python3 "${REPO_ROOT}/scripts/make-dmg-dsstore.py" "${MOUNT_POINT}" "${VOL_NAME}" "${MOUNT_POINT}/.DS_Store" ${DECK_LAYOUT[@]+"${DECK_LAYOUT[@]}"}
else
  # The pre-baked layout knows Fugue.app and Applications only; Finder places the launcher itself.
  cp "${REPO_ROOT}/${DS_STORE_TEMPLATE}" "${MOUNT_POINT}/.DS_Store"
fi

sync
sleep 1
hdiutil detach "${MOUNT_POINT}" -quiet

echo "==> converting to compressed read-only ULMO dmg"
hdiutil convert "${DMG_RW}" -format ULMO -o "${DMG_FINAL}" >/dev/null

echo "Created: ${REPO_ROOT}/${DMG_FINAL} ($(du -h "${DMG_FINAL}" | awk '{print $1}'))"
