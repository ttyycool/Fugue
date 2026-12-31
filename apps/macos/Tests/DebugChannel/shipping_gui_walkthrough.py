#!/usr/bin/env python3
"""
Full real-machine GUI walkthrough & screenshot audit of shipping dist/Fugue.app
using an isolated HOME + --state-dir (zero touch to user personal config or sessions).
"""
import hashlib
import json
import os
import shutil
import subprocess
import tempfile
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
os.chdir(ROOT)

APP_BIN = ROOT / "dist/Fugue.app/Contents/MacOS/Fugue"
CLI_BIN = ROOT / "dist/Fugue.app/Contents/Resources/bin/fugue"
HELPER_SRC = ROOT / "apps/macos/Tests/DebugChannel/ShippingGUIHelper.swift"
HELPER_BIN = ROOT / ".cache/debug/shipping-gui-helper"
OUT_DIR = ROOT / ".cache/shipping-gui-walkthrough"

assert APP_BIN.exists(), f"Missing {APP_BIN}"
assert CLI_BIN.exists(), f"Missing {CLI_BIN}"

HELPER_BIN.parent.mkdir(parents=True, exist_ok=True)
if not HELPER_BIN.exists() or HELPER_SRC.stat().st_mtime > HELPER_BIN.stat().st_mtime:
    subprocess.run(["swiftc", str(HELPER_SRC), "-o", str(HELPER_BIN)], check=True)

if OUT_DIR.exists():
    shutil.rmtree(OUT_DIR)
OUT_DIR.mkdir(parents=True, exist_ok=True)

REAL_HOME = Path.home()
WATCHED_PERSONAL_PATHS = [
    REAL_HOME / ".claude/settings.json",
    REAL_HOME / ".claude/skills/fugue/SKILL.md",
    REAL_HOME / ".codex/hooks.json",
    REAL_HOME / ".agents/skills/fugue/SKILL.md",
    REAL_HOME / ".config/starship.toml",
    REAL_HOME / "Library/Preferences/local.fugue.terminal.plist",
]


def file_fingerprint(p: Path):
    if not p.exists():
        return {"exists": False}
    st = p.stat()
    h = hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else "dir"
    return {"exists": True, "size": st.st_size, "mtime_ns": st.st_mtime_ns, "sha256": h}


before_personal = {str(p): file_fingerprint(p) for p in WATCHED_PERSONAL_PATHS}

short_id = uuid.uuid4().hex[:8]
sandbox = Path(f"/tmp/fugue-e2e-{short_id}")
sandbox.mkdir(parents=True, mode=0o700)
sandbox = sandbox.resolve()
iso_home = sandbox / "home"
iso_state = sandbox / "state"
iso_home.mkdir(parents=True, mode=0o700)
iso_state.mkdir(parents=True, mode=0o700)

# Copy user's starship.toml read-only into isolated HOME if present so Starship renders identically
real_starship = REAL_HOME / ".config/starship.toml"
if real_starship.is_file():
    (iso_home / ".config").mkdir(parents=True, exist_ok=True)
    shutil.copy2(real_starship, iso_home / ".config/starship.toml")

(iso_home / ".zshrc").write_text(
    'export LANG=en_US.UTF-8\n'
    'export LC_ALL=en_US.UTF-8\n'
    'if command -v starship >/dev/null 2>&1; then\n'
    '  eval "$(starship init zsh)"\n'
    'fi\n'
)

lua_dir = iso_state / "config/fugue"
lua_dir.mkdir(parents=True, exist_ok=True)
(lua_dir / "init.lua").write_text(
    """
fugue.action {
    name = "e2e_lua_palette",
    title = "Lua: Verify Isolated Session",
    category = "Developer",
    description = "Zero-argument Lua action visible in Command Palette",
    run = function(ctx)
        return { palette_ready = true, origin = ctx.origin }
    end
}

fugue.action {
    name = "e2e_lua_hello",
    title = "E2E Lua Hello",
    description = "Shipping GUI walkthrough Lua verification action",
    args = {
        count = "integer",
        note = "string?"
    },
    run = function(ctx, args)
        return { ok_lua = true, origin = ctx.origin, count = args.count + 10, note = args.note or "shipping" }
    end
}
"""
)

for sample_rel in ["projects/fugue-demo/README.md", "notes/架构说明.md", "scripts/deploy.sh"]:
    sample_path = iso_home / sample_rel
    sample_path.parent.mkdir(parents=True, exist_ok=True)
    sample_path.write_text("# sample\n")


