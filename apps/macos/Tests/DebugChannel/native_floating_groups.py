"""Native nested/multiple floating-group geometry, host and raw PTY input checks.

This is a current-behavior regression scene, not a new reference app pixel oracle.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shlex
import subprocess
import time
from floating_material_sync_analysis import foreground_rect

ROOT = Path(__file__).resolve().parents[4]
os.chdir(ROOT)
spec = importlib.util.spec_from_file_location('d', ROOT / 'scripts/fugue-debug.py')
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)
parser = argparse.ArgumentParser()
parser.add_argument('appearance', choices=['light', 'dark'])
parser.add_argument('--no-build', action='store_true')
args = parser.parse_args()
d.require_interactive_desktop(not args.no_build, optimized=True)
inputs = [p for p in (ROOT / 'apps/macos/Sources').rglob('*') if p.is_file()]
inputs += [ROOT / 'apps/macos/Package.swift', ROOT / 'scripts/build.sh']
assert not [str(p) for p in inputs if p.stat().st_mtime > d.APP.stat().st_mtime], 'Stale Debug app'
helper = ROOT / '.cache/debug/material-matrix-ui'
source = ROOT / 'apps/macos/Tests/DebugChannel/MaterialMatrixNativeUI.swift'
if not helper.exists() or source.stat().st_mtime > helper.stat().st_mtime:
    subprocess.run(['swiftc', str(source), '-o', str(helper)], check=True)
s, process = d.launch(build=False, optimized=True)
e = dict(session=str(s), pid=process.pid, appearance=args.appearance,
         binarySHA256=hashlib.sha256(d.APP.read_bytes()).hexdigest(),
         scope='Two floating groups; nested rows/columns; native geometry/hosts and Unicode/native-arrow PTY routing',
         limit='No all-pixel, exact animation curve, real IME or input-latency certification',
         actions=[], inputs=[], passed=False)
owned = set()
fixtures = {}
identities = {}

def raw(op, **fields):
    return d.exchange(s, {'op': op, **fields})

def state(capture=False):
    return raw('state', **({'text': 'capture'} if capture else {}))['windows'][0]

def ready(capture=False):
    w = state(capture)
    assert d.foreground_ready(w), 'Owned foreground lost; no reactivation'
    return w

def mutate(op, **fields):
    ready()
    return raw(op, window=wid, **fields)

def pane(w, pid):
    return next(p for p in w['panes'] if p['id'] == pid)

def wait_for(test, message, capture=False):
    deadline = time.monotonic() + 3
    while True:
        w = ready(capture)
        if test(w):
            return w
        assert time.monotonic() < deadline, message
        time.sleep(.02)

def fixture(pid):
    mutate('focus', pane=pid)
    path = s / ('input-' + pid)
    command = 'python3 -u ' + shlex.quote(str(ROOT / 'apps/macos/Tests/DebugChannel/FloatingInputFixture.py'))
    mutate('text', text=command + ' ' + shlex.quote(str(path)) + '\n')
    wait_for(lambda w: path.exists() and pane(w, pid).get('viewport', '').startswith('FUGUE_FLOAT_INPUT_READY'),
             'Raw receiver not ready', capture=True)
    fixtures[pid] = path
    identities[pid] = pane(ready(), pid)['viewIdentity']

def check_input(pid, name):
    # Focus must return with the native responder transferred before the next key.
    mutate('focus', pane=pid)
    w = ready()
    assert pane(w, pid)['responder'] and pane(w, pid)['presentationEligible']
    before = {p: path.read_bytes() for p, path in fixtures.items()}
    text = '浮层' + str(len(e['inputs']))
    mutate('text', text=text)
    mutate('key', text='\uf702', keyCode=123)  # Native Left Arrow, no active composition.
    expected = text.encode() + b'\x1b[D'
    start = time.monotonic()
    wait_for(lambda w: fixtures[pid].read_bytes() == before[pid] + expected, 'PTY input missing or changed')
    assert all(path.read_bytes() == before[p] for p, path in fixtures.items() if p != pid), 'Input crossed panes'
    e['inputs'].append(dict(name=name, pane=pid, expectedHex=expected.hex(),
                            completionWait=time.monotonic() - start))

def check_geometry(w):
    maximum = 0
    for p in w['panes']:
        if p['id'] in identities:
            assert p['viewIdentity'] == identities[p['id']], 'Live terminal replaced'
        if not p['floating'] or not p['presentationEligible']:
            continue
        # Restoring zoom also scales newly visible siblings. Observe the header
        # in the same root coordinates instead of adding its unscaled 36 pt.
        expected = foreground_rect(p)
        paints = [m for m in w['materials'] if m.get('pane') == p['id'] and m['visible']]
        error = min((max(abs(m['rect'][k] - v) for k, v in expected.items()) for m in paints), default=1e9)
        maximum = max(maximum, error)
    assert maximum <= 1, 'Background/foreground diverged: ' + str(maximum)
    return maximum

def sample(name, action, **fields):
    response = mutate('sample', action=action, duration=.8, interval=.016, **fields)
    e['actions'].append(dict(name=name, sample=response))
    owned.update(d.descendants(process.pid))
    assert response['foregroundEligible'], 'Foreground lost during ' + name
    e['actions'][-1]['maxGeometryDelta'] = max(check_geometry(f['state']) for f in response['frames'])
    return ready()

def hosts(w):
    return {m['viewIdentity'] for m in w['materials']
            if m['role'] in ['floatingBackdrop', 'floatingSheet']}

try:
    subprocess.run(['.cache/debug/activate-fugue-debug', str(process.pid)], check=True, capture_output=True)
    wid = state()['id']
    d.wait_for_foreground(s, wid)
    owned.update(d.descendants(process.pid))
    ready()
    subprocess.run([str(helper), str(process.pid), str(wid), str(s / 'position.json'), 'place-main'],
                   check=True, capture_output=True)
    mutate('appearance', value=args.appearance)
    mutate('interface', interface={'format': 'fugue-interface-appearance-v1', 'style': 'glass',
                                   'tintWithTheme': True, 'paneGlass': True})
    base = ready()['panes'][0]['id']
    fixture(base)
    mutate('split', axis='columns', pane=base)
    first = next(p['id'] for p in ready()['panes'] if p['focused'])
    fixture(first)
    mutate('split', axis='columns', pane=base)
    second = next(p['id'] for p in ready()['panes'] if p['focused'])
    fixture(second)
    sample('float-first', 'float', pane=first)
    sample('float-second', 'float', pane=second)
    initial_hosts = hosts(ready())
    assert len(initial_hosts) == 4, 'Two independent shared material stacks required'
    for target in [first, second, base, first]:
        check_input(target, 'two-groups-focus')
    sample('nested-rows', 'split', pane=first, axis='rows')
    lower = next(p['id'] for p in ready()['panes'] if p['focused'])
    fixture(lower)
    sample('nested-columns', 'split', pane=first, axis='columns')
    upper_right = next(p['id'] for p in ready()['panes'] if p['focused'])
    fixture(upper_right)
    assert hosts(ready()) == initial_hosts
    for target in [upper_right, lower, second]:
        check_input(target, 'nested-focus')
    sample('nested-zoom', 'zoom', pane=upper_right)
    check_input(upper_right, 'zoomed-input')
    sample('nested-restore', 'zoom', pane=upper_right)
    assert hosts(ready()) == initial_hosts, 'Zoom replaced a group host'
    sample('nested-close', 'closePane', pane=upper_right)
    assert not pane(ready(), lower)['starting']
    check_input(lower, 'after-nested-close')
    sample('independent-layer-close', 'closePane', pane=second)
    assert len(hosts(ready())) == 2
    check_input(first, 'after-other-layer-close')
    sample('nested-dock', 'float', pane=lower)
    check_input(lower, 'docked-input')
    sample('last-layer-close', 'closePane', pane=first)
    assert not hosts(ready()), 'Floating hosts leaked'
    check_input(base, 'all-floats-closed')
    e['scenarioPassed'] = True
except Exception as error:
    import traceback
    e.update(error=str(error), traceback=traceback.format_exc())
finally:
    owned.update(d.descendants(process.pid))
    try:
        raw('quit')
        process.wait(timeout=6)
    except Exception as error:
        e['cleanupError'] = str(error)
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=3)
    end = time.monotonic() + 3
    while owned & d.live_pids() and time.monotonic() < end:
        time.sleep(.05)
    e.update(exitCode=process.returncode, socketRemoved=not (s / 'control.sock').exists(),
             remainingChildren=sorted(owned & d.live_pids()))
    e['passed'] = bool(e.get('scenarioPassed')) and e['exitCode'] == 0 and e['socketRemoved'] and not e['remainingChildren']
    (s / 'floating-groups.json').write_text(json.dumps(e, indent=2) + '\n')
    output = ROOT / ('.cache/floating-groups-' + args.appearance)
    output.with_name(output.name + '-current-attempt.json').write_text(json.dumps(e, indent=2) + '\n')
    if e['passed']:
        output.with_suffix('.json').write_text(json.dumps(e, indent=2) + '\n')
    print({k: v for k, v in e.items() if k not in ['actions', 'inputs', 'traceback']})
assert e['passed']
