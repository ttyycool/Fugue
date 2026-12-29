#!/bin/sh
# Automated verification for scripts/bundle-layout.sh (permanent executable paths, compat symlinks,
# codesign --verify --deep --strict with symlinks, atomic zero-gap bundle replacement, rollback
# safety on staged build failure, and DMG `cp -R` symlink preservation).
# Runs strictly in $TMPDIR with lightweight fake bundles (no full compilation, no dist/ writes).
set -eu

repo_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=scripts/bundle-layout.sh
. "$repo_dir/scripts/bundle-layout.sh"

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/fugue-bundle-layout-test.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT

write_plist() {
    _path="$1"
    _exe="$2"
    _id="$3"
    _ver="$4"
    cat > "$_path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>${_exe}</string>
    <key>CFBundleIdentifier</key><string>${_id}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${_ver}</string>
    <key>CFBundleVersion</key><string>${_ver}</string>
</dict>
</plist>
EOF
}

# Builds a pre-7b0b0bd layout bundle (where Fugue Server.app/Contents/MacOS/fugue-server was the binary).
build_legacy_bundle() {
    _dst="$1"
    _ver="$2"
    _helper="$_dst/Contents/Helpers/Fugue Server.app"
    mkdir -p "$_dst/Contents/MacOS" "$_dst/Contents/Helpers" "$_helper/Contents/MacOS"
    cp /usr/bin/true "$_dst/Contents/MacOS/Fugue"
    cp /usr/bin/true "$_helper/Contents/MacOS/fugue-server"
    chmod 755 "$_dst/Contents/MacOS/Fugue" "$_helper/Contents/MacOS/fugue-server"
    write_plist "$_dst/Contents/Info.plist" "Fugue" "local.fugue.bundle-test" "$_ver"
    write_plist "$_helper/Contents/Info.plist" "fugue-server" "local.fugue.bundle-test.server-helper" "$_ver"
    ln -sfn "Fugue Server.app/Contents/MacOS/fugue-server" "$_dst/Contents/Helpers/fugue-server"
    codesign --force --sign - "$_helper" >/dev/null 2>&1
    codesign --force --sign - "$_dst" >/dev/null 2>&1
    codesign --verify --deep --strict "$_dst"
}

# Builds a new split layout bundle using the exact helpers from scripts/bundle-layout.sh.
build_new_bundle() {
    _dst="$1"
    _ver="$2"
    _helper="$_dst/Contents/Helpers/Fugue Server.app"
    mkdir -p "$_dst/Contents/MacOS" "$_dst/Contents/Helpers" "$_helper/Contents/MacOS"
    cp /usr/bin/true "$_dst/Contents/MacOS/Fugue"
    cp /usr/bin/true "$_helper/Contents/MacOS/Fugue Server"
    cp /usr/bin/true "$_helper/Contents/MacOS/Fugue Host"
    chmod 755 "$_dst/Contents/MacOS/Fugue" "$_helper/Contents/MacOS/Fugue Server" "$_helper/Contents/MacOS/Fugue Host"
    write_plist "$_dst/Contents/Info.plist" "Fugue" "local.fugue.bundle-test" "$_ver"
    write_plist "$_helper/Contents/Info.plist" "Fugue Server" "local.fugue.bundle-test.server-helper" "$_ver"
    ensure_server_helper_compat_links "$_helper"
    codesign --force --identifier "local.fugue.bundle-test.server-helper" --sign - "$_helper/Contents/MacOS/Fugue Host" >/dev/null 2>&1
    codesign --force --sign - "$_helper" >/dev/null 2>&1
    ln -sfn "Fugue Server.app/Contents/MacOS/Fugue Server" "$_dst/Contents/Helpers/fugue-server"
    codesign --force --sign - "$_dst" >/dev/null 2>&1
    codesign --verify --deep --strict "$_dst"
    verify_bundle_paths "$_dst" "Fugue" true
}

live_app="$work_dir/Fugue.app"