def fnv1a_suite(resolved_state_dir: Path) -> str:
    h = 0xCBF29CE484222325
    for b in str(resolved_state_dir.resolve()).encode("utf-8"):
        h ^= b
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"local.fugue.state.{h:016x}"


suite_name = fnv1a_suite(iso_state)

env = os.environ.copy()
for k in ["FUGUE_SOCKET", "FUGUE_PANE", "FUGUE_CLI", "FUGUE_STATE_DIR"]:
    env.pop(k, None)
env["HOME"] = str(iso_home)
env["ZDOTDIR"] = str(iso_home)
env["LANG"] = "en_US.UTF-8"

proc = subprocess.Popen(
    [str(APP_BIN), "--state-dir", str(iso_state), "--cwd", str(iso_home)],
    env=env,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
pid = proc.pid

report = {
    "pid": pid,
    "sandbox": str(sandbox),
    "isolatedHome": str(iso_home),
    "isolatedStateDir": str(iso_state),
    "preferencesSuite": suite_name,
    "shippingBinarySHA256": hashlib.sha256(APP_BIN.read_bytes()).hexdigest(),
    "screenshots": [],
    "checks": {},
    "passed": False,
}


def helper(*args, timeout=15):
    res = subprocess.run(
        [str(HELPER_BIN), str(pid), *args],
        capture_output=True,
        text=True,
        cwd=ROOT,
        timeout=timeout,
    )
    assert res.returncode == 0, f"Helper {args} failed: stdout={res.stdout} stderr={res.stderr}"
    line = res.stdout.strip().splitlines()[-1] if res.stdout.strip() else "{}"
    return json.loads(line)


def cli(*args, json_out=True, timeout=10):
    cmd = [str(CLI_BIN), "--state-dir", str(iso_state), *args]
    if json_out and "--json" not in cmd:
        cmd.append("--json")
    res = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=timeout)
    assert res.returncode == 0, f"CLI {args} failed ({res.returncode}): stdout={res.stdout} stderr={res.stderr}"
    return json.loads(res.stdout) if json_out else res.stdout


def snap(name: str, kind: str = "workspace"):
    out = OUT_DIR / name
    info = helper("capture", kind, str(out))
    assert out.exists() and out.stat().st_size > 1000, f"Empty screenshot {out}"
    report["screenshots"].append({"name": name, "kind": kind, "path": str(out), "width": info["width"], "height": info["height"]})
    return str(out)


def descendants(root_pid: int) -> set[int]:
    res = subprocess.run(["ps", "-axo", "pid=,ppid="], capture_output=True, text=True, check=True)
    children_map: dict[int, list[int]] = {}
    for line in res.stdout.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
            children_map.setdefault(int(parts[1]), []).append(int(parts[0]))
    seen: set[int] = set()
    stack = list(children_map.get(root_pid, []))
    while stack:
        cur = stack.pop()
        if cur not in seen:
            seen.add(cur)
            stack.extend(children_map.get(cur, []))
    return seen


tracked_children: set[int] = set()

