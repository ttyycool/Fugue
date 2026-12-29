"""Check held caption drags with the Windows input queue in an idle desktop session.

After cargo build, run python check_caption_drag.py --use-mouse. This temporarily
moves the pointer. Posted WM_LBUTTONDOWN tests only reach the client fallback.
Windows must deliver WM_NCLBUTTONDOWN itself for this regression.
For the split terminal focus probe, build with --features visual-tests and
run python check_caption_drag.py --use-mouse --split.
"""
from pathlib import Path
import ctypes as c
from ctypes import wintypes as w
import argparse
import json
import os
import runpy
import subprocess
import tempfile
import time

u = c.windll.user32
u.SetProcessDpiAwarenessContext(c.c_void_p(-4))
u.WindowFromPoint.argtypes = [w.POINT]
u.WindowFromPoint.restype = w.HWND
u.GetForegroundWindow.restype = w.HWND
u.SendMessageW.argtypes = [w.HWND, w.UINT, w.WPARAM, w.LPARAM]
u.GetAsyncKeyState.restype = c.c_short


def pointer():
    p = w.POINT()
    assert u.GetCursorPos(c.byref(p))
    return p.x, p.y


def window_for(proc):
    @c.WINFUNCTYPE(w.BOOL, w.HWND, w.LPARAM)
    def select(hwnd, _):
        pid = w.DWORD()
        u.GetWindowThreadProcessId(hwnd, c.byref(pid))
        r = w.RECT()
        if pid.value == proc.pid and u.IsWindowVisible(hwnd) and u.GetClientRect(hwnd, c.byref(r)) and r.right >= 760:
            found.append(hwnd)
        return True
    found = []
    for _ in range(150):
        assert proc.poll() is None, "development client exited early"
        u.EnumWindows(select, 0)
        if found:
            return found[0]
        time.sleep(0.08)
    raise RuntimeError("No development window")


def corner(hwnd):
    r = w.RECT()
    assert u.GetWindowRect(hwnd, c.byref(r))
    return r.left, r.top


def move(x, y):
    # Absolute virtual-desktop coordinates, including monitors left of the primary.
    def absolute(p, origin, extent):
        return int((p - u.GetSystemMetrics(origin) + 0.5) * 65536 / u.GetSystemMetrics(extent))
    u.mouse_event(0xC001, absolute(x, 76, 78), absolute(y, 77, 79), 0, 0)