# 1. Start with a pre-split legacy bundle already in use at `$live_app`.
stage_init=$(mktemp -d "$work_dir/.stage-init.XXXXXX")
build_legacy_bundle "$stage_init/Fugue.app" "1.0"
atomic_replace_bundle "$stage_init/Fugue.app" "$live_app"
rmdir "$stage_init"

# 2. Swap legacy -> new layout AND 25 rapid new -> newer atomic swaps while a concurrent reader
#    continuously checks that the legacy `fugue-server` path and main app executable NEVER vanish.
stop_file="$work_dir/stop-poller"
poller_log="$work_dir/poller.log"
python3 - "$live_app" "$stop_file" >"$poller_log" 2>&1 <<'PY' &
import os, sys

app, stop_file = sys.argv[1], sys.argv[2]
legacy_path = os.path.join(app, "Contents", "Helpers", "Fugue Server.app", "Contents", "MacOS", "fugue-server")
helpers_link = os.path.join(app, "Contents", "Helpers", "fugue-server")
main_exe = os.path.join(app, "Contents", "MacOS", "Fugue")

checks = 0
failures = []
while not os.path.exists(stop_file) or checks < 200:
    checks += 1
    for name, path in [("main", main_exe), ("legacy_macos_fugue_server", legacy_path), ("helpers_fugue_server", helpers_link)]:
        real = os.path.realpath(path)
        if not (os.path.isfile(real) and os.access(real, os.X_OK)):
            failures.append((checks, name, path, real))
            if len(failures) >= 10:
                break
    if len(failures) >= 10:
        break

print(f"checks={checks} failures={len(failures)}")
for f in failures:
    print("FAIL:", f)
sys.exit(1 if failures else 0)
PY
poller_pid=$!

for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
    stage_n=$(mktemp -d "$work_dir/.stage-swap.XXXXXX")
    build_new_bundle "$stage_n/Fugue.app" "2.$i"
    atomic_replace_bundle "$stage_n/Fugue.app" "$live_app"
    rm -rf "$stage_n"
done

touch "$stop_file"
if ! wait "$poller_pid"; then
    cat "$poller_log" >&2
    exit 1
fi
poller_summary=$(cat "$poller_log")
printf 'PASS: zero-gap atomic swap (legacy -> new + 25 swaps; %s)\n' "$poller_summary"

# 3. Verify final swapped bundle passes deep strict codesign + permanent path checks, including
#    that the retired `Fugue Server.app/Contents/MacOS/fugue-server` symlink resolves to
#    `Fugue Server` (not `Fugue Host`).
codesign --verify --deep --strict "$live_app"
verify_bundle_paths "$live_app" "Fugue" true
legacy_link="$live_app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server"
expected_server="$live_app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Server"
python3 - "$legacy_link" "$expected_server" <<'PY'
import os, sys
link_path, expected = sys.argv[1], sys.argv[2]
assert os.path.islink(link_path), f"not a symlink: {link_path}"
assert os.readlink(link_path) == "Fugue Server", f"unexpected target: {os.readlink(link_path)!r}"
assert os.path.realpath(link_path) == os.path.realpath(expected), (
    f"resolved {os.path.realpath(link_path)!r} != {os.path.realpath(expected)!r}"
)
PY
final_ver=$(plutil -extract CFBundleShortVersionString raw "$live_app/Contents/Info.plist")
[ "$final_ver" = "2.25" ] || { printf 'FAIL: expected version 2.25, got %s\n' "$final_ver" >&2; exit 1; }
printf 'PASS: codesign --verify --deep --strict, verify_bundle_paths, and legacy fugue-server -> Fugue Server\n'

# 4. Verify continuous polling across new -> newer swaps sees ALL new permanent paths (`Fugue Host`
#    and `Fugue Server`) without a single miss.
stop_file2="$work_dir/stop-poller2"
poller_log2="$work_dir/poller2.log"
python3 - "$live_app" "$stop_file2" >"$poller_log2" 2>&1 <<'PY' &
import os, sys

