#!/usr/bin/env python3
"""Exercise only explicitly launched Fugue debug instances via private IPC and scoped native helpers."""
import argparse
import json
import math
import os
import signal
from pathlib import Path
import socket
import stat
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / '.cache/debug/FugueDebug.app/Contents/MacOS/FugueDebug'
# Required fields, optional fields. Kept in sync with DebugRequest by live smoke.
COMMANDS = {
    'hello': ([], []), 'state': ([], ['text']), 'quit': ([], []), 'newWindow': ([], []),
    'split': (['window', 'axis'], ['pane']), 'closePane': (['window'], ['pane']),
    'zoom': (['window'], ['pane']), 'float': (['window'], ['pane']),
    'balance': (['window'], []), 'focus': (['window'], ['pane']), 'newTab': (['window'], []),
    'selectTab': (['window', 'tab'], []), 'find': (['window'], []),
    'text': (['window', 'text'], []), 'key': (['window', 'text', 'keyCode'], ['modifiers']),
    'pointer': (['window', 'event', 'x', 'y'], ['modifiers']),
    'gesture': (['window', 'pane', 'action', 'value', 'x', 'y'], []),
    'resize': (['window', 'width', 'height'], []), 'animation': (['window', 'value'], []),
    'appearance': (['window', 'value'], []), 'screenshot': (['window'], ['value']),
    'paneStyle': (['window', 'value'], []),
    'paneHeaders': (['window', 'value'], []),
    'typography': (['window', 'typography'], ['fontSize']),
    'theme': (['window', 'themes'], []),
    'interface': (['window', 'interface'], []),
    'themeImport': (['window', 'path'], []), 'themeRemove': (['window', 'value'], []),
    'tabStyle': (['window', 'value'], []), 'sidebar': (['window', 'value'], []), 'sidebarGroup': (['window', 'value'], []),
    'toggle': (['window', 'value'], []),
    'hover': (['window', 'x', 'y'], ['value']),
    'sample': (['window', 'action'], ['pane', 'axis', 'width', 'height', 'duration', 'interval', 'value']),
}


def protocol_schema():
    fields = {
        'path': {'type': 'string', 'pattern': '^/', 'maxLength': 4096},
        'window': {'type': 'integer'}, 'pane': {'type': 'string', 'format': 'uuid'},
        'tab': {'type': 'string', 'format': 'uuid'}, 'axis': {'enum': ['columns', 'rows']},
        'text': {'type': 'string', 'description': 'At most 32768 UTF-8 bytes'},
        'keyCode': {'type': 'integer', 'minimum': 0, 'maximum': 65535},
        'modifiers': {'type': 'array', 'items': {'enum': ['command', 'shift', 'control', 'option']}},
        'x': {'type': 'number', 'minimum': 0}, 'y': {'type': 'number', 'minimum': 0},
        'width': {'type': 'number', 'minimum': 760, 'maximum': 3000},
        'height': {'type': 'number', 'minimum': 440, 'maximum': 2000},
        'event': {'enum': ['click', 'down', 'drag', 'up', 'move']}, 'value': {'type': 'string'},
        'action': {'enum': ['split', 'closePane', 'zoom', 'balance', 'float', 'resize', 'sidebar']},
        'duration': {'type': 'number', 'minimum': 0.1, 'maximum': 3},
        'interval': {'type': 'number', 'minimum': 0.01, 'maximum': 0.1},
    }
    typography_schema = json.loads((ROOT / 'docs/terminal-typography.schema.json').read_text())
    typography_schema.pop('$schema', None)
    fields['typography'] = typography_schema
    theme_schema = json.loads((ROOT / 'docs/workspace-themes.schema.json').read_text())
    theme_schema.pop('$schema', None)
    fields['themes'] = theme_schema
    interface_schema = json.loads((ROOT / 'docs/interface-appearance.schema.json').read_text())
    interface_schema.pop('$schema', None)
    fields['interface'] = interface_schema
    fields['fontSize'] = {'type': 'number', 'minimum': 10, 'maximum': 28}
    variants = []
    for op, (required, optional) in COMMANDS.items():
        props = {'op': {'const': op}, **{name: dict(fields[name]) for name in required + optional}}
        if op == 'state': props['text'] = {'const': 'capture'}
        if op == 'animation': props['value'] = {'enum': ['snappy', 'natural', 'off']}
        if op == 'appearance': props['value'] = {'enum': ['auto', 'light', 'dark']}
        if op == 'paneStyle': props['value'] = {'enum': ['comfortable', 'compact']}
        if op == 'paneHeaders': props['value'] = {'enum': ['shown', 'hidden']}
        if op == 'tabStyle': props['value'] = {'enum': ['above', 'left', 'right']}
        if op == 'sidebar': props['value'] = {'enum': ['shown', 'hidden']}
        if op == 'sidebarGroup': props['value'] = {'enum': ['expanded', 'collapsed']}
        variant = {'type': 'object', 'required': ['op', *required], 'properties': props, 'additionalProperties': False}
        if op == 'gesture':
            props['action'] = {'enum': ['pinch', 'sidebar']}
            props['value'] = {'enum': ['began', 'changed', 'ended', 'cancelled']}
            props['x'] = {'type': 'number', 'minimum': -100, 'maximum': 100}
            props['y'] = {'type': 'number', 'minimum': -100, 'maximum': 100}
            variant['allOf'] = [{'if': {'properties': {'action': {'const': 'pinch'}}}, 'then': {'properties': {'x': {'minimum': -0.25, 'maximum': 0.25}, 'y': {'const': 0}}}}]
        if op == 'sample':
            props['value'] = {'enum': ['shown', 'hidden']}
            variant['allOf'] = [
                {'if': {'properties': {'action': {'const': 'split'}}}, 'then': {'required': ['axis']}},
                {'if': {'properties': {'action': {'const': 'resize'}}}, 'then': {'required': ['width', 'height']}},
                {'if': {'properties': {'action': {'const': 'sidebar'}}}, 'then': {'required': ['value']}, 'else': {'not': {'required': ['value']}}},
            ]
        variants.append(variant)
    return {'$schema': 'https://json-schema.org/draft/2020-12/schema',
            'title': 'Fugue debug protocol v1 request', 'oneOf': variants}


def exchange(session, command, timeout=8, check=True):
    encoded = json.dumps(command, ensure_ascii=False, allow_nan=False).encode() + b'\n'
    if len(encoded) > 65537: raise ValueError('Request exceeds 64 KiB')
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(timeout)
        client.connect(str(Path(session) / 'control.sock'))
        client.sendall(encoded)
        chunks = bytearray()
        while not chunks.endswith(b'\n'):
            chunk = client.recv(65536)
            if not chunk: raise RuntimeError('Debug server closed without a response')
            chunks.extend(chunk)
            if len(chunks) > 32 * 1024 * 1024: raise RuntimeError('Debug response exceeds 32 MiB')
    response = json.loads(chunks)
    if response.get('protocol') != 1: raise RuntimeError('Unsupported debug protocol')
    if check and not response.get('ok'): raise RuntimeError(response.get('error', 'Debug operation failed'))
    return response


