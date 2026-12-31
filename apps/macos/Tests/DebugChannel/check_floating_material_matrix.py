"""Compare owned floating group captures with the installed native material oracle."""
import argparse, json
from pathlib import Path
from PIL import Image
ROOT = Path(__file__).resolve().parents[4]

def check(paths, tolerance=3):
    reference=json.loads((ROOT/'apps/macos/Tests/FugueTests/Fixtures/reference-floating-material-matrix-1696.json').read_text())
    result=dict(scope=reference['scope'],limit=reference['limit'],tolerancePerChannel=tolerance,samples=[],passed=True)
    for path in paths:
        evidence=json.loads(Path(path).read_text())
        assert evidence.get('scenarioPassed') and evidence['exitCode']==0 and evidence['socketRemoved'] and not evidence['remainingChildren']
        cases=evidence['cases'];assert [c['name']for c in cases]==['comfortableGlass','comfortablePlain','compactGlass','compactPlain']
        identities={p['id']:p['viewIdentity']for p in cases[0]['state']['panes']}
        scheme=evidence['appearance']
        for case in cases:
            state=case['state'];assert all(state[k]for k in ['active','windowActive','key','visible','occlusionVisible'])
            assert identities=={p['id']:p['viewIdentity']for p in state['panes']}
            panes=state['panes'];base=[p for p in panes if not p['floating']];floats=sorted([p for p in panes if p['floating']],key=lambda p:p['actual']['y'])
            assert len(base)==1 and len(floats)==2 and floats[1]['focused']
            expected=reference['samples'][scheme][case['name']]
            actualAreas=[p['actual']for p in [base[0],*floats]]
            geometry=max(abs(a[k]-b[k])for a,b in zip(actualAreas,expected['areas'])for k in ['x','y','width','height'])
            image=Image.open(case['path']).convert('RGB');assert image.size==(2560,1600)
            pixels={k:image.getpixel((round(x*2),round(y*2)))for k,(x,y)in expected['points'].items()}
            delta={k:max(abs(a-b)for a,b in zip(pixels[k],rgb))for k,rgb in expected['pixels'].items()}
            visible=[m for m in state['materials']if m['visible']]
            glass=state['interfaceAppearance']['paneGlass'];compact=state['paneStyle']=='compact'
            backdrops=[m for m in visible if m['role']=='floatingBackdrop'];sheets=[m for m in visible if m['role']=='floatingSheet'];children=[m for m in visible if m['role']=='floatingPane']
            backend=len(backdrops)==1 and backdrops[0]['kind']=='visualEffect' and len(sheets)==1 and sheets[0]['kind']==('liquidGlass'if glass else'paint') and len(children)==2 and all(m['kind']=='paint'for m in children)
            if backend:
                group=dict(x=floats[0]['target']['x'],y=floats[0]['target']['y'],width=floats[0]['target']['width'],height=floats[1]['target']['y']+floats[1]['target']['height']-floats[0]['target']['y'])
                backend &= all(abs(m['rect'][k]-v)<=1 for m in [backdrops[0],sheets[0]]for k,v in group.items())
            baseAlpha=.8 if scheme=='dark'and glass and not compact else .7
            alpha=all(abs(p['viewAlpha']-a)<.001 for p,a in [(base[0],baseAlpha),(floats[0],.7),(floats[1],1)])
            maximum=max(delta.values());ok=maximum<=tolerance and geometry<=1 and backend and alpha
            result['samples'].append(dict(appearance=scheme,name=case['name'],pixels=pixels,delta=delta,maxDelta=maximum,geometryDelta=geometry,backendMatches=backend,alphaMatches=alpha))
            result['passed'] &= ok
    result['maxDelta']=max(s['maxDelta']for s in result['samples'])
    return result

if __name__=='__main__':
    parser=argparse.ArgumentParser();parser.add_argument('captures',nargs='+',type=Path);parser.add_argument('--output',type=Path,required=True);args=parser.parse_args()
    result=check(args.captures);args.output.write_text(json.dumps(result,indent=2)+'\n');print(json.dumps({k:v for k,v in result.items()if k!='samples'},indent=2));raise SystemExit(0 if result['passed']else 1)
