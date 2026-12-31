"""Combined native foreground & CLI acceptance batch for full local visual parity."""
import hashlib
import importlib.util
import json
import os
import plistlib
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
os.chdir(ROOT)
spec = importlib.util.spec_from_file_location("d", ROOT / "scripts/fugue-debug.py")
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)

d.require_interactive_desktop(False, optimized=True)
inputs = [p for p in (ROOT / "apps/macos/Sources").rglob("*") if p.is_file()] + [ROOT / "apps/macos/Package.swift", ROOT / "scripts/build.sh"]
assert not [str(p) for p in inputs if p.stat().st_mtime > d.APP.stat().st_mtime], "Stale Debug app"

helper = ROOT / ".cache/debug/settings-navigation-ui"
source = ROOT / "apps/macos/Tests/DebugChannel/SettingsNavigationNativeUI.swift"
if not helper.exists() or source.stat().st_mtime > helper.stat().st_mtime:
    subprocess.run(["swiftc", str(source), "-o", str(helper)], check=True)

position = ROOT / ".cache/debug/material-matrix-ui"
position_source = ROOT / "apps/macos/Tests/DebugChannel/MaterialMatrixNativeUI.swift"
if not position.exists() or position_source.stat().st_mtime > position.stat().st_mtime:
    subprocess.run(["swiftc", str(position_source), "-o", str(position)], check=True)

CLI = ROOT / ".cache/debug/FugueDebug.app/Contents/Resources/bin/fugue"
lua_init = """
fugue.action {
    name = "cli_ping",
    title = "CLI Ping",
    description = "Verifies live CLI Lua action dispatch",
    args = {
        count = "integer",
        label = "string?"
    },
    run = function(ctx, args)
        return { origin = ctx.origin, block = ctx.block_id, total = args.count + 1, label = args.label or "ok" }
    end
}
"""
s, p = d.launch(build=False, optimized=True, config_text=lua_init)
children = set()
saved_pb = subprocess.run(["pbpaste"], capture_output=True)
pb_touched = False
report = {
    "session": str(s),
    "pid": p.pid,
    "binarySHA256": hashlib.sha256(d.APP.read_bytes()).hexdigest(),
    "passed": False,
    "startedAt": time.time(),
    "screenshots": {},
    "cliChecks": [],
}


def raw(op, **fields):
    return d.exchange(s, {"op": op, **fields})


def state():
    return raw("state")["windows"][0]


def active():
    w = state()
    assert d.foreground_ready(w) or (w.get("active") and w.get("settingsWindow", {}).get("key")), "Foreground lost; aborting without stealing focus"


def cli(*args):
    r = subprocess.run([str(CLI), *args, "--socket", str(s / "local.sock"), "--json"], capture_output=True, text=True, cwd=s, timeout=8)
    assert r.returncode == 0, (args, r.stdout, r.stderr)
    val = json.loads(r.stdout)
    report["cliChecks"].append({"args": list(args), "ok": val.get("ok")})
    return val


