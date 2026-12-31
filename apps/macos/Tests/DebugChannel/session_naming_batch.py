"""One foreground lease: native session-naming switch, live hook/guide, CLI rename and titles."""
import hashlib, importlib.util, json, os, subprocess, time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
os.chdir(ROOT)
spec = importlib.util.spec_from_file_location("d", ROOT / "scripts/fugue-debug.py")
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)

d.require_interactive_desktop(False, optimized=True)
assert all(
    q.stat().st_mtime <= d.APP.stat().st_mtime for q in (ROOT / "apps/macos/Sources").rglob("*") if q.is_file()
), "Stale candidate"
assert (
    (ROOT / ".cache/debug/settings-navigation-ui").stat().st_mtime
    >= (ROOT / "apps/macos/Tests/DebugChannel/SettingsNavigationNativeUI.swift").stat().st_mtime
)

CLI = ROOT / ".cache/debug/FugueDebug.app/Contents/Resources/bin/fugue"
s, p = d.launch(build=False, optimized=True)
children = set()
report = {
    "session": str(s),
    "pid": p.pid,
    "binarySHA256": hashlib.sha256(d.APP.read_bytes()).hexdigest(),
    "passed": False,
    "startedAt": time.time(),
    "phases": [],
    "cliResponses": [],
}


def raw(op, **fields):
    return d.exchange(s, {"op": op, **fields})


def state():
    return raw("state")["windows"][0]


def active():
    w = state()
    assert d.foreground_ready(w) or (
        w.get("active") and w.get("settingsWindow", {}).get("key")
    ), "Foreground lost; do not reacquire"


def settings(mode):
    active()
    raw("key", window=wid, keyCode=43, text=",", modifiers=["command"])
    d.wait_for(s, lambda v: v["windows"][0]["settingsWindow"].get("key"), "Settings key")
    output = s / (mode + ".json")
    r = subprocess.run(
        [str(ROOT / ".cache/debug/settings-navigation-ui"), str(p.pid), str(output), mode],
        capture_output=True,
        text=True,
        timeout=25,
    )
    value = json.loads(output.read_text())
    value.update(exit=r.returncode, stdout=r.stdout, stderr=r.stderr)
    report["phases"].append(value)
    assert r.returncode == 0 and value["passed"], value
    d.wait_for(
        s,
        lambda v: d.foreground_ready(v["windows"][0]) and not v["windows"][0]["settingsVisible"],
        "Settings returned",
    )
    return value


def cli(*args, check=True, require_active=True):
    if require_active:
        active()
    r = subprocess.run([str(CLI), *args], capture_output=True, text=True, cwd=s, timeout=8)
    if not check:
        return r
    assert r.returncode == 0, (args, r.stdout, r.stderr)
    value = json.loads(r.stdout)
    if value.get("protocol") == 1:
        report["cliResponses"].append(value)
    return value


