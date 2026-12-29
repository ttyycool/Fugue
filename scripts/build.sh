#!/bin/sh
set -eu
repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_dir"
case "${1:-}" in
    "") app_dir="$repo_dir/dist/Fugue.app"; executable=Fugue ;;
    --qa) app_dir="$repo_dir/.cache/qa/FugueQA.app"; executable=FugueQA ;;
    --debug) app_dir="$repo_dir/.cache/debug/FugueDebug.app"; executable=FugueDebug ;;
    --debug-optimized) app_dir="$repo_dir/.cache/debug/FugueDebug.app"; executable=FugueDebug ;;
    # Fugue Dev: day-to-day local builds that never share identity or state with an installed Fugue.
    --dev) app_dir="$repo_dir/.cache/dev/FugueDev.app"; executable=FugueDev ;;
    *) printf 'Usage: sh scripts/build.sh [--qa|--debug|--debug-optimized|--dev]\n' >&2; exit 2 ;;
esac
. "$repo_dir/scripts/bundle-layout.sh"
# Only a build with no signing identity at all (the same precedence as `sign_identity` below) is
# ad-hoc; check before compiling that it would not replace a certificate-signed app.
if [ -z "${FUGUE_SIGN_IDENTITY:-}" ] && [ -z "${FUGUE_LOCAL_SIGN_IDENTITY:-}" ]; then
    refuse_adhoc_over_signed_bundle "$app_dir" || exit 1
fi
expected_signature=$(printf '%s\n' 93967b7f9478e94dcbb42125c8a90f34feb40d75 "$(shasum -a 256 scripts/patches/ghostty-readline-resize.patch | cut -d ' ' -f 1)" 'vt-features=-glyph-protocol')
actual_signature=$(test ! -f .cache/ghostty-vt/fugue-build-signature || cat .cache/ghostty-vt/fugue-build-signature)
if [ ! -f .cache/ghostty-vt/lib/libghostty-vt.a ] || [ "$expected_signature" != "$actual_signature" ]; then
    sh scripts/build-ghostty.sh
fi
configuration=release
# Start Rust `fugue-server` compilation in parallel with Swift so both toolchains overlap.
cargo_pid=""
cargo_log=""
server_binary=""
# The `fugue` CLI is the Rust one (server/crates/fugue-cli), built with the server. FUGUE_SWIFT_CLI=1
# (or no cargo) bundles the Swift FugueCLI instead, kept for one release as a fallback.
cli_binary=""
# rustup's default place, for a shell (a CI runner's) that did not put it on PATH.
if ! command -v cargo >/dev/null 2>&1 && [ -x "$HOME/.cargo/bin/cargo" ]; then
    PATH="$HOME/.cargo/bin:$PATH"
    export PATH
fi
# A Release app has no terminals without fugue-server (only DEBUG builds may run a shell
# themselves), so a build that would ship without it stops here instead of producing a signed,
# notarized app that cannot open one.
if ! command -v cargo >/dev/null 2>&1 && { [ "$executable" = Fugue ] || [ "$executable" = FugueQA ]; }; then
    printf '%s\n' \
        "error: cargo was not found, so fugue-server (server/) cannot be built." \
        "A release Fugue opens no terminals without it. Install Rust (https://rustup.rs, or" \
        "install Rust on the build machine) and build again." >&2
    exit 1
fi
if command -v cargo >/dev/null 2>&1 && [ -f "$repo_dir/server/Cargo.toml" ]; then
    cargo_log=$(mktemp "${TMPDIR:-/tmp}/fugue-cargo-build.XXXXXX")
    if [ "${1:-}" != --debug-optimized ] && { [ "$executable" = FugueDebug ] || [ "$executable" = FugueDev ]; }; then
        server_binary="$repo_dir/server/target/debug/fugue-server"
        cli_binary="$repo_dir/server/target/debug/fugue"
        (cd "$repo_dir/server" && cargo build --bin fugue-server --bin fugue-host --bin fugue) >"$cargo_log" 2>&1 &
        cargo_pid=$!
    else
        server_binary="$repo_dir/server/target/release/fugue-server"
        cli_binary="$repo_dir/server/target/release/fugue"
        (cd "$repo_dir/server" && cargo build --release --bin fugue-server --bin fugue-host --bin fugue) >"$cargo_log" 2>&1 &
        cargo_pid=$!
    fi
fi

if [ "${1:-}" = --debug-optimized ]; then
    # Isolate diagnostic compiler flags from the shipping Release build cache.
    scratch_dir="$repo_dir/.cache/debug-optimized-build"
    swift build -c release --scratch-path "$scratch_dir" -Xswiftc -DDEBUG -Xswiftc -DFUGUE_DEBUG_OPTIMIZED -Xcc -DFUGUE_DEBUG_SUPPORT -Xlinker -dead_strip
    binary_dir=$(swift build -c release --scratch-path "$scratch_dir" --show-bin-path)
else
    if [ "$executable" = FugueDebug ] || [ "$executable" = FugueDev ]; then
        configuration=debug
        swift build -c "$configuration"
    else
        # SwiftPM passes these flags to every product. An exact export
        # requires the symbol even in products that do not define it. Patterns
        # keep each product's own entry point without requiring both.
        swift build -c "$configuration" \
            -Xswiftc -Osize \
            -Xlinker -dead_strip \
            -Xlinker -dead_strip_dylibs \
            -Xlinker -exported_symbol -Xlinker '_main*' \
            -Xlinker -exported_symbol -Xlinker '_fugue_server_menu_run*'
    fi
    binary_dir="$repo_dir/.build/$configuration"
fi
if [ -n "$cargo_pid" ]; then
    if ! wait "$cargo_pid"; then
        cat "$cargo_log" >&2
        rm -f "$cargo_log"
        exit 1
    fi
    rm -f "$cargo_log"
fi
if [ "$executable" = FugueDebug ]; then
    mkdir -p .cache/debug
    # #filePath is used for checkout ownership checks even when invoked elsewhere.
    # Only rebuild helper tools when their source is newer, and compile them in parallel.
    dbg_pids=""
    for helper_name in activate-fugue-debug fugue-os-drag record-fugue-window; do
        src="$repo_dir/scripts/${helper_name}.swift"
        dst=".cache/debug/${helper_name}"
        if [ ! -x "$dst" ] || [ "$src" -nt "$dst" ]; then
            swiftc "$src" -o "$dst" &
            dbg_pids="$dbg_pids $!"
        fi
    done
    for pid in $dbg_pids; do
        wait "$pid"
    done