def launch(session=None, build=True, optimized=False, shell_mode='fixture', background=False, passive=False, config_text=None, defaults=None, environment=None):
    if shell_mode not in ('fixture', 'login'): raise ValueError('Shell mode must be fixture or login')
    if background and passive: raise ValueError('Choose only one debug execution mode')
    if build: subprocess.run(['sh', 'scripts/build.sh', '--debug-optimized' if optimized else '--debug'], cwd=ROOT, check=True)
    if not APP.exists(): raise RuntimeError('Build the debug app first')
    if session is None:
        session = Path(tempfile.mkdtemp(prefix='fugue-dbg-', dir='/tmp')).resolve()
    else:
        session = Path(session).resolve()
        session.mkdir(mode=0o700, parents=False, exist_ok=False)
    if session.stat().st_mode & 0o077: raise RuntimeError('Session directory must be private (0700)')
    log = open(session / 'app.log', 'xb')
    os.chmod(log.name, 0o600)
    # environment: the variables the app starts with, in place of this process's own.
    env = {**(os.environ if environment is None else environment), 'HISTFILE': '/dev/null'}
    if shell_mode == 'fixture':
        # Keep native/PTY verification independent of user login profiles, RVM
        # hooks, exported functions and readline bindings. Production launch is
        # unchanged; --shell-mode login explicitly exercises that environment.
        shell = session / 'fixture-shell'
        shell.write_text('#!/bin/sh\nif [ "$#" -eq 1 ] && [ "$1" = "-l" ]; then set -- -i; fi\nexec /bin/bash --noprofile --norc "$@"\n')
        shell.chmod(0o700)
        for key in list(env):
            if key.startswith('BASH_FUNC_') or key in ('ENV', 'BASH_ENV', 'PROMPT_COMMAND', 'SHELLOPTS', 'BASHOPTS', 'CDPATH'):
                del env[key]
        env.update(SHELL=str(shell), INPUTRC='/dev/null', HISTSIZE='0', PS1='fugue> ', BASH_SILENCE_DEPRECATION_WARNING='1')
    if config_text is not None:
        (session / 'init.lua').write_text(config_text)
    arguments = [str(APP), '--cwd', str(ROOT), '--debug-socket', str(session / 'control.sock')]
    if background: arguments.append('--debug-background')
    if passive: arguments.append('--debug-passive')
    # System settings the run must not inherit from the machine, as AppKit launch arguments.
    for key, value in (defaults or {}).items(): arguments += ['-' + key, str(value)]
    process = subprocess.Popen(arguments,
                               stdout=log, stderr=subprocess.STDOUT, env=env)
    log.close()
    verified = False
    try:
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            if process.poll() is not None: raise RuntimeError(f'Debug app exited; see {session / "app.log"}')
            try:
                hello = exchange(session, {'op': 'hello'}, timeout=1)
                if hello['pid'] != process.pid: raise RuntimeError('Unexpected socket owner')
                verified = True
                missing = set(COMMANDS) - set(hello.get('capabilities', []))
                if missing: raise RuntimeError('Debug app is out of date; rebuild for operations: ' + ', '.join(sorted(missing)))
                expected_mode = 'background' if background else 'passive' if passive else 'interactive'
                if hello.get('executionMode') != expected_mode:
                    raise RuntimeError(f'Requested {expected_mode} mode, but the app did not confirm it; rebuild the current Debug app')
                if optimized and hello.get('buildProfile') != 'optimized-debug':
                    actual = hello.get('buildProfile', 'legacy-debug')
                    raise RuntimeError(f'Requested optimized-debug, running {actual}; rebuild with --debug-optimized')
                break
            except (FileNotFoundError, ConnectionRefusedError, socket.timeout): time.sleep(0.05)
        else: raise RuntimeError('Debug app did not become ready')
        metadata = {'pid': process.pid, 'socket': str(session / 'control.sock'), 'executable': str(APP), 'protocol': 1,
                    'buildProfile': hello.get('buildProfile', 'legacy-debug'), 'shellMode': shell_mode,
                    'executionMode': hello.get('executionMode', 'interactive'), 'preferencesScope': hello.get('preferencesScope', '')}
        (session / 'session.json').write_text(json.dumps(metadata, indent=2) + '\n')
        os.chmod(session / 'session.json', 0o600)
        return session, process
    except BaseException:
        if verified and process.poll() is None:
            try:
                exchange(session, {'op': 'quit'}, timeout=2)
                process.wait(timeout=5)
            except (OSError, RuntimeError, subprocess.TimeoutExpired): pass
        if process.poll() is None: process.terminate()
        try: process.wait(timeout=5)
        except subprocess.TimeoutExpired: process.kill(); process.wait(timeout=3)
        (session / 'control.sock').unlink(missing_ok=True)
        raise


def wait_for(session, predicate, description, timeout=10):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        state = exchange(session, {'op': 'state', 'text': 'capture'})
        if predicate(state): return state
        time.sleep(0.05)
    raise AssertionError(f'Timed out: {description}')


FOREGROUND_FIELDS = ('active', 'key', 'visible', 'windowActive', 'occlusionVisible')


def foreground_ready(window):
    return all(window.get(field) is True for field in FOREGROUND_FIELDS)


def wait_for_foreground(session, window_id, timeout=3):
    """Read only: await initial AppKit/WindowServer readiness without activating."""
    consecutive = 0
    selected = None
    def settled(state):
        nonlocal consecutive, selected
        selected = next((window for window in state['windows'] if window['id'] == window_id), None)
        consecutive = consecutive + 1 if selected is not None and foreground_ready(selected) else 0
        return consecutive >= 2
    wait_for(session, settled, 'Owned window initial foreground and visibility settled', timeout=timeout)
    return selected


def descendants(root):
    pairs = []
    for line in subprocess.check_output(['ps', '-axo', 'pid=,ppid='], text=True).splitlines():
        pid, parent = map(int, line.split())
        pairs.append((pid, parent))
    result = {root}
    while True:
        expanded = result | {pid for pid, parent in pairs if parent in result}
        if expanded == result: return result - {root}
        result = expanded


def live_pids():
    return {int(line.split()[0]) for line in subprocess.check_output(['ps', '-axo', 'pid=,stat='], text=True).splitlines()
            if len(line.split()) == 2 and not line.split()[1].startswith('Z')}


def require_interactive_desktop(build, optimized=False):
    if build: subprocess.run(['sh', 'scripts/build.sh', '--debug-optimized' if optimized else '--debug'], cwd=ROOT, check=True)
    helper = ROOT / '.cache/debug/activate-fugue-debug'
    if not helper.exists(): raise RuntimeError('Build the debug app and desktop-status helper first')
    status = json.loads(subprocess.check_output([str(helper), '--desktop-status'], text=True, timeout=3))
    if not status['available'] or status['locked']:
        print(json.dumps({'passed': False, 'blocked': 'desktop_locked_or_unavailable', 'appLaunched': False, 'desktop': status}), flush=True)
        raise SystemExit(75)


