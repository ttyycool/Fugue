"""Check the Windows GUI and CLI layout without opening windows or using a real profile."""
import importlib.util
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch


path = Path(__file__).resolve().parents[2] / "scripts/build-windows-dev.py"
spec = importlib.util.spec_from_file_location("windows_dev", path)
windows_dev = importlib.util.module_from_spec(spec)
spec.loader.exec_module(windows_dev)


class WindowsDevPackage(unittest.TestCase):
    def setUp(self):
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        root = Path(scratch.name)
        self.dest = root / "dist"
        self.inputs = [root / name for name in ("gui", "agents", "daemon", "cli", "dll", "host")]
        for source in self.inputs:
            source.write_bytes(source.name.encode())

    @patch.object(windows_dev.subprocess, "run")
    def test_frontends_build_with_disjoint_features(self, run):
        def artifact(command, **kwargs):
            name = command[command.index("--bin") + 1]
            return windows_dev.subprocess.CompletedProcess(command, 0, stdout=json.dumps({
                "reason": "compiler-artifact", "target": {"name": name},
                "executable": str(self.dest / (name + ".exe")),
            }).encode())

        run.side_effect = artifact
        outputs = windows_dev.build_frontends({}, offline=True)
        self.assertEqual(run.call_count, 2)
        roles = [("fugue-gpui", "terminal-ui"), ("fugue-agents-gpui", "agents-ui")]
        for (name, feature), output, call in zip(roles, outputs, run.call_args_list):
            args = call.args[0]
            self.assertIn("--no-default-features", args)
            self.assertEqual(args.count("--features"), 1)
            self.assertEqual(args[args.index("--features") + 1], feature)
            if feature == "agents-ui":
                self.assertEqual(args[args.index("--profile") + 1], "agents-dev")
            else:
                self.assertNotIn("--profile", args)
            self.assertEqual(args.count("--bin"), 1)
            self.assertEqual(output, self.dest / (name + ".exe"))

    @patch.object(windows_dev.subprocess, "run")
    def test_gui_and_cli_are_separate_and_version_check_is_headless(self, run):
        windows_dev.package(self.dest, *self.inputs)
        self.assertEqual((self.dest / "Fugue.exe").read_bytes(), b"gui")
        self.assertEqual((self.dest / "Fugue Agents.exe").read_bytes(), b"agents")
        self.assertEqual((self.dest / "server/fugue.exe").read_bytes(), b"cli")
        self.assertEqual((self.dest / "server/Fugue Server.exe").read_bytes(), b"daemon")
        self.assertEqual((self.dest / "server/ghostty-vt.dll").read_bytes(), b"dll")
        self.assertEqual((self.dest / "server/Fugue Host.exe").read_bytes(), b"host")
        license_file = "SymbolsNerdFont-LICENSE"
        original = windows_dev.ROOT / "shared/resources/SymbolFonts" / license_file
        self.assertEqual((self.dest / license_file).read_bytes(), original.read_bytes())
        run.assert_called_once()
        args = run.call_args.args[0]
        self.assertEqual(Path(args[0]).name, "Fugue Server.exe")
        self.assertEqual(args[1:], ["--version"])
        self.assertEqual(run.call_args.kwargs["creationflags"],
                         getattr(windows_dev.subprocess, "CREATE_NO_WINDOW", 0))

    @patch.object(windows_dev.subprocess, "run")
    def test_failed_server_check_keeps_previous_package(self, run):
        windows_dev.package(self.dest, *self.inputs)
        self.inputs[0].write_bytes(b"new GUI")
        run.side_effect = windows_dev.subprocess.CalledProcessError(1, "version")
        with self.assertRaises(windows_dev.subprocess.CalledProcessError):
            windows_dev.package(self.dest, *self.inputs)
        self.assertEqual((self.dest / "Fugue.exe").read_bytes(), b"gui")
        self.assertFalse(list(self.dest.glob("staging-*")))

    @patch.object(windows_dev.subprocess, "run")
    @patch.object(windows_dev.time, "sleep")
    def test_transient_version_lock_retries_only_the_daemon(self, sleep, run):
        replace = Path.replace
        attempts = []

        def mapped_once(source, target):
            if target.name == "Fugue Server.exe":
                attempts.append(source)
                if len(attempts) == 1:
                    error = PermissionError("still mapped")
                    error.winerror = 32
                    raise error
            return replace(source, target)

        with patch.object(Path, "replace", mapped_once):
            windows_dev.package(self.dest, *self.inputs)
        self.assertEqual(len(attempts), 2)
        run.assert_called_once()
        sleep.assert_called_once()
        self.assertEqual((self.dest / "server/Fugue Server.exe").read_bytes(), b"daemon")
        self.assertFalse(list(self.dest.glob("staging-*")))

    @patch.object(windows_dev.subprocess, "run")
    @patch.object(windows_dev.time, "sleep")
    def test_unchanged_daemon_retries_probe_cleanup_before_gui_update(self, sleep, run):
        windows_dev.package(self.dest, *self.inputs)
        self.inputs[0].write_bytes(b"new GUI")
        unlink = Path.unlink
        attempts = []

        def mapped_once(source, *args, **kwargs):
            if source.name == "Fugue Server.exe":
                self.assertEqual(source, Path(run.call_args.args[0][0]))
                self.assertEqual((self.dest / "Fugue.exe").read_bytes(), b"gui")
                attempts.append(source)
                if len(attempts) == 1:
                    error = PermissionError("still mapped")
                    error.winerror = 32
                    raise error
            return unlink(source, *args, **kwargs)

        with patch.object(Path, "unlink", mapped_once):
            windows_dev.package(self.dest, *self.inputs)
        self.assertEqual(len(attempts), 2)
        sleep.assert_called_once()
        self.assertEqual((self.dest / "Fugue.exe").read_bytes(), b"new GUI")
        self.assertEqual((self.dest / "server/Fugue Server.exe").read_bytes(), b"daemon")
        self.assertFalse(list(self.dest.glob("staging-*")))

    @patch.object(windows_dev.subprocess, "run")
    @patch.object(windows_dev.time, "sleep")
    def test_persistent_lock_restores_existing_files_and_removes_new_ones(self, sleep, run):
        windows_dev.package(self.dest, *self.inputs)
        (self.dest / "server/fugue.exe").unlink()
        for source in self.inputs:
            source.write_bytes(b"new")
        replace = Path.replace

        def locked_daemon(source, target):
            if target.name == "Fugue Server.exe":
                error = PermissionError("locked")
                error.winerror = 32
                raise error
            return replace(source, target)

        with patch.object(Path, "replace", locked_daemon), self.assertRaises(PermissionError):
            windows_dev.package(self.dest, *self.inputs)
        self.assertEqual(sleep.call_count, 5)
        self.assertEqual((self.dest / "Fugue.exe").read_bytes(), b"gui")
        self.assertEqual((self.dest / "server/Fugue Server.exe").read_bytes(), b"daemon")
        self.assertEqual((self.dest / "server/ghostty-vt.dll").read_bytes(), b"dll")
        self.assertEqual((self.dest / "Fugue Agents.exe").read_bytes(), b"agents")
        self.assertEqual((self.dest / "server/Fugue Host.exe").read_bytes(), b"host")
        self.assertFalse((self.dest / "server/fugue.exe").exists())
        self.assertFalse(list(self.dest.glob("staging-*")))

    @patch.object(windows_dev.subprocess, "run")
    def test_running_agents_rolls_back_terminal_update(self, run):
        windows_dev.package(self.dest, *self.inputs)
        self.inputs[0].write_bytes(b"updated terminal")
        self.inputs[1].write_bytes(b"updated agents")
        replace = Path.replace

        def mapped(source, target):
            if target.name == "Fugue Agents.exe":
                raise PermissionError("Agents is open")
            return replace(source, target)

        with patch.object(Path, "replace", mapped), self.assertRaises(PermissionError):
            windows_dev.package(self.dest, *self.inputs)
        self.assertEqual((self.dest / "Fugue.exe").read_bytes(), b"gui")
        self.assertEqual((self.dest / "Fugue Agents.exe").read_bytes(), b"agents")
        self.assertFalse(list(self.dest.glob("staging-*")))

    @patch.object(windows_dev.time, "sleep")
    def test_access_denied_is_not_retried(self, sleep):
        with patch.object(Path, "replace", side_effect=PermissionError("denied")):
            with self.assertRaises(PermissionError):
                windows_dev.replace_file(self.inputs[0], self.dest / "Fugue.exe")
        sleep.assert_not_called()


if __name__ == "__main__":
    unittest.main()