app, stop_file = sys.argv[1], sys.argv[2]
macos = os.path.join(app, "Contents", "Helpers", "Fugue Server.app", "Contents", "MacOS")
paths = [
    ("main", os.path.join(app, "Contents", "MacOS", "Fugue")),
    ("server", os.path.join(macos, "Fugue Server")),
    ("host", os.path.join(macos, "Fugue Host")),
    ("legacy", os.path.join(macos, "fugue-server")),
    ("helpers", os.path.join(app, "Contents", "Helpers", "fugue-server")),
]

checks = 0
failures = []
while not os.path.exists(stop_file) or checks < 200:
    checks += 1
    for name, path in paths:
        real = os.path.realpath(path)
        if not (os.path.isfile(real) and os.access(real, os.X_OK)):
            failures.append((checks, name, path, real))
            if len(failures) >= 10:
                break
    if len(failures) >= 10:
        break

print(f"checks={checks} failures={len(failures)}")
for f in failures:
    print("FAIL:", f)
sys.exit(1 if failures else 0)
PY
poller2_pid=$!

for i in 1 2 3 4 5 6 7 8 9 10; do
    stage_n=$(mktemp -d "$work_dir/.stage-swap2.XXXXXX")
    build_new_bundle "$stage_n/Fugue.app" "3.$i"
    atomic_replace_bundle "$stage_n/Fugue.app" "$live_app"
    rm -rf "$stage_n"
done

touch "$stop_file2"
if ! wait "$poller2_pid"; then
    cat "$poller_log2" >&2
    exit 1
fi
printf 'PASS: zero-gap new -> newer swaps for all 5 permanent paths (%s)\n' "$(cat "$poller_log2")"

# 5. Failed staged build must leave the live bundle untouched and valid.
bad_stage=$(mktemp -d "$work_dir/.stage-bad.XXXXXX")
mkdir -p "$bad_stage/Fugue.app/Contents/MacOS"
cp /usr/bin/true "$bad_stage/Fugue.app/Contents/MacOS/Fugue"
if verify_bundle_paths "$bad_stage/Fugue.app" "Fugue" true 2>/dev/null; then
    printf 'FAIL: verify_bundle_paths should have rejected incomplete staged bundle\n' >&2
    exit 1
fi
rm -rf "$bad_stage"
kept_ver=$(plutil -extract CFBundleShortVersionString raw "$live_app/Contents/Info.plist")
[ "$kept_ver" = "3.10" ] || { printf 'FAIL: live bundle mutated after failed stage: %s\n' "$kept_ver" >&2; exit 1; }
codesign --verify --deep --strict "$live_app"
verify_bundle_paths "$live_app" "Fugue" true
printf 'PASS: failed staged build leaves live bundle untouched and valid\n'

# 6. Negative path checks: missing legacy symlink, wrong target (`Fugue Host`), and absolute
#    symlink all fail.
neg_stage=$(mktemp -d "$work_dir/.stage-neg.XXXXXX")
build_new_bundle "$neg_stage/Fugue.app" "9.0"
rm -f "$neg_stage/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server"
if verify_bundle_paths "$neg_stage/Fugue.app" "Fugue" true 2>/dev/null; then
    printf 'FAIL: expected failure when legacy fugue-server symlink is missing\n' >&2
    exit 1
fi
ln -sfn "Fugue Host" "$neg_stage/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server"
if verify_bundle_paths "$neg_stage/Fugue.app" "Fugue" true 2>/dev/null; then
    printf 'FAIL: expected failure when legacy fugue-server points to Fugue Host instead of Fugue Server\n' >&2
    exit 1
fi
ln -sfn "$neg_stage/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Server" \
    "$neg_stage/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/fugue-server"
if verify_bundle_paths "$neg_stage/Fugue.app" "Fugue" true 2>/dev/null; then
    printf 'FAIL: expected failure when legacy fugue-server uses an absolute symlink target\n' >&2
    exit 1