def model_smoke(build=True, optimized=False):
    """Check hidden model/layout fixtures; never certify foreground UI or cadence."""
    session, process = launch(build=build, optimized=optimized, background=True)
    evidence = {'session': str(session), 'pid': process.pid, 'scenarioPassed': False, 'scope': 'background-model-only'}
    children = descendants(process.pid)
    def call(op, **fields): return exchange(session, {'op': op, **fields})
    try:
        hello = call('hello')
        assert hello['executionMode'] == 'background'
        evidence['desktop'] = hello['desktop']
        first = wait_for(session, lambda s: len(s['windows']) == 1 and bool(s['windows'][0]['panes']), 'hidden workspace registered')['windows'][0]
        wid = first['id']
        assert not any(first[k] for k in ['active', 'key', 'visible', 'windowActive', 'occlusionVisible'])
        call('paneStyle', window=wid, value='compact')
        call('split', window=wid, axis='columns'); call('split', window=wid, axis='rows')
        compact = wait_for(session, lambda s: len(s['windows'][0]['panes']) == 3 and all(p.get('mounted') for p in s['windows'][0]['panes']), 'three hidden native surfaces mounted')['windows'][0]
        assert compact['paneStyle'] == 'compact' and compact['geometry']['gutter'] == 0
        targets = sorted((p['target'] for p in compact['panes']), key=lambda r: (r['x'], r['y']))
        expected = [(-1,39,641,762),(640,39,641,381),(640,420,641,381)]
        assert [tuple(r[k] for k in ['x','y','width','height']) for r in targets] == expected
        evidence['compactTargets'] = targets
        expected_bodies = [(-1,75,641,726),(640,75,641,345),(640,456,641,345)]
        def native_bodies(state):
            panes = state['windows'][0]['panes']
            if any('actual' not in p for p in panes): return []
            return sorted((tuple(p['actual'][k] for k in ['x','y','width','height']) for p in panes))
        native = wait_for(session, lambda s: native_bodies(s) == expected_bodies, 'hidden native Compact bounds settled')
        evidence['hiddenNativeBounds'] = native_bodies(native)
        identities = {p['id']:p['viewIdentity'] for p in compact['panes']}
        call('paneHeaders', window=wid, value='hidden')
        hidden = wait_for(session, lambda s: s['windows'][0]['showsPaneHeaders'] is False and native_bodies(s) == expected,
                          'hidden headers release their full height without replacing terminals')['windows'][0]
        assert hidden['geometry']['headerHeight'] == 0
        assert all(identities[p['id']] == p['viewIdentity'] for p in hidden['panes'])
        assert all(c.get('presentationEligible') is False for c in hidden['controls'] if c['kind'] == 'PaneMoveView')
        evidence['headerHiddenNativeBounds'] = native_bodies({'windows':[hidden]})
        invalid_headers = exchange(session, {'op':'paneHeaders','window':wid,'value':'future-mode'}, check=False)
        assert invalid_headers.get('ok') is False and call('state')['windows'][0]['showsPaneHeaders'] is False
        call('paneHeaders', window=wid, value='shown')
        wait_for(session, lambda s: native_bodies(s) == expected_bodies and s['windows'][0]['geometry']['headerHeight'] == 36,
                 'restored headers retain native terminal identities')
        sample = call('sample', window=wid, action='balance', duration=.1, interval=.02)
        assert sample['foregroundEligible'] is False
        evidence['foregroundEligible'] = False
        refusals = {}
        for op, fields in [('text',{'text':'must not reach a terminal'}), ('key',{'keyCode':0,'text':'a'}), ('pointer',{'event':'click','x':10,'y':10}), ('screenshot',{})]:
            response = exchange(session, {'op':op,'window':wid,**fields}, check=False)
            assert response.get('ok') is False and 'background' in response.get('error','').lower()
            refusals[op] = response['error']
        evidence['nativeOperationsRefused'] = refusals
        invalid = exchange(session, {'op':'paneStyle','window':wid,'value':'future-style'}, check=False)
        assert invalid.get('ok') is False
        call('paneStyle', window=wid, value='comfortable')
        restored = call('state')['windows'][0]
        assert restored['paneStyle'] == 'comfortable' and restored['geometry']['gutter'] == 8
        assert all(identities[p['id']] == p['viewIdentity'] for p in restored['panes'])
        assert not any(restored[k] for k in ['active','key','visible','windowActive','occlusionVisible'])
        evidence['sameViews'] = True
        evidence['scenarioPassed'] = True
    except Exception as error:
        evidence['error'] = str(error)
    finally:
        children.update(descendants(process.pid))
        try:
            if process.poll() is None: call('quit')
        except Exception as error: evidence['quitError'] = str(error)
        try: process.wait(timeout=6)
        except subprocess.TimeoutExpired:
            process.terminate()
            try: process.wait(timeout=3)
            except subprocess.TimeoutExpired: process.kill(); process.wait(timeout=3)
        end = time.monotonic()+3
        while children & live_pids() and time.monotonic()<end: time.sleep(.05)
        evidence.update(exitCode=process.returncode, socketRemovedByApp=not(session/'control.sock').exists(), remainingOwnedChildren=sorted(children & live_pids()))
        evidence['passed'] = evidence['scenarioPassed'] and evidence['exitCode']==0 and evidence['socketRemovedByApp'] and not evidence['remainingOwnedChildren']
        (session/'model-smoke.json').write_text(json.dumps(evidence,indent=2)+'\n')
        print(json.dumps(evidence,indent=2))
    assert evidence['passed'], 'Background model/layout check failed'


