#!/usr/bin/env python3
"""Check whether a terminal still carries Fugue's macOS privacy permissions.

Use it after Fugue was rebuilt (`scripts/build.sh`), updated, or its server was updated, in a
terminal that was already open before:

    cd ~/Documents/<a folder you already work in>
    python3 <repo>/scripts/check-terminal-privacy.py

It reports where macOS privacy checks (TCC) for this terminal are attributed, the way `tccd`
resolves them, then confirms by listing the protected folder:

- while the responsible process (the terminal's PTY host, `Fugue Host`) is alive, `tccd` asks the
  kernel for that process's executable path. If its executable was deleted the path cannot be
  built and every request is refused without a prompt ("failed to construct a process for the
  responsible audit token").
- once the responsible process has exited, `tccd` opens the recorded executable by file id and,
  failing that, by the recorded path. If neither exists any more, macOS judges each program on its
  own and may ask about it.

It never causes a new permission prompt. It lists the folder (default `~/Documents`, or
`--folder`) only when the attribution resolves to a signed app AND the current directory is inside
that folder: this terminal already reached it, so macOS has an answer on record for this app and
will not ask. Otherwise it only reports. `--pid PID` reports on another process (no listing: the
listing would be attributed to this script's own terminal). `--no-read` only reports.

A terminal macOS already refused can stay refused even after its attribution is fixed (the kernel
caches the refusal for that terminal); the listing shows that, and only a new terminal helps.

Exit status: 0 = attribution resolves to an app and (unless not listed) the folder was readable;
1 = the listing was refused or the attribution is broken; 2 = usage or platform error.
"""

import argparse
import ctypes
import ctypes.util
import os
import subprocess
import sys

TASK_AUDIT_TOKEN = 15
MAXPATHLEN = 1024


class AuditToken(ctypes.Structure):
    _fields_ = [("val", ctypes.c_uint32 * 8)]


class FsId(ctypes.Structure):
    _fields_ = [("val", ctypes.c_int32 * 2)]


def load_libsystem():
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    lib.mach_task_self.restype = ctypes.c_uint32
    lib.task_name_for_pid.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.POINTER(ctypes.c_uint32)]
    lib.task_info.argtypes = [ctypes.c_uint32, ctypes.c_int, ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
    lib.proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
    lib.responsibility_get_responsible_for_pid.argtypes = [
        ctypes.c_int, ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_uint64),
        ctypes.POINTER(ctypes.c_size_t), ctypes.c_char_p,
    ]
    lib.responsibility_get_attribution_for_audittoken.argtypes = [AuditToken, ctypes.c_int]
    lib.responsibility_get_attribution_for_audittoken.restype = ctypes.c_void_p
    lib.responsibility_identity_get_binary_path.argtypes = [ctypes.c_void_p]
    lib.responsibility_identity_get_binary_path.restype = ctypes.c_char_p
    lib.responsibility_identity_get_binary_signing_id.argtypes = [ctypes.c_void_p]
    lib.responsibility_identity_get_binary_signing_id.restype = ctypes.c_char_p
    lib.responsibility_identity_release.argtypes = [ctypes.c_void_p]
    lib.fsgetpath.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.POINTER(FsId), ctypes.c_uint64]
    lib.fsgetpath.restype = ctypes.c_ssize_t
    return lib


def proc_path(lib, pid):
    buf = ctypes.create_string_buffer(4 * MAXPATHLEN)
    n = lib.proc_pidpath(pid, buf, len(buf))
    return os.fsdecode(buf.value) if n > 0 else None


def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def identity(lib, pid):
    """The responsibility identity macOS recorded for `pid`, or None."""
    rpid = ctypes.c_int(0)
    uid = ctypes.c_uint64(0)
    size = ctypes.c_size_t(MAXPATHLEN + 1)
    rbuf = ctypes.create_string_buffer(MAXPATHLEN + 1)
    lib.responsibility_get_responsible_for_pid(pid, ctypes.byref(rpid), ctypes.byref(uid), ctypes.byref(size), rbuf)

    port = ctypes.c_uint32(0)
    if lib.task_name_for_pid(lib.mach_task_self(), pid, ctypes.byref(port)) != 0:
        return None
    token = AuditToken()
    count = ctypes.c_uint32(8)
    if lib.task_info(port.value, TASK_AUDIT_TOKEN, ctypes.byref(token), ctypes.byref(count)) != 0:
        return None
    ident = lib.responsibility_get_attribution_for_audittoken(token, 0)
    if not ident:
        return None
    try:
        raw_path = lib.responsibility_identity_get_binary_path(ident)
        signing_id = lib.responsibility_identity_get_binary_signing_id(ident)
        # The recorded file id (private layout, macOS 15/26): tccd opens the executable by it
        # first. Only trusted when the recorded volume matches the recorded path's volume.
        by_id = None
        try:
            base = ctypes.cast(ident, ctypes.POINTER(ctypes.c_uint8))
            valid = base[0x7C] & 1
            fileid = ctypes.cast(ident + 0x60, ctypes.POINTER(ctypes.c_uint64))[0]
            fsid0 = ctypes.cast(ident + 0x70, ctypes.POINTER(ctypes.c_int32))[0]
            if valid and fileid:
                fsid = FsId()
                fsid.val[0] = fsid0
                out = ctypes.create_string_buffer(4 * MAXPATHLEN)
                if lib.fsgetpath(out, len(out), ctypes.byref(fsid), fileid) >= 0:
                    by_id = os.fsdecode(out.value)
        except (ValueError, OSError):
            by_id = None
        return {
            "rpid": rpid.value,
            "path": os.fsdecode(raw_path) if raw_path else None,
            "signing_id": signing_id.decode() if signing_id else None,
            "by_id": by_id,
        }
    finally:
        lib.responsibility_identity_release(ident)


