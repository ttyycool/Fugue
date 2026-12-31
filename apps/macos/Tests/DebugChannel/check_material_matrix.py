"""Compare qualified owned captures with the frozen, backdrop-scoped reference matrix."""
import argparse,json
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4]
def check(paths,tolerance=3):
 reference=json.loads((ROOT/'apps/macos/Tests/FugueTests/Fixtures/reference-native-material-matrix-1696.json').read_text());result={'scope':reference['inactiveScope'],'limit':reference['limit'],'tolerancePerChannel':tolerance,'samples':[],'passed':True}
 for path in paths:
  evidence=json.loads(Path(path).read_text());assert evidence['passed']and evidence['exitCode']==0 and evidence['socketRemoved']and not evidence['remainingChildren']
  assert len(evidence['samples'])==12
  for sample in evidence['samples']:
   scheme=sample['appearance'];name=sample['name'];expected=reference['samples'][scheme][name];delta={role:max(abs(a-b)for a,b in zip(sample['pixels'][role],rgb))for role,rgb in expected.items()}
   assert sample['mainFocused']==sample['windowActive']
   expectedAlpha=reference['contentAlpha']['active']if sample['mainFocused']else reference['contentAlpha']['nativePaneGlassInactive']if name.startswith('paneGlass')else reference['contentAlpha']['plainInactive'][scheme]
   assert abs(sample['viewAlpha']-expectedAlpha)<.001
   glass=not name.startswith('classic');paneGlass=name.startswith('paneGlass');visible=[m for m in sample['materials']if m['visible']]
   if glass:assert any(m['role']=='window'and m['kind']=='visualEffect'for m in visible)
   if glass:assert any(m['role']=='pane'and m['kind']==('liquidGlass'if paneGlass else'paint')for m in visible)
   # Source cell colors independently qualify content alpha, not just surfaces.
   from PIL import Image
   image=Image.open(sample['path']).convert('RGB')
   for stripe,y in [('rgbSame',294),('paletteSame',350),('inverse',406),('rgbOther',462)]:
    actual=image.getpixel((800,y));expectedProgram=reference['programSamples'][scheme][name][stripe]
    delta['program-'+stripe]=max(abs(a-b)for a,b in zip(actual,expectedProgram))
   maximum=max(delta.values());result['samples'].append({'appearance':scheme,'name':name,'delta':delta,'maxDelta':maximum});result['passed'] &= maximum<=tolerance
 result['maxDelta']=max(s['maxDelta']for s in result['samples']);return result
if __name__=='__main__':
 parser=argparse.ArgumentParser();parser.add_argument('captures',nargs='+',type=Path);parser.add_argument('--output',type=Path,required=True);args=parser.parse_args();result=check(args.captures);args.output.write_text(json.dumps(result,indent=2)+'\n');print(json.dumps({k:v for k,v in result.items()if k!='samples'},indent=2));raise SystemExit(0 if result['passed']else 1)