def smoke(build=True, optimized=False):
    require_interactive_desktop(build, optimized=optimized)
    session, process = launch(build=False, optimized=optimized)
    evidence = {'session': str(session), 'checks': [], 'artifacts': [], 'scenarioPassed': False}
    evidence['buildProfile'] = json.loads((session / 'session.json').read_text())['buildProfile']
    owned_children = set()
    def checked(name): evidence['checks'].append(name)
    def call(op, **fields):
        if op == 'closePane' or (op == 'sample' and fields.get('action') == 'closePane'):
            owned_children.update(descendants(process.pid))
        return exchange(session, {'op': op, **fields})
    def one(state):
        assert len(state['windows']) == 1
        return state['windows'][0]
    def active_pane(window): return next(p for p in window['panes'] if p['focused'])
    def sample(op, **args):
        response = call('sample', window=wid, action=op, **args)
        output = session / f'{len(evidence["artifacts"]):02d}-{op}-sample.json'
        output.write_text(json.dumps(response, indent=2))
        evidence['artifacts'].append(str(output))
        timing_fields = ['actionDuration', 'maxCallbackGap', 'requestedInterval',
                         'startedAt', 'samplingStartedAt', 'maxSnapshotDuration', 'foregroundEligible']
        evidence.setdefault('sampling', []).append({key: response[key] for key in timing_fields if key in response})
        assert response.get('foregroundEligible') is True, 'UI sample lost its active, key, visible foreground window'
        return response['frames']
    def capture_contains(state, text): return text in active_pane(one(state)).get('capture', '')
    try:
        hello = call('hello')
        assert hello['debug'] and hello['pid'] == process.pid and hello['bundle'] == 'local.fugue.debug'
        assert set(hello['capabilities']) == set(COMMANDS)
        assert hello['requestFields'] == {op: sorted(required + optional) for op, (required, optional) in COMMANDS.items()}
        assert json.loads((ROOT / 'docs/debug-channel.schema.json').read_text()) == protocol_schema()
        assert stat.S_IMODE((session / 'control.sock').stat().st_mode) == 0o600
        checked('isolated debug process, schema agreement, v1 capabilities, private socket')
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as idle:
            idle.connect(str(session / 'control.sock'))
            idle.sendall(b'{"op":')
            assert call('hello')['pid'] == process.pid
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as fragmented:
            fragmented.settimeout(3)
            fragmented.connect(str(session / 'control.sock'))
            fragmented.sendall(b'{"op":')
            time.sleep(0.02)
            fragmented.sendall(b'"hello"}\n')
            assert json.loads(fragmented.makefile('rb').readline())['pid'] == process.pid
        checked('idle client cannot block healthy requests; fragmented JSON is reassembled')
        state = wait_for(session, lambda s: bool(s['windows']) and any(p['mounted'] for p in s['windows'][0]['panes']), 'native window mounted')
        window = one(state); wid = window['id']; original = active_pane(window)['id']
        identity = active_pane(window)['viewIdentity']
        # No model injection: text goes through the real native responder into a real PTY.
        call('text', window=wid, text="printf '\\nDEBUG_CHANNEL_READY\\n'\n")
        wait_for(session, lambda s: capture_contains(s, '\nDEBUG_CHANNEL_READY'), 'real shell execution')
        checked('native text input executes in real PTY')
        # Establish a painted baseline before measuring subsequent interactions.
        baseline = call('screenshot', window=wid)
        evidence['artifacts'].append(baseline['path'])
        bad = exchange(session, {'op': 'split', 'window': wid, 'axis': 'diagonal'}, check=False)
        assert not bad['ok'] and len(one(call('state'))['panes']) == 1
        bad = exchange(session, {'op': 'newTab', 'window': -123}, check=False)
        assert not bad['ok']
        bad = exchange(session, {'op': 'newTab', 'window': wid, 'unexpected': True}, check=False)
        assert not bad['ok'] and len(one(call('state'))['tabs']) == 1
        checked('invalid fields, enum and foreign window rejected before mutation')
        full = active_pane(window)['actual']['width']
        frames = sample('split', axis='columns', duration=3)
        after = wait_for(session, lambda s: len(one(s)['panes']) == 2 and all(p['mounted'] and abs(p['actual']['width'] - p['target']['width']) < 1 for p in one(s)['panes']), 'split surfaces mounted')
        window = one(after); added = active_pane(window)['id']
        survivor = next(p for p in window['panes'] if p['id'] == original)
        half = survivor['actual']['width']
        assert survivor['viewIdentity'] == identity and half < full - 100
        widths = [next(p['actual']['width'] for p in f['state']['panes'] if p['id'] == original) for f in frames]
        assert any(half + 2 < width < full - 2 for width in widths), f'No split intermediate frames: {widths}'
        checked('split has actual native intermediate frames and stable terminal view')
        # Exercise the real divider event path using its actual mounted hit target.
        divider = next(c for c in window['controls'] if c['kind'] == 'DividerView' and not c['hidden'])['rect']
        x, y = divider['x'] + divider['width'] / 2, divider['y'] + divider['height'] / 2
        call('pointer', window=wid, event='down', x=x, y=y)
        positions = []
        for delta in (15, 40, 75, 40, 0):
            call('pointer', window=wid, event='drag', x=x+delta, y=y)
            current = one(wait_for(session, lambda s: any(c['kind'] == 'DividerView' and not c['hidden']
                and abs(c['rect']['x'] + c['rect']['width']/2 - (x+delta)) < 2
                for c in one(s)['controls']), 'queued native divider event applied'))
            handle = next(c['rect'] for c in current['controls'] if c['kind'] == 'DividerView' and not c['hidden'])
            positions.append(handle['x'] + handle['width']/2)
            assert abs(positions[-1] - (x+delta)) < 2, (delta, positions)
        call('pointer', window=wid, event='up', x=x, y=y)
        checked('native divider drag follows forward and reverse pointer samples')
        # Native key route and field editor ownership, including actual query editing.
        call('focus', window=wid, pane=original)
        call('find', window=wid)
        call('text', window=wid, text='DEBUG_CHANNEL_READY')
        wait_for(session, lambda s: active_pane(one(s))['searchQuery'] == 'DEBUG_CHANNEL_READY', 'Find field text')
        call('key', window=wid, keyCode=53, text='\u001b')
        wait_for(session, lambda s: not active_pane(one(s))['searchOpen'], 'Escape closes Find')
        checked('native Find text and Escape preserve terminal ownership')
        frames = sample('zoom', pane=original, duration=3)
        zoom_widths = [next(p['actual']['width'] for p in f['state']['panes'] if p['id'] == original) for f in frames]
        assert any(half + 2 < width < full - 2 for width in zoom_widths), f'No zoom intermediate frames: {zoom_widths}'
        window = one(call('state'))
        assert window['zoomed'] == original and active_pane(window)['responder']
        call('zoom', window=wid, pane=original)
        wait_for(session, lambda s: not one(s)['zoomed'] and abs(active_pane(one(s))['actual']['width'] - half) < 1, 'zoom restored')
        frames = sample('closePane', pane=added, duration=3)
        close_widths = [next(p['actual']['width'] for p in f['state']['panes'] if p['id'] == original) for f in frames]
        assert any(half + 2 < width < full - 2 for width in close_widths), f'No close intermediate frames: {close_widths}'
        checked('Natural zoom and close have actual native intermediate frames')
        call('animation', window=wid, value='off')
        call('split', window=wid, axis='columns')
        window = one(wait_for(session, lambda s: len(one(s)['panes']) == 2 and all(p['mounted'] and abs(p['actual']['width'] - p['target']['width']) < 1 for p in one(s)['panes']), 'Off split mounted'))
        added = active_pane(window)['id']
        call('focus', window=wid, pane=original)
        frames = sample('closePane', pane=added, duration=0.2)
        survivor = active_pane(one(call('state')))
        assert survivor['id'] == original and survivor['viewIdentity'] == identity and survivor['responder']
        assert all(abs(next(p['actual']['width'] for p in f['state']['panes'] if p['id'] == original) - full) < 2 for f in frames[1:])
        checked('zoom/restore focus and Off close retain the original terminal')
        call('animation', window=wid, value='natural')
        call('text', window=wid, text="printf '\\033[31mDEBUG_SCREENSHOT\\033[0m\\n'\n")
        wait_for(session, lambda s: capture_contains(s, 'DEBUG_SCREENSHOT'), 'screenshot fixture output')
        screenshot = call('screenshot', window=wid)
        assert Path(screenshot['path']).read_bytes().startswith(b'\x89PNG\r\n\x1a\n')
        evidence['artifacts'].append(screenshot['path'])
        checked('real window PNG exported')
        call('appearance', window=wid, value='dark')
        wait_for(session, lambda s: one(s)['dark'] and active_pane(one(s)).get('viewDark'), 'native dark appearance applied')
        screenshot = call('screenshot', window=wid)
        evidence['artifacts'].append(screenshot['path'])
        checked('dark theme reaches the real native surface and PNG')
        call('newTab', window=wid)
        wait_for(session, lambda s: len(one(s)['tabs']) == 2 and active_pane(one(s))['mounted'], 'new tab mounted')
        new_tab = one(call('state'))['selectedTab']
        original_tab = next(t['id'] for t in one(call('state'))['tabs'] if original in t['panes'])
        call('selectTab', window=wid, tab=original_tab)
        wait_for(session, lambda s: capture_contains(s, '\nDEBUG_CHANNEL_READY') and active_pane(one(s))['responder'], 'original tab PTY retained')
        call('selectTab', window=wid, tab=new_tab)
        call('closePane', window=wid)
        wait_for(session, lambda s: len(one(s)['tabs']) == 1 and one(s)['selectedTab'] == original_tab, 'temporary tab closed')
        call('newWindow')
        state = wait_for(session, lambda s: len(s['windows']) == 2, 'owned second window')
        other = next(w['id'] for w in state['windows'] if w['id'] != wid)
        call('closePane', window=other)
        wait_for(session, lambda s: len(s['windows']) == 1 and one(s)['id'] == wid, 'owned second window closed')
        checked('tab PTY retention and owned-window lifecycle')
        evidence['scenarioPassed'] = True
    finally:
        owned_children.update(descendants(process.pid))
        try:
            if process.poll() is None: exchange(session, {'op': 'quit'}, timeout=3)
        finally:
            try: process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.terminate()
                try: process.wait(timeout=3)
                except subprocess.TimeoutExpired: process.kill(); process.wait(timeout=3)
            evidence['exitCode'] = process.returncode
            evidence['socketRemoved'] = not (session / 'control.sock').exists()
            deadline = time.monotonic() + 3
            remaining = owned_children & live_pids()
            while remaining and time.monotonic() < deadline:
                time.sleep(0.05)
                remaining &= live_pids()
            evidence['remainingOwnedChildren'] = sorted(remaining)
            evidence['passed'] = evidence['scenarioPassed'] and process.returncode == 0 and evidence['socketRemoved'] and not remaining
            (session / 'evidence.json').write_text(json.dumps(evidence, indent=2) + '\n')
            print(json.dumps(evidence, indent=2))
    assert evidence['passed'], 'Debug instance did not shut down cleanly'



