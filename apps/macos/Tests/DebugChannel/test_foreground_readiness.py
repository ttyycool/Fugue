import importlib.util
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[4]
spec = importlib.util.spec_from_file_location('fugue_debug', ROOT / 'scripts/fugue-debug.py')
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)

class ForegroundReadinessTests(unittest.TestCase):
    def window(self, **fields):
        return {'id': 123, **dict.fromkeys(d.FOREGROUND_FIELDS, True), **fields}

    def replay(self, windows):
        calls = []
        source = iter(windows)
        def exchange(session, request):
            calls.append(request)
            return {'windows': next(source)}
        with patch.object(d, 'exchange', exchange), patch.object(d.time, 'sleep'):
            result = d.wait_for_foreground('/owned-fixture', 123)
        self.assertTrue(all(call['op'] == 'state' for call in calls), 'Readiness must not activate, send keys or mutate windows')
        return result, calls

    def test_app_activation_precedes_windowserver_visibility(self):
        target = self.window()
        result, calls = self.replay([[self.window(windowActive=False, occlusionVisible=False)], [target], [target]])
        self.assertEqual(result, target)
        self.assertEqual(len(calls), 3, 'A frontmost app acknowledgement is insufficient before window visibility settles')

    def test_foreign_window_and_transient_focus_do_not_satisfy_readiness(self):
        target = self.window()
        result, calls = self.replay([[self.window(id=456)], [target], [self.window(key=False)], [target], [target]])
        self.assertEqual(result['id'], 123)
        self.assertEqual(len(calls), 5)

    def test_missing_flags_are_ineligible(self):
        self.assertFalse(d.foreground_ready({'active': True, 'key': True}))
        for field in d.FOREGROUND_FIELDS:
            self.assertFalse(d.foreground_ready(self.window(**{field: False})))

if __name__ == '__main__':
    unittest.main()
