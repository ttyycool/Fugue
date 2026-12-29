#!/bin/sh
# Use curl for CDN transfers; Zig verifies each extracted package's manifest hash.
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
zig_executable="$repo_dir/.cache/zig-aarch64-macos-0.17.0/zig"
zig_cache=$("$zig_executable" env | awk -F '"' '/\.global_cache_dir =/ { print $2; exit }')
cd "$repo_dir"
mkdir -p .cache/prefetched .cache/prefetch-verified .cache/downloads

fetch_package() {
    package_url=$1
    package_hash=$2
    package_dir="$repo_dir/.cache/prefetched/$package_hash"
    verification_marker="$repo_dir/.cache/prefetch-verified/$package_hash"
    mkdir -p "$package_dir"
    # Keep verification state outside the package so its content hash stays valid.
    rm -f "$package_dir/.fugue-verified"
    if [ ! -f "$verification_marker" ]; then
        cached_archive="$zig_cache/p/$package_hash.tar.gz"
        if [ -f "$cached_archive" ]; then
            tar -xzf "$cached_archive" -C "$package_dir" --strip-components=1
        else
            case "$package_url" in
                git+https://codeberg.org/*)
                    remote_url=${package_url#git+}
                    remote_revision=${remote_url##*#}
                    remote_url=${remote_url%#*}
                    package_url="$remote_url/archive/$remote_revision.tar.gz"
                    ;;
            esac
            package_archive="$repo_dir/.cache/downloads/$package_hash.tar.gz"
            rm -f "$package_archive.tmp"
            curl --fail --location --retry 5 --retry-delay 2 --connect-timeout 30 "$package_url" -o "$package_archive.tmp"
            mv -f "$package_archive.tmp" "$package_archive"
            tar -xzf "$package_archive" -C "$package_dir" --strip-components=1
        fi
        actual_hash=$("$zig_executable" fetch "$package_dir")
        if [ "$actual_hash" != "$package_hash" ]; then
            printf 'Package hash mismatch: %s\n' "$package_hash" >&2
            exit 1
        fi
        touch "$verification_marker"
    fi
}

# A fixed upstream revision bounds this list to the VT build's actual dependencies.
awk -F '"' '
    /\.(zigimg|uucode|iterm2_themes) = / { wanted = 1 }
    wanted && /\.url = / { url = $2 }
    wanted && /\.hash = / { print url "\t" $2; wanted = 0 }
' .cache/ghostty/build.zig.zon |
while IFS="$(printf '\t')" read -r package_url package_hash; do
    fetch_package "$package_url" "$package_hash"
done

for manifest in translate-c highway zlib wuffs; do
    awk -F '"' '/\.url = / { url = $2 } /\.hash = / { print url "\t" $2 }' ".cache/ghostty/pkg/$manifest/build.zig.zon" |
    while IFS="$(printf '\t')" read -r package_url package_hash; do
        fetch_package "$package_url" "$package_hash"
    done
done

translate_hash=$(awk -F '"' '/\.hash = / { print $2; exit }' .cache/ghostty/pkg/translate-c/build.zig.zon)
awk -F '"' '/\.url = / { url = $2 } /\.hash = / { print url "\t" $2 }' ".cache/prefetched/$translate_hash/build.zig.zon" |
while IFS="$(printf '\t')" read -r package_url package_hash; do
    fetch_package "$package_url" "$package_hash"
done