def ui_smoke(build=True, optimized=False):
    """Exercise visible buttons and real event-queue shortcuts, not model commands."""
    require_interactive_desktop(build, optimized=optimized)
    session, process = launch(build=False, optimized=optimized)
    evidence = {'session': str(session), 'checks': [], 'scenarioPassed': False}
    evidence['buildProfile'] = json.loads((session / 'session.json').read_text())['buildProfile']
    children = set()
    input_started = False
    def prepare_input(window_id):
        nonlocal input_started
        windows = exchange(session, {'op': 'state'})['windows']
        target = next((w for w in windows if w['id'] == window_id), None)
        if target is None: raise RuntimeError('Native input target is no longer an owned window')
        if input_started:
            if not foreground_ready(target):
                raise RuntimeError('No input posted: owned foreground was lost after the batch started')
            return
        if not target['active'] or not target['key']:
            activator = ROOT / '.cache/debug/activate-fugue-debug'
            result = subprocess.run([str(activator), str(process.pid)], capture_output=True, text=True, timeout=3)
            if result.returncode:
                raise RuntimeError('No input posted: ' + result.stderr.strip())
        wait_for_foreground(session, window_id)
        input_started = True
    def call(op, **fields):
        if op in ('pointer', 'key'): children.update(descendants(process.pid))
        if op in ('key', 'text') or (op == 'pointer' and fields.get('event') in ('down', 'click')):
            prepare_input(fields['window'])
        return exchange(session, {'op': op, **fields})
    def state(): return call('state')['windows'][0]
    def wait(condition, description):
        deadline = time.monotonic() + 7
        while time.monotonic() < deadline:
            window = state()
            if condition(window): return window
            time.sleep(0.05)
        raise AssertionError(f'{description}: {json.dumps(state())}')
    def settled(window):
        if window['zoomed']:
            pane = next(p for p in window['panes'] if p['id'] == window['zoomed'])
            return pane['mounted'] and abs(pane['actual']['width'] - window['content']['width'] + metrics['outerInset'] * 2) < 1
        return all(p['mounted'] and 'target' in p and
                   abs(p['actual']['width'] - p['target']['width']) < 1 and
                   abs(p['actual']['height'] - p['target']['height'] + metrics['headerHeight']) < 1
                   for p in window['panes'])
    def active(window): return next(p for p in window['panes'] if p['focused'])
    def click(x, y): call('pointer', window=wid, event='click', x=x, y=y)
    def header(action):
        pane = active(wait(settled, 'native pane geometry settled'))
        body = pane['actual']
        rect = {**body, 'y': body['y'] - metrics['headerHeight']}
        index = {'splitRight': 4, 'splitDown': 3, 'float': 2, 'zoom': 1, 'close': 0}[action]
        offset = metrics['headerControlTrailing'] + metrics['headerControlSize'] / 2 + index * (metrics['headerControlSize'] + metrics['headerControlSpacing'])
        click(rect['x'] + rect['width'] - offset, rect['y'] + metrics['headerHeight'] / 2)
    def key(code, text, modifiers=None): call('key', window=wid, keyCode=code, text=text, modifiers=modifiers or [])
    def checked(name): evidence['checks'].append(name)
    try:
        hello = call('hello')
        if 'geometry' not in hello: raise RuntimeError('Rebuild the debug app to expose current chrome geometry')
        metrics = hello['geometry']
        evidence['geometry'] = metrics
        window = wait(lambda w: w['panes'] and settled(w), 'initial native window')
        wid = window['id']; original = active(window)['id']; original_tab = window['selectedTab']
        header('close')
        # A subsequent event-queue round trip ensures the disabled click was processed.
        key(3, 'f', ['command'])
        wait(lambda w: active(w)['searchOpen'], 'Command-F')
        assert len(state()['panes']) == 1
        key(53, '\u001b')
        wait(lambda w: not active(w)['searchOpen'], 'Escape closes initial Find')
        checked('single-pane close remains disabled through a native click')
        call('text', window=wid, text="printf '\\nUIAUDIT_NEEDLE_one α🙂\\nUIAUDIT_NEEDLE_two\\nUIAUDIT_NEEDLE_three\\n'; printf '\\n%s\\n' 'UIAUDIT_'\"EXECUTED_READY\"\n")
        # A partial command echo also contains matches. Wait for an execution-only
        # marker before comparing match indices across Return/Shift-Return.
        wait_for(session, lambda s: any('\nUIAUDIT_EXECUTED_READY' in p.get('capture', '')
                 for p in s['windows'][0]['panes']), 'native UI fixture command completed')
        key(3, 'f', ['command'])
        wait(lambda w: active(w)['searchOpen'], 'Command-F opens Find')
        call('text', window=wid, text='UIAUDIT_NEEDLE')
        window = wait(lambda w: active(w)['searchTotal'] >= 3 and active(w)['searchQuery'] == 'UIAUDIT_NEEDLE', 'real Find matches')
        selected = active(window)['searchSelected']
        key(36, '\r')
        wait(lambda w: active(w)['searchSelected'] != selected, 'Return navigates Find')
        key(36, '\r', ['shift'])
        wait(lambda w: active(w)['searchSelected'] == selected, 'Shift-Return navigates back')
        checked('native Command-F, Return and Shift-Return honor currentEvent modifiers')
        header('splitRight')
        wait(lambda w: len(w['panes']) == 2 and settled(w), 'header Split Right settles')
        assert next(p for p in state()['panes'] if p['id'] == original)['searchQuery'] == 'UIAUDIT_NEEDLE'
        checked('header Split Right settles while another pane retains Find')
        header('splitDown')
        wait(lambda w: len(w['panes']) == 3 and settled(w), 'header Split Down settles')
        header('close')
        wait(lambda w: len(w['panes']) == 2 and settled(w), 'header Close collapses lower split')
        checked('header Split Down and Close keep native frames aligned')
        right = active(state())['id']
        header('zoom')
        wait(lambda w: w['zoomed'] == right and active(w)['actual']['width'] > 1263, 'header Zoom')
        header('zoom')
        wait(lambda w: not w['zoomed'] and settled(w), 'header Restore')
        assert next(p for p in state()['panes'] if p['id'] == original)['searchQuery'] == 'UIAUDIT_NEEDLE'
        checked('header Zoom/Restore preserves the other pane Find state')
        header('float')
        wait(lambda w: any(c['kind'] == 'FloatingPointerView' and not c['hidden'] for c in w['controls']) and settled(w), 'header Float')
        header('float')
        wait(lambda w: not any(c['kind'] == 'FloatingPointerView' and not c['hidden'] for c in w['controls']) and settled(w), 'header Dock')
        header('close')
        window = wait(lambda w: len(w['panes']) == 1 and settled(w) and active(w)['searchOpen'], 'header Close restores original Find')
        assert active(window)['id'] == original and active(window)['searchQuery'] == 'UIAUDIT_NEEDLE'
        checked('header Float/Dock/Close restore the original Find editor')
        # Find's actual native NSButton is a different tracking path from SwiftUI.
        rect = active(window)['actual']
        click(rect['x'] + rect['width'] - 24, rect['y'] + 25)
        wait(lambda w: not active(w)['searchOpen'] and active(w)['responder'], 'native Find Done')
        checked('Find Done NSButton closes and restores terminal input')
        key(17, 't', ['command'])
        wait(lambda w: len(w['tabs']) == 2 and active(w)['mounted'], 'Command-T')
        key(18, '1', ['command'])
        wait(lambda w: w['selectedTab'] == original_tab and active(w)['id'] == original and active(w)['responder'], 'Command-1')
        key(19, '2', ['command'])
        wait(lambda w: w['selectedTab'] != original_tab, 'Command-2')
        key(13, 'w', ['command'])
        wait(lambda w: len(w['tabs']) == 1 and w['selectedTab'] == original_tab and active(w)['responder'], 'Command-W')
        checked('native tab shortcuts select and close the intended tab')
        screenshot = call('screenshot', window=wid)
        evidence['screenshot'] = screenshot['path']
        evidence['finalState'] = state()
        evidence['scenarioPassed'] = True
    finally:
        children.update(descendants(process.pid))
        try:
            if process.poll() is None: exchange(session, {'op': 'quit'}, timeout=3)
        finally:
            try: process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.terminate()
                try: process.wait(timeout=3)
                except subprocess.TimeoutExpired: process.kill(); process.wait(timeout=3)
            remaining = children & live_pids()
            deadline = time.monotonic() + 3
            while remaining and time.monotonic() < deadline:
                time.sleep(0.05); remaining &= live_pids()
            evidence.update(exitCode=process.returncode, socketRemoved=not (session / 'control.sock').exists(), remainingOwnedChildren=sorted(remaining))
            evidence['passed'] = evidence['scenarioPassed'] and process.returncode == 0 and evidence['socketRemoved'] and not remaining
            (session / 'ui-evidence.json').write_text(json.dumps(evidence, indent=2) + '\n')
            print(json.dumps(evidence, indent=2))
    assert evidence['passed'], 'Native UI scenario or cleanup failed'


