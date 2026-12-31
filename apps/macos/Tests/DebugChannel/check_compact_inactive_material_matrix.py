"""Compare owned three-pane captures against the reference app Compact reference."""
import argparse, json
from pathlib import Path
from PIL import Image

ROOT = Path(__file__).resolve().parents[4]

def check(paths, tolerance=3):
    reference = json.loads((ROOT/'apps/macos/Tests/FugueTests/Fixtures/reference-compact-inactive-material-matrix-1696.json').read_text())
    result = dict(scope=reference['scope'], limit=reference['limit'], tolerancePerChannel=tolerance, samples=[], passed=True)
    for path in paths:
        evidence = json.loads(Path(path).read_text())
        assert evidence.get('scenarioPassed') and evidence['exitCode'] == 0 and evidence['socketRemoved'] and not evidence['remainingChildren']
        cases = evidence['cases']
        assert [c['name'] for c in cases] == ['comfortableGlass', 'compactGlass', 'compactGlass-settings-key', 'compactPlain', 'compactPlain-settings-key', 'compactGlassRestored', 'compactGlassRestored-settings-key']
        identities = {p['id']: p['viewIdentity'] for p in cases[0]['state']['panes']}
        scheme = 'dark' if cases[0]['state']['panes'][0]['viewDark'] else 'light'
        for case in cases:
            state = case['state']
            mainKey = not case['name'].endswith('-settings-key')
            assert state['active'] and state['visible'] and state['occlusionVisible']
            assert state['windowActive'] == mainKey
            assert state['key'] == mainKey
            if not mainKey: assert state['settingsWindow']['key']
            assert identities == {p['id']: p['viewIdentity'] for p in state['panes']}
            compact = case['name'] != 'comfortableGlass'
            visible = [m for m in state['materials'] if m['visible']]
            assert sum(m['role'] == 'pane' and m['kind'] == 'liquidGlass' for m in visible) == (0 if compact else 3)
            if not compact:
                continue
            for pane in state['panes']:
                paneGlass = state['interfaceAppearance']['paneGlass']
                focused = pane['focused'] and not (paneGlass and not mainKey)
                alpha = (1 if focused else 0.7) if mainKey else ((0.8 if scheme == 'dark' else 0.85) if focused else (0.5 if scheme == 'dark' else 0.6))
                assert abs(pane['viewAlpha'] - alpha) < 0.001
            image = Image.open(case['path']).convert('RGB')
            assert image.size == (2560, 1600)
            actual = {key: image.getpixel((int(x*2), int(y*2))) for key, (x,y) in reference['points'].items()}
            expected = reference['samples'][scheme][case['name']]
            delta = {key: max(abs(a-b) for a,b in zip(actual[key], rgb)) for key,rgb in expected.items()}
            maximum = max(delta.values())
            result['samples'].append(dict(appearance=scheme, name=case['name'], pixels=actual, delta=delta, maxDelta=maximum))
            result['passed'] &= maximum <= tolerance
    result['maxDelta'] = max(s['maxDelta'] for s in result['samples'])
    return result

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('captures', nargs='+', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    result = check(args.captures)
    args.output.write_text(json.dumps(result, indent=2)+'\n')
    print(json.dumps({k:v for k,v in result.items() if k != 'samples'}, indent=2))
    raise SystemExit(0 if result['passed'] else 1)
