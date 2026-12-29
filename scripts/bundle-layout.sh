#!/bin/sh
# Shared bundle layout, permanent-path verification, and atomic replacement helpers
# sourced by scripts/build.sh, scripts/make-dmg.sh, and scripts/test-bundle-layout.sh.
#
# PERMANENT EXECUTABLE PATH INVARIANT (macOS TCC attribution across updates):
# macOS `tccd` snapshots a PTY holder's `(fsid/fileid, binary_path)` when a terminal starts.
# When Fugue updates and replaces the bundle on disk, surviving terminals outlive the old binary
# inode (`openbyid_np` -> ENOENT) and `tccd` falls back to `realpath(binary_path)` to attribute
# privacy checks to the enclosing `Fugue.app`. If a previously shipped executable path disappears
# (even briefly during an in-place rebuild), surviving terminals lose Fugue's TCC attribution and
# prompt per child binary.
#
# Rules for all future changes and renames:
#   1. NEVER delete a previously shipped executable path under
#      `Contents/Helpers/Fugue Server.app/Contents/MacOS/` or `Contents/Helpers/`.
#      If an executable is ever renamed again, keep a relative symlink from the retired name
#      to the current host/server executable inside the bundle BEFORE signing.
#   2. Always assemble, sign, and verify the new `.app` bundle in a sibling staging directory on
#      the same volume, then swap it into place atomically (`atomic_replace_bundle`).

# Ensures legacy compatibility symlinks exist inside `Fugue Server.app/Contents/MacOS` BEFORE
# `codesign` seals `Fugue Server.app`, so `_CodeSignature/CodeResources` records them cleanly.
ensure_server_helper_compat_links() {
    _helper_app="$1"
    _macos="$_helper_app/Contents/MacOS"
    if [ ! -f "$_macos/Fugue Server" ]; then
        printf 'error: missing %s before creating legacy compat link\n' "$_macos/Fugue Server" >&2
        return 1
    fi
    # Retired pre-split server/holder name (`fugue-server` prior to the `Fugue Server` /
    # `Fugue Host` split): point to `Fugue Server` (which shares the helper signing identity and
    # still handles `pty-holder` as well as normal server startup), so pre-split servers relaunch
    # into the new server cleanly and surviving terminals keep TCC attribution inside `Fugue.app`.
    ln -sfn "Fugue Server" "$_macos/fugue-server"
}

# Verifies that all permanent executable paths and compatibility symlinks exist inside `<app_dir>`
# and resolve to valid executables within the bundle.
# Usage: verify_bundle_paths <app_dir> <executable> <server_in_helper:true|false> [expect_standalone_server:true|false]
verify_bundle_paths() {
    _app="$1"
    _exe="$2"
    _in_helper="${3:-false}"
    _standalone="${4:-false}"

    if [ ! -x "$_app/Contents/MacOS/$_exe" ]; then
        printf 'error: bundle verification failed: missing executable %s\n' "$_app/Contents/MacOS/$_exe" >&2
        return 1
    fi

    if [ "$_in_helper" = true ]; then
        python3 - "$_app" <<'PY'
import os, sys

app = sys.argv[1]
helper_macos = os.path.join(app, "Contents", "Helpers", "Fugue Server.app", "Contents", "MacOS")
server_bin = os.path.join(helper_macos, "Fugue Server")
host_bin = os.path.join(helper_macos, "Fugue Host")
legacy_server_link = os.path.join(helper_macos, "fugue-server")
helpers_link = os.path.join(app, "Contents", "Helpers", "fugue-server")

def fail(msg):
    sys.stderr.write(f"error: bundle path verification failed: {msg}\n")
    sys.exit(1)

for label, path in [("Fugue Server", server_bin), ("Fugue Host", host_bin)]:
    if not os.path.isfile(path) or not os.access(path, os.X_OK):
        fail(f"missing executable {label} at {path}")
    if os.path.islink(path):
        fail(f"{label} must be a regular executable, not a symlink: {path}")

for label, link_path, expected_target in [
    ("Fugue Server.app/Contents/MacOS/fugue-server", legacy_server_link, server_bin),
    ("Contents/Helpers/fugue-server", helpers_link, server_bin),
]:
    if not os.path.islink(link_path):
        fail(f"{label} must be a symlink at {link_path}")
    raw = os.readlink(link_path)
    if os.path.isabs(raw):
        fail(f"{label} symlink target must be relative, got {raw!r}")
    resolved = os.path.realpath(link_path)
    expected = os.path.realpath(expected_target)
    if resolved != expected:
        fail(f"{label} resolves to {resolved!r}, expected {expected!r}")
    if not os.path.isfile(resolved) or not os.access(resolved, os.X_OK):
        fail(f"{label} resolved target is not executable: {resolved}")
PY
    elif [ "$_standalone" = true ]; then
        if [ ! -x "$_app/Contents/Helpers/fugue-server" ]; then
            printf 'error: bundle verification failed: missing standalone server %s\n' "$_app/Contents/Helpers/fugue-server" >&2
            return 1
        fi
    fi
}

