import unittest
from glass_motion_analysis import classify_boundary_gaps
class BoundaryCadenceTests(unittest.TestCase):
 def test_mid_motion_freeze_stays_a_failure_signal(self):
  active,tail=classify_boundary_gaps([{'elapsed':0,'right':600},{'elapsed':.25,'right':900},{'elapsed':.3,'right':1271}],1271,7)
  self.assertGreater(max(g['gap']for g in active),.12)
 def test_pixel_quantization_at_native_endpoint_remains_recorded(self):
  active,tail=classify_boundary_gaps([{'elapsed':.5,'right':1272},{'elapsed':.82,'right':1271}],1271,7)
  self.assertEqual(active,[]);self.assertAlmostEqual(tail[0]['gap'],.32)
if __name__=='__main__':unittest.main()