def os_drag_smoke(build=True, optimized=False):
    """Exercise AppKit's OS drag session inside one explicitly owned window."""
    require_interactive_desktop(build, optimized=optimized)
    helper = ROOT / '.cache/debug/fugue-os-drag'
    if not helper.exists(): raise RuntimeError('Build the debug OS drag helper first')
    status = json.loads(subprocess.check_output([str(helper), '--status'], text=True, timeout=3))
    if status.get('leftButtonHeld') or not all(status.get(name) for name in ('unlocked', 'accessibility', 'eventPosting')):
        reason = 'pointer_already_held' if status.get('leftButtonHeld') else 'existing_os_drag_access_unavailable'
        print(json.dumps({'passed': False, 'blocked': reason,
                          'appLaunched': False, 'access': status}), flush=True)
        raise SystemExit(75)
    session, process = launch(build=False, optimized=optimized)
    evidence = {'session': str(session), 'pid': process.pid, 'checks': [], 'scenarioPassed': False}
    evidence['buildProfile'] = json.loads((session / 'session.json').read_text())['buildProfile']
    children = descendants(process.pid)
    def call(op, **fields): return exchange(session, {'op': op, **fields})
    def wait(predicate, description):
        return wait_for(session, lambda s: predicate(s['windows'][0]), description)['windows'][0]
    def pane(window, pane_id): return next(p for p in window['panes'] if p['id'] == pane_id)
    def activate():
        result = subprocess.run([str(ROOT / '.cache/debug/activate-fugue-debug'), str(process.pid)],
                                capture_output=True, text=True, timeout=4)
        if result.returncode: raise RuntimeError(result.stderr.strip())
        return wait(lambda w: w['active'] and w['key'] and w['windowActive'] and w['occlusionVisible'],
                    'Owned window foreground and visible')
    def drag(window, source, target, cancel=False):
        children.update(descendants(process.pid))
        a, b = pane(window, source)['target'], pane(window, target)['target']
        command = [str(helper), str(process.pid), str(window['id']),
            str(a['x'] + 80), str(a['y'] + 18), str(b['x'] + b['width'] / 2),
            str(b['y'] + b['height'] / 2), 'cancel' if cancel else 'drop']
        runner = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            output, error = runner.communicate(timeout=12)
        except BaseException:
            # SIGTERM lets the native helper cancel and release a held pointer.
            # subprocess.run(timeout=...) would immediately SIGKILL it instead.
            runner.terminate()
            try: runner.communicate(timeout=3)
            except subprocess.TimeoutExpired: runner.kill(); runner.communicate()
            raise
        evidence.setdefault('events', []).append({'returnCode': runner.returncode, 'stdout': output, 'stderr': error})
        if runner.returncode: raise RuntimeError(error.strip())
    try:
        initial = activate()
        wid, left = initial['id'], initial['panes'][0]['id']
        call('split', window=wid, axis='columns')
        def settled(window):
            return len(window['panes']) == 2 and all(
                p.get('actual') and abs(p['actual']['width'] - p['target']['width']) < 1
                for p in window['panes'])
        before = wait(settled, 'Initial split painted')
        right = next(p['id'] for p in before['panes'] if p['id'] != left)
        identities = {p['id']: p['viewIdentity'] for p in before['panes']}
        before = activate(); evidence['before'] = before
        drag(before, left, right)
        swapped = wait(lambda w: w['paneDrag']['nativeEnds'] >= 1 and not w['paneDrag']['active']
            and pane(w, left)['actual']['x'] > 640 and pane(w, right)['actual']['x'] < 10,
            'OS swap and native completion')
        evidence['swapped'] = swapped
        assert swapped['paneDrag']['nativeBegins'] == 1 and swapped['paneDrag']['nativeLastOperation'] == 16
        assert identities == {p['id']: p['viewIdentity'] for p in swapped['panes']}
        assert pane(swapped, right)['focused'] and pane(swapped, right)['responder']
        assert 'preview' not in swapped['paneDrag']
        evidence['checks'].append('OS drag pickup/drop swaps panes and retains native terminal identities/focus')
        call('find', window=wid); call('text', window=wid, text='drag-probe')
        call('key', window=wid, text='', keyCode=123, modifiers=['shift'])
        wait(lambda w: pane(w, right).get('searchSelection', {}).get('length') == 1, 'Find selection ready')
        finding = activate(); evidence['beforeCancel'] = finding
        selection = pane(finding, right)['searchSelection']
        rects = {p['id']: p['target'] for p in finding['panes']}
        drag(finding, left, right, cancel=True)
        cancelled = wait(lambda w: w['paneDrag']['nativeEnds'] >= 2 and not w['paneDrag']['active'],
                         'OS Escape cancellation completed')
        evidence['cancelled'] = cancelled
        assert cancelled['paneDrag']['nativeBegins'] == 2 and cancelled['paneDrag']['nativeLastOperation'] == 0
        assert rects == {p['id']: p['target'] for p in cancelled['panes']}
        assert identities == {p['id']: p['viewIdentity'] for p in cancelled['panes']}
        assert pane(cancelled, right)['focused'] and pane(cancelled, right)['searchOpen']
        assert pane(cancelled, right)['searchQuery'] == 'drag-probe'
        assert pane(cancelled, right)['searchSelection'] == selection
        assert cancelled['firstResponder'] == 'NSTextView' and 'preview' not in cancelled['paneDrag']
        evidence['checks'].append('OS Escape cancellation preserves layout, Find query/selection and editor focus')
        evidence['screenshot'] = call('screenshot', window=wid)['path']
        evidence['scenarioPassed'] = True
    except Exception as error:
        evidence['error'] = str(error)
        try: evidence['failureState'] = call('state')
        except Exception as observation: evidence['observationError'] = str(observation)
    finally:
        children.update(descendants(process.pid))
        try:
            if process.poll() is None: exchange(session, {'op': 'quit'}, timeout=3)
        finally:
            try: process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.terminate()
                try: process.wait(timeout=3)
                except subprocess.TimeoutExpired: process.kill(); process.wait(timeout=3)
            remaining = children & live_pids()
            deadline = time.monotonic() + 3
            while remaining and time.monotonic() < deadline:
                time.sleep(0.05); remaining &= live_pids()
            evidence.update(exitCode=process.returncode, socketRemoved=not (session / 'control.sock').exists(),
                            remainingOwnedChildren=sorted(remaining))
            evidence['passed'] = evidence['scenarioPassed'] and process.returncode == 0 and evidence['socketRemoved'] and not remaining
            (session / 'os-drag-evidence.json').write_text(json.dumps(evidence, indent=2) + '\n')
            print(json.dumps(evidence, indent=2))
    assert evidence['passed'], 'OS drag scenario or cleanup failed'


def native_geometry_settled(window):
    panes = [pane for pane in window['panes'] if pane['mounted'] and pane['presentationEligible']]
    if not panes: return False
    for pane in panes:
        target = window.get('canvas') if window.get('zoomed') == pane['id'] else pane.get('target')
        actual, header = pane.get('actual'), pane.get('headerHeight')
        if not isinstance(target, dict) or not isinstance(actual, dict) or not isinstance(header, (int, float)):
            return False
        if not math.isfinite(header): return False
        for key in ('x', 'y', 'width', 'height'):
            if not all(isinstance(rect.get(key), (int, float)) and math.isfinite(rect[key]) for rect in (target, actual)):
                return False
        expected = {'x': target['x'], 'y': target['y'] + header,
                    'width': target['width'], 'height': target['height'] - header}
        if any(abs(actual[key] - expected[key]) > .25 for key in expected): return False
    return True