try:
    # Wait for control.sock inside isolated state-dir
    sock_path = iso_state / "control.sock"
    deadline = time.monotonic() + 8.0
    while not sock_path.exists() and time.monotonic() < deadline:
        assert proc.poll() is None, f"Fugue exited early: {proc.stderr.read()}"
        time.sleep(0.05)
    assert sock_path.exists(), f"Control socket not created at {sock_path}"

    act = helper("activate")
    report["checks"]["initialWindowTitle"] = act.get("title")
    tracked_children.update(descendants(pid))

    # Wait for initial shell prompt (Starship!) to settle
    ls0 = cli("ls")
    sess0 = ls0["sessions"][0]
    win0 = sess0["windows"][0]
    blk0 = win0["blocks"][0]["block_id"]
    assert "-" in sess0["label"], f"Expected workspace slug, got {sess0['label']}"
    report["checks"]["initialSlug"] = sess0["label"]

    time.sleep(1.2)
    # Send showcase output (CJK + Powerline + Blocks + Nerd Font icons + TrueColor) into the live zsh+starship shell!
    showcase_cmd = (
        "printf '\\n\\033[1;34m[Fugue 真机 GUI 多语言与符号验收]\\033[0m 中文 日本語 한국어 🚀\\n"
        "Powerline: \\033[38;2;22;93;255m\\ue0b6\\033[48;2;22;93;255;38;2;255;255;255m \\U000f0035 ~ \\033[0m\\033[38;2;22;93;255m\\ue0b4\\033[0m "
        "\\033[48;2;40;167;69;38;2;255;255;255m \\ue702 main \\033[48;2;111;66;193;38;2;40;167;69m\\ue0b0\\033[38;2;255;255;255m \\uf113 v0.1.0 \\033[0m\\033[38;2;111;66;193m\\ue0b0\\033[0m\\n"
        "Blocks: \\033[38;2;166;227;161m▁▂▃▄▅▆▇█ ✔\\033[0m  Link: https://example.com/fugue\\n'"
    )
    cli("send", showcase_cmd, "--enter", "-b", blk0)
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        cap = cli("capture", "-b", blk0)["text"]
        if "多语言与符号验收" in cap and "▁▂▃▄▅▆▇█" in cap:
            break
        time.sleep(0.1)
    time.sleep(0.5)  # allow trailing starship prompt to render

    # 01: Light Mode + Starship + CJK + Powerline + Blocks
    helper("menu", "View", "Customize View", "Color Scheme", "Light")
    time.sleep(0.35)
    snap("01-starship-showcase-light.png", "workspace")

    # 02: Dark Mode on same live terminal
    helper("menu", "View", "Customize View", "Color Scheme", "Dark")
    time.sleep(0.35)
    snap("02-starship-showcase-dark.png", "workspace")

    # Switch back to Light for splits, floating, zoom
    helper("menu", "View", "Customize View", "Color Scheme", "Light")
    time.sleep(0.25)

    # 03: Split Right + Split Down (3 panes with headers & inactive fade)
    sp_right = cli("split", "right", "-b", blk0, "--ratio", "50")
    blk_right = sp_right["block_id"]
    cli("send", "printf '\\033[1;32mRight Pane — Build Runner\\033[0m\\n'", "--enter", "-b", blk_right)
    sp_down = cli("split", "down", "-b", blk_right, "--ratio", "50")
    blk_down = sp_down["block_id"]
    cli("send", "printf '\\033[1;35mBottom-Right Pane — Logs\\033[0m\\n'", "--enter", "-b", blk_down)
    tracked_children.update(descendants(pid))
    time.sleep(0.6)
    snap("03-splits-headers-light.png", "workspace")

    # 04: Float Pane -> screenshot -> Dock Pane
    helper("menu", "View", "Pane", "Float / Dock Pane")
    time.sleep(0.45)
    snap("04-floating-pane.png", "workspace")
    helper("menu", "View", "Pane", "Float / Dock Pane")
    time.sleep(0.45)

    # 05: Zoom Pane -> screenshot -> Restore Pane
    helper("menu", "View", "Pane", "Zoom / Restore Pane")
    time.sleep(0.40)
    snap("05-zoomed-pane.png", "workspace")
    helper("menu", "View", "Pane", "Zoom / Restore Pane")
    time.sleep(0.40)

    # Close extra panes in tab 1 so Find & Path Browser have a clean full viewport
    cli("block", "close", blk_down)
    cli("block", "close", blk_right)
    time.sleep(0.35)

    # 06: Create named tabs + Left Sidebar + Activity Popover
    tab2 = cli("window", "new", "Build & QA", "--focus=false", "-c", str(iso_home))["window_id"]
    tab3 = cli("window", "new", "汉语标签页", "--focus=false", "-c", str(iso_home))["window_id"]
    tracked_children.update(descendants(pid))
    helper("menu", "View", "Customize View", "Tab Style", "Left Side")
    time.sleep(0.40)
    helper("menu", "View", "Activity")
    time.sleep(0.35)
    snap("06-sidebar-left-tabs-activity.png", "workspace")
    # Dismiss Activity popover with Escape
    helper("key", "53")
    time.sleep(0.25)

    # 07: Right Sidebar + Compact Pane Style
    helper("menu", "View", "Customize View", "Tab Style", "Right Side")
    helper("menu", "View", "Customize View", "Pane Style", "Compact")
    time.sleep(0.45)
    snap("07-sidebar-right-compact.png", "workspace")

    # Restore Above tabs + Comfortable density
    helper("menu", "View", "Customize View", "Tab Style", "Above")
    helper("menu", "View", "Customize View", "Pane Style", "Comfortable")
    time.sleep(0.40)

    # 08: Find in Scrollback
    helper("menu", "Edit", "Find in Scrollback")
    time.sleep(0.25)
    helper("type", "Powerline")
    time.sleep(0.35)
    snap("08-terminal-find-search.png", "workspace")
    helper("key", "53")  # Escape closes Find
    time.sleep(0.25)

    # 09: Insert Path… local Path Browser overlay
    helper("menu", "Edit", "Insert Path…")
    time.sleep(0.35)
    snap("09-insert-path-browser.png", "workspace")
    helper("key", "53")  # Escape closes Path Browser
    time.sleep(0.25)

    # 10: Command Palette (with custom Lua action search!)
    helper("menu", "View", "Command Palette")
    time.sleep(0.30)
    helper("type", "Lua")
    time.sleep(0.25)
    snap("10-command-palette-lua.png", "workspace")
    helper("key", "53")  # Clear query
    time.sleep(0.15)
    helper("key", "53")  # Close Command Palette
    time.sleep(0.25)

    # 11: Glass (Tinted Dark — tintWithTheme defaults to True)
    helper("menu", "View", "Customize View", "Color Scheme", "Dark")
    helper("menu", "View", "Customize View", "Interface Style", "Glass")
    time.sleep(0.45)
    snap("11-glass-tinted-dark.png", "workspace")

    # 12: Glass (Light)
    helper("menu", "View", "Customize View", "Color Scheme", "Light")
    time.sleep(0.45)
    snap("12-glass-tinted-light.png", "workspace")

    # Restore Classic before Settings walkthrough
    helper("menu", "View", "Customize View", "Interface Style", "Classic")
    time.sleep(0.30)

    # 13: Open Settings -> Interface page
    helper("menu", "Fugue", "Settings…")
    time.sleep(0.45)
    snap("13-settings-interface.png", "settings")

    # 14: Customize Pane Behavior subpage -> enable Focus follows mouse & Highlight active pane
    helper("ax-click", "fugue-customize-pane-behavior")
    time.sleep(0.30)
    ffm = helper("ax-info", "fugue-focus-follows-mouse")
    if ffm.get("bool") is False:
        helper("ax-click", "fugue-focus-follows-mouse")
    hap = helper("ax-info", "fugue-highlight-active-pane")
    if hap.get("bool") is False:
        helper("ax-click", "fugue-highlight-active-pane")
    time.sleep(0.25)
    snap("14-settings-pane-behavior.png", "settings")

    # 15: Settings -> Themes + Custom Theme Editor sheet
    helper("ax-click", "fugue-settings-page-themes")
    time.sleep(0.35)
    snap("15-settings-themes.png", "settings")
    helper("ax-click", "fugue-theme-new-light")
    time.sleep(0.40)
    snap("15b-theme-editor-sheet.png", "settings")
    helper("ax-click", "fugue-theme-editor-cancel")
    time.sleep(0.30)

    # 16 & 17: Settings -> Terminal (top & scrolled bottom Selection preview)
    helper("ax-click", "fugue-settings-page-terminal")
    time.sleep(0.35)
    ic_info = helper("ax-info", "fugue-improve-contrast")
    report["checks"]["defaultImproveContrastInGUI"] = ic_info.get("bool")
    assert ic_info.get("bool") is False, f"Expected Improve text contrast default off, got {ic_info}"
    snap("16-settings-terminal-top.png", "settings")
    helper("ax-scroll", "settings", "-320")
    helper("ax-scroll", "settings", "-320")
    time.sleep(0.30)
    snap("17-settings-terminal-selection.png", "settings")

    # 18: Settings -> Shortcuts
    helper("ax-click", "fugue-settings-page-shortcuts")
    time.sleep(0.35)
    err_info = helper("ax-info", "fugue-shortcuts-config-error")
    assert not err_info.get("found"), f"Unexpected Lua config error: {err_info}"
    snap("18-settings-shortcuts.png", "settings")

    # 19: Settings -> Agent Integrations (install into isolated --state-dir!)
    helper("ax-click", "fugue-settings-page-integrations")
    time.sleep(0.35)
    ag_info = helper("ax-info", "fugue-agent-integrations-enabled")
    if ag_info.get("bool") is False:
        helper("ax-click", "fugue-agent-integrations-enabled")
        time.sleep(0.8)
    snap("19-settings-agent-integrations.png", "settings")
    assert (iso_state / ".claude/skills/fugue/SKILL.md").is_file(), "Expected Claude skill in isolated state-dir"
    assert (iso_state / ".agents/skills/fugue/SKILL.md").is_file(), "Expected Agents skill in isolated state-dir"
    report["checks"]["isolatedAgentIntegrationInstalled"] = True

    # 20: Settings -> Notifications
    helper("ax-click", "fugue-settings-page-notifications")
    time.sleep(0.35)
    snap("20-settings-notifications.png", "settings")

    # 21: Settings -> Developer (enable Developer Mode + Show Details)
    helper("ax-click", "fugue-settings-page-developer")
    time.sleep(0.30)
    dev_info = helper("ax-info", "fugue-developer-enabled")
    if dev_info.get("bool") is False:
        helper("ax-click", "fugue-developer-enabled")
        time.sleep(0.25)
    helper("ax-click", "fugue-developer-details")
    time.sleep(0.20)
    snap("21-settings-developer.png", "settings")
    helper("ax-close", "settings")
    time.sleep(0.35)

    # 22: Active Pane Highlight on split workspace + Move Tab to New Window + About Fugue
    sp2 = cli("split", "right", "-b", blk0, "--ratio", "50")
    tracked_children.update(descendants(pid))
    time.sleep(0.45)
    snap("22-workspace-active-highlight.png", "workspace")

    # Tear off tab2 into a second WorkspaceWindow!
    cli("focus", tab2)
    time.sleep(0.25)
    helper("menu", "File", "Move Tab to New Window")
    time.sleep(0.50)
    wins_info = helper("windows")
    report["checks"]["windowsAfterTearOff"] = wins_info["count"]
    assert wins_info["count"] >= 2, f"Expected >=2 windows after Move Tab to New Window, got {wins_info}"
    snap("23-torn-off-second-window.png", "second")

    # Open About Fugue panel
    helper("menu", "Fugue", "About Fugue")
    time.sleep(0.40)
    snap("24-about-fugue.png", "about")

    # Verify CLI + Lua action + shortcut list + skill status over --state-dir
    assert "~" in report["checks"]["initialWindowTitle"], f"Expected ~ in window title, got {report['checks']['initialWindowTitle']}"
    actions_list = cli("actions")["actions"]
    fs_action = next(a for a in actions_list if a["name"] == "client.window.fullscreen.toggle")
    assert fs_action["shortcut"] == "⌃⌘F", f"Expected ⌃⌘F for Toggle Full Screen, got {fs_action}"
    report["checks"]["toggleFullScreenShortcut"] = fs_action["shortcut"]
    lua_res = cli("do", "e2e_lua_hello", "-b", blk0, "count=32", "note=gui-verified")
    assert lua_res["result"] == {"ok_lua": True, "origin": "cli", "count": 42, "note": "gui-verified"}, lua_res
    skill_status = cli("skill", "status")
    assert all(h["id"] in ["claude", "codex", "traex", "agy", "cursor"] for h in skill_status["harnesses"])
    report["checks"]["luaAndSkillCLIPassed"] = True

    # Clean Quit via Fugue -> Quit Fugue menu item
    helper("menu", "Fugue", "Quit Fugue")
    proc.wait(timeout=8)
    report["checks"]["cleanQuitExitCode"] = proc.returncode
    assert proc.returncode == 0, f"Expected exit code 0, got {proc.returncode}"
    report["scenarioPassed"] = True

