#!/bin/sh
set -eu
# Cross-platform build driver for `libghostty-vt` + `fugue-server` (and the `fugue` CLI).
# Supported targets:
#   macos-arm64 | macos-x86_64 | macos-universal
#   linux-x86_64 | linux-arm64
#   windows-x86_64 | windows-arm64
# Pass `--vt-only` to build/verify only `libghostty-vt` for the target.

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
target="${1:-macos-arm64}"
vt_only="${2:-}"

zig_bin="${ZIG_BIN:-}"
if [ -z "$zig_bin" ]; then
    for cand in \
        "$repo_dir/.cache/zig-aarch64-macos-0.17.0/zig" \
        "$(command -v zig 2>/dev/null || true)"; do
        if [ -n "$cand" ] && [ -x "$cand" ]; then
            zig_bin="$cand"
            break
        fi
    done
fi
if [ -z "$zig_bin" ]; then
    printf 'Zig 0.17.0 not found; run scripts/build-ghostty.sh first.\n' >&2
    exit 1
fi

ghostty_src=""
for cand in "$repo_dir/.cache/ghostty"; do
    if [ -d "$cand/.git" ]; then
        ghostty_src="$cand"
        break
    fi
done
if [ -z "$ghostty_src" ]; then
    printf 'Ghostty checkout not found; run scripts/build-ghostty.sh first.\n' >&2
    exit 1
fi

build_one() {
    name="$1"
    zig_target="$2"
    rust_target="$3"
    static_vt="$4"

    vt_out="$repo_dir/.cache/ghostty-vt-$name"
    printf '==> [%s] Building libghostty-vt (%s)\n' "$name" "$zig_target"
    (cd "$ghostty_src" && "$zig_bin" build -Demit-lib-vt=true -Demit-xcframework=false -Dtarget="$zig_target" -Doptimize=ReleaseFast --prefix "$vt_out")

    if [ "$vt_only" = "--vt-only" ]; then
        printf '==> [%s] libghostty-vt built at %s\n' "$name" "$vt_out"
        return 0
    fi

    if [ "$vt_only" = "--shim-check" ]; then
        printf '==> [%s] Verifying C shim cross-compile via zig cc (%s)\n' "$name" "$zig_target"
        shim_obj=$(mktemp "${TMPDIR:-/tmp}/fugue_vt_shim_${name}.XXXXXX.o")
        "$zig_bin" cc -target "$zig_target" -std=c11 -Wall -Wextra -Werror \
            -I"$repo_dir/server/crates/fugue-vt/c_shim" \
            -I"$vt_out/include" \
            -c "$repo_dir/server/crates/fugue-vt/c_shim/fugue_vt_shim.c" \
            -o "$shim_obj"
        file "$shim_obj"
        rm -f "$shim_obj"
        printf '==> [%s] C shim verified clean for %s\n' "$name" "$zig_target"
        return 0
    fi

    printf '==> [%s] Building fugue-server (%s)\n' "$name" "$rust_target"
    host_triple=$(rustc -vV | awk '/host:/ { print $2 }')
    mkdir -p "$repo_dir/dist/server/$name"
    ext=""
    case "$name" in
        windows-*)
            ext=".exe"
            ;;
    esac
    if [ "$rust_target" = "$host_triple" ]; then
        (cd "$repo_dir/server" && FUGUE_GHOSTTY_VT_DIR="$vt_out" FUGUE_GHOSTTY_STATIC="$static_vt" cargo build --release --bin fugue-server --bin fugue)
        bin_path="$repo_dir/server/target/release/fugue-server$ext"
    else
        if command -v rustup >/dev/null 2>&1; then
            rustup target add "$rust_target" >/dev/null 2>&1 || true
        fi
        shim_dir=$(mktemp -d)
        cc_wrapper="$shim_dir/zig-cc-target"
        ar_wrapper="$shim_dir/zig-ar-target"
        cat > "$cc_wrapper" <<EOF
#!/bin/sh
# Strip --target=... and -target <arg> injected by cc-rs so Zig uses its own -target $zig_target.
# On windows-gnu, also strip rustc's GNU ld flags that break Zig's mingw-w64 driver (-Wl,-Bdynamic,
# -nodefaultlibs, -l:libpthread.a, and raw CRT libs that Zig provides automatically).
orig_count=\$#
skip_next=0
is_win_gnu=0
case "$zig_target" in *-windows-gnu) is_win_gnu=1 ;; esac
i=0
while [ "\$i" -lt "\$orig_count" ]; do
    arg="\$1"
    shift
    i=\$((i + 1))
    if [ "\$skip_next" = "1" ]; then
        skip_next=0
        continue
    fi
    case "\$arg" in
        --target=*) continue ;;
        -target|--target) skip_next=1; continue ;;
    esac
    if [ "\$is_win_gnu" = "1" ]; then
        case "\$arg" in
            -lgcc_eh)
                set -- "\$@" "-lunwind"
                continue
                ;;
            -Wl,-Bdynamic|-Wl,-Bstatic|-nodefaultlibs|-l:libpthread.a|-lmsvcrt|-lmingwex|-lmingw32|-lgcc|-fno-use-linker-plugin)
                continue
                ;;
        esac
    fi
    set -- "\$@" "\$arg"
done
exec "$zig_bin" cc -target $zig_target "\$@"
EOF
        cat > "$ar_wrapper" <<EOF
#!/bin/sh
exec "$zig_bin" ar "\$@"
EOF
        cat > "$shim_dir/x86_64-w64-mingw32-dlltool" <<EOF
#!/bin/sh
exec "$zig_bin" dlltool "\$@"
EOF
        cat > "$shim_dir/aarch64-w64-mingw32-dlltool" <<EOF
