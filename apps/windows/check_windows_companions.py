"""Exercise the packaged Windows dev frontends on a disposable profile and pipe."""
import argparse
import ctypes as c
from ctypes import wintypes as w
import json
import os
from pathlib import Path
import runpy
import struct
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
u = c.windll.user32


def wait_for(predicate, label):
    deadline = time.monotonic() + 16
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(.08)
    raise AssertionError(f"Timed out waiting for {label}")


def windows(process):
    assert process.poll() is None, f"Frontend exited early ({process.returncode})"
    found = []

    @c.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)
    def visit(hwnd, _):
        pid, rect = w.DWORD(), w.RECT()
        u.GetWindowThreadProcessId(hwnd, c.byref(pid))
        if (pid.value == process.pid and u.IsWindowVisible(hwnd)
                and u.GetClientRect(hwnd, c.byref(rect)) and rect.right > 600):
            title = c.create_unicode_buffer(256)
            u.GetWindowTextW(hwnd, title, 256)
            found.append((hwnd, title.value))
        return True

    u.EnumWindows(visit, 0)
    return found


def rpc(pipe, method, **params):
    def read(size):
        data = bytearray()
        while len(data) < size:
            block = stream.read(size - len(data))
            if not block:
                raise EOFError(method)
            data.extend(block)
        return data

    with open(pipe, "r+b", buffering=0) as stream:
        payload = json.dumps(dict(id="1", method=method, params=params)).encode()
        stream.write(struct.pack("<BBHII", 1, 1, 0, 0, len(payload)) + payload)
        while True:
            version, kind, _, _, size = struct.unpack("<BBHII", read(12))
            assert version == 1 and size <= 32 * 1024 * 1024
            data = read(size)
            if kind == 0x81:
                reply = json.loads(data)
                assert reply["ok"], reply.get("error")
                return reply.get("result")


class Icon(c.Structure):
    _fields_ = [("size", w.DWORD), ("hwnd", w.HWND), ("id", w.UINT), ("guid", c.c_byte * 16)]


def has_icon(hwnd):
    rect = w.RECT()
    icon = Icon(c.sizeof(Icon), hwnd, 1)
    return c.windll.shell32.Shell_NotifyIconGetRect(c.byref(icon), c.byref(rect)) >= 0