# Prints the leaf certificate `<app>` is signed with; nothing for an ad-hoc, unsigned or missing one.
bundle_signing_authority() {
    [ -d "$1" ] || return 0
    codesign -dvv "$1" 2>&1 | sed -n 's/^Authority=//p' | head -n 1
}

# Refuses to replace a certificate-signed `<existing_app>` with an ad-hoc signed build. To macOS an
# ad-hoc signature is a different app: the privacy permissions granted to the signed one (Full Disk
# Access, folders, Accessibility, Screen Recording) no longer match, including for the terminals
# that are already open. `FUGUE_ALLOW_ADHOC_SIGN=1` replaces it anyway, with a warning.
# Usage: refuse_adhoc_over_signed_bundle <existing_app>
refuse_adhoc_over_signed_bundle() {
    _authority=$(bundle_signing_authority "$1")
    [ -n "$_authority" ] || return 0
    if [ "${FUGUE_ALLOW_ADHOC_SIGN:-}" = 1 ]; then
        printf 'warning: replacing %s, signed with "%s", by an ad-hoc signed build (FUGUE_ALLOW_ADHOC_SIGN=1): macOS will treat it as a different app and drop its privacy permissions\n' "$1" "$_authority" >&2
        return 0
    fi
    printf '%s\n' \
        "error: $1 is signed with the certificate \"$_authority\", but FUGUE_LOCAL_SIGN_IDENTITY is not set, so this build would be signed ad-hoc." \
        "To macOS an ad-hoc signature is a different app: it would lose its privacy permissions (Full Disk Access, folders, Accessibility, Screen Recording), also in terminals that are already open." \
        "Build with FUGUE_LOCAL_SIGN_IDENTITY=\"$_authority\", or set FUGUE_ALLOW_ADHOC_SIGN=1 to replace it with an ad-hoc build anyway." >&2
    return 1
}

# Atomically replaces `<target_app>` with the fully assembled, signed, and verified `<stage_app>`.
# - When `<target_app>` does not exist yet: single `mv` (`rename(2)`).
# - When `<target_app>` already exists: single macOS `renamex_np(stage, target, RENAME_SWAP)`
#   kernel syscall so there is zero gap where `<target_app>` or any path inside it is missing.
#   After a successful swap, `<stage_app>` holds the previous bundle for caller cleanup; on any
#   error before or during swap, `<target_app>` remains completely intact.
atomic_replace_bundle() {
    _stage="$1"
    _target="$2"

    if [ ! -d "$_stage" ]; then
        printf 'error: atomic_replace_bundle: staged bundle missing: %s\n' "$_stage" >&2
        return 1
    fi
    mkdir -p "$(dirname "$_target")"

    if [ ! -e "$_target" ] && [ ! -L "$_target" ]; then
        mv "$_stage" "$_target"
        return 0
    fi

    python3 - "$_stage" "$_target" <<'PY'
import ctypes, os, sys

stage, target = sys.argv[1], sys.argv[2]
RENAME_SWAP = 0x00000002

libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
libc.renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
libc.renamex_np.restype = ctypes.c_int

rc = libc.renamex_np(os.fsencode(stage), os.fsencode(target), RENAME_SWAP)
if rc != 0:
    err = ctypes.get_errno()
    sys.stderr.write(
        f"error: atomic bundle swap (renamex_np RENAME_SWAP) failed for {target!r}: "
        f"[errno {err}] {os.strerror(err)}\n"
    )
    sys.exit(1)
PY
}

# RETIRED BUNDLES (macOS TCC attribution while old processes still run):
# A process started from the previous bundle (the app, `Fugue Server`, and above all `Fugue Host`,
# the responsible process of every terminal) keeps running after the swap. While it is alive,
# `tccd` attributes its terminals' privacy requests by asking the kernel for its executable path,
# which follows the old files wherever they move. If they are deleted that path cannot be built
# and every request from those terminals is refused ("failed to construct a process for the
# responsible audit token"), and the kernel sandbox caches the refusal for that responsible
# identity, so it outlives even the server update. The swapped-out bundle is therefore kept in
# `<parent>/.fugue-retired.*/<Name>.app` (a rename, nothing is copied) and only deleted once no
# running process has its executable inside it. After that, terminals whose responsible process
# exited are attributed through the executable path recorded when they started, which the new
# bundle provides again.