#!/bin/sh
exec "$zig_bin" dlltool "\$@"
EOF
        chmod +x "$cc_wrapper" "$ar_wrapper" "$shim_dir/x86_64-w64-mingw32-dlltool" "$shim_dir/aarch64-w64-mingw32-dlltool"
        env_var=$(printf '%s' "$rust_target" | tr 'a-z-' 'A-Z_')
        # A rustc without this target's std (Homebrew's has only the host's) cannot cross-compile:
        # use the repo's cached toolchain when it has the target (`.cache/rust-toolchain-<ver>`,
        # std from static.rust-lang.org/dist/rust-std-<ver>-<target>.tar.xz copied into its
        # lib/rustlib). RUSTC set by the caller wins.
        rustc_bin="${RUSTC:-}"
        if [ -z "$rustc_bin" ] && [ ! -d "$(rustc --print sysroot)/lib/rustlib/$rust_target" ]; then
            for cand in "$repo_dir"/.cache/rust-toolchain-*/bin/rustc; do
                if [ -x "$cand" ] && [ -d "$(dirname "$(dirname "$cand")")/lib/rustlib/$rust_target" ]; then
                    rustc_bin="$cand"
                    break
                fi
            done
        fi
        # musl: Zig's cc brings the C runtime's start files; Rust's own copies collide with them
        # ("duplicate symbol: _start").
        target_rustflags=""
        case "$rust_target" in *-linux-musl) target_rustflags="-C link-self-contained=no" ;; esac
        cc_var=$(printf 'CC_%s' "$rust_target" | tr '-' '_')
        ar_var=$(printf 'AR_%s' "$rust_target" | tr '-' '_')
        (cd "$repo_dir/server" && \
            env \
                "PATH=$shim_dir:$PATH" \
                "FUGUE_ZIG_BIN=$zig_bin" \
                "FUGUE_GHOSTTY_VT_DIR=$vt_out" \
                "FUGUE_GHOSTTY_STATIC=$static_vt" \
                "$cc_var=$cc_wrapper" \
                "$ar_var=$ar_wrapper" \
                "CARGO_TARGET_${env_var}_LINKER=$cc_wrapper" \
                ${rustc_bin:+"RUSTC=$rustc_bin"} \
                ${target_rustflags:+"CARGO_TARGET_${env_var}_RUSTFLAGS=$target_rustflags"} \
                cargo build --release --target "$rust_target" --bin fugue-server --bin fugue)
        rm -rf "$shim_dir"
        bin_path="$repo_dir/server/target/$rust_target/release/fugue-server$ext"
    fi
    cp -f "$bin_path" "$repo_dir/dist/server/$name/"
    # The `fugue` CLI (server/crates/fugue-cli) beside the server: its terminals find it there.
    cp -f "$(dirname "$bin_path")/fugue$ext" "$repo_dir/dist/server/$name/"
    if [ -f "$vt_out/lib/libghostty-vt.0.1.0.dylib" ]; then
        cp -f "$vt_out/lib/libghostty-vt.0.1.0.dylib" "$repo_dir/dist/server/$name/libghostty-vt.dylib"
    elif [ "$static_vt" = "0" ] && [ -f "$vt_out/lib/libghostty-vt.so.0.1.0" ]; then
        mkdir -p "$repo_dir/dist/server/$name/lib"
        cp -f "$vt_out/lib/libghostty-vt.so.0.1.0" "$repo_dir/dist/server/$name/lib/libghostty-vt.so.0"
    elif [ "$static_vt" = "0" ] && [ -f "$vt_out/bin/ghostty-vt.dll" ]; then
        cp -f "$vt_out/bin/ghostty-vt.dll" "$repo_dir/dist/server/$name/"
    fi
    printf '==> [%s] Packaged in dist/server/%s\n' "$name" "$name"
}

case "$target" in
    macos-arm64)
        build_one macos-arm64 aarch64-macos aarch64-apple-darwin 0
        ;;
    macos-x86_64)
        build_one macos-x86_64 x86_64-macos x86_64-apple-darwin 0
        ;;
    macos-universal)
        build_one macos-arm64 aarch64-macos aarch64-apple-darwin 0
        build_one macos-x86_64 x86_64-macos x86_64-apple-darwin 0
        mkdir -p "$repo_dir/dist/server/macos-universal"
        lipo -create \
            "$repo_dir/.cache/ghostty-vt-macos-arm64/lib/libghostty-vt.0.1.0.dylib" \
            "$repo_dir/.cache/ghostty-vt-macos-x86_64/lib/libghostty-vt.0.1.0.dylib" \
            -output "$repo_dir/dist/server/macos-universal/libghostty-vt.dylib"
        if [ "$vt_only" != "--vt-only" ]; then
            lipo -create \
                "$repo_dir/dist/server/macos-arm64/fugue-server" \
                "$repo_dir/dist/server/macos-x86_64/fugue-server" \
                -output "$repo_dir/dist/server/macos-universal/fugue-server"
        fi
        printf '==> Universal macOS artifacts ready in dist/server/macos-universal\n'
        ;;
    linux-x86_64)
        build_one linux-x86_64 x86_64-linux-musl x86_64-unknown-linux-musl 1
        ;;
    linux-arm64)
        build_one linux-arm64 aarch64-linux-musl aarch64-unknown-linux-musl 1
        ;;
    windows-x86_64)
        build_one windows-x86_64 x86_64-windows-gnu x86_64-pc-windows-gnu 1
        ;;
    windows-arm64)
        build_one windows-arm64 aarch64-windows-gnu aarch64-pc-windows-gnullvm 1
        ;;
    *)
        printf 'Unsupported target: %s\n' "$target" >&2
        exit 2
        ;;
esac
