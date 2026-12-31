import importlib.util
import copy
import json
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[4]
spec = importlib.util.spec_from_file_location('debug_driver', ROOT / 'scripts/fugue-debug.py')
driver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(driver)
fixture = json.loads((Path(__file__).with_name('motion-cadence-cases.json')).read_text())
CASES = {case['name']: case['sample'] for case in fixture['cases']}


class MotionCadenceTests(unittest.TestCase):
    def test_actual_sidebar_origin_is_required_even_when_width_matches(self):
        state = copy.deepcopy(fixture['endpoints']['sidebar'])
        self.assertTrue(driver.native_geometry_settled(state))
        state['panes'][0]['actual']['x'] += 1
        self.assertFalse(driver.native_geometry_settled(state))

    def test_zoom_uses_visible_canvas_instead_of_underlying_split_target(self):
        self.assertTrue(driver.native_geometry_settled(fixture['endpoints']['zoom']))

    def test_empty_native_presentation_is_not_a_settled_layout(self):
        self.assertFalse(driver.native_geometry_settled({'panes': []}))

    def test_real_off_restore_idle_tail_does_not_fail_motion(self):
        result = driver.motion_cadence(CASES['settled-off-tail'])
        self.assertTrue(result['motionWithinBudget'])
        self.assertFalse(result['allCallbacksWithinBudget'])
        self.assertEqual(len(result['settledTailGaps']), 1)

    def test_real_unfinished_sidebar_gap_remains_a_failure(self):
        result = driver.motion_cadence(CASES['unfinished-sidebar-gap'])
        self.assertFalse(result['motionWithinBudget'])
        self.assertEqual(len(result['activeGaps']), 1)

    def test_matching_bounds_do_not_skip_an_unfinished_fade(self):
        sample = copy.deepcopy(CASES['settled-off-tail'])
        sample['motionSettlingDuration'] = 1.0
        for frame in sample['frames']: frame['state']['animation'] = 'natural'
        self.assertFalse(driver.motion_cadence(sample)['motionWithinBudget'])

    def test_unknown_animated_settling_time_is_conservative(self):
        sample = copy.deepcopy(CASES['settled-off-tail'])
        for frame in sample['frames']: frame['state']['animation'] = 'natural'
        self.assertFalse(driver.motion_cadence(sample)['motionWithinBudget'])

    def test_nominal_spring_end_cannot_hide_actual_unfinished_geometry(self):
        sample = copy.deepcopy(CASES['unfinished-sidebar-gap'])
        sample['motionSettlingDuration'] = .1
        self.assertFalse(driver.motion_cadence(sample)['motionWithinBudget'])

    def test_sync_action_delay_is_not_hidden_by_a_settled_tail(self):
        sample = copy.deepcopy(CASES['settled-off-tail'])
        sample['actionDuration'] += .2
        for frame in sample['frames'][1:]: frame['elapsed'] += .2
        result = driver.motion_cadence(sample)
        self.assertFalse(result['motionWithinBudget'])
        self.assertTrue(result['slowAction'])


if __name__ == '__main__':
    unittest.main()