# Moves the bundle that `atomic_replace_bundle` swapped out (now `<stage_root>/<name>.app`) to a
# sibling `.fugue-retired.*` directory instead of deleting it. A stage without a swapped-out bundle
# (first build) is removed. Never fails the build: if the rename fails, the old bundle is deleted
# as before, with a warning.
# Usage: retire_swapped_bundle <stage_root> <name.app>
retire_swapped_bundle() {
    _stage_root="$1"
    _name="$2"
    [ -d "$_stage_root" ] || return 0
    if [ ! -d "$_stage_root/$_name" ]; then
        rm -rf "$_stage_root"
        return 0
    fi
    rm -f "$_stage_root/.build.pid"
    _parent=$(dirname "$_stage_root")
    _suffix=${_stage_root##*.fugue-build-stage.}
    if ! mv "$_stage_root" "$_parent/.fugue-retired.$_suffix" 2>/dev/null; then
        printf 'warning: could not keep the previous bundle for programs still running from it; deleting it\n' >&2
        rm -rf "$_stage_root"
    fi
}

# Prints the `.fugue-retired.*` directories under `<parent_dir>` that some running process still
# has its executable in (by the kernel's current path of each process's executable).
retired_bundles_in_use() {
    python3 - "$1" <<'PY'
import ctypes, glob, os, sys

parent = sys.argv[1]
retired = [os.path.realpath(p) + os.sep for p in glob.glob(os.path.join(parent, ".fugue-retired.*")) if os.path.isdir(p)]
if not retired:
    sys.exit(0)
lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
count = lib.proc_listallpids(None, 0)
if count <= 0:
    # Cannot tell: report every one as in use so nothing is deleted.
    print("\n".join(retired))
    sys.exit(0)
pids = (ctypes.c_int * (count * 2))()
count = lib.proc_listallpids(pids, ctypes.sizeof(pids))
used = set()
files = set()
path = ctypes.create_string_buffer(4096)
for pid in pids[:max(count, 0)]:
    if lib.proc_pidpath(pid, path, len(path)) <= 0:
        continue
    exe = os.fsdecode(path.value)
    for r in retired:
        if exe.startswith(r):
            used.add(r)
    try:
        st = os.stat(exe)
        files.add((st.st_dev, st.st_ino))
    except OSError:
        pass
# By file too: a hard-link copy taken before an updater swaps the bundle holds the running files
# while the kernel may still name them by their original path.
for r in retired:
    if r in used:
        continue
    for root, _dirs, names in os.walk(r):
        if any((st.st_dev, st.st_ino) in files for st in (os.lstat(os.path.join(root, n)) for n in names)):
            used.add(r)
            break
print("\n".join(sorted(used)))
PY
}

# Deletes the `.fugue-retired.*` directories under `<parent_dir>` that no running process has its
# executable in. Only directories with that prefix are touched; when the check cannot run, nothing
# is deleted.
prune_retired_bundles() {
    _parent="$1"
    [ -d "$_parent" ] || return 0
    set -- "$_parent"/.fugue-retired.*
    [ -e "$1" ] || [ -L "$1" ] || return 0
    _in_use=$(retired_bundles_in_use "$_parent") || return 0
    for _retired in "$@"; do
        [ -d "$_retired" ] && [ ! -L "$_retired" ] || continue
        _real=$(cd "$_retired" 2>/dev/null && pwd -P) || continue
        if printf '%s\n' "$_in_use" | grep -Fxq "$_real/"; then
            continue
        fi
        rm -rf "$_retired"
    done
}

# Returns 0 if another live process matching `<marker>` (outside `$$`'s own ancestor/descendant
# chain) is running, 1 otherwise.
other_build_process_running() {
    _marker="${1:-scripts/build.sh}"
    python3 - "$$" "$_marker" <<'PY'
import subprocess, sys

self_pid = int(sys.argv[1])
marker = sys.argv[2]
out = subprocess.check_output(["/bin/ps", "-axo", "pid=,ppid=,stat=,command="], text=True)

ppid_of = {}
children_of = {}
entries = []
for line in out.splitlines():
    parts = line.strip().split(None, 3)
    if len(parts) < 4:
        continue
    pid, ppid, stat, cmd = int(parts[0]), int(parts[1]), parts[2], parts[3]
    if stat.startswith("Z"):
        continue
    ppid_of[pid] = ppid
    children_of.setdefault(ppid, []).append(pid)
    entries.append((pid, cmd))

# Exclude this shell, its ancestors (e.g. `sh -c "sh scripts/build.sh"`), and its descendants
# (e.g. command substitution subshells and this python helper).
excluded = {self_pid}
cur = self_pid
while cur in ppid_of:
    parent = ppid_of[cur]
    if parent <= 1 or parent in excluded:
        break
    excluded.add(parent)
    cur = parent
queue = [self_pid]
while queue:
    node = queue.pop(0)
    for child in children_of.get(node, []):
        if child not in excluded:
            excluded.add(child)
            queue.append(child)

for pid, cmd in entries:
    if pid in excluded:
        continue
    if marker in cmd:
        sys.exit(0)
sys.exit(1)
PY
}

# Removes stale `.fugue-build-stage.*` directories under `<parent_dir>` that are not owned by any
# live build process:
# - stages whose `.build.pid` is alive are always preserved;
# - stages whose `.build.pid` is dead are removed;
# - ownerless stages (no valid `.build.pid`) are removed only when no other build matching
#   `<marker>` (default: `scripts/build.sh`) is running.
prune_stale_build_stages() {
    _parent="$1"
    _marker="${2:-scripts/build.sh}"
    [ -d "$_parent" ] || return 0

    _other_running=false
    if other_build_process_running "$_marker"; then
        _other_running=true
    fi

    for _stage in "$_parent"/.fugue-build-stage.*; do
        [ -d "$_stage" ] || continue
        if [ -f "$_stage/.build.pid" ]; then
            _owner=$(cat "$_stage/.build.pid" 2>/dev/null || true)
            case "$_owner" in
                ""|*[!0-9]*)
                    if [ "$_other_running" = false ]; then
                        rm -rf "$_stage"
                    fi
                    ;;
                *)
                    if [ "$_owner" = "$$" ] || kill -0 "$_owner" 2>/dev/null; then
                        continue
                    fi
                    rm -rf "$_stage"
                    ;;
            esac
        elif [ "$_other_running" = false ]; then
            rm -rf "$_stage"
        fi
    done
}