fi
rm -rf "$neg_stage"
printf 'PASS: verify_bundle_paths rejects missing, mispointed, and absolute symlinks\n'

# 7. DMG staging (`cp -R`) preserves relative symlinks and passes deep strict signature verification.
dmg_stage=$(mktemp -d "$work_dir/.dmg-stage.XXXXXX")
cp -R "$live_app" "$dmg_stage/"
verify_bundle_paths "$dmg_stage/Fugue.app" "Fugue" true
codesign --verify --deep --strict "$dmg_stage/Fugue.app"
rm -rf "$dmg_stage"
printf 'PASS: DMG cp -R preserves symlinks and passes codesign --verify --deep --strict\n'

# 8. Interrupt (Ctrl+C / SIGINT) and mid-build failure terminate background jobs before deleting
#    the staging directory, leaving zero `.fugue-build-stage.*` residue and zero live writers.
#    Note: POSIX `&` jobs ignore SIGINT, so we launch the simulated foreground build via Python
#    with SIGINT reset to SIG_DFL (matching an interactive foreground `sh scripts/build.sh`),
#    while its internal `&` jobs inherit SIG_IGN just like real `scripts/build.sh` background jobs.
interrupt_dir="$work_dir/interrupt-case"
mkdir -p "$interrupt_dir"
ready_file="$work_dir/interrupt-ready"
writer_pids_file="$work_dir/interrupt-writer-pids"
python3 - "$repo_dir/scripts/bundle-layout.sh" "$interrupt_dir" "$ready_file" "$writer_pids_file" <<'PY'
import os, signal, subprocess, sys, time

layout_sh, interrupt_dir, ready_file, pids_out = sys.argv[1:5]
script = r'''
    set -eu
    . "$1"
    parent="$2"
    ready="$3"
    pids_out="$4"
    bg_pids=""
    main_bin_pid=""
    cleanup_done=0
    app_stage_root=$(create_build_stage "$parent" "fugue-test-no-match-marker")
    cleanup_build_stage() {
        if [ "$cleanup_done" = 1 ]; then
            return 0
        fi
        cleanup_done=1
        trap "" INT TERM
        terminate_and_wait_pids $bg_pids $main_bin_pid
        rm -rf "$app_stage_root"
    }
    trap cleanup_build_stage EXIT
    trap "cleanup_build_stage; exit 130" INT
    trap "cleanup_build_stage; exit 143" TERM

    (
        sleep 0.4
        mkdir -p "$app_stage_root/Fugue.app/Contents/Applications"
        touch "$app_stage_root/Fugue.app/Contents/Applications/leaked-main"
    ) &
    main_bin_pid=$!

    (
        sleep 0.4
        mkdir -p "$app_stage_root/Fugue.app/Contents/Helpers"
        touch "$app_stage_root/Fugue.app/Contents/Helpers/leaked-bg"
    ) &
    bg_pids="$bg_pids $!"

    printf "%s %s\n" "$main_bin_pid" "$bg_pids" > "$pids_out"
    touch "$ready"
    wait "$main_bin_pid"
'''

def reset_sigint():
    signal.signal(signal.SIGINT, signal.SIG_DFL)

proc = subprocess.Popen(
    ["/bin/sh", "-c", script, "_", layout_sh, interrupt_dir, ready_file, pids_out],
    preexec_fn=reset_sigint,
)
deadline = time.monotonic() + 10.0
while not os.path.exists(ready_file):
    if time.monotonic() >= deadline:
        proc.kill()
        proc.wait()
        sys.stderr.write("FAIL: timed out waiting for interrupt test script\n")
        sys.exit(1)
    time.sleep(0.02)

os.kill(proc.pid, signal.SIGINT)
rc = proc.wait(timeout=8)
if rc != 130:
    sys.stderr.write(f"FAIL: expected exit 130 on SIGINT, got {rc}\n")
    sys.exit(1)