try:
    subprocess.run([".cache/debug/activate-fugue-debug", str(p.pid)], check=True, capture_output=True)
    wid = state()["id"]
    d.wait_for_foreground(s, wid)
    children = d.descendants(p.pid)
    subprocess.run([str(position), str(p.pid), str(wid), str(s / "position.json"), "place-main"], check=True, capture_output=True)

    # 1. Default workspace slug & GUI Rename Workspace via Command Palette
    w0 = state()
    initial_slug = w0["workspaceName"]
    assert "-" in initial_slug and initial_slug == initial_slug.lower(), f"Expected adjective-noun slug, got {initial_slug}"
    assert w0["windowTitle"].endswith(" - " + initial_slug)
    report["initialSlug"] = initial_slug

    active()
    raw("key", window=wid, keyCode=35, text="p", modifiers=["command", "shift"])
    d.wait_for(s, lambda v: v["windows"][0]["palette"]["visible"], "Command Palette open")
    raw("text", window=wid, text="Rename Workspace")
    time.sleep(0.08)
    raw("key", window=wid, keyCode=36, text="\r", modifiers=[])
    d.wait_for(s, lambda v: v["windows"][0]["palette"]["mode"] == "workspaceRename", "Workspace rename mode active")
    raw("text", window=wid, text="fugue-parity-verified")
    time.sleep(0.06)
    raw("key", window=wid, keyCode=36, text="\r", modifiers=[])
    w_renamed = d.wait_for(
        s,
        lambda v: not v["windows"][0]["palette"]["visible"] and v["windows"][0]["workspaceName"] == "fugue-parity-verified",
        "GUI workspace rename applied",
    )["windows"][0]
    assert w_renamed["windowTitle"].endswith(" - fugue-parity-verified")
    report["guiWorkspaceRenamePassed"] = True

    # 2. Settings UI pass: Pane Behavior subpage + Back/Forward, Selection preview, Developer Cursor Shaders
    active()
    raw("key", window=wid, keyCode=43, text=",", modifiers=["command"])
    d.wait_for(s, lambda v: v["windows"][0]["settingsWindow"].get("key"), "Owned Settings key")
    ui_out = s / "parity-settings-ui.json"
    ui_res = subprocess.run([str(helper), str(p.pid), str(ui_out), "parity-completion"], capture_output=True, text=True, timeout=35)
    ui_report = json.loads(ui_out.read_text()) if ui_out.exists() else {}
    report["settingsUI"] = ui_report
    assert ui_res.returncode == 0 and ui_report.get("passed"), (ui_res.stdout, ui_res.stderr, ui_report)
    for key in ["pane-behavior-settingsImage", "terminal-selection-previewImage", "terminal-cursor-shadersImage"]:
        if key in ui_report:
            report["screenshots"][key] = ui_report[key]

    d.wait_for(s, lambda v: d.foreground_ready(v["windows"][0]) and not v["windows"][0]["settingsVisible"], "Returned from Settings")
    w_after = state()
    assert w_after["paneBehavior"]["focusFollowsMouse"] is True
    assert w_after["paneBehavior"]["highlightActivePane"] is True
    assert w_after["paneBehavior"]["highlightAnimation"] == "move"
    assert w_after["cursorShadersEnabled"] is True
    assert w_after["cursorShader"] == "blaze"

    # 3. Split pane + Focus follows mouse (hover without click) + Active pane highlight screenshot
    first_block = "block:" + w_after["panes"][0]["id"]
    split_reply = cli("split", "right", "-b", first_block, "--ratio", "50")
    second_block = split_reply["block_id"]
    w_split = d.wait_for(
        s,
        lambda v: len(v["windows"][0]["panes"]) == 2
        and all(x.get("mounted") for x in v["windows"][0]["panes"])
        and all(abs(x["actual"]["width"] - x["target"]["width"]) < 0.5 for x in v["windows"][0]["panes"]),
        "Two settled mounted panes",
    )["windows"][0]
    pane_left = next(x for x in w_split["panes"] if "block:" + x["id"] == first_block)
    pane_right = next(x for x in w_split["panes"] if "block:" + x["id"] == second_block)
    assert pane_right["focused"] is True and pane_left["focused"] is False

    # Move pointer over left pane without clicking!
    active()
    rect_left = pane_left["actual"]
    raw("pointer", window=wid, event="move", x=rect_left["x"] + rect_left["width"] * 0.5, y=rect_left["y"] + rect_left["height"] * 0.5)
    w_hovered = d.wait_for(
        s,
        lambda v: next(x for x in v["windows"][0]["panes"] if "block:" + x["id"] == first_block)["focused"] is True,
        "Focus follows mouse focused left pane without click",
    )["windows"][0]
    report["focusFollowsMousePassed"] = True

    time.sleep(0.35)  # Allow the 0.22s Active Pane Highlight 'Move' spring transition to settle on the focused left pane
    shot_main = raw("screenshot", window=wid)["path"]
    report["screenshots"]["workspaceActiveHighlight"] = shot_main

    # 4. Real Metal cursor shader frames & clean return to idle
    active()
    raw("text", window=wid, text="printf 'CURSOR_SHADER_AND_COPY_SHINE_OK\\n'\n")
    d.wait_for(s, lambda v: v["windows"][0]["cursorEffect"]["renderedFrames"] > 0, "Metal cursor shader rendered frames")
    d.wait_for(s, lambda v: v["windows"][0]["cursorEffect"]["animating"] is False, "Metal cursor shader auto-stopped at idle")
    w_shader = state()
    report["cursorEffect"] = w_shader["cursorEffect"]
    assert w_shader["cursorEffect"]["enabled"] is True and w_shader["cursorEffect"]["renderedFrames"] > 0

    # 5. Real copy shine animation on Cmd+A -> Cmd+C
    active()
    pb_touched = True
    raw("key", window=wid, keyCode=0, text="a", modifiers=["command"])
    time.sleep(0.08)
    raw("key", window=wid, keyCode=8, text="c", modifiers=["command"])
    d.wait_for(
        s,
        lambda v: sum(x["copyAnimationCount"] for x in v["windows"][0]["panes"]) >= 1,
        "Copy shine triggered on Cmd+C",
    )
    d.wait_for(
        s,
        lambda v: all(x["copyAnimating"] is False for x in v["windows"][0]["panes"]),
        "Copy shine timer auto-stopped",
    )
    report["copyShinePassed"] = True

    # 6. Expanded CLI commands end-to-end over local.sock
    ver = cli("version")
    assert ver["app_pid"] == p.pid and ver["version"]
    new_win = cli("window", "new", "cli-tab", "--focus=false", "-c", "/tmp")
    new_wid = new_win["window_id"]
    ren_win = cli("window", "rename", new_wid, "cli-tab-renamed")
    assert ren_win["label"] == "cli-tab-renamed"
    insp_blk = cli("block", "inspect", first_block)
    assert insp_blk["screen"] == "primary" and isinstance(insp_blk["mouse_tracking"], int)
    cli("resize", first_block, "right", "8")
    cli("swap", first_block, second_block)
    cli("move", second_block, "down", first_block, "--ratio", "45")
    z1 = cli("zoom", "-b", first_block)
    z2 = cli("zoom", "-b", first_block)
    assert z1["zoomed"] is True and z2["zoomed"] is False
    acts = cli("actions")
    assert any(a["name"] == "cli_ping" and a["origin"] == "lua" for a in acts["actions"])
    lua_res = cli("do", "cli_ping", "-b", first_block, "count=41", "label=live")
    assert lua_res["result"] == {"origin": "cli", "block": first_block.split(":", 1)[1], "total": 42, "label": "live"}
    cli("do", "pane.balance")
    cli("window", "close", new_wid)
    cli("block", "close", second_block)

    scope = raw("hello")["preferencesScope"]
    saved_prefs = plistlib.loads(subprocess.run(["defaults", "export", scope, "-"], capture_output=True, check=True).stdout)
    assert "paneBehavior" in saved_prefs and "developer" in saved_prefs
    report["scenarioPassed"] = True
