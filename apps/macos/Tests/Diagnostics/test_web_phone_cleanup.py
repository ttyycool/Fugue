import runpy
import signal
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

PHONE = runpy.run_path(str(Path(__file__).resolve().parents[4] / 'scripts/web-phone.py'))


class WebPhoneCleanupTests(unittest.TestCase):
    def test_browser_timeout_does_not_skip_server_cleanup(self):
        phone = PHONE['Phone'](None)
        phone.browser = 'test'
        phone.server = Mock()
        phone.state_dir = Path('/tmp/fgph-fixture')
        with patch.object(PHONE['fr'], 'stop_scratch_servers') as stop, \
                patch.object(subprocess, 'run', side_effect=subprocess.TimeoutExpired('close', 30)):
            with self.assertRaises(subprocess.TimeoutExpired):
                phone.down()
            phone.server.terminate.assert_called_once()
            stop.assert_called_once_with(phone.state_dir)

    def test_termination_runs_finally_and_restores_signal_handlers(self):
        phone = PHONE['Phone'](None)
        before = signal.getsignal(signal.SIGTERM)
        with tempfile.TemporaryDirectory() as directory, \
                patch.object(tempfile, 'mkdtemp', return_value=directory), \
                patch.object(PHONE['fr'], 'stop_scratch_servers') as stop:
            def interrupt(*args, **kwargs):
                handler = signal.getsignal(signal.SIGTERM)
                self.assertTrue(callable(handler))
                handler(signal.SIGTERM, None)

            try:
                with patch.object(subprocess, 'Popen', side_effect=interrupt), self.assertRaises(SystemExit):
                    phone.up()
            finally:
                phone.down()
            stop.assert_called_once_with(Path(directory))
            self.assertEqual(signal.getsignal(signal.SIGTERM), before)