def frame_shape(hwnd, *, hits=False):
    """Measure the actual window region in frame coordinates, including during a move."""
    g = c.windll.gdi32
    g.CreateRectRgn.restype = w.HANDLE
    g.DeleteObject.argtypes = [w.HANDLE]
    g.GetRgnBox.argtypes = [w.HANDLE, c.POINTER(w.RECT)]
    g.PtInRegion.argtypes = [w.HANDLE, c.c_int, c.c_int]
    u.GetWindowRgn.argtypes = [w.HWND, w.HANDLE]
    mask = g.CreateRectRgn(0, 0, 0, 0)
    assert mask
    try:
        p, size, bounds = w.POINT(), w.RECT(), w.RECT()
        assert u.GetWindowRgn(hwnd, mask) != 0
        assert u.GetClientRect(hwnd, c.byref(size))
        assert u.ClientToScreen(hwnd, c.byref(p))
        x0, y0 = corner(hwnd)
        x, y = p.x - x0, p.y - y0
        width, height = size.right, size.bottom
        assert g.GetRgnBox(mask, c.byref(bounds))
        rect = (bounds.left, bounds.top, bounds.right, bounds.bottom)
        assert rect == (x, y, x + width, y + height), f"visible rim {rect} outside client {(x, y, width, height)}"
        dpi = u.GetDpiForWindow(hwnd)
        n = round(24 * dpi / 96)
        arcs = []
        for a, sx in ((x, 1), (x+width-1, -1)):
            for b, sy in ((y, 1), (y+height-1, -1)):
                arc = []
                for dy in range(n):
                    bits = [bool(g.PtInRegion(mask, a+dx*sx, b+dy*sy)) for dx in range(n)]
                    assert bits[-1] and bits == sorted(bits), "detached corner or frame fragment"
                    arc.append(bits.index(True))
                assert arc[0] > 0 and arc[-1] == 0 and arc == sorted(arc, reverse=True)
                arcs.append(arc)
        assert all(arc == arcs[0] for arc in arcs)
        if hits:
            d = round(6 * dpi / 96)
            for dx, dy, hit in ((2,height//2,10), (width-3,height//2,11),
                                 (width//2,2,12), (width//2,height-3,15),
                                 (d,d,13), (width-1-d,d,14),
                                 (d,height-1-d,16), (width-1-d,height-1-d,17)):
                pos = ((p.x+dx) & 65535) | (((p.y+dy) & 65535) << 16)
                assert u.SendMessageW(hwnd, 0x84, 0, pos) == hit, f"resize handle {hit} at {(dx, dy)}"
        return rect, arcs[0]
    finally:
        g.DeleteObject(mask)


def theme_reset(hwnd):
    """Exercise a theme notification on this disposable HWND only."""
    before = frame_shape(hwnd, hits=True)
    dwm = c.windll.dwmapi
    for fn in (dwm.DwmGetWindowAttribute, dwm.DwmSetWindowAttribute):
        fn.argtypes = [w.HWND, w.DWORD, c.c_void_p, w.DWORD]
    preference = 33  # DWMWA_WINDOW_CORNER_PREFERENCE

    def read():
        value = w.DWORD()
        if dwm.DwmGetWindowAttribute(hwnd, preference, c.byref(value), c.sizeof(value)) == 0:
            return value.value
        return None

    expected = read()
    try:
        # Simulate a lost DWM preference where supported. No global setting
        # is touched. Older builds still exercise the region and resize grips.
        if expected == 2:  # DWMWCP_ROUND
            square = w.DWORD(1)
            dwm.DwmSetWindowAttribute(hwnd, preference, c.byref(square), c.sizeof(square))
        u.SendMessageW(hwnd, 0x031A, 0, 0)  # WM_THEMECHANGED
        scenarios = Path(__file__).resolve().parents[2] / "Tests/Regression/scenarios.py"
        runpy.run_path(str(scenarios))["windows_caption_theme_reset"](
            before, frame_shape(hwnd, hits=True), expected, read())
    finally:
        if expected is not None and read() != expected:
            value = w.DWORD(expected)
            dwm.DwmSetWindowAttribute(hwnd, preference, c.byref(value), c.sizeof(value))


def held_frame(hwnd, directory):
    """One held native drag. Save only the test window's own visible surface."""
    from PIL import ImageGrab, ImageDraw
    original = pointer()
    try:
        trace = []
        def sample(label):
            rect, arc = frame_shape(hwnd, hits=label != "held")
            trace.append((rect, arc))
            assert trace[-1] == trace[0], "window shape changed during drag"
            left, top = corner(hwnd)
            box = (left+rect[0],top+rect[1],left+rect[2],top+rect[3])
            assert u.GetForegroundWindow() == hwnd
            if (box[0] >= 0 and box[1] >= 0 and box[2] <= u.GetSystemMetrics(0)
                    and box[3] <= u.GetSystemMetrics(1)):
                image = ImageGrab.grab(box).convert("RGBA")
                if corner(hwnd) != (left, top) or u.GetForegroundWindow() != hwnd:
                    return
                draw = ImageDraw.Draw(image)
                for y, inset in enumerate(arc):
                    if inset:
                        for row in (y, image.height-1-y):
                            for start in (0, image.width-inset):
                                draw.line((start, row, start+inset-1, row), fill=(0,0,0,0))
                image.save(directory / f"frame-{label}.png")
        assert u.GetForegroundWindow() == hwnd
        sample("still")
        drag(hwnd, 790, 23, on_move=lambda: sample("held"))
        sample("released")
        print("Frame drag: 4 symmetric corners, 8 resize handles, no outer strips", trace[0], flush=True)
    finally:
        if u.GetForegroundWindow() == hwnd:
            move(*original)


def custom_contour_enabled():
    class Contrast(c.Structure):
        _fields_ = [("size", w.UINT), ("flags", w.DWORD), ("scheme", w.LPWSTR)]

    info = Contrast(c.sizeof(Contrast))
    return bool(u.SystemParametersInfoW(0x42, info.size, c.byref(info), 0) and not info.flags & 1)


def drag(hwnd, x, y, *, click=False, maximized=False, immediate=False, caption=True, horizontal=False, on_move=None):
    samples = []
    check_shape = caption and not click and custom_contour_enabled()

    def sample(phase):
        rect, arc = frame_shape(hwnd, hits=phase == "released")
        samples.append((phase, u.GetDpiForWindow(hwnd), rect, arc))

    if check_shape and not u.IsZoomed(hwnd):
        sample("before")
    if maximized:
        u.ShowWindow(hwnd, 3)  # SW_MAXIMIZE
        time.sleep(.65)
        assert u.IsZoomed(hwnd), "could not maximize the development window"
    scale = u.GetDpiForWindow(hwnd) / 96
    x, y = round(x * scale), round(y * scale)
    p = w.POINT(x, y)
    assert u.ClientToScreen(hwnd, c.byref(p))
    before = corner(hwnd)
    foreground, target = u.GetForegroundWindow(), u.WindowFromPoint(p)
    assert foreground == target == hwnd, (foreground, target, hwnd)
    move(p.x, p.y)
    if not immediate:
        time.sleep(0.24)
    assert pointer() == (p.x, p.y) and u.WindowFromPoint(p) == hwnd
    assert u.GetForegroundWindow() == hwnd
    assert not any(u.GetAsyncKeyState(k) < 0 for k in (1, 2, 4, 16, 17, 18, 91, 92))
    hit = "fast" if immediate else u.SendMessageW(hwnd, 0x84, 0, (p.x & 65535) | ((p.y & 65535) << 16))
    expected_hit = 2 if caption else 1  # HTCAPTION / HTCLIENT
    assert immediate or hit == expected_hit, f"expected hit {expected_hit} at {x}, {y}, got {hit}"
    if maximized and not immediate and caption:
        # Windows may finish tracking the old client area after entering
        # the caption. A stationary press must still take the native path.
        screen = (p.x & 65535) | ((p.y & 65535) << 16)
        u.SendMessageW(hwnd, 0xA0, 2, screen)  # WM_NCMOUSEMOVE, HTCAPTION
        u.SendMessageW(hwnd, 0x2A2, 0, 0)  # WM_NCMOUSELEAVE while still over the title
        u.SendMessageW(hwnd, 0x2A3, 0, 0)  # delayed WM_MOUSELEAVE
        assert u.SendMessageW(hwnd, 0x84, 0, screen) == 2, "late leave invalidated the caption"
    assert pointer() == (p.x, p.y) and u.WindowFromPoint(p) == hwnd
    trace = []
    u.mouse_event(2, 0, 0, 0, 0)
    try:
        if not immediate:
            time.sleep(0.12)
        previous = p.x, p.y
        # A native split-header click may drift diagonally on a scaled display.
        steps = (1, round(3 * scale)) if click else (1, 4, 10, 18, 26, 34, 42, 50)
        if maximized:
            # Move far enough from the screen edge to leave the snap zone.
            steps += (70, 90, 110, 130, 150, 170)
        for step in steps:
            assert pointer() == previous and u.GetForegroundWindow() == hwnd, "desktop input interrupted"
            previous = p.x + step, p.y if horizontal else p.y + step // 2
            move(*previous)
            time.sleep(0.035)
            trace.append(corner(hwnd))
            if check_shape and step in (34, 130) and not u.IsZoomed(hwnd):
                sample("held")
            if step == 34 and on_move:
                on_move()
    finally:
        u.mouse_event(4, 0, 0, 0, 0)
    time.sleep(0.24)
    after = corner(hwnd)
    if not caption:
        assert after == before and all(pt == before for pt in trace), "title drag moved the window"
        assert bool(u.IsZoomed(hwnd)) == maximized, "title drag changed window state"
        return
    if click:
        scenarios = Path(__file__).resolve().parents[2] / "Tests/Regression/scenarios.py"
        runpy.run_path(str(scenarios))["windows_caption_jitter"](
            before, trace, after, [(s, s // 2) for s in steps], scale)
        print(f"click ({x}, {y}) hit={hit} unchanged={after}", flush=True)
        return
    if check_shape:
        sample("released")
        live = w.BOOL()
        tracking = bool(u.SystemParametersInfoW(38, 0, c.byref(live), 0) and live.value)
        scenarios = Path(__file__).resolve().parents[2] / "Tests/Regression/scenarios.py"
        runpy.run_path(str(scenarios))["windows_caption_contour"](
            samples, restored=maximized, live_drag=tracking)
    print(f"drag ({x}, {y}) hit={hit} before={before} held={trace} after={after}", flush=True)
    if maximized:
        assert not u.IsZoomed(hwnd), "caption drag did not restore the maximized window"
        assert after != before and after[1] > before[1]
        assert u.WindowFromPoint(w.POINT(*previous)) == hwnd, "lost the restored window"
        full = w.BOOL()
        if u.SystemParametersInfoW(38, 0, c.byref(full), 0) and full.value:
            assert len(set(trace[-6:])) > 1, "restored window stopped following the held pointer"
        return
    expected = before[0] + 50, before[1] + 25
    assert after == expected, f"window stopped at {after} instead of {expected}"
    full = w.BOOL()
    if u.SystemParametersInfoW(38, 0, c.byref(full), 0) and full.value:  # SPI_GETDRAGFULLWINDOWS
        assert len(set(trace)) > 1, "window did not track the held pointer"
    u.SetWindowPos(hwnd, 0, *before, 0, 0, 0x15)
    time.sleep(.3)
    assert corner(hwnd) == before


def probe(exe, side):
    wait_idle()
    old = pointer()
    assert not any(u.GetAsyncKeyState(k) < 0 for k in (1, 2, 4))
    with tempfile.TemporaryDirectory(prefix="fugue-drag-") as scratch:
        prefs = {"tab_style": side, "sidebar_width": 240, "sidebar_visible": True, "pane_style": "comfortable", "fill_tabs": False}
        Path(scratch, "gpui-prefs.json").write_text(json.dumps(prefs), encoding="utf8")
        env = dict(os.environ, FUGUE_GPUI_DEV_DIR=scratch)
        env.pop("FUGUE_GPUI_CAPTURE", None)
        if side == "split":
            env["FUGUE_GPUI_CAPTURE"] = "caption-focus"
        proc = subprocess.Popen([str(exe)], env=env, cwd=scratch, creationflags=subprocess.CREATE_NO_WINDOW)
        try:
            hwnd = window_for(proc)
            # Keep both the start and end points away from monitor edges.
            scale = u.GetDpiForWindow(hwnd) / 96
            width, height = round(1280 * scale), round(720 * scale)
            assert u.SetWindowPos(hwnd, 0, 90, 90, width, height, 0x0004)
            u.SetForegroundWindow(hwnd)
            time.sleep(1.1)
            if u.GetForegroundWindow() != hwnd:
                # The foreground lock may still be active at process start.
                # Retry only while the desktop is idle. Never click to activate.
                wait_idle()
                assert pointer() == old
                move(*old)
                u.SetForegroundWindow(hwnd)
                time.sleep(.4)
            print(side, 'frame', corner(hwnd), 'dpi', u.GetDpiForWindow(hwnd), flush=True)
            if side == "above" and custom_contour_enabled():
                theme_reset(hwnd)
            if side == "split":
                for action in ("drag", "click"):
                    for _ in range(100):
                        if Path(scratch, action).is_file():
                            break
                        assert proc.poll() is None, "split fixture exited early"
                        time.sleep(0.05)
                    else:
                        raise RuntimeError("Split fixture not ready. Build with --features visual-tests")
                    drag(hwnd, 1040, 63, click=action == "click")
                    Path(scratch, action + ".done").touch()
                assert proc.wait(timeout=15) == 0 and Path(scratch, "passed.txt").is_file()
                return
            # The pane title reserves its entire gesture, including the
            # part crossing into a blank, draggable header region.
            title = {"left": (290, 25), "right": (133, 25), "above": (58, 64)}[side]
            drag(hwnd, *title, caption=False)
            drag(hwnd, 790, 25)
            # No warm-up, synthetic non-client query or dwell before moving.
            # This takes the client path if Windows still has the previous hit.
            drag(hwnd, 650, 13, immediate=True)
            if side == "above":
                # The first tab may lift and slide horizontally. Its title
                # never starts a native window move, even coming straight
                # from a blank caption without waiting for another frame.
                drag(hwnd, 270, 23, immediate=True, caption=False, horizontal=True)
                drag(hwnd, 270, 23, caption=False, horizontal=True)
                # Lower left transparent corner of the comfortable 34 pt
                # session capsule. The title itself must stay a button.
                drag(hwnd, 87, 34)
            if side == "left":
                drag(hwnd, 135, 25)  # gap between sidebar controls
                drag(hwnd, *title, maximized=True, caption=False)
                drag(hwnd, 790, 25, maximized=True)
                # Without a warm-up hit, the maximized window can receive
                # a captured client down instead of a non-client down.
                drag(hwnd, 790, 25, maximized=True, immediate=True)
        finally:
            if proc.poll() is None:
                proc.terminate()
            proc.wait(timeout=10)
            u.SetCursorPos(*old)


def wait_idle():
    last = (w.DWORD * 2)(8, 0)
    for _ in range(120):
        if u.GetLastInputInfo(c.byref(last)) and (c.windll.kernel32.GetTickCount() - last[1]) % 2**32 > 3500:
            return
        time.sleep(0.5)
    raise RuntimeError("Desktop busy")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--use-mouse", action="store_true", required=True)
    parser.add_argument("--split", action="store_true", help="test focus on two terminal PTYs")
    parser.add_argument("--exe", type=Path, help="path to a staged development binary")
    args = parser.parse_args()
    if not __debug__:
        raise RuntimeError("This test requires Python assertions")
    binary = args.exe.resolve(strict=True) if args.exe else Path(__file__).resolve().parent / "target/debug/fugue-gpui.exe"
    for style in (("split",) if args.split else ("left", "right", "above")):
        probe(binary, style)