PY
# Wait past the 0.4s background delay to confirm no surviving writer recreates the staging dir.
sleep 0.7
for wp in $(cat "$writer_pids_file"); do
    if kill -0 "$wp" 2>/dev/null; then
        printf 'FAIL: background writer pid %s still alive after SIGINT cleanup\n' "$wp" >&2
        exit 1
    fi
done
leftover=$(find "$interrupt_dir" -maxdepth 1 -name '.fugue-build-stage.*' | head -n1 || true)
[ -z "$leftover" ] || { printf 'FAIL: staging dir left after SIGINT: %s\n' "$leftover" >&2; exit 1; }

# 8b. Mid-build failure (a failing background job under `set -e`) also terminates sibling writers
#     and leaves zero staging directory residue.
fail_dir="$work_dir/fail-case"
mkdir -p "$fail_dir"
fail_pids_file="$work_dir/fail-writer-pids"
fail_rc=0
sh -c '
    set -eu
    . "$1"
    parent="$2"
    pids_out="$3"
    bg_pids=""
    main_bin_pid=""
    cleanup_done=0
    app_stage_root=$(create_build_stage "$parent" "fugue-test-no-match-marker")
    cleanup_build_stage() {
        if [ "$cleanup_done" = 1 ]; then
            return 0
        fi
        cleanup_done=1
        trap "" INT TERM
        terminate_and_wait_pids $bg_pids $main_bin_pid
        rm -rf "$app_stage_root"
    }
    trap cleanup_build_stage EXIT
    trap "cleanup_build_stage; exit 130" INT
    trap "cleanup_build_stage; exit 143" TERM

    (
        sleep 0.1
        exit 1
    ) &
    bg_pids="$bg_pids $!"

    (
        sleep 0.4
        mkdir -p "$app_stage_root/Fugue.app/Contents/Applications"
        touch "$app_stage_root/Fugue.app/Contents/Applications/leaked-on-fail"
    ) &
    bg_pids="$bg_pids $!"

    printf "%s\n" "$bg_pids" > "$pids_out"
    for pid in $bg_pids; do
        wait "$pid"
    done
' _ "$repo_dir/scripts/bundle-layout.sh" "$fail_dir" "$fail_pids_file" || fail_rc=$?
[ "$fail_rc" -ne 0 ] || { printf 'FAIL: expected non-zero exit on failing background job\n' >&2; exit 1; }
sleep 0.7
for wp in $(cat "$fail_pids_file"); do
    if kill -0 "$wp" 2>/dev/null; then
        printf 'FAIL: sibling background writer pid %s still alive after build failure\n' "$wp" >&2
        exit 1
    fi
done
leftover=$(find "$fail_dir" -maxdepth 1 -name '.fugue-build-stage.*' | head -n1 || true)
[ -z "$leftover" ] || { printf 'FAIL: staging dir left after mid-build failure: %s\n' "$leftover" >&2; exit 1; }
printf 'PASS: SIGINT and mid-build failure stop background jobs and leave zero staging residue\n'

# 9. Startup stale-stage pruning removes dead/unowned staging dirs while preserving any stage
#    owned by a live build (or ownerless stages while another build is running).
prune_dir="$work_dir/prune-case"
mkdir -p "$prune_dir"
test_marker="fugue-bundle-layout-active-build-$$"

# Dead-PID stage (reap a short-lived process to get a guaranteed-dead PID).
sh -c 'exit 0' &
dead_pid=$!
wait "$dead_pid"
dead_stage="$prune_dir/.fugue-build-stage.dead01"
mkdir -p "$dead_stage"
printf '%s\n' "$dead_pid" > "$dead_stage/.build.pid"

# Legacy ownerless stage (no `.build.pid`).
legacy_stage="$prune_dir/.fugue-build-stage.legacy"
mkdir -p "$legacy_stage"