fi
# Assemble, sign, and verify the entire bundle in a sibling staging directory on the same
# filesystem, then swap it atomically into `$final_app_dir` at the very end. That avoids any
# window where `Fugue.app`, `Fugue Server.app`, `Fugue Host`, `Fugue Server`, or the legacy
# `fugue-server` symlink is missing or half-signed while terminals are running, and keeps the
# previous bundle completely intact if any build, sign, or verification step fails
# (helpers from scripts/bundle-layout.sh, sourced at the top).
final_app_dir="$app_dir"
final_app_parent=$(dirname "$final_app_dir")
final_app_name=$(basename "$final_app_dir")
bg_pids=""
main_bin_pid=""
cleanup_done=0
# Previous bundles kept for programs that were still running from them (see "RETIRED BUNDLES" in
# scripts/bundle-layout.sh) go once nothing runs from them any more.
prune_retired_bundles "$final_app_parent"
app_stage_root=$(create_build_stage "$final_app_parent")
app_dir="$app_stage_root/$final_app_name"
cleanup_build_stage() {
    if [ "$cleanup_done" = 1 ]; then
        return 0
    fi
    cleanup_done=1
    trap '' INT TERM
    # shellcheck disable=SC2086
    terminate_and_wait_pids $bg_pids $main_bin_pid
    rm -rf "$app_stage_root"
}
trap cleanup_build_stage EXIT
trap 'cleanup_build_stage; exit 130' INT
trap 'cleanup_build_stage; exit 143' TERM

mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources" "$app_dir/Contents/Resources/bin" "$app_dir/Contents/Helpers" "$app_dir/Contents/Frameworks"

# APFS clonefile fast copy helper (falls back to standard cp on non-APFS volumes).
fast_cp() {
    cp -cf "$@" 2>/dev/null || cp "$@"
}
fast_cp_r() {
    cp -cR "$@" 2>/dev/null || cp -R "$@"
}

# Resolve signing identity early so helper signing and caches share the exact same key.
sign_identity="-"
sign_extra=""
if [ -n "${FUGUE_SIGN_IDENTITY:-}" ]; then
    sign_identity="$FUGUE_SIGN_IDENTITY"
    sign_extra="--timestamp --options runtime"
elif [ -n "${FUGUE_LOCAL_SIGN_IDENTITY:-}" ]; then
    # A stable local identity (e.g. a self-signed "Fugue Local Signing" certificate) instead of
    # ad-hoc: macOS keeps Accessibility / Screen Recording grants across reinstalls only for a
    # stable signature. Signed like the ad-hoc build otherwise: no hardened runtime (a
    # self-signed certificate has no team ID, so library validation would refuse the bundled
    # dylibs) and no timestamp.
    sign_identity="$FUGUE_LOCAL_SIGN_IDENTITY"
fi
# fugue-server and the libghostty-vt.dylib it loads carry the app's signature: the server is the
# responsible process for macOS privacy permissions of every program in its terminals, so its
# grants last across reinstalls only with a stable identity (FUGUE_LOCAL_SIGN_IDENTITY locally,
# Developer ID with the hardened runtime on Tron, where library validation needs the dylib signed
# by the same team), and an ad-hoc signature only for ad-hoc builds.
server_sign_identity="$sign_identity"
server_sign_extra="$sign_extra"
# The server runs from the menu bar helper's bundle (Fugue Server.app/Contents/MacOS), so System
# Settings lists its terminals' permissions as "Fugue Server" with Fugue's icon;
# Contents/Helpers/fugue-server stays as a link to it. Without the helper it stays in Helpers.
server_in_helper=false
if [ -x "$binary_dir/FugueServerHelper" ] && [ -n "$server_binary" ] && [ -f "$server_binary" ]; then
    host_binary="$(dirname "$server_binary")/fugue-host"
    menu_library="$binary_dir/libFugueServerMenu.dylib"
    if [ ! -x "$host_binary" ] || [ ! -f "$menu_library" ]; then
        echo "Missing Fugue Host or menu library" >&2
        exit 1
    fi
    if ! nm -gU "$menu_library" | grep -q ' _fugue_server_menu_run$'; then
        echo "Missing Fugue Server menu entry point" >&2
        exit 1
    fi
    server_in_helper=true
fi

# Bundle the Rust persistent backend (`fugue-server`) plus shared `libghostty-vt.dylib`.
has_bundled_server=false
ghostty_sig_file=""
ghostty_sig_to_write=""
if [ -n "$server_binary" ] && [ -f "$server_binary" ]; then
    has_bundled_server=true
    ghostty_dylib="$repo_dir/.cache/ghostty-vt/lib/libghostty-vt.0.1.0.dylib"
    if [ -f "$ghostty_dylib" ]; then
        ghostty_sig="$(shasum -a 256 "$ghostty_dylib" | cut -d ' ' -f 1):$server_sign_identity"
        ghostty_sig_file="$repo_dir/.cache/.ghostty-dylib-sig.$(printf '%s' "$final_app_dir" | shasum -a 256 | cut -d ' ' -f 1)"
        if [ -f "$final_app_dir/Contents/Frameworks/libghostty-vt.0.1.0.dylib" ] \
           && [ -f "$ghostty_sig_file" ] \
           && [ "$(cat "$ghostty_sig_file")" = "$ghostty_sig" ]; then
            fast_cp "$final_app_dir/Contents/Frameworks/libghostty-vt.0.1.0.dylib" "$app_dir/Contents/Frameworks/libghostty-vt.0.1.0.dylib"
            ln -sf libghostty-vt.0.1.0.dylib "$app_dir/Contents/Frameworks/libghostty-vt.0.dylib"
            ln -sf libghostty-vt.0.dylib "$app_dir/Contents/Frameworks/libghostty-vt.dylib"
        else
            ghostty_sig_to_write="$ghostty_sig"
            (
                fast_cp -f "$ghostty_dylib" "$app_dir/Contents/Frameworks/libghostty-vt.0.1.0.dylib"
                ln -sf libghostty-vt.0.1.0.dylib "$app_dir/Contents/Frameworks/libghostty-vt.0.dylib"
                ln -sf libghostty-vt.0.dylib "$app_dir/Contents/Frameworks/libghostty-vt.dylib"
                # shellcheck disable=SC2086
                codesign --force $server_sign_extra --sign "$server_sign_identity" "$app_dir/Contents/Frameworks/libghostty-vt.0.1.0.dylib"
            ) &
            bg_pids="$bg_pids $!"
        fi
    fi
    if [ "$server_in_helper" = false ]; then
    (
        server_tmp=$(mktemp "$app_dir/Contents/Helpers/.fugue-server.XXXXXX")
        trap 'rm -f "$server_tmp"' EXIT
        fast_cp "$server_binary" "$server_tmp"
        chmod 755 "$server_tmp"
        rm -f "$app_dir/Contents/Helpers/fugue-server"
        # shellcheck disable=SC2086
        codesign --force $server_sign_extra --sign "$server_sign_identity" --identifier local.fugue.server "$server_tmp"
        mv -f "$server_tmp" "$app_dir/Contents/Helpers/fugue-server"
        trap - EXIT
    ) &
    bg_pids="$bg_pids $!"
    fi