def outermost_app(path):
    """The outermost `*.app` directory containing `path` (tccd attributes nested helpers to it)."""
    parts = os.path.realpath(path).split(os.sep)
    for i in range(1, len(parts)):
        if parts[i].endswith(".app"):
            return os.sep.join(parts[: i + 1])
    return None


def bundle_identity(app):
    try:
        out = subprocess.run(["/usr/bin/codesign", "-dv", app], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None, False
    ident = None
    for line in out.stderr.splitlines():
        if line.startswith("Identifier="):
            ident = line.split("=", 1)[1]
    valid = subprocess.run(["/usr/bin/codesign", "--verify", app], capture_output=True).returncode == 0
    return ident, valid


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pid", type=int,
                    help="report on another process instead (never reads the folder: the read would be"
                         " attributed to this script's own terminal, not to that process)")
    ap.add_argument("--folder", default=os.path.expanduser("~/Documents"))
    ap.add_argument("--no-read", action="store_true", help="only report the attribution")
    args = ap.parse_args()

    if sys.platform != "darwin":
        print("macOS only")
        return 2
    if args.pid is None or args.pid == os.getpid():
        args.pid = os.getpid()
    else:
        args.no_read = True
    lib = load_libsystem()
    ident = identity(lib, args.pid)
    if ident is None:
        print(f"pid {args.pid}: macOS gives no responsibility identity (is it running, and yours?)")
        return 2

    rpid = ident["rpid"]
    print(f"pid {args.pid}: program {proc_path(lib, args.pid) or '?'}")
    print(f"  recorded responsible executable: {ident['path']} ({ident['signing_id']})")
    if rpid and rpid != args.pid and pid_alive(rpid):
        resolved = proc_path(lib, rpid)
        print(f"  responsible process {rpid} is alive; its executable now: {resolved or 'cannot be resolved'}")
        if not resolved:
            print("BROKEN: the responsible process's executable was deleted. macOS refuses this terminal's"
                  " privacy requests without asking (Operation not permitted). Open a new terminal.")
            return 1
    else:
        resolved = ident["by_id"] or (os.path.realpath(ident["path"]) if ident["path"] and os.path.exists(ident["path"]) else None)
        print(f"  responsible process has exited; recorded executable found at: {resolved or 'nowhere'}")
        if not resolved:
            print("BROKEN: macOS can no longer find the app this terminal belonged to and judges each program"
                  " on its own (it may ask about each one). Open a new terminal.")
            return 1

    app = outermost_app(resolved)
    if not app:
        print(f"  attributed to the bare executable {resolved} (no app bundle)")
        print("NOT CHECKED: privacy requests are judged for that executable itself; not reading the folder.")
        return 1
    app_id, valid = bundle_identity(app)
    print(f"  attributed app: {app} ({app_id or 'unsigned'}, signature {'valid' if valid else 'INVALID'})")
    if not app_id or not valid:
        print("NOT CHECKED: the attributed app has no valid signature; not reading the folder.")
        return 1
    if args.no_read:
        print("OK: attribution resolves to the app above (folder not listed).")
        return 0
    folder = os.path.realpath(os.path.expanduser(args.folder))
    here = os.path.realpath(os.getcwd())
    if here != folder and not here.startswith(folder + os.sep):
        print(f"OK: attribution resolves to the app above. Not listing {folder}: the current directory is"
              " not inside it, so this terminal may never have been allowed there and listing it could ask."
              " cd into a folder under it that you already work in and run again.")
        return 0
    try:
        os.listdir(folder)
    except PermissionError as e:
        print(f"DENIED: listing {folder} was refused ({e}). Open a new terminal (for an agent, resume its"
              " session there).")
        return 1
    except OSError as e:
        print(f"ERROR: listing {folder} failed: {e}")
        return 1
    print(f"OK: {folder} is readable from this terminal.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