def motion_cadence(result, budget=.12):
    """Keep idle main-loop jitter separate from delays during an unfinished transition.

    A tail needs both final native geometry and the production spring's complete
    unit settling window, so a fade is not ignored merely because bounds match.
    Unknown timing/geometry stays a motion warning. Raw whole-sample metrics remain.
    """
    frames = result['frames']
    action_duration = result['actionDuration']

    def poses(state):
        observed = {}
        for pane in state.get('panes', []):
            if not pane.get('mounted') or not pane.get('presentationEligible'): continue
            rect = pane.get('actual', {})
            if not all(isinstance(rect.get(key), (int, float)) and math.isfinite(rect[key])
                       for key in ('x', 'y', 'width', 'height')): return None
            observed[pane['id']] = tuple(rect[key] for key in ('x', 'y', 'width', 'height'))
        return observed or None

    final_poses = poses(frames[-1]['state'])
    settling = result.get('motionSettlingDuration')
    if settling is None and frames[0]['state'].get('animation') == 'off': settling = 0
    if not isinstance(settling, (int, float)) or not math.isfinite(settling) or settling < 0: settling = None

    def at_endpoint(state):
        current = poses(state)
        return current is not None and final_poses is not None and current.keys() == final_poses.keys() and all(
            abs(a - b) <= .25 for pane, rect in current.items() for a, b in zip(rect, final_poses[pane]))

    active, idle = [], []
    for index, (before, after) in enumerate(zip(frames, frames[1:])):
        # The first scheduled callback starts after the synchronous action.
        previous_time = action_duration if index == 0 else before['elapsed']
        gap = after['elapsed'] - previous_time
        if gap <= budget: continue
        tail = (settling is not None and before['elapsed'] >= action_duration + settling and
                at_endpoint(before['state']) and at_endpoint(after['state']))
        record = {'fromElapsed': previous_time, 'toElapsed': after['elapsed'], 'gap': gap}
        (idle if tail else active).append(record)
    if result['maxCallbackGap'] > budget and not active and not idle:
        active.append({'gap': result['maxCallbackGap'], 'reason': 'Missing callback bracket; cannot classify'})
    slow_action = action_duration > budget
    return {'motionWithinBudget': not active and not slow_action,
            'allCallbacksWithinBudget': result['maxCallbackGap'] <= budget,
            'actionDuration': action_duration, 'slowAction': slow_action, 'activeGaps': active, 'settledTailGaps': idle}