# Prunes stale build stages under `<parent_dir>`, creates a fresh `.fugue-build-stage.XXXXXX`,
# writes `$$` into `.build.pid` (outside the staged `.app` bundle), and prints the stage path.
create_build_stage() {
    _parent="$1"
    _marker="${2:-scripts/build.sh}"
    mkdir -p "$_parent"
    prune_stale_build_stages "$_parent" "$_marker"
    _stage=$(mktemp -d "$_parent/.fugue-build-stage.XXXXXX")
    printf '%s\n' "$$" > "$_stage/.build.pid"
    printf '%s\n' "$_stage"
}

# Terminates each given PID and its entire descendant tree (SIGTERM, escalating to SIGKILL after a
# short grace period) and waits for all direct children to be reaped, so no background job can
# write into or recreate a staging directory after cleanup begins.
terminate_and_wait_pids() {
    [ "$#" -gt 0 ] || return 0
    python3 - "$@" <<'PY' || true
import os, signal, subprocess, sys, time

roots = []
for arg in sys.argv[1:]:
    try:
        pid = int(arg)
        if pid > 0:
            roots.append(pid)
    except ValueError:
        pass
if not roots:
    sys.exit(0)

def live_descendants(seed_pids):
    try:
        out = subprocess.check_output(["/bin/ps", "-axo", "pid=,ppid=,stat="], text=True)
    except Exception:
        return []
    children = {}
    alive = set()
    for line in out.splitlines():
        parts = line.split()
        if len(parts) != 3:
            continue
        pid, ppid, stat = int(parts[0]), int(parts[1]), parts[2]
        if stat.startswith("Z"):
            continue
        alive.add(pid)
        children.setdefault(ppid, []).append(pid)
    ordered = []
    seen = set()
    queue = [p for p in seed_pids if p in alive]
    while queue:
        p = queue.pop(0)
        if p in seen:
            continue
        seen.add(p)
        ordered.append(p)
        queue.extend(children.get(p, []))
    return ordered

def signal_all(pids, sig):
    for p in pids:
        try:
            os.kill(p, sig)
        except (ProcessLookupError, PermissionError):
            pass

known = set(roots)
targets = live_descendants(list(known))
if not targets:
    sys.exit(0)
known.update(targets)
signal_all(targets, signal.SIGTERM)

deadline = time.monotonic() + 2.0
while time.monotonic() < deadline:
    targets = live_descendants(list(known))
    if not targets:
        sys.exit(0)
    known = set(targets)
    signal_all(targets, signal.SIGTERM)
    time.sleep(0.05)

targets = live_descendants(list(known))
if targets:
    known = set(targets)
    signal_all(targets, signal.SIGKILL)
    kill_deadline = time.monotonic() + 1.0
    while time.monotonic() < kill_deadline:
        targets = live_descendants(list(known))
        if not targets:
            break
        known = set(targets)
        signal_all(targets, signal.SIGKILL)
        time.sleep(0.05)
PY
    for _pid in "$@"; do
        { wait "$_pid"; } 2>/dev/null || true
    done
}
