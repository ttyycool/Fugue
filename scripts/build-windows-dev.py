"""Build the native Windows development clients, tray, CLI and daemon as one folder.

Run python scripts/build-windows-dev.py [--offline] with native MSVC Rust and
the Ghostty VT SDK from scripts/build-server.ps1 or FUGUE_GHOSTTY_VT_DIR.
The build does not launch the desktop, register a service or restart a daemon.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[1]


def build(project, bins, env, *, offline, release=False, frontend=None):
    args = ["cargo", "build", "--locked", "--message-format=json-render-diagnostics"]
    if offline:
        args.append("--offline")
    if release:
        args.append("--release")
    if frontend == "agents-ui" and not release:
        args.extend(["--profile", "agents-dev"])
    if frontend:
        args.extend(["--no-default-features", "--features", frontend])
    for name in bins:
        args.extend(["--bin", name])
    result = subprocess.run(args, cwd=ROOT / project, env=env, check=True, stdout=subprocess.PIPE)
    # Use the paths reported by Cargo, including a custom target directory.
    outputs = {}
    for line in result.stdout.splitlines():
        event = json.loads(line)
        if event["reason"] == "compiler-artifact" and event.get("executable"):
            name = event["target"]["name"]
            if name in bins:
                outputs[name] = Path(event["executable"])
    if set(outputs) != set(bins):
        raise RuntimeError(f"Missing outputs for {project}: {set(bins) - outputs.keys()}")
    return outputs


def build_frontends(env, *, offline):
    # Cargo unifies features within an invocation. Build separately so the
    # terminal never links Deck/WebView2 and Agents omits the terminal view.
    gui = build("apps/windows", ["fugue-gpui"], env, offline=offline, frontend="terminal-ui")
    agents = build("apps/windows", ["fugue-agents-gpui"], env, offline=offline, frontend="agents-ui")
    return gui["fugue-gpui"], agents["fugue-agents-gpui"]


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.digest()


def retry_sharing_violation(operation, *args):
    # The executable may still be mapped briefly after --version exits.
    for delay in (0.05, 0.1, 0.2, 0.4, 0.8):
        try:
            return operation(*args)
        except PermissionError as error:
            if getattr(error, "winerror", None) != 32:  # ERROR_SHARING_VIOLATION
                raise
            time.sleep(delay)
    return operation(*args)


def replace_file(source, target):
    retry_sharing_violation(source.replace, target)


def package(folder, gui, agents, server, cli, dll, host):
    # Windows names are case insensitive. The tray resolves the GUI one
    # directory above the CLI. Terminals need the CLI next to the server.
    files = {
        "Fugue.exe": gui,
        "Fugue Agents.exe": agents,
        "SymbolsNerdFont-LICENSE": ROOT / "shared/resources/SymbolFonts/SymbolsNerdFont-LICENSE",
        "server/fugue.exe": cli,
        "server/ghostty-vt.dll": dll,
        "server/Fugue Host.exe": host,
        "server/Fugue Server.exe": server,
    }
    folder.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=folder, prefix="staging-") as tmp:
        stage = Path(tmp)
        (stage / "server").mkdir()
        changed = []
        for name, source in files.items():
            shutil.copy2(source, stage / name)
            expected = digest(source)
            if digest(stage / name) != expected:
                raise RuntimeError(f"Copy failed for {name}")
            if not (folder / name).is_file() or digest(folder / name) != expected:
                changed.append(name)
        daemon = "server/Fugue Server.exe"
        probe = stage / daemon
        subprocess.run([str(probe), "--version"], check=True,
                       creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        if daemon not in changed:
            # An unchanged probe never goes through replace_file. Release
            # it before committing the GUI, while a failure is still safe.
            retry_sharing_violation(probe.unlink)
        (folder / "server").mkdir(exist_ok=True)
        # Preserve the previous set until every component has been installed.
        # A locked daemon must not leave a newer GUI and CLI behind.
        previous = stage / "previous"
        (previous / "server").mkdir(parents=True)
        for name in changed:
            if (folder / name).is_file():
                shutil.copy2(folder / name, previous / name)
        installed = []
        try:
            for name in changed:
                replace_file(stage / name, folder / name)
                installed.append(name)
        except OSError:
            for name in reversed(installed):
                if (previous / name).is_file():
                    replace_file(previous / name, folder / name)
                else:
                    (folder / name).unlink()
            raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--offline", action="store_true", help="Use the local Cargo cache")
    args = parser.parse_args()
    rust = subprocess.check_output(["rustc", "-vV"], text=True)
    host = next(line.split()[1] for line in rust.splitlines() if line.startswith("host:"))
    arch = {"x86_64-pc-windows-msvc": "x86_64", "aarch64-pc-windows-msvc": "arm64"}.get(host)
    if not arch or os.environ.get("CARGO_BUILD_TARGET", host) != host:
        parser.error("Use a native x64 or ARM64 Windows MSVC Rust toolchain.")
    cache = ROOT / ".cache"
    vt = Path(os.environ.get("FUGUE_GHOSTTY_VT_DIR") or cache / f"ghostty-vt-windows-{arch}").resolve()
    dll = vt / "bin/ghostty-vt.dll"
    if not dll.is_file():
        parser.error(f"Missing {dll}. Set FUGUE_GHOSTTY_VT_DIR to the dynamic Ghostty VT SDK.")
    env = dict(os.environ, FUGUE_GHOSTTY_VT_DIR=str(vt), CARGO_PROFILE_DEV_DEBUG="0")
    env.pop("FUGUE_GHOSTTY_STATIC", None)
    zig = cache / f"zig-{arch}-windows-0.17.0/zig.exe"
    if zig.is_file():
        env.setdefault("FUGUE_ZIG_BIN", str(zig))
    server = build("server", ["fugue-server", "fugue-host", "fugue"], env, offline=args.offline, release=True)
    gui, agents = build_frontends(env, offline=args.offline)
    output = ROOT / "dist/windows-dev"
    package(output, gui, agents, server["fugue-server"], server["fugue"], dll, server["fugue-host"])
    print(f"Windows development client ready in {output}")


if __name__ == "__main__":
    main()