fi
# Stage executables inside `$app_dir` (which is itself inside `$app_stage_root`, cleaned up by
# `cleanup_build_stage` on exit/error).
binary_tmp=$(mktemp "$app_dir/Contents/MacOS/.${executable}.XXXXXX")
helper_tmp=$(mktemp "$app_dir/Contents/Helpers/.FuguePTYLauncher.XXXXXX")
cli_tmp=$(mktemp "$app_dir/Contents/Resources/bin/.fugue.XXXXXX")
(
    fast_cp "$binary_dir/Fugue" "$binary_tmp"
    chmod 755 "$binary_tmp"
    if [ "$configuration" = release ] && [ "$executable" != FugueDebug ]; then
        if [ "${FUGUE_SKIP_DSYM:-0}" != "1" ]; then
            dsym_dir="$repo_dir/.build/${executable}.app.dSYM"
            rm -rf "$dsym_dir"
            dsymutil "$binary_tmp" -o "$dsym_dir" >/dev/null 2>&1 || true
        fi
        strip "$binary_tmp"
        for rpath in $(otool -l "$binary_tmp" | awk '/cmd LC_RPATH/{f=1;next} f && /path /{print $2; f=0}'); do
            case "$rpath" in
                /Applications/Xcode*|/Library/Developer/*)
                    install_name_tool -delete_rpath "$rpath" "$binary_tmp"
                    ;;
            esac
        done
    fi
    # Ensure GUI binary resolves embedded Sparkle.framework from Contents/Frameworks/.
    if ! otool -l "$binary_tmp" | awk '/cmd LC_RPATH/{f=1;next} f && /path /{print $2; f=0}' | grep -qx '@executable_path/../Frameworks'; then
        install_name_tool -add_rpath "@executable_path/../Frameworks" "$binary_tmp"
    fi
    mv -f "$binary_tmp" "$app_dir/Contents/MacOS/$executable"
) &
main_bin_pid=$!

(
    fast_cp "$binary_dir/FuguePTYLauncher" "$helper_tmp"
    chmod 755 "$helper_tmp"
    if [ "$configuration" = release ] && [ "$executable" != FugueDebug ]; then
        strip "$helper_tmp"
    fi
    # shellcheck disable=SC2086
    codesign --force $sign_extra --sign "$sign_identity" --identifier local.fugue.pty-launcher "$helper_tmp"
    mv -f "$helper_tmp" "$app_dir/Contents/Helpers/FuguePTYLauncher"
) &
bg_pids="$bg_pids $!"

# Standalone lightweight CLI binary (zero GUI/engine/Lua/Sparkle linkage).
rm -f "$app_dir/Contents/Helpers/fugue"
cli_source="$binary_dir/FugueCLI"
if [ "${FUGUE_SWIFT_CLI:-0}" != 1 ] && [ -n "$cli_binary" ] && [ -f "$cli_binary" ]; then
    cli_source="$cli_binary"
fi
(
    fast_cp "$cli_source" "$cli_tmp"
    chmod 755 "$cli_tmp"
    if [ "$cli_source" = "$binary_dir/FugueCLI" ] && [ "$configuration" = release ] && [ "$executable" != FugueDebug ]; then
        if [ "${FUGUE_SKIP_DSYM:-0}" != "1" ]; then
            cli_dsym_dir="$repo_dir/.build/${executable}CLI.dSYM"
            rm -rf "$cli_dsym_dir"
            dsymutil "$cli_tmp" -o "$cli_dsym_dir" >/dev/null 2>&1 || true
        fi
        strip "$cli_tmp"
        for rpath in $(otool -l "$cli_tmp" | awk '/cmd LC_RPATH/{f=1;next} f && /path /{print $2; f=0}'); do
            case "$rpath" in
                /Applications/Xcode*|/Library/Developer/*)
                    install_name_tool -delete_rpath "$rpath" "$cli_tmp"
                    ;;
            esac
        done
    fi
    # shellcheck disable=SC2086
    codesign --force $sign_extra --sign "$sign_identity" --identifier local.fugue.cli "$cli_tmp"
    mv -f "$cli_tmp" "$app_dir/Contents/Resources/bin/fugue"
) &
bg_pids="$bg_pids $!"

wait "$main_bin_pid"
main_bin_pid=""

# Embed, thin, and prune Sparkle.framework (cached by binary hash + arch to skip repeated lipo/prune).
sparkle_src="$binary_dir/Sparkle.framework"
if [ ! -d "$sparkle_src" ]; then
    sparkle_src=$(find "$repo_dir/.build" -name Sparkle.framework -type d 2>/dev/null | head -n1 || true)
fi
sparkle_resign_needed=true
if [ -n "$sparkle_src" ] && [ -d "$sparkle_src" ]; then
    mkdir -p "$app_dir/Contents/Frameworks"
    sparkle_dst="$app_dir/Contents/Frameworks/Sparkle.framework"
    app_archs=$(lipo -archs "$app_dir/Contents/MacOS/$executable" 2>/dev/null || true)
    sparkle_bin="$sparkle_src/Versions/B/Sparkle"
    sparkle_key=$(printf '%s\n%s\n' "$([ -f "$sparkle_bin" ] && shasum -a 256 "$sparkle_bin" | cut -d ' ' -f 1 || echo none)" "$app_archs" | shasum -a 256 | cut -d ' ' -f 1)
    sparkle_cache="$repo_dir/.cache/sparkle-thin/$sparkle_key/Sparkle.framework"
    sparkle_sig_file="$repo_dir/.cache/.sparkle-app-sig.$(printf '%s' "$final_app_dir" | shasum -a 256 | cut -d ' ' -f 1)"
    sparkle_app_sig="$sparkle_key:$sign_identity:$sign_extra"
    sparkle_sig_to_write=""
    if [ ! -d "$sparkle_cache" ]; then
        sparkle_stage=$(mktemp -d "$repo_dir/.cache/.sparkle-stage.XXXXXX")
        fast_cp_r "$sparkle_src" "$sparkle_stage/Sparkle.framework"
        rm -rf "$sparkle_stage/Sparkle.framework/Versions/B/Headers" \
               "$sparkle_stage/Sparkle.framework/Versions/B/PrivateHeaders" \
               "$sparkle_stage/Sparkle.framework/Versions/B/Modules" \
               "$sparkle_stage/Sparkle.framework/Headers" \
               "$sparkle_stage/Sparkle.framework/PrivateHeaders" \
               "$sparkle_stage/Sparkle.framework/Modules" \
               "$sparkle_stage/Sparkle.framework/Versions/B/XPCServices" \
               "$sparkle_stage/Sparkle.framework/XPCServices" \
               "$sparkle_stage/Sparkle.framework/Versions/B/Resources/SUUpdatePermissionPrompt.nib" \
               "$sparkle_stage/Sparkle.framework/Versions/B/Resources/SUUpdateAlert.nib" \
               "$sparkle_stage/Sparkle.framework/Versions/B/Resources/ReleaseNotesColorStyle.css"
        for lproj in "$sparkle_stage/Sparkle.framework/Versions/B/Resources"/*.lproj; do
            [ -d "$lproj" ] || continue
            base=$(basename "$lproj")
            case "$base" in
                en.lproj|zh_CN.lproj|Base.lproj) ;;
                *) rm -rf "$lproj" ;;
            esac
        done
        if [ "$(printf '%s' "$app_archs" | wc -w | tr -d ' ')" = "1" ] && [ -n "$app_archs" ]; then
            find "$sparkle_stage/Sparkle.framework" -type f | while IFS= read -r macho; do
                archs=$(lipo -archs "$macho" 2>/dev/null || true)
                case " $archs " in
                    *" $app_archs "*)
                        if [ "$archs" != "$app_archs" ]; then
                            if lipo "$macho" -thin "$app_archs" -output "$macho.thin" 2>/dev/null; then
                                cat "$macho.thin" > "$macho"
                                rm -f "$macho.thin"
                            fi
                        fi
                        ;;
                esac
            done
        fi
        mkdir -p "$(dirname "$sparkle_cache")"
        rm -rf "$sparkle_cache"
        mv "$sparkle_stage/Sparkle.framework" "$sparkle_cache"
        rmdir "$sparkle_stage"
    fi
    if [ -d "$final_app_dir/Contents/Frameworks/Sparkle.framework" ] && [ -f "$sparkle_sig_file" ] && [ "$(cat "$sparkle_sig_file")" = "$sparkle_app_sig" ]; then
        fast_cp_r "$final_app_dir/Contents/Frameworks/Sparkle.framework" "$sparkle_dst"
        sparkle_resign_needed=false
    else
        rm -rf "$sparkle_dst"
        fast_cp_r "$sparkle_cache" "$sparkle_dst"
        sparkle_sig_to_write="$sparkle_app_sig"
    fi
fi
# The headless updater (Sources/FugueUpdater): the menu bar helper runs it while the Terminal app
# is closed, so an install whose Terminal is never opened still updates. It loads the
# Sparkle.framework embedded above, so it ships only with it, in every flavour. A build without a
# feed in its Info.plist (local builds, Fugue Dev) carries it too: it then reports "not
# configured" and does nothing.
updater_dst="$app_dir/Contents/Helpers/FugueUpdater"
if [ -x "$binary_dir/FugueUpdater" ] && [ -d "$app_dir/Contents/Frameworks/Sparkle.framework" ]; then
    (
        updater_tmp=$(mktemp "$app_dir/Contents/Helpers/.FugueUpdater.XXXXXX")
        trap 'rm -f "$updater_tmp"' EXIT
        fast_cp "$binary_dir/FugueUpdater" "$updater_tmp"
        chmod 755 "$updater_tmp"
        if [ "$configuration" = release ] && [ "$executable" != FugueDebug ]; then
            strip "$updater_tmp"
            for rpath in $(otool -l "$updater_tmp" | awk '/cmd LC_RPATH/{f=1;next} f && /path /{print $2; f=0}'); do
                case "$rpath" in
                    /Applications/Xcode*|/Library/Developer/*)
                        install_name_tool -delete_rpath "$rpath" "$updater_tmp"
                        ;;
                esac
            done
        fi
        # From Contents/Helpers, the embedded Sparkle.framework is in ../Frameworks.
        if ! otool -l "$updater_tmp" | awk '/cmd LC_RPATH/{f=1;next} f && /path /{print $2; f=0}' | grep -qx '@executable_path/../Frameworks'; then
            install_name_tool -add_rpath "@executable_path/../Frameworks" "$updater_tmp"
        fi
        # Signed like the other helper executables. Under the hardened runtime it loads
        # Sparkle.framework, which carries the same team's signature, and needs no entitlement.
        # shellcheck disable=SC2086
        codesign --force $sign_extra --sign "$sign_identity" --identifier local.fugue.updater "$updater_tmp"
        mv -f "$updater_tmp" "$updater_dst"
        trap - EXIT
    ) &
    bg_pids="$bg_pids $!"
else
    rm -f "$updater_dst"
fi
cp Resources/Info.plist "$app_dir/Contents/Info.plist"
ssot_version=$(grep -Eo 'shortVersion = "[^"]+"' Sources/FugueFoundation/FugueVersion.swift 2>/dev/null | head -n1 | sed -E 's/shortVersion = "([^"]+)"/\1/' || true)
app_version="${FUGUE_APP_VERSION:-${ssot_version:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)}}"
if [ -n "$app_version" ]; then
    plutil -replace CFBundleShortVersionString -string "$app_version" "$app_dir/Contents/Info.plist"
fi
app_build="${FUGUE_BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || true)}"
if [ -n "$app_build" ]; then
    plutil -replace CFBundleVersion -string "$app_build" "$app_dir/Contents/Info.plist"
fi
sparkle_feed="${FUGUE_SPARKLE_FEED_URL:-}"
if [ -z "$sparkle_feed" ] && [ -n "${TRON_TOS_BUCKET_NAME:-}" ] && [ -n "${TRON_PROJECT_ID:-}" ]; then
    sparkle_feed="https://lf3-cdn-tos.bytegoofy.com/obj/${TRON_TOS_BUCKET_NAME}/${TRON_PROJECT_ID}/sparkle/appcast.xml"
fi
if [ -n "$sparkle_feed" ]; then
    plutil -replace SUFeedURL -string "$sparkle_feed" "$app_dir/Contents/Info.plist"
fi
sparkle_public_key="${FUGUE_SPARKLE_PUBLIC_KEY:-}"
if [ -z "$sparkle_public_key" ] && [ -n "${SPARKLE_ED25519_PRIVATE_KEY:-}" ]; then
    # Auto-derive SUPublicEDKey from SPARKLE_ED25519_PRIVATE_KEY so Tron CI only needs the private key
    # and the baked public key can never drift from the signing key.
    sparkle_public_key=$(swift -e '
import Foundation
import CryptoKit
let b64 = (ProcessInfo.processInfo.environment["SPARKLE_ED25519_PRIVATE_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
guard let raw = Data(base64Encoded: b64) else { exit(1) }
let pub: Data
if raw.count == 32 {
    pub = try Curve25519.Signing.PrivateKey(rawRepresentation: raw).publicKey.rawRepresentation
} else if raw.count == 96 {
    pub = raw.suffix(32)
} else {
    exit(1)
}
print(pub.base64EncodedString())
' 2>/dev/null || true)
fi
if [ -n "$sparkle_public_key" ]; then
    plutil -replace SUPublicEDKey -string "$sparkle_public_key" "$app_dir/Contents/Info.plist"
fi
# The app icon follows the system appearance from Assets.car (Resources/AppIcon.icon, see
# scripts/build-app-icon.sh); the .icns alone is the fallback without actool.
# Note: Xcode 16.1's actool does not understand Xcode 26's `.icon` format and exits 0 without
# emitting Assets.car/AppIcon.icns, so verify both output files exist before copying.
# Cache the compiled Assets.car/AppIcon.icns by source hash + actool version (saves ~9.5s/build).
rm -f "$app_dir/Contents/Resources/Assets.car"
icon_sig=$(
    {
        xcrun actool --version 2>/dev/null || true
        if [ -d Resources/AppIcon.icon ]; then
            find Resources/AppIcon.icon -type f | LC_ALL=C sort | while IFS= read -r f; do
                shasum -a 256 "$f"
            done
        elif [ -f Resources/AppIcon.icon ]; then
            shasum -a 256 Resources/AppIcon.icon
        fi
    } | shasum -a 256 | cut -d ' ' -f 1
)
icon_cache="$repo_dir/.cache/app-icon/$icon_sig"
if [ ! -f "$icon_cache/.done" ]; then
    icon_work=$(mktemp -d)
    mkdir -p "$icon_cache"
    # actool is given an absolute path: with a relative one it can answer "where is the input
    # document" and produce nothing (seen from ~/repos/…; a worktree under /private/tmp was fine).
    if xcrun actool "$repo_dir/Resources/AppIcon.icon" --compile "$icon_work" --platform macosx \
            --minimum-deployment-target 14.0 --app-icon AppIcon --optimization space --output-partial-info-plist "$icon_work/partial.plist" >/dev/null 2>&1 \
            && [ -f "$icon_work/Assets.car" ] && [ -f "$icon_work/AppIcon.icns" ]; then
        mv "$icon_work/Assets.car" "$icon_cache/Assets.car"
        mv "$icon_work/AppIcon.icns" "$icon_cache/AppIcon.icns"
        printf 'car\n' > "$icon_cache/.done"
    else
        printf 'icns\n' > "$icon_cache/.done"
    fi
    rm -rf "$icon_work"
fi
if [ -f "$icon_cache/Assets.car" ] && [ -f "$icon_cache/AppIcon.icns" ]; then
    fast_cp "$icon_cache/Assets.car" "$app_dir/Contents/Resources/Assets.car"
    fast_cp "$icon_cache/AppIcon.icns" "$app_dir/Contents/Resources/AppIcon.icns"
    plutil -replace CFBundleIconName -string AppIcon "$app_dir/Contents/Info.plist"
else
    printf 'actool did not produce Assets.car: falling back to Resources/AppIcon.icns\n' >&2
    fast_cp Resources/AppIcon.icns "$app_dir/Contents/Resources/AppIcon.icns"
fi
if [ "$executable" = FugueQA ]; then
    plutil -replace CFBundleIdentifier -string local.fugue.qa "$app_dir/Contents/Info.plist"
    plutil -replace CFBundleName -string FugueQA "$app_dir/Contents/Info.plist"
    plutil -replace CFBundleDisplayName -string FugueQA "$app_dir/Contents/Info.plist"
    plutil -replace CFBundleExecutable -string FugueQA "$app_dir/Contents/Info.plist"
fi
if [ "$executable" = FugueDebug ]; then
    plutil -replace CFBundleIdentifier -string local.fugue.debug "$app_dir/Contents/Info.plist"
    plutil -replace CFBundleName -string FugueDebug "$app_dir/Contents/Info.plist"
    plutil -replace CFBundleDisplayName -string FugueDebug "$app_dir/Contents/Info.plist"
    plutil -replace CFBundleExecutable -string FugueDebug "$app_dir/Contents/Info.plist"
fi
if [ "$executable" = FugueDev ]; then
    dev_plist="$app_dir/Contents/Info.plist"
    plutil -replace CFBundleIdentifier -string local.fugue.dev "$dev_plist"
    plutil -replace CFBundleName -string "Fugue Dev" "$dev_plist"
    plutil -replace CFBundleDisplayName -string "Fugue Dev" "$dev_plist"
    plutil -replace CFBundleExecutable -string FugueDev "$dev_plist"
    # "Open With" documents and updates stay with the installed app. SUFeedURL is removed after the
    # environment-driven injection above, so a local feed variable cannot leak in.
    for key in CFBundleDocumentTypes SUFeedURL; do
        plutil -remove "$key" "$dev_plist" 2>/dev/null || true
    done
    # fugue:// stays with the installed app; Fugue Dev answers its own fugue-dev:// links.
    plutil -replace CFBundleURLTypes -json \
        '[{"CFBundleTypeRole":"Viewer","CFBundleURLName":"local.fugue.dev","CFBundleURLSchemes":["fugue-dev"]}]' \
        "$dev_plist"
    plutil -replace SUEnableAutomaticChecks -bool NO "$dev_plist"
    # Pinned state directory (FugueStateDirectory.pinnedInfoPlistKey): every launch (Finder, Dock, open,
    # direct exec) keeps its control socket, preferences suite, Lua config and agent integrations there,
    # and the bundled fugue CLI only addresses this build. Override per checkout with FUGUE_DEV_STATE_DIR.
    dev_state_dir=${FUGUE_DEV_STATE_DIR:-}
    [ -n "$dev_state_dir" ] || dev_state_dir='~/Library/Application Support/Fugue Dev'
    plutil -replace FugueStateDirectory -string "$dev_state_dir" "$dev_plist"
    # An orange DEV band on the icon, so Fugue Dev never looks like the installed app in the Dock,
    # the app switcher or Finder. Any failure keeps the standard icon.
    icon_tool="$repo_dir/.cache/dev/dev-app-icon"
    icon_out="$repo_dir/.cache/dev/AppIcon-dev.icns"
    if [ ! -x "$icon_tool" ] || [ "$repo_dir/scripts/dev-app-icon.swift" -nt "$icon_tool" ]; then
        swiftc -O "$repo_dir/scripts/dev-app-icon.swift" -o "$icon_tool" || rm -f "$icon_tool"
    fi
    if [ -x "$icon_tool" ] && "$icon_tool" "$app_dir/Contents/Resources/AppIcon.icns" "$icon_out" DEV; then
        mv -f "$icon_out" "$app_dir/Contents/Resources/AppIcon.icns"
        # The layered Assets.car icon would take precedence over the badged AppIcon.icns.
        rm -f "$app_dir/Contents/Resources/Assets.car"
        plutil -remove CFBundleIconName "$dev_plist" 2>/dev/null || true
    else
        rm -f "$icon_out"
        printf 'Could not badge the Fugue Dev icon; keeping the standard icon\n' >&2
    fi
fi
# Remove non-runtime files and retired Go/JSONSchema license artifacts from packaged bundles.
rm -f "$app_dir/Contents/Resources/showcase.sh" \
      "$app_dir/Contents/Resources/JSONSchema-LICENSE" \
      "$app_dir/Contents/Resources/Go-Runtime-LICENSE"
# SwiftUI looks literal strings up in the main bundle, in the language the interface uses
# (Settings › Interface › Language): Simplified Chinese, with English as the development language.
# Localization.swift reads the same main-bundle zh-Hans.lproj in packaged apps, so the duplicate
# Localization copy inside Fugue_Fugue.bundle is stripped below.
rm -rf "$app_dir/Contents/Resources/zh-Hans.lproj" "$app_dir/Contents/Resources/en.lproj"
cp -R Sources/Fugue/Localization/zh-Hans.lproj "$app_dir/Contents/Resources/zh-Hans.lproj"
mkdir -p "$app_dir/Contents/Resources/en.lproj"
printf '/* English is the source language. */\n' > "$app_dir/Contents/Resources/en.lproj/Localizable.strings"
# Replace the generated resource bundle as a unit: merging directories retains
# removed assets (for example PDF glyphs replaced by gradient-preserving PNGs).
resource_stage=$(mktemp -d "$app_dir/Contents/Resources/.fugue-resources.XXXXXX")
fast_cp_r "$binary_dir/Fugue_Fugue.bundle" "$resource_stage/"
rm -rf "$resource_stage/Fugue_Fugue.bundle/Localization"
rm -f "$resource_stage/Fugue_Fugue.bundle/SymbolFonts/SymbolsNerdFont-LICENSE"
find "$resource_stage/Fugue_Fugue.bundle" -type f \( -name "provenance.json" -o -name "NOTICE.md" \) -delete
if [ -f "$resource_stage/Fugue_Fugue.bundle/ProgramGlyphs/catalog.json" ]; then
    python3 -c 'import json,sys;p=sys.argv[1];d=json.load(open(p,"r",encoding="utf-8"));open(p,"w",encoding="utf-8").write(json.dumps(d,separators=(",",":"),ensure_ascii=False))' "$resource_stage/Fugue_Fugue.bundle/ProgramGlyphs/catalog.json"
fi
rm -rf "$app_dir/Contents/Resources/Fugue_Fugue.bundle"
mv "$resource_stage/Fugue_Fugue.bundle" "$app_dir/Contents/Resources/Fugue_Fugue.bundle"
rmdir "$resource_stage"
fast_cp .cache/ghostty/LICENSE "$app_dir/Contents/Resources/Ghostty-LICENSE"
fast_cp Sources/Fugue/SymbolFonts/SymbolsNerdFont-LICENSE "$app_dir/Contents/Resources/SymbolsNerdFont-LICENSE"
fast_cp Sources/CLua/LICENSE "$app_dir/Contents/Resources/Lua-LICENSE"
# Resolve parent bundle id once before launching parallel sub-bundle staging/signing jobs.
parent_id=$(plutil -extract CFBundleIdentifier raw "$app_dir/Contents/Info.plist")

# "Fugue Agents.app" for Applications: a small launcher that opens the Fugue Agents embedded in
# Fugue.app (Contents/Applications), so it has its own icon in Applications, Launchpad and
# Spotlight while it is installed and updated with Fugue. make-dmg.sh puts it next to Fugue.app;
# Fugue copies it into Applications at launch when an update brought it (DeckLauncherInstaller).
launcher_dir="$app_dir/Contents/Helpers/Fugue Agents Launcher.app"
rm -rf "$launcher_dir"
# Its name before the rename (Fugue Deck), left by an earlier build in the same dist/Fugue.app.
rm -rf "$app_dir/Contents/Helpers/Fugue Deck Launcher.app"
if [ -x "$binary_dir/FugueDeckLauncher" ]; then
    (
        launcher_stage=$(mktemp -d "$app_dir/Contents/.fugue-deck-launcher.XXXXXX")
        launcher_app="$launcher_stage/Fugue Agents Launcher.app"
        mkdir -p "$launcher_app/Contents/MacOS" "$launcher_app/Contents/Resources"
        fast_cp "$binary_dir/FugueDeckLauncher" "$launcher_app/Contents/MacOS/FugueDeckLauncher"
        chmod 755 "$launcher_app/Contents/MacOS/FugueDeckLauncher"
        if [ "$configuration" = release ] && [ "$executable" != FugueDebug ]; then
            strip "$launcher_app/Contents/MacOS/FugueDeckLauncher"
        fi
        launcher_icon=Resources/AppIcon.icns
        [ -f Resources/FugueDeck/AppIcon.icns ] && launcher_icon=Resources/FugueDeck/AppIcon.icns
        fast_cp "$launcher_icon" "$launcher_app/Contents/Resources/AppIcon.icns"
        launcher_plist="$launcher_app/Contents/Info.plist"
        cp Resources/FugueDeckLauncher/Info.plist "$launcher_plist"
        [ -n "$app_version" ] && plutil -replace CFBundleShortVersionString -string "$app_version" "$launcher_plist"
        [ -n "$app_build" ] && plutil -replace CFBundleVersion -string "$app_build" "$launcher_plist"
        # The launcher looks for the Fugue it belongs to; a QA, debug or dev build's is its own app.
        plutil -replace FugueParentBundleIdentifier -string "$parent_id" "$launcher_plist"
        if [ "$executable" != Fugue ]; then
            plutil -replace CFBundleIdentifier -string "$parent_id.deck.launcher" "$launcher_plist"
        fi
        # shellcheck disable=SC2086
        codesign --force $sign_extra --sign "$sign_identity" "$launcher_app"
        mv "$launcher_app" "$launcher_dir"
        rmdir "$launcher_stage"
    ) &
    bg_pids="$bg_pids $!"
fi
# "Fugue Server.app": the menu bar helper of this Mac's fugue-server (status icon, start, stop,
# restart, Server Settings), the Mac counterpart of the Windows tray. The Terminal app and Fugue
# Agents start it with the server; it can also open at login. One per install: a QA, debug or dev
# build's helper has its own identifier, beside the installed one.
server_helper_dir="$app_dir/Contents/Helpers/Fugue Server.app"
rm -rf "$server_helper_dir"
if [ -x "$binary_dir/FugueServerHelper" ]; then
    (
        server_helper_stage=$(mktemp -d "$app_dir/Contents/.fugue-server-helper.XXXXXX")
        server_helper_app="$server_helper_stage/Fugue Server.app"
        mkdir -p "$server_helper_app/Contents/MacOS" "$server_helper_app/Contents/Resources"
        if [ "$server_in_helper" = false ]; then
            fast_cp "$binary_dir/FugueServerHelper" "$server_helper_app/Contents/MacOS/FugueServerHelper"
            chmod 755 "$server_helper_app/Contents/MacOS/FugueServerHelper"
        fi
        # Fugue's arrow without the Terminal's `_` prompt cursor (Resources/FugueServerHelper/
        # AppIconSource, built by `scripts/build-app-icon.sh --server-helper`): System Settings and
        # Finder show it beside "Fugue Server". As Fugue's own icon, it comes from the Icon Composer
        # document compiled into Assets.car: macOS 26 shrinks a plain .icns of another shape into a
        # grey frame. The .icns (actool's rendering, in the system's shape) is the fallback without
        # actool. The Dev build's gets the same DEV band as Fugue Dev's own icon, on the .icns alone.
        server_helper_icon="$server_helper_app/Contents/Resources/AppIcon.icns"
        server_helper_plist="$server_helper_app/Contents/Info.plist"
        cp Resources/FugueServerHelper/Info.plist "$server_helper_plist"
        fast_cp Resources/FugueServerHelper/AppIcon.icns "$server_helper_icon"
        if [ "$executable" = FugueDev ] && [ -x "${icon_tool:-}" ]; then
            # iconutil, inside the tool, wants an .icns name.
            "$icon_tool" "$server_helper_icon" "$server_helper_stage/AppIcon-dev.icns" DEV \
                && mv -f "$server_helper_stage/AppIcon-dev.icns" "$server_helper_icon" \
                || rm -f "$server_helper_stage/AppIcon-dev.icns"
        elif [ -d Resources/FugueServerHelper/AppIcon.icon ]; then
            helper_icon_sig=$(
                {
                    xcrun actool --version 2>/dev/null || true
                    find Resources/FugueServerHelper/AppIcon.icon -type f | LC_ALL=C sort | while IFS= read -r f; do
                        shasum -a 256 "$f"
                    done
                } | shasum -a 256 | cut -d ' ' -f 1
            )
            helper_icon_cache="$repo_dir/.cache/app-icon/server-helper-$helper_icon_sig"
            if [ ! -f "$helper_icon_cache/.done" ]; then
                helper_icon_work=$(mktemp -d)
                mkdir -p "$helper_icon_cache"
                # Xcode 16.1's actool does not read `.icon` and exits 0 without output: check the files.
                if xcrun actool "$repo_dir/Resources/FugueServerHelper/AppIcon.icon" --compile "$helper_icon_work" --platform macosx \
                        --minimum-deployment-target 14.0 --app-icon AppIcon --optimization space \
                        --output-partial-info-plist "$helper_icon_work/partial.plist" >/dev/null 2>&1 \
                        && [ -f "$helper_icon_work/Assets.car" ] && [ -f "$helper_icon_work/AppIcon.icns" ]; then
                    mv "$helper_icon_work/Assets.car" "$helper_icon_cache/Assets.car"
                    mv "$helper_icon_work/AppIcon.icns" "$helper_icon_cache/AppIcon.icns"
                    printf 'car\n' > "$helper_icon_cache/.done"
                else
                    printf 'icns\n' > "$helper_icon_cache/.done"
                fi
                rm -rf "$helper_icon_work"
            fi
            if [ -f "$helper_icon_cache/Assets.car" ] && [ -f "$helper_icon_cache/AppIcon.icns" ]; then
                fast_cp "$helper_icon_cache/Assets.car" "$server_helper_app/Contents/Resources/Assets.car"
                fast_cp "$helper_icon_cache/AppIcon.icns" "$server_helper_icon"
                plutil -replace CFBundleIconName -string AppIcon "$server_helper_plist"
            else
                printf 'actool did not produce the server helper Assets.car: using Resources/FugueServerHelper/AppIcon.icns\n' >&2
            fi
        fi
        [ -n "$app_version" ] && plutil -replace CFBundleShortVersionString -string "$app_version" "$server_helper_plist"
        [ -n "$app_build" ] && plutil -replace CFBundleVersion -string "$app_build" "$server_helper_plist"
        plutil -replace CFBundleIdentifier -string "$parent_id.server-helper" "$server_helper_plist"
        if [ "$server_in_helper" = true ]; then
            # The status item and the server update as one executable. Any of
            # these three inputs changing should trigger the usual server handoff.
            server_revision="${FUGUE_SERVER_REVISION:-$(shasum -a 256 "$server_binary" "$host_binary" "$menu_library" | awk '{print $1}' | shasum -a 256 | cut -c 1-12)}"
            plutil -replace FugueServerRevision -string "$server_revision" "$server_helper_plist"
            plutil -replace CFBundleExecutable -string "Fugue Server" "$server_helper_plist"
            plutil -replace FugueIntegratedServer -bool true "$server_helper_plist"
            macos="$server_helper_app/Contents/MacOS"
            frameworks="$server_helper_app/Contents/Frameworks"
            mkdir -p "$frameworks"
            fast_cp "$server_binary" "$macos/Fugue Server"
            fast_cp "$host_binary" "$macos/Fugue Host"
            fast_cp "$menu_library" "$frameworks/libFugueServerMenu.dylib"
            chmod 755 "$macos/Fugue Server" "$macos/Fugue Host"
            # Preserve retired executable paths inside `Fugue Server.app/Contents/MacOS` before
            # sealing `Fugue Server.app` so surviving terminals keep TCC attribution across updates.
            # Any future rename MUST retain a relative symlink here (see scripts/bundle-layout.sh).
            ensure_server_helper_compat_links "$server_helper_app"
            # The public CLI alias lives at Contents/Helpers/fugue-server.
            # There is only one entry in the app for the menu and service.
            codesign --force $server_sign_extra --sign "$server_sign_identity" "$frameworks/libFugueServerMenu.dylib"
            # Both executables carry the same privacy identity. Sign the nested
            # host before sealing the app, which signs the main executable.
            if [ -n "$server_sign_extra" ]; then
                codesign --force $server_sign_extra --entitlements "$repo_dir/Resources/Fugue.entitlements" \
                    --identifier "$parent_id.server-helper" --sign "$server_sign_identity" "$macos/Fugue Host"
                codesign --force $server_sign_extra --entitlements "$repo_dir/Resources/Fugue.entitlements" \
                    --sign "$server_sign_identity" "$server_helper_app"
            else
                codesign --force --identifier "$parent_id.server-helper" --sign "$server_sign_identity" "$macos/Fugue Host"
                codesign --force --sign "$server_sign_identity" "$server_helper_app"
            fi
        else
            codesign --force $sign_extra --sign "$sign_identity" "$server_helper_app"
        fi
        mv "$server_helper_app" "$server_helper_dir"
        rmdir "$server_helper_stage"
    ) &
    bg_pids="$bg_pids $!"
fi
# A fixed App Icon choice writes a Finder custom icon onto the bundle (see AppIconController);
# codesign refuses that detritus, so drop it before signing. The app writes it again on launch.
rm -f "$app_dir/Icon$(printf '\r')"
find "$app_dir/Contents/Resources" -name '.DS_Store' -delete
xattr -d com.apple.FinderInfo "$app_dir" 2>/dev/null || true
touch "$app_dir"
# Re-sign Sparkle inner helpers and framework only when Sparkle or signing identity changed.
if [ -d "$app_dir/Contents/Frameworks/Sparkle.framework" ] && [ "$sparkle_resign_needed" = true ]; then
    (
        sp="$app_dir/Contents/Frameworks/Sparkle.framework/Versions/B"
        # shellcheck disable=SC2086
        [ -f "$sp/Autoupdate" ] && codesign --force $sign_extra --sign "$sign_identity" "$sp/Autoupdate"
        # shellcheck disable=SC2086
        [ -d "$sp/Updater.app" ] && codesign --force $sign_extra --sign "$sign_identity" "$sp/Updater.app"
        # shellcheck disable=SC2086
        codesign --force $sign_extra --sign "$sign_identity" "$app_dir/Contents/Frameworks/Sparkle.framework"
    ) &
    bg_pids="$bg_pids $!"
fi
# Fugue Agents travels inside Fugue.app (Contents/Applications), so one install and one update
# carry the terminal, Fugue Agents and fugue-server at the same version. It finds the server and
# the terminal through the bundle it sits in; whichever app opens first starts the server. Its
# executable, bundle identifier and data keep the internal name FugueDeck.
# Its name before the rename (Fugue Deck), left by an earlier build in the same dist/Fugue.app.
rm -rf "$app_dir/Contents/Applications/Fugue Deck.app"
if [ -x "$binary_dir/FugueDeck" ] && [ -d "$binary_dir/Fugue_FugueDeck.bundle" ]; then
    (
        deck_dir="$app_dir/Contents/Applications/Fugue Agents.app"
        deck_stage=$(mktemp -d "$app_dir/Contents/.fugue-deck.XXXXXX")
        mkdir -p "$deck_stage/Fugue Agents.app/Contents/MacOS" "$deck_stage/Fugue Agents.app/Contents/Resources"
        fast_cp "$binary_dir/FugueDeck" "$deck_stage/Fugue Agents.app/Contents/MacOS/FugueDeck"
        chmod 755 "$deck_stage/Fugue Agents.app/Contents/MacOS/FugueDeck"
        if [ "$configuration" = release ] && [ "$executable" != FugueDebug ]; then
            strip "$deck_stage/Fugue Agents.app/Contents/MacOS/FugueDeck"
        fi
        fast_cp_r "$binary_dir/Fugue_FugueDeck.bundle" "$deck_stage/Fugue Agents.app/Contents/Resources/"
        fast_cp Resources/FugueDeck/AppIcon.icns "$deck_stage/Fugue Agents.app/Contents/Resources/AppIcon.icns"
        deck_plist="$deck_stage/Fugue Agents.app/Contents/Info.plist"
        cp Resources/FugueDeck/Info.plist "$deck_plist"
        [ -n "$app_version" ] && plutil -replace CFBundleShortVersionString -string "$app_version" "$deck_plist"
        [ -n "$app_build" ] && plutil -replace CFBundleVersion -string "$app_build" "$deck_plist"
        if [ "$executable" != Fugue ]; then
            # A QA, debug or dev build's Fugue Agents is its own app too, beside the installed one.
            plutil -replace CFBundleIdentifier -string "$parent_id.deck" "$deck_plist"
        fi
        find "$deck_stage" -name '.DS_Store' -delete
        # shellcheck disable=SC2086
        codesign --force $sign_extra --sign "$sign_identity" "$deck_stage/Fugue Agents.app"
        mkdir -p "$app_dir/Contents/Applications"
        rm -rf "$deck_dir"
        mv "$deck_stage/Fugue Agents.app" "$deck_dir"
        rmdir "$deck_stage"
    ) &
    bg_pids="$bg_pids $!"
fi
# Wait for all parallel staging, strip, dsymutil and inner codesign jobs before sealing the bundle.
for pid in $bg_pids; do
    wait "$pid"
done
bg_pids=""
# Contents/Helpers/fugue-server: a link to the server in Fugue Server.app, for scripts, older
# clients and anything else that names the old place.
if [ "$server_in_helper" = true ]; then
    ln -sfn "Fugue Server.app/Contents/MacOS/Fugue Server" "$app_dir/Contents/Helpers/fugue-server"
fi
# Programs run in a terminal are attributed to Fugue for privacy prompts. Under the hardened
# runtime macOS denies them the camera, microphone, Apple Events and personal data unless the app
# is signed with the matching entitlements; the usage strings in Info.plist are not enough.
# Ad-hoc local builds have no hardened runtime and are signed without them.
if [ -n "$sign_extra" ]; then
    # shellcheck disable=SC2086
    codesign --force $sign_extra --entitlements "$repo_dir/Resources/Fugue.entitlements" --sign "$sign_identity" "$app_dir"
else
    codesign --force --sign "$sign_identity" "$app_dir"
fi
codesign --verify --deep --strict "$app_dir"
# Permanent path invariant check (Fugue Server, Fugue Host, and legacy `fugue-server` compat
# symlinks). Future renames must keep old paths as relative symlinks (see scripts/bundle-layout.sh).
verify_bundle_paths "$app_dir" "$executable" "$server_in_helper" "$has_bundled_server"
# Final step: atomically swap the verified staged bundle into `$final_app_dir`.
atomic_replace_bundle "$app_dir" "$final_app_dir"
# The swapped-out bundle stays (renamed, not copied) while any process still runs from it: deleting
# it would cost every terminal of a still-running `Fugue Host` its privacy permissions.
retire_swapped_bundle "$app_stage_root" "$final_app_name"
prune_retired_bundles "$final_app_parent"
if [ -n "${ghostty_sig_to_write:-}" ] && [ -n "${ghostty_sig_file:-}" ]; then
    printf '%s\n' "$ghostty_sig_to_write" > "$ghostty_sig_file"
fi
if [ -n "${sparkle_sig_to_write:-}" ] && [ -n "${sparkle_sig_file:-}" ]; then
    printf '%s\n' "$sparkle_sig_to_write" > "$sparkle_sig_file"
fi
printf 'Built %s\n' "$final_app_dir"