except Exception as error:
    import traceback
    report.update(error=str(error), traceback=traceback.format_exc())
    try:
        report["failureState"] = raw("state")
    except Exception:
        pass
finally:
    if pb_touched and saved_pb.returncode == 0:
        subprocess.run(["pbcopy"], input=saved_pb.stdout)
    children.update(d.descendants(p.pid))
    try:
        raw("quit")
        p.wait(timeout=6)
    except Exception as error:
        report["cleanupError"] = str(error)
        if p.poll() is None:
            p.terminate()
            p.wait(timeout=3)
    end = time.monotonic() + 3
    while children & d.live_pids() and time.monotonic() < end:
        time.sleep(0.04)
    report.update(
        exitCode=p.returncode,
        socketsRemoved=not (s / "control.sock").exists() and not (s / "local.sock").exists(),
        remainingChildren=sorted(children & d.live_pids()),
        finishedAt=time.time(),
    )
    report["passed"] = bool(report.get("scenarioPassed")) and p.returncode == 0 and report["socketsRemoved"] and not report["remainingChildren"]
    (s / "parity-completion-report.json").write_text(json.dumps(report, indent=2) + "\n")
    (ROOT / ".cache/parity-completion-current-attempt.json").write_text(json.dumps(report, indent=2) + "\n")
    if report["passed"]:
        (ROOT / ".cache/parity-completion.json").write_text(json.dumps(report, indent=2) + "\n")
    print({k: v for k, v in report.items() if k not in ["failureState", "traceback", "settingsUI", "cliChecks"]})

assert report["passed"], report.get("error", "Parity completion batch failed")