# Active stage owned by a live process.
sleep 30 &
active_owner_pid=$!
active_stage="$prune_dir/.fugue-build-stage.active"
mkdir -p "$active_stage"
printf '%s\n' "$active_owner_pid" > "$active_stage/.build.pid"

# Simulate another concurrent build process matching `$test_marker` (sibling of the pruning shell).
python3 -c 'import time; time.sleep(30)' "$test_marker" &
other_build_pid=$!

sh -c 'set -eu; . "$1"; prune_stale_build_stages "$2" "$3"' _ "$repo_dir/scripts/bundle-layout.sh" "$prune_dir" "$test_marker"
[ ! -d "$dead_stage" ] || { printf 'FAIL: dead-PID stage should have been pruned\n' >&2; terminate_and_wait_pids "$active_owner_pid" "$other_build_pid"; exit 1; }
[ -d "$active_stage" ] || { printf 'FAIL: active-PID stage must be preserved\n' >&2; terminate_and_wait_pids "$active_owner_pid" "$other_build_pid"; exit 1; }
[ -d "$legacy_stage" ] || { printf 'FAIL: ownerless stage must be preserved while another build runs\n' >&2; terminate_and_wait_pids "$active_owner_pid" "$other_build_pid"; exit 1; }

# Once no other build is running, `create_build_stage` prunes the ownerless legacy stage too,
# while still keeping the live active-PID stage and recording the caller PID in the new stage.
terminate_and_wait_pids "$other_build_pid"
fresh_info=$(sh -c '
    set -eu
    . "$1"
    s=$(create_build_stage "$2" "$3")
    printf "%s|%s|%s\n" "$$" "$s" "$(cat "$s/.build.pid")"
' _ "$repo_dir/scripts/bundle-layout.sh" "$prune_dir" "$test_marker")
fresh_caller_pid=$(printf '%s' "$fresh_info" | cut -d '|' -f 1)
fresh_stage=$(printf '%s' "$fresh_info" | cut -d '|' -f 2)
fresh_recorded_pid=$(printf '%s' "$fresh_info" | cut -d '|' -f 3)
[ ! -d "$legacy_stage" ] || { printf 'FAIL: ownerless stage should be pruned when no other build runs\n' >&2; terminate_and_wait_pids "$active_owner_pid"; exit 1; }
[ -d "$active_stage" ] || { printf 'FAIL: active-PID stage must still be preserved\n' >&2; terminate_and_wait_pids "$active_owner_pid"; exit 1; }
[ -d "$fresh_stage" ] && [ "$fresh_recorded_pid" = "$fresh_caller_pid" ] || {
    printf 'FAIL: fresh stage missing or wrong .build.pid (%s != %s)\n' "$fresh_recorded_pid" "$fresh_caller_pid" >&2
    terminate_and_wait_pids "$active_owner_pid"
    exit 1
}
terminate_and_wait_pids "$active_owner_pid"
rm -rf "$active_stage" "$fresh_stage"
printf 'PASS: prune_stale_build_stages / create_build_stage respect active builds and clear stale stages\n'

# 10. An ad-hoc build never silently replaces a certificate-signed bundle (`build.sh` calls
#     `refuse_adhoc_over_signed_bundle` when no signing identity is set). `codesign` is stubbed so
#     no certificate is needed.
signed_app="$work_dir/signed-case/Fugue.app"
mkdir -p "$signed_app/Contents/MacOS"
codesign() { printf 'Executable=%s\nIdentifier=local.fugue.bundle-test\nAuthority=Test Local Signing\nAuthority=Test Root\n' "$2" >&2; }
if refuse_adhoc_over_signed_bundle "$signed_app" 2>"$work_dir/refuse.err"; then
    printf 'FAIL: an ad-hoc build must refuse to replace a certificate-signed bundle\n' >&2
    exit 1
fi
grep -q 'FUGUE_LOCAL_SIGN_IDENTITY="Test Local Signing"' "$work_dir/refuse.err" || {
    printf 'FAIL: the refusal must name the certificate to set:\n%s\n' "$(cat "$work_dir/refuse.err")" >&2
    exit 1
}
( FUGUE_ALLOW_ADHOC_SIGN=1; export FUGUE_ALLOW_ADHOC_SIGN; refuse_adhoc_over_signed_bundle "$signed_app" 2>"$work_dir/allow.err" ) || {
    printf 'FAIL: FUGUE_ALLOW_ADHOC_SIGN=1 must allow the ad-hoc replacement\n' >&2
    exit 1
}
grep -q '^warning: ' "$work_dir/allow.err" || { printf 'FAIL: the allowed ad-hoc replacement must warn\n' >&2; exit 1; }
codesign() { printf 'Executable=%s\nIdentifier=local.fugue.bundle-test\nSignature=adhoc\n' "$2" >&2; }
refuse_adhoc_over_signed_bundle "$signed_app" || { printf 'FAIL: ad-hoc over ad-hoc must be allowed\n' >&2; exit 1; }
unset -f codesign
refuse_adhoc_over_signed_bundle "$work_dir/missing-case/Fugue.app" || { printf 'FAIL: a first build (no bundle yet) must be allowed\n' >&2; exit 1; }
refuse_adhoc_over_signed_bundle "$live_app" || { printf 'FAIL: replacing a real ad-hoc bundle must be allowed\n' >&2; exit 1; }
printf 'PASS: ad-hoc builds refuse to replace certificate-signed bundles unless FUGUE_ALLOW_ADHOC_SIGN=1\n'

# 11. The bundle a build swaps out is kept (renamed into `.fugue-retired.*`) while a process still
#     runs from it, and pruned only once none does; nothing else in the directory is touched.
#     A still-running `Fugue Host` whose executable was deleted makes macOS refuse the privacy
#     requests of all its terminals.
retire_dir="$work_dir/retire-case"
mkdir -p "$retire_dir/.unrelated"
make_host_bundle() {
    _host="$1/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Host"
    mkdir -p "$(dirname "$_host")"
    cp /bin/sleep "$_host"
    codesign --force --sign - "$_host" >/dev/null 2>&1
}
make_host_bundle "$retire_dir/Fugue.app"
"$retire_dir/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Host" 300 &
old_host_pid=$!
retire_stage=$(create_build_stage "$retire_dir")
make_host_bundle "$retire_stage/Fugue.app"
atomic_replace_bundle "$retire_stage/Fugue.app" "$retire_dir/Fugue.app"
retire_swapped_bundle "$retire_stage" "Fugue.app"
[ ! -e "$retire_stage" ] || { printf 'FAIL: the stage must be gone after retiring\n' >&2; kill "$old_host_pid"; exit 1; }
set -- "$retire_dir"/.fugue-retired.*
retired="$1"
[ -d "$retired/Fugue.app" ] || { printf 'FAIL: the swapped-out bundle must be kept in .fugue-retired.*\n' >&2; kill "$old_host_pid"; exit 1; }
[ ! -e "$retired/.build.pid" ] || { printf 'FAIL: a retired bundle must not keep the build owner marker\n' >&2; kill "$old_host_pid"; exit 1; }
running_exe=$(python3 -c 'import ctypes,os,sys; b=ctypes.create_string_buffer(4096); ctypes.CDLL("/usr/lib/libSystem.B.dylib").proc_pidpath(int(sys.argv[1]),b,4096); print(os.fsdecode(b.value))' "$old_host_pid")
case "$running_exe" in
    "$(cd "$retired" && pwd -P)"/Fugue.app/*) ;;
    *) printf 'FAIL: the running old host must resolve into the retired bundle, got %s\n' "$running_exe" >&2; kill "$old_host_pid"; exit 1 ;;
esac
prune_retired_bundles "$retire_dir"
[ -d "$retired/Fugue.app" ] || { printf 'FAIL: a retired bundle a process still runs from must not be pruned\n' >&2; kill "$old_host_pid"; exit 1; }
kill "$old_host_pid"
wait "$old_host_pid" 2>/dev/null || true
prune_retired_bundles "$retire_dir"
[ ! -e "$retired" ] || { printf 'FAIL: an unused retired bundle must be pruned\n' >&2; exit 1; }
[ -d "$retire_dir/Fugue.app" ] && [ -d "$retire_dir/.unrelated" ] || { printf 'FAIL: pruning touched more than .fugue-retired.*\n' >&2; exit 1; }
# A first build has nothing to retire: the empty stage just goes.
first_stage=$(create_build_stage "$work_dir/first-case")
mkdir -p "$first_stage/Fugue.app"
atomic_replace_bundle "$first_stage/Fugue.app" "$work_dir/first-case/Fugue.app"
retire_swapped_bundle "$first_stage" "Fugue.app"
[ ! -e "$first_stage" ] && [ -z "$(find "$work_dir/first-case" -maxdepth 1 -name '.fugue-retired.*')" ] || {
    printf 'FAIL: a first build must leave neither a stage nor a retired dir\n' >&2; exit 1; }
# build.sh keeps the swapped-out bundle right after the swap and prunes before staging.
awk '/^atomic_replace_bundle /{swap=NR} /^retire_swapped_bundle /{retire=NR} END{exit !(swap && retire == swap + 3)}' "$repo_dir/scripts/build.sh" || {
    printf 'FAIL: build.sh must retire the swapped-out bundle right after atomic_replace_bundle\n' >&2; exit 1; }
grep -q '^prune_retired_bundles "\$final_app_parent"$' "$repo_dir/scripts/build.sh" || {
    printf 'FAIL: build.sh must prune retired bundles\n' >&2; exit 1; }
# A file or link that sorts first does not stop the directories after it from being pruned.
mkdir -p "$retire_dir/mixed/.fugue-retired.zzz/Fugue.app" "$retire_dir/mixed/elsewhere"
: > "$retire_dir/mixed/.fugue-retired.000file"
ln -s ../elsewhere "$retire_dir/mixed/.fugue-retired.001link"
prune_retired_bundles "$retire_dir/mixed"
[ ! -e "$retire_dir/mixed/.fugue-retired.zzz" ] || { printf 'FAIL: a retired dir after a plain file must be pruned\n' >&2; exit 1; }
[ -f "$retire_dir/mixed/.fugue-retired.000file" ] && [ -L "$retire_dir/mixed/.fugue-retired.001link" ] && [ -d "$retire_dir/mixed/elsewhere" ] || {
    printf 'FAIL: pruning touched a file, a link or what a link points to\n' >&2; exit 1; }
# A hard-link copy (what the app takes before Sparkle swaps the bundle) is in use while a process
# runs the same file, even named by its original path.
make_host_bundle "$retire_dir/linked/Fugue.app"
"$retire_dir/linked/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Host" 300 &
linked_host_pid=$!
mkdir -p "$retire_dir/linked/.fugue-retired.copy/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS"
ln "$retire_dir/linked/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Host" \
   "$retire_dir/linked/.fugue-retired.copy/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Host"
stat "$retire_dir/linked/Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Host" >/dev/null
prune_retired_bundles "$retire_dir/linked"
[ -d "$retire_dir/linked/.fugue-retired.copy" ] || { printf 'FAIL: a hard-link copy of a running file must not be pruned\n' >&2; kill "$linked_host_pid"; exit 1; }
kill "$linked_host_pid"
wait "$linked_host_pid" 2>/dev/null || true
prune_retired_bundles "$retire_dir/linked"
[ ! -e "$retire_dir/linked/.fugue-retired.copy" ] || { printf 'FAIL: an unused hard-link copy must be pruned\n' >&2; exit 1; }
printf 'PASS: swapped-out bundles are kept while a process runs from them and pruned afterwards\n'
