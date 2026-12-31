#!/bin/sh
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ghostty_revision=93967b7f9478e94dcbb42125c8a90f34feb40d75
zig_version=0.17.0
zig_checksum=b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a
cd "$repo_dir"
mkdir -p .cache
zig_executable="$repo_dir/.cache/zig-aarch64-macos-$zig_version/zig"
if [ ! -x "$zig_executable" ]; then
    rm -f .cache/zig.tar.xz.tmp
    curl --fail --location --retry 5 --retry-delay 2 --connect-timeout 30 \
        "https://ziglang.org/download/$zig_version/zig-aarch64-macos-$zig_version.tar.xz" \
        -o .cache/zig.tar.xz.tmp
    mv -f .cache/zig.tar.xz.tmp .cache/zig.tar.xz
    actual_checksum=$(shasum -a 256 .cache/zig.tar.xz | cut -d ' ' -f 1)
    if [ "$actual_checksum" != "$zig_checksum" ]; then
        rm -f .cache/zig.tar.xz
        printf 'Zig archive checksum mismatch\n' >&2
        exit 1
    fi
    tar -xJf .cache/zig.tar.xz -C .cache
fi
if [ -d .cache/ghostty/.git ]; then
    if [ "$(git -C .cache/ghostty rev-parse HEAD)" != "$ghostty_revision" ]; then
        if [ -n "$(git -C .cache/ghostty status --porcelain)" ]; then
            printf 'Ghostty checkout has local edits; refusing to replace them\n' >&2
            exit 1
        fi
        git -C .cache/ghostty checkout --detach "$ghostty_revision"
    fi
elif [ ! -f .cache/ghostty/.fugue-revision ] || [ "$(cat .cache/ghostty/.fugue-revision)" != "$ghostty_revision" ]; then
    # Fetch the pinned revision archive via curl instead of `git clone` so CI runners
    # behind corporate HTTP proxies avoid full-history clones and interactive git prompts.
    mkdir -p .cache/downloads
    ghostty_archive="$repo_dir/.cache/downloads/ghostty-$ghostty_revision.tar.gz"
    if [ ! -s "$ghostty_archive" ]; then
        rm -f "$ghostty_archive.tmp"
        curl --fail --location --retry 5 --retry-delay 2 --connect-timeout 30 \
            "https://github.com/ghostty-org/ghostty/archive/$ghostty_revision.tar.gz" \
            -o "$ghostty_archive.tmp"
        mv -f "$ghostty_archive.tmp" "$ghostty_archive"
    fi
    ghostty_stage="$repo_dir/.cache/ghostty.extract"
    rm -rf "$ghostty_stage"
    mkdir -p "$ghostty_stage"
    tar -xzf "$ghostty_archive" -C "$ghostty_stage" --strip-components=1
    printf '%s\n' "$ghostty_revision" > "$ghostty_stage/.fugue-revision"
    rm -rf .cache/ghostty
    mv "$ghostty_stage" .cache/ghostty
fi
resize_patch="$repo_dir/scripts/patches/ghostty-readline-resize.patch"
# Stop git-apply from walking up into Fugue's own .git when .cache/ghostty came from a tarball.
if GIT_CEILING_DIRECTORIES="$repo_dir/.cache" git -C .cache/ghostty apply --check "$resize_patch" 2>/dev/null; then
    GIT_CEILING_DIRECTORIES="$repo_dir/.cache" git -C .cache/ghostty apply "$resize_patch"
elif ! GIT_CEILING_DIRECTORIES="$repo_dir/.cache" git -C .cache/ghostty apply --reverse --check "$resize_patch" 2>/dev/null; then
    printf 'Ghostty prompt-resize patch conflicts with the checkout\n' >&2
    exit 1
fi
sh "$repo_dir/scripts/prefetch-ghostty.sh"
cd .cache/ghostty
# The snapshot codec stays: a terminal attached to fugue-server restores its screen from the
# server's snapshot (tc_terminal_restore_snapshot). Kitty graphics stays for inline images.
vt_features='-glyph-protocol'
ghostty_version=$(awk -F '"' '/\.version = / { print $2; exit }' "$repo_dir/.cache/ghostty/build.zig.zon" 2>/dev/null || true)
ghostty_version="${ghostty_version:-1.4.1-dev}+$(printf '%s' "$ghostty_revision" | cut -c1-7)"
"$zig_executable" build -Demit-lib-vt=true -Demit-xcframework=false -Doptimize=ReleaseFast "-Dvt-features=$vt_features" "-Dversion-string=$ghostty_version" --prefix "$repo_dir/.cache/ghostty-vt"
printf '%s\n' "$ghostty_revision" "$(shasum -a 256 "$resize_patch" | cut -d ' ' -f 1)" "vt-features=$vt_features" > "$repo_dir/.cache/ghostty-vt/fugue-build-signature"
# SwiftPM does not track the archive passed through unsafe linker flags.
swift package --package-path "$repo_dir/apps/macos" clean
if [ -d "$repo_dir/.cache/debug-optimized-build" ]; then
    swift package --package-path "$repo_dir/apps/macos" --scratch-path "$repo_dir/.cache/debug-optimized-build" clean
fi
