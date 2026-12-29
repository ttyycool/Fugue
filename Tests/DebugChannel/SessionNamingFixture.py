"""Executes installed SessionStart/skill guide and inherited rename inside a live PTY."""
import json, os, re, select, subprocess, sys, time, tty
from pathlib import Path

tty.setraw(0)
root = Path(sys.argv[1])
cli = os.environ["FUGUE_CLI"]


def wait_file(path: Path, deadline: float):
    while time.monotonic() < deadline:
        if path.exists():
            return
        time.sleep(0.03)
    raise TimeoutError(f"Timed out waiting for {path}")


def run_installed():
    context = json.loads(subprocess.check_output([cli, "whoami", "--json"], text=True, timeout=5))
    settings = json.loads((root / ".claude/settings.local.json").read_text())
    hooks = [
        h
        for group in settings["hooks"]["SessionStart"]
        for h in group["hooks"]
        if h.get("command", "").endswith("# fugue-managed-session-start-v1")
    ]
    assert len(hooks) == 1
    hook = subprocess.run(["/bin/sh", "-c", hooks[0]["command"]], capture_output=True, text=True, timeout=6)
    assert hook.returncode == 0 and all(context[k] in hook.stdout for k in ["block_id", "window_id", "session_id"])
    entry = (root / ".agents/skills/fugue/SKILL.md").read_text()
    command = re.search(r"```sh\n(.*?)\n```", entry, re.S)[1]
    guide = subprocess.run(["/bin/sh", "-c", command], capture_output=True, text=True, timeout=5)
    assert guide.returncode == 0 and "# Fugue" in guide.stdout
    return {"context": context, "hook": hook.stdout, "guide": guide.stdout}


deadline = time.monotonic() + 45
os.write(1, b"NAMING_FIXTURE_READY\r\n")

wait_file(root / "phase-on.go", deadline)
on_data = run_installed()
renamed = json.loads(
    subprocess.check_output([cli, "session", "rename", "--json", "  fix-login-redirect  "], text=True, timeout=5)
)
on_data["renamed"] = renamed
tmp_on = root / "phase-on.pending"
tmp_on.write_text(json.dumps(on_data, indent=2) + "\n")
tmp_on.replace(root / "phase-on.json")

wait_file(root / "phase-off.go", deadline)
off_data = run_installed()
tmp_off = root / "phase-off.pending"
tmp_off.write_text(json.dumps(off_data, indent=2) + "\n")
tmp_off.replace(root / "phase-off.json")
os.write(1, b"NAMING_FIXTURE_DONE\r\n")
while time.monotonic() < deadline:
    if select.select([0], [], [], 0.1)[0] and not os.read(0, 4096):
        break