def passive_motion_smoke(build=True, optimized=False):
    """Record owned inactive windows; never activate or synthesize native input."""
    require_interactive_desktop(build, optimized=optimized)
    session, process = launch(build=False, optimized=optimized, passive=True)
    children = descendants(process.pid)
    recorder = None
    recorder_log = None
    evidence = {'session': str(session), 'pid': process.pid, 'passed': False,
                'foregroundVerified': False, 'samples': {}, 'rejectedInput': {},
                'callbackGapBudgetSeconds': .12, 'cadenceWarnings': [],
                'cadenceByPhase': {}, 'motionCadenceWarnings': []}

    def call(op, **fields): return exchange(session, {'op': op, **fields})
    def scene(): return call('state')['windows'][0]
    def passive(window):
        return window['visible'] and not any(window[k] for k in ('active', 'key', 'windowActive'))
    def admitted():
        if not passive(scene()) or recorder is not None and recorder.poll() is not None:
            raise RuntimeError('Passive window/capture no longer eligible; no further mutation')
    def settled(window):
        return native_geometry_settled(window)
    def sample(name, action, **fields):
        admitted()
        result = call('sample', window=window_id, action=action, duration=.8, interval=1 / 60, **fields)
        evidence['samples'][name] = result
        cadence = motion_cadence(result, evidence['callbackGapBudgetSeconds'])
        evidence['cadenceByPhase'][name] = cadence
        if not cadence['motionWithinBudget']:
            evidence['motionCadenceWarnings'].append({'phase': name, **cadence})
        if not cadence['allCallbacksWithinBudget']:
            evidence['cadenceWarnings'].append({'phase': name, 'maxCallbackGap': result['maxCallbackGap'],
                                                'maxSnapshotDuration': result['maxSnapshotDuration'],
                                                'backgroundMaxCallbackGap': result['backgroundHeartbeat']['maxCallbackGap']})
        if result['foregroundEligible'] or not all(passive(frame['state']) for frame in result['frames']):
            raise RuntimeError('Passive sample acquired focus or lost its visible window')
        if not native_geometry_settled(result['frames'][-1]['state']):
            raise RuntimeError('Native endpoint is not settled: ' + name)
        admitted()
        return result
    def widths(result):
        return [next(pane['actual']['width'] for pane in frame['state']['panes'] if pane['id'] == original_id)
                for frame in result['frames']]
    def assert_motion(result, enabled, label):
        values = widths(result)
        low, high = sorted((values[0], values[-1]))
        intermediate = any(low + 2 < value < high - 2 for value in values[1:])
        if intermediate != enabled:
            raise RuntimeError(f'{label}: intermediate native widths did not match mode: {values}')
    def finish_recorder():
        try:
            if recorder is None: return
            (session / 'motion-stop').touch()
            try: recorder.wait(timeout=8)
            except subprocess.TimeoutExpired:
                recorder.terminate()
                try: recorder.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    recorder.kill(); recorder.wait(timeout=3)
            evidence['recorderExitCode'] = recorder.returncode
            ready = session / 'motion-ready.json'
            if 'recording' not in evidence and ready.exists():
                evidence['recording'] = json.loads(ready.read_text())
            if 'recording' in evidence:
                report = Path(evidence['recording']['directory']) / 'report.json'
                if report.exists(): evidence['recordingResult'] = json.loads(report.read_text())
        except BaseException as error:
            evidence['recorderCleanupError'] = str(error)
        finally:
            if recorder_log is not None: recorder_log.close()

    try:
        hello = call('hello')
        evidence['hello'] = hello
        assert hello['executionMode'] == 'passive' and hello['activationPolicy'] == 1
        assert hello['requestFields'] == {op: sorted(a + b) for op, (a, b) in COMMANDS.items()}
        assert json.loads((ROOT / 'docs/debug-channel.schema.json').read_text()) == protocol_schema()
        window = wait_for(session, lambda state: passive(state['windows'][0]) and
                          bool(state['windows'][0]['panes'][0].get('viewIdentity')),
                          'Inactive visible test window')['windows'][0]
        window_id = window['id']
        original_id = window['panes'][0]['id']
        identity = window['panes'][0]['viewIdentity']
        for op, fields in [('key', {'keyCode': 7, 'text': 'x'}), ('text', {'text': 'passive-check'}),
                           ('pointer', {'event': 'click', 'x': 200, 'y': 100})]:
            result = exchange(session, {'op': op, 'window': window_id, **fields}, check=False)
            assert not result['ok'] and 'passive mode' in result['error']
            evidence['rejectedInput'][op] = result
        recorder_log = open(session / 'recorder.log', 'w')
        recorder = subprocess.Popen([str(ROOT / '.cache/debug/record-fugue-window'), str(session)],
                                    cwd=ROOT, stdout=recorder_log, stderr=subprocess.STDOUT)
        # Recorder startup includes two IPC subprocesses and asynchronous SCK
        # discovery/start; its individual eight-second waits are sequential.
        deadline = time.monotonic() + 25
        while not (session / 'motion-ready.json').exists():
            if recorder.poll() is not None:
                raise RuntimeError('Recorder startup failed: ' + (session / 'recorder.log').read_text())
            if time.monotonic() > deadline: raise RuntimeError('Recorder startup timed out')
            time.sleep(.02)
        evidence['recording'] = json.loads((session / 'motion-ready.json').read_text())
        for mode in ('snappy', 'natural', 'off'):
            admitted()
            call('animation', window=window_id, value=mode)
            call('tabStyle', window=window_id, value='above')
            window = wait_for(session, lambda state: settled(state['windows'][0]), 'Above geometry settled')['windows'][0]
            full_width = window['panes'][0]['actual']['width']
            split = sample(mode + '-split', 'split', axis='columns')
            last = split['frames'][-1]['state']
            added = next(pane['id'] for pane in last['panes'] if pane['id'] != original_id)
            zoom = sample(mode + '-zoom', 'zoom', pane=original_id)
            restore = sample(mode + '-restore', 'zoom', pane=original_id)
            close = sample(mode + '-close', 'closePane', pane=added)
            assert zoom['frames'][-1]['state']['zoomed'] == original_id
            assert not restore['frames'][-1]['state']['zoomed']
            assert abs(widths(zoom)[-1] - full_width) < .25 and abs(widths(close)[-1] - full_width) < .25
            assert abs(widths(restore)[-1] - widths(split)[-1]) < .25
            for name, result in [('split', split), ('zoom', zoom), ('restore', restore), ('close', close)]:
                assert_motion(result, mode != 'off', mode + '-' + name)
            admitted()
            call('tabStyle', window=window_id, value='left')
            wait_for(session, lambda state: settled(state['windows'][0]), 'Side geometry settled')
            hidden = sample(mode + '-sidebar-hide', 'sidebar', value='hidden')
            shown = sample(mode + '-sidebar-show', 'sidebar', value='shown')
            assert_motion(hidden, mode != 'off', mode + '-sidebar-hide')
            assert_motion(shown, mode != 'off', mode + '-sidebar-show')
            for result in (split, zoom, restore, close, hidden, shown):
                for frame in result['frames']:
                    pane = next(pane for pane in frame['state']['panes'] if pane['id'] == original_id)
                    assert pane['viewIdentity'] == identity and pane['inputDocument'] == 'window'
        admitted()
        call('newWindow')
        final = wait_for(session, lambda state: len(state['windows']) == 2 and
                         all(passive(window) for window in state['windows']), 'Both windows remain passive')
        evidence['finalWindows'] = final
        evidence['scenarioPassed'] = True
    except Exception as error:
        evidence['error'] = str(error)
    finally:
        finish_recorder()
        children.update(descendants(process.pid))
        try:
            if process.poll() is None: call('quit')
            process.wait(timeout=6)
        except Exception as error:
            evidence['cleanupError'] = str(error)
            if process.poll() is None:
                process.terminate()
                try: process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill(); process.wait(timeout=3)
        deadline = time.monotonic() + 3
        while children & live_pids() and time.monotonic() < deadline: time.sleep(.05)
        evidence.update(exitCode=process.returncode, socketRemoved=not (session / 'control.sock').exists(),
                        remainingChildren=sorted(children & live_pids()))
        evidence['passed'] = (evidence.get('scenarioPassed', False) and evidence.get('recorderExitCode') == 0 and
                              evidence.get('recordingResult', {}).get('passiveQualified') is True and
                              evidence['exitCode'] == 0 and evidence['socketRemoved'] and not evidence['remainingChildren'])
        evidence['cadenceWithinBudget'] = not evidence['cadenceWarnings'] and evidence.get('scenarioPassed', False)
        evidence['motionCadenceWithinBudget'] = not evidence['motionCadenceWarnings'] and evidence.get('scenarioPassed', False)
        evidence['passed'] = evidence['passed'] and evidence['motionCadenceWithinBudget']
        (session / 'passive-motion.json').write_text(json.dumps(evidence, indent=2) + '\n')
        summary = {key: value for key, value in evidence.items() if key not in ('samples', 'hello', 'finalWindows', 'cadenceByPhase')}
        if 'recordingResult' in summary:
            summary['recordingResult'] = {key: value for key, value in evidence['recordingResult'].items() if key != 'sourceFrames'}
            summary['recordingResult']['sourceFrameCount'] = len(evidence['recordingResult'].get('sourceFrames', []))
        print(json.dumps(summary, indent=2))
    if not evidence['passed']: raise RuntimeError('Passive motion check failed; see ' + str(session / 'passive-motion.json'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    start = sub.add_parser('launch'); start.add_argument('--session'); start.add_argument('--no-build', action='store_true'); start.add_argument('--hold', action='store_true', help='Keep the launcher alive until the debug app exits')
    start.add_argument('--shell-mode', choices=['fixture', 'login'], default='fixture', help='Use a clean Bash fixture (default) or the inherited login-shell environment')
    execution = start.add_mutually_exclusive_group()
    execution.add_argument('--background', action='store_true', help='Create hidden model/layout fixtures without native input or visual capture')
    execution.add_argument('--passive', action='store_true', help='Order visible test windows behind other apps without activation or native input')
    call = sub.add_parser('call'); call.add_argument('session'); call.add_argument('request', help='One JSON request')
    stop = sub.add_parser('stop'); stop.add_argument('session')
    test = sub.add_parser('smoke'); test.add_argument('--no-build', action='store_true')
    ui = sub.add_parser('ui-smoke'); ui.add_argument('--no-build', action='store_true')
    drag = sub.add_parser('os-drag-smoke'); drag.add_argument('--no-build', action='store_true')
    model = sub.add_parser('model-smoke'); model.add_argument('--no-build', action='store_true')
    passive_motion = sub.add_parser('passive-motion-smoke'); passive_motion.add_argument('--no-build', action='store_true')
    for command in (start, test, ui, drag, model, passive_motion):
        command.add_argument('--optimized', action='store_true', help='Use an optimized diagnostic build in an isolated build cache')
    schema = sub.add_parser('schema'); schema.add_argument('--write', action='store_true')
    args = parser.parse_args()
    if args.command == 'launch':
        session, process = launch(args.session, build=not args.no_build, optimized=args.optimized, shell_mode=args.shell_mode, background=args.background, passive=args.passive)
        print(json.dumps({'session': str(session), 'pid': process.pid}), flush=True)
        if args.hold:
            def interrupt(_signum, _frame): raise KeyboardInterrupt
            previous = signal.signal(signal.SIGTERM, interrupt)
            try:
                process.wait()
            except KeyboardInterrupt:
                if process.poll() is None:
                    try: exchange(session, {'op': 'quit'}, timeout=3)
                    finally:
                        try: process.wait(timeout=5)
                        except subprocess.TimeoutExpired: process.terminate(); process.wait(timeout=3)
            finally:
                signal.signal(signal.SIGTERM, previous)
            if process.returncode: raise SystemExit(process.returncode)
    elif args.command == 'call': print(json.dumps(exchange(args.session, json.loads(args.request)), indent=2, ensure_ascii=False))
    elif args.command == 'stop':
        metadata = json.loads((Path(args.session) / 'session.json').read_text())
        hello = exchange(args.session, {'op': 'hello'})
        if hello['pid'] != metadata['pid']: raise RuntimeError('Session PID does not match; refusing to stop')
        children = descendants(hello['pid'])
        exchange(args.session, {'op': 'quit'})
        deadline = time.monotonic() + 5
        remaining = ({hello['pid']} | children) & live_pids()
        while remaining and time.monotonic() < deadline:
            time.sleep(0.05)
            remaining &= live_pids()
        if remaining or (Path(args.session) / 'control.sock').exists():
            raise RuntimeError(f'Session did not shut down cleanly; remaining PIDs: {sorted(remaining)}')
        print(json.dumps({'ok': True, 'exited': True, 'socketRemoved': True}))
    elif args.command == 'model-smoke': model_smoke(build=not args.no_build, optimized=args.optimized)
    elif args.command == 'passive-motion-smoke': passive_motion_smoke(build=not args.no_build, optimized=args.optimized)
    elif args.command == 'smoke': smoke(build=not args.no_build, optimized=args.optimized)
    elif args.command == 'ui-smoke': ui_smoke(build=not args.no_build, optimized=args.optimized)
    elif args.command == 'os-drag-smoke': os_drag_smoke(build=not args.no_build, optimized=args.optimized)
    elif args.command == 'schema':
        text = json.dumps(protocol_schema(), indent=2) + '\n'
        if args.write: (ROOT / 'docs/debug-channel.schema.json').write_text(text)
        else: print(text, end='')


if __name__ == '__main__': main()
