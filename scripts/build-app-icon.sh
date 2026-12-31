#!/bin/sh
# Builds an app icon from the 1024 px sources Bright.png (light) and Twilight.png (dark).
#
#   sh scripts/build-app-icon.sh                  Fugue (shared/icons/terminal)
#   sh scripts/build-app-icon.sh --server-helper  Fugue Server (shared/icons/server)
#
# The sources become:
#   - AppIcon.icon: an Icon Composer document whose layer shows Bright, or Twilight in dark
#     appearance (512 px layers scaled 2x to fill the 1024 px canvas). scripts/build.sh compiles
#     it with actool into Assets.car, so macOS picks the matching artwork before the app starts
#     because a runtime swap made the Dock icon flash. macOS 26 also draws only such an
#     icon (or one in its own rounded-square shape) full size: a plain .icns of another shape is
#     shrunk into a grey frame.
#   - AppIcon.icns: the fallback when actool is unavailable (actool's light rendering, in the
#     system's shape).
#   - Fugue only: apps/macos/Sources/Terminal/AppIcons/{Bright,Twilight}.heic, the fixed choices in
#     Settings › Interface › App Icon.
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
case "${1:-}" in
    --server-helper) base="$repo_dir/apps/macos/Resources/FugueServerHelper"; source_dir="$repo_dir/shared/icons/server"; heic=false ;;
    "") base="$repo_dir/Resources"; source_dir="$repo_dir/shared/icons/terminal"; heic=true ;;
    *) echo "usage: $0 [--server-helper]" >&2; exit 2 ;;
esac
icon="$base/AppIcon.icon"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

for variant in Bright Twilight; do
    test -f "$source_dir/$variant.png" || { echo "Missing $source_dir/$variant.png" >&2; exit 1; }
    if [ "$heic" = true ]; then
        sips -z 256 256 "$source_dir/$variant.png" --out "$work/$variant-256.png" >/dev/null
        sips -s format heic -s formatOptions 85 "$work/$variant-256.png" --out "$repo_dir/apps/macos/Sources/Terminal/AppIcons/$variant.heic" >/dev/null
        rm -f "$repo_dir/apps/macos/Sources/Terminal/AppIcons/$variant.png"
    fi
done

# The sources are finished icons on Apple's grid (an 824 px rounded square, 100 px margin). An Icon
# Composer layer is the full square: crop to it, fill the corners, and let the system mask it.
# Keep layers at 512 px (JPEG q90, 4:4:4) with scale 2 so Assets.car stays compact (~1.08 MB) while
# filling the full 1024x1024 Icon Composer canvas.
rm -rf "$icon"
mkdir -p "$icon/Assets"
if python3 -c "import PIL" >/dev/null 2>&1; then
    python3 - "$source_dir" "$icon/Assets" <<'PY'
import pathlib, sys
from PIL import Image

src_dir, out_dir = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
for variant in ("Bright", "Twilight"):
    src = Image.open(src_dir / f"{variant}.png").convert("RGBA")
    crop = src.crop((100, 100, 924, 924)).resize((512, 512), Image.Resampling.LANCZOS)
    edge = crop.getpixel((256, 3))[:3]
    bg = Image.new("RGB", (512, 512), edge)
    bg.paste(crop, (0, 0), crop.split()[3])
    bg.save(out_dir / f"{variant}.jpg", "JPEG", quality=90, subsampling=0)
PY
else
    for variant in Bright Twilight; do
        sips -c 824 824 "$source_dir/$variant.png" --out "$work/$variant-crop.png" >/dev/null
        sips -z 512 512 "$work/$variant-crop.png" --out "$work/$variant-512.png" >/dev/null
        swift "$repo_dir/scripts/flatten-icon-layer.swift" "$work/$variant-512.png" "$icon/Assets/$variant.jpg" 512
    done
fi
# Note: Icon Composer's schema treats `image-name` and `image-name-specializations` as mutually
# exclusive — specifying `image-name` causes actool to ignore `image-name-specializations`. Put
# both the default (light) and dark variants inside `image-name-specializations`.
cat > "$icon/icon.json" <<'JSON'
{
  "groups" : [
    {
      "layers" : [
        {
          "glass" : false,
          "image-name-specializations" : [
            { "value" : "Bright.jpg" },
            { "appearance" : "dark", "value" : "Twilight.jpg" }
          ],
          "name" : "Art",
          "position" : {
            "scale" : 2,
            "translation-in-points" : [ 0, 0 ]
          }
        }
      ],
      "shadow" : { "kind" : "neutral", "opacity" : 0.5 },
      "specular" : false,
      "translucency" : { "enabled" : false, "value" : 0.5 }
    }
  ],
  "supported-platforms" : { "squares" : [ "macOS" ] }
}
JSON

mkdir -p "$work/compiled"
xcrun actool "$icon" --compile "$work/compiled" --platform macosx --minimum-deployment-target 14.0 \
    --app-icon AppIcon --optimization space --output-partial-info-plist "$work/partial.plist" >/dev/null
cp "$work/compiled/AppIcon.icns" "$base/AppIcon.icns"
printf 'Built %s and %s\n' "$icon" "$base/AppIcon.icns"