finally:
    tracked_children.update(descendants(pid))
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=4)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=2)

    # Wait up to 3s for any PTY children to exit
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline:
        live = {int(x) for x in subprocess.run(["ps", "-axo", "pid="], capture_output=True, text=True).stdout.split() if x.isdigit()}
        if not (tracked_children & live):
            break
        time.sleep(0.05)
    live = {int(x) for x in subprocess.run(["ps", "-axo", "pid="], capture_output=True, text=True).stdout.split() if x.isdigit()}
    remaining = sorted(tracked_children & live)

    socket_removed = not (iso_state / "control.sock").exists()

    # Clean up isolated UserDefaults suite & temp sandbox
    subprocess.run(["defaults", "delete", suite_name], capture_output=True)
    shutil.rmtree(sandbox, ignore_errors=True)

    after_personal = {str(p): file_fingerprint(p) for p in WATCHED_PERSONAL_PATHS}
    personal_untouched = before_personal == after_personal

    report.update(
        exitCode=proc.returncode,
        socketRemoved=socket_removed,
        remainingChildren=remaining,
        personalConfigUntouched=personal_untouched,
        screenshotCount=len(report["screenshots"]),
    )
    report["passed"] = (
        bool(report.get("scenarioPassed"))
        and proc.returncode == 0
        and socket_removed
        and not remaining
        and personal_untouched
    )
    (OUT_DIR / "report.json").write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    print(json.dumps({k: v for k, v in report.items() if k != "screenshots"}, indent=2, ensure_ascii=False))

assert report["passed"], f"Walkthrough failed: {report}"