try:
    for name in [".claude", ".codex"]:
        (s / name).mkdir(exist_ok=True)
    initial_setup = cli("skill", "setup", "--project", "--json", require_active=False)
    initial_status = cli("skill", "status", "--project", "--json", require_active=False)
    assert all(not h["session_naming"] for h in initial_status["harnesses"])
    assert 'fugue-stub: "2"' in (s / ".agents/skills/fugue/SKILL.md").read_text()

    subprocess.run([".cache/debug/activate-fugue-debug", str(p.pid)], check=True, capture_output=True)
    wid = state()["id"]
    d.wait_for_foreground(s, wid)
    report["foregroundStartedAt"] = time.time()

    before = state()
    default_name = before["workspaceName"]
    assert before["windowTitle"].endswith(" - " + default_name)
    sessions = cli("ls", "--socket", str(s / "local.sock"), "--json")["sessions"]
    sid = sessions[0]["session_id"]
    wid_tab = sessions[0]["windows"][0]["window_id"]
    orig_block = sessions[0]["windows"][0]["blocks"][0]["block_id"]

    split_created = cli(
        "split",
        "--socket",
        str(s / "local.sock"),
        "-b",
        orig_block,
        "--split",
        "right",
        "--json",
        "--",
        "/usr/bin/python3",
        "-u",
        str(ROOT / "apps/macos/Tests/DebugChannel/SessionNamingFixture.py"),
        str(s),
    )
    fixture_block = split_created["block_id"]
    d.wait_for(
        s,
        lambda v: "NAMING_FIXTURE_READY"
        in cli("capture", "--socket", str(s / "local.sock"), "-b", fixture_block, "--json")["text"],
        "Naming fixture ready",
    )

    settings("session-naming-on")
    assert state()["agentIntegrations"]["sessionNaming"] is True
    on_status = cli("skill", "status", "--project", "--json")
    assert all(h["session_naming"] for h in on_status["harnesses"])
    assert all(
        i["state"] in ["current", "unsupported"] for h in on_status["harnesses"] for i in h["items"]
    )
    report["statusOn"] = on_status

    (s / "phase-on.go").write_text("1")
    d.wait_for(s, lambda v: (s / "phase-on.json").exists(), "Hook/guide on and inherited rename")
    on_phase = json.loads((s / "phase-on.json").read_text())
    assert "Give the workspace a label describing the user's task" in on_phase["hook"]
    assert "fugue skill show --session-naming=true" in on_phase["hook"]
    assert "Give the workspace a label describing the user's task" in on_phase["guide"]
    assert on_phase["renamed"]["session_id"] == sid and on_phase["renamed"]["label"] == "fix-login-redirect"

    renamed_state = state()
    assert renamed_state["workspaceName"] == "fix-login-redirect"
    assert renamed_state["windowTitle"].endswith(" - fix-login-redirect")
    inspected = cli("session", "inspect", sid, "--socket", str(s / "local.sock"), "--json")["sessions"][0]
    assert inspected["label"] == "fix-login-redirect"
    assert inspected["windows"][0]["window_id"] == wid_tab
    assert [b["block_id"] for b in inspected["windows"][0]["blocks"]] == [orig_block, fixture_block]
    assert inspected["windows"][0]["layout"]["type"] == "split"

    dashed = cli(
        "session",
        "rename",
        sid,
        "--socket",
        str(s / "local.sock"),
        "--json",
        "--",
        "--leading-label",
    )
    assert dashed["label"] == "--leading-label"
    assert state()["workspaceName"] == "--leading-label"
    assert state()["windowTitle"].endswith(" - --leading-label")

    bad_ctrl = cli(
        "session", "rename", sid, "--socket", str(s / "local.sock"), "--json", "bad\nname", check=False
    )
    bad_len = cli(
        "session", "rename", sid, "--socket", str(s / "local.sock"), "--json", "x" * 129, check=False
    )
    assert bad_ctrl.returncode != 0 and bad_len.returncode != 0
    assert state()["workspaceName"] == "--leading-label"

    reset = cli("session", "rename", sid, "--socket", str(s / "local.sock"), "--json", "   ")
    assert reset["label"] == default_name
    assert state()["workspaceName"] == default_name
    assert state()["windowTitle"].endswith(" - " + default_name)

    settings("session-naming-off")
    assert state()["agentIntegrations"]["sessionNaming"] is False
    off_status = cli("skill", "status", "--project", "--json")
    assert all(not h["session_naming"] for h in off_status["harnesses"])
    report["statusOff"] = off_status

    (s / "phase-off.go").write_text("1")
    d.wait_for(s, lambda v: (s / "phase-off.json").exists(), "Hook/guide off")
    off_phase = json.loads((s / "phase-off.json").read_text())
    only_when_asked = "Rename the workspace only when the user asks, using the requested label."
    assert only_when_asked in off_phase["hook"] and only_when_asked in off_phase["guide"]
    assert "Give the workspace a label describing the user's task" not in off_phase["guide"]

    cli("kill", "--socket", str(s / "local.sock"), "-b", fixture_block, "--json")
    cli("skill", "remove", "--project", "--json")
    report["foregroundEndedAt"] = time.time()
    report["foregroundSeconds"] = round(report["foregroundEndedAt"] - report["foregroundStartedAt"], 2)
    report.update(
        scenarioPassed=True,
        nativeNamingSwitchOnOff=True,
        installedHookAndGuideOnOff=True,
        inheritedAndExplicitCLIRename=True,
        leadingDashAndBoundaryValidation=True,
        windowTitleAndSplitLayoutPreserved=True,
    )
except Exception as error:
    import traceback

    report.update(error=str(error), traceback=traceback.format_exc())
    try:
        report["failureState"] = raw("state")
    except Exception:
        pass
finally:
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
        time.sleep(0.05)
    report.update(
        exitCode=p.returncode,
        socketsRemoved=not (s / "control.sock").exists() and not (s / "local.sock").exists(),
        remainingChildren=sorted(children & d.live_pids()),
        finishedAt=time.time(),
    )
    report["passed"] = (
        bool(report.get("scenarioPassed"))
        and p.returncode == 0
        and report["socketsRemoved"]
        and not report["remainingChildren"]
    )
    (s / "session-naming-report.json").write_text(json.dumps(report, indent=2) + "\n")
    (ROOT / ".cache/session-naming-current-attempt.json").write_text(json.dumps(report, indent=2) + "\n")
    print(
        {
            k: v
            for k, v in report.items()
            if k not in ["failureState", "traceback", "phases", "statusOn", "statusOff", "cliResponses"]
        }
    )
assert report["passed"], report.get("error", "Session naming batch failed")