def exercise(folder, scratch, integrated=False):
    instance = uuid.uuid4()
    pipe = rf"\\.\pipe\fugue-dev-{instance}"
    env = {k: v for k, v in os.environ.items() if not k.startswith("FUGUE_")}
    env.update(FUGUE_GPUI_DEV_DIR=str(scratch), FUGUE_GPUI_DEV_SERVER=str(instance))
    started = []
    tray_class = f"FugueServerUIWindowClass-{instance}"
    server_exe = "server/Fugue Server.exe"
    if integrated:
        # Never drive the installed menu or let a release server ignore the test profile.
        if b"FugueServerUIWindowClass-" not in (folder / server_exe).read_bytes():
            raise RuntimeError("Integrated tray check requires a debug server with profile isolation")
        env.update(LOCALAPPDATA=str(scratch), APPDATA=str(scratch), USERNAME=f"dev-{instance}")
    u.FindWindowW.restype = w.HWND
    u.FindWindowW.argtypes = [w.LPCWSTR, w.LPCWSTR]

    def tray():
        return u.FindWindowW(tray_class, None)

    def owner(hwnd):
        pid = w.DWORD()
        u.GetWindowThreadProcessId(hwnd, c.byref(pid))
        return pid.value

    def command(menu, action):
        assert menu and menu == tray()
        assert u.PostMessageW(menu, 0x111, action, 0)


    def launch(name, *args):
        proc = subprocess.Popen([str(folder / name), *args], cwd=scratch, env=env,
                                creationflags=subprocess.CREATE_NO_WINDOW)
        started.append(proc)
        return proc

    def window(proc):
        found = wait_for(lambda: windows(proc), "window")
        assert len(found) == 1, found
        return found[0]

    def close(proc, hwnd):
        assert u.PostMessageW(hwnd, 0x10, 0, 0)
        assert proc.wait(timeout=10) == 0

    def state():
        return rpc(pipe, "server.state")["sessions"]

    def info():
        return rpc(pipe, "server.info")

    def live_tray(previous=0):
        hwnd = tray()
        if not hwnd or owner(hwnd) == previous:
            return None
        try:
            return hwnd if owner(hwnd) == info()["server_pid"] else None
        except (OSError, EOFError):
            return None

    try:
        if integrated:
            service = launch(server_exe, "--minimized", "--auto-start")
            menu = wait_for(live_tray, "integrated tray")
            assert owner(menu) == service.pid
            wait_for(lambda: has_icon(menu), "registered tray icon")
            command(menu, 2006)  # Quit hides the icon, keeps the service.
            wait_for(lambda: not has_icon(menu), "hidden tray icon")
            assert info()["server_pid"] == service.pid
            assert launch(server_exe, "--minimized").wait(timeout=8) == 0
            wait_for(lambda: has_icon(menu), "restored tray icon")
            print("Tray and Server share one PID, Quit and restore passed", flush=True)
        agents = launch("Fugue Agents.exe")
        ah, title = window(agents)
        assert title == "Fugue Agents", title
        server = info()["server_pid"]
        assert state() == [], "Agents created a shell before the first send"
        print("Agents first, no terminal or PTY", flush=True)
        u.ShowWindow(ah, 6)
        if integrated:
            command(menu, 2007)  # Open Fugue Agents
        else:
            assert launch("Fugue Agents.exe").wait(timeout=8) == 0
        wait_for(lambda: not u.IsIconic(ah), "existing Agents instance")
        assert window(agents)[0] == ah
        terminal = launch("Fugue.exe")
        th, _ = window(terminal)
        sessions = wait_for(state, "first session")
        assert len(sessions) == 1
        session = sessions[0]
        block = session["windows"][0]["blocks"][0]["block_id"]
        host = info()["pty_holders"]["blocks"][0]["holder_pid"]
        pane = str(uuid.UUID(block.removeprefix("block:")))
        target = json.dumps({"Pane": {"host": None, "pane": pane}})
        u.ShowWindow(th, 6)
        assert launch("Fugue.exe", "--navigate", target).wait(timeout=8) == 0
        wait_for(lambda: not u.IsIconic(th), "pane activation")
        assert window(terminal)[0] == th
        print("Shared server and warm activation", flush=True)
        close(terminal, th)
        assert window(agents)[0] == ah
        assert info()["server_pid"] == server
        assert state()[0]["session_id"] == session["session_id"]
        terminal = launch("Fugue.exe", "--navigate", target)
        th, _ = window(terminal)
        close(agents, ah)
        assert window(terminal)[0] == th
        assert info()["server_pid"] == server
        after = state()
        runpy.run_path(str(ROOT / "apps/macos/Tests/Regression/scenarios.py"))["windows_companion_lifecycle"](
            terminal.pid, agents.pid, sessions, after, server, host)
        assert info()["pty_holders"]["blocks"][0]["holder_pid"] == host
        print("Independent exits and terminal reattach passed", flush=True)
        close(terminal, th)
        if integrated:
            command(menu, 2008)  # Restart while the terminal is detached.
            menu = wait_for(lambda: live_tray(server), "replacement integrated Server")
            assert info()["pty_holders"]["blocks"][0]["holder_pid"] == host
            assert state()[0]["session_id"] == session["session_id"]
            rpc(pipe, "session.destroy", session_id=session["session_id"])
            wait_for(lambda: not state() and info()["block_count"] == 0, "empty server")
            before = owner(menu)
            command(menu, 2003)  # Stop, with no terminals to confirm.
            def stopped():
                try:
                    info()
                except (OSError, EOFError):
                    return tray() == menu and has_icon(menu)
                return False
            wait_for(stopped, "stopped menu")
            time.sleep(.6)
            command(menu, 2002)  # Start
            menu = wait_for(lambda: live_tray(before), "start from stopped tray")
            assert has_icon(menu)
            print("Tray restart, PTY preservation, stop and start passed", flush=True)
    finally:
        for process in started:
            if integrated and process == service:
                continue
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=6)
        try:
            for session in state():
                rpc(pipe, "session.destroy", session_id=session["session_id"])
            rpc(pipe, "server.shutdown", only_if_empty=True)
            time.sleep(.6)
        except (OSError, EOFError):
            pass
        if integrated:
            if tray():
                command(tray(), 2006)
            wait_for(lambda: not tray(), "test tray exit")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions required")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--folder", type=Path, default=ROOT / "dist/windows-dev")
    parser.add_argument("--integrated", action="store_true", help="Exercise the isolated desktop Server and tray")
    args = parser.parse_args()
    folder = args.folder.resolve(strict=True)
    for name in ("Fugue.exe", "Fugue Agents.exe", "server/Fugue Server.exe", "server/Fugue Host.exe"):
        if not (folder / name).is_file():
            parser.error(f"Missing packaged binary {name}")
    with tempfile.TemporaryDirectory(prefix="fugue-apps-") as profile:
        exercise(folder, Path(profile), args.integrated)
