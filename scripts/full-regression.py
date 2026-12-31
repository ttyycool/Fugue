#!/usr/bin/env python3
"""Fugue full regression: for refactors and releases, not for everyday changes.

It runs two layers and writes a report under reports/full-regression/<timestamp>/:
  1. units: the whole `swift test` suite.
  2. scenarios (apps/macos/Tests/Regression/scenarios.py): UI, appearance and interaction in fresh
     FugueDebug instances, each asserting on the app's state and comparing screenshots with
     apps/macos/Tests/Regression/baselines.

Usage:
  python3 scripts/full-regression.py                   # everything
  python3 scripts/full-regression.py --skip-units      # scenarios only
  python3 scripts/full-regression.py --only palette-root --only main-dark
  python3 scripts/full-regression.py --area palette
  python3 scripts/full-regression.py --record [--only NAME]   # (re)write baselines after an intended change
  python3 scripts/full-regression.py --list

The scenarios bring debug windows to the front while they run; leave the machine alone.
Screenshots are real window captures, so the terminal running this needs Screen Recording access.
"""
import argparse, atexit, datetime, importlib.util, json, os, platform, pwd, re, shutil, signal, subprocess, sys, tempfile, time, traceback
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('fugue_debug', ROOT / 'scripts/fugue-debug.py')
dbg = importlib.util.module_from_spec(spec); spec.loader.exec_module(dbg)
sys.path.insert(0, str(ROOT / 'apps/macos/Tests/Regression'))
import scenarios  # noqa: E402

BASELINES = ROOT / 'apps/macos/Tests/Regression/baselines'
FIXTURE = Path('/tmp/fugue-regression')
# A pixel counts as changed when a channel moves by more than CHANNEL_DELTA; a screenshot
# passes while at most CHANGED_PIXELS do (an insertion point or a stray cursor fits).
CHANNEL_DELTA = 24
CHANGED_PIXELS = 400
# With a mouse attached macOS draws scroll bars all the time; they take width and move rows.
SYSTEM_DEFAULTS = {'AppleShowScrollBars': 'WhenScrolling'}
ARROWS = {'down': '', 'up': ''}
TEXT = {'return': '\r', 'escape': '\x1b', 'tab': '\t'}
MACHINE_NAME = 'studio-mac'


def isolated_environment(state_dir=None, server=False):
    """This process's environment without anything that points at the user's Fugue.

    A shell inside a Fugue tab carries FUGUE_SOCKET, FUGUE_SERVER_SOCKET, FUGUE_SESSION and more,
    and a Debug build shares the release's runtime folder: without this, a debug instance (or a
    unit test) attaches to the user's own fugue-server and opens its sessions there. Each instance
    gets its own state folder; one without `server` runs local terminals, one with it starts a
    scratch fugue-server in that folder (no menu bar helper for it).

    That server names itself after the machine, and Settings › Remote Hosts shows the name. It gets a
    made-up one: a baseline is committed, and must neither carry this Mac's name nor depend on it."""
    env = {key: value for key, value in os.environ.items() if not key.startswith('FUGUE_')}
    if state_dir is not None:
        env['FUGUE_STATE_DIR'] = str(state_dir)
        env.pop('COMPUTERNAME', None)
        env['HOSTNAME'] = MACHINE_NAME
        env['FUGUE_NO_MENU_BAR_HELPER'] = '1'
        if not server: env['FUGUE_USE_LOCAL_PTY'] = '1'
    return env


def stop_scratch_servers(state_dir):
    """Ends the fugue-server (and anything else) started for this state folder, then removes it."""
    def pids():
        out = subprocess.run(['pgrep', '-f', str(state_dir)], capture_output=True, text=True).stdout
        return [int(pid) for pid in out.split() if int(pid) != os.getpid()]
    for sig, wait in ((signal.SIGTERM, 4.0), (signal.SIGKILL, 2.0)):
        running = pids()
        if not running: break
        for pid in running:
            try: os.kill(pid, sig)
            except OSError: pass
        deadline = time.monotonic() + wait
        while time.monotonic() < deadline and pids(): time.sleep(0.1)
    forget_state_preferences(state_dir)
    shutil.rmtree(state_dir, ignore_errors=True)


# An app instance keeps its settings in the defaults suite of its state folder,
# ~/Library/Preferences/local.fugue.state.<hash>.plist (FugueStateDirectory.preferencesSuiteName).
# Every scratch folder made one more file there. cfprefsd may write the file again some seconds
# after the instance quits, so the files are deleted when the folder goes and once more as the
# harness exits.
_forgotten_preferences = set()


def state_preferences_files(state_dir):
    """The preference files an instance that used `state_dir` may have written: FNV-1a of its path as
    the app resolves it. resolvingSymlinksInPath drops a leading /private (/tmp/x stays /tmp/x), so
    every spelling of the folder is covered; all of them name only this folder."""
    real = os.path.realpath(str(state_dir))
    spellings = {str(state_dir).rstrip('/'), real, real[len('/private'):] if real.startswith('/private/') else real}
    # cfprefsd writes under the account's home, whatever HOME says.
    preferences = Path(pwd.getpwuid(os.getuid()).pw_dir) / 'Library/Preferences'
    files = set()
    for spelling in spellings:
        value = 0xcbf29ce484222325
        for byte in spelling.encode():
            value = ((value ^ byte) * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
        files.add(preferences / f'local.fugue.state.{value:016x}.plist')
    return files


def forget_state_preferences(state_dir):
    """Deletes the preference file of a scratch state folder this harness made, now and at exit."""
    paths = state_preferences_files(state_dir)
    if not _forgotten_preferences: atexit.register(_sweep_forgotten_preferences)
    _forgotten_preferences.update(paths)
    for path in paths: path.unlink(missing_ok=True)


def _sweep_forgotten_preferences(settle=6.0):
    deadline = time.monotonic() + settle
    while True:
        for path in _forgotten_preferences: path.unlink(missing_ok=True)
        if time.monotonic() >= deadline: break
        time.sleep(0.5)


def machine():
    scale = None
    try:
        out = subprocess.run(['system_profiler', 'SPDisplaysDataType'], capture_output=True, text=True, timeout=20).stdout
        scale = 'Retina' if 'Retina' in out else 'standard'
    except Exception: pass
    return {'macOS': platform.mac_ver()[0], 'arch': platform.machine(), 'display': scale}


class Driver:
    def __init__(self, session, window_id, out, record, shots, pid=None):
        self.session, self.window_id, self.out, self.record, self.shots, self.pid = session, window_id, out, record, shots, pid

    def call(self, request): return dbg.exchange(self.session, request)

    def op(self, op, **fields):
        result = self.call({'op': op, 'window': self.window_id, **fields})
        time.sleep(0.15)
        return result

    def window(self):
        state = self.call({'op': 'state', 'text': 'capture'})
        return next(w for w in state['windows'] if w['id'] == self.window_id)

    def expect(self, predicate, description, timeout=4):
        deadline, last, error = time.monotonic() + timeout, None, None
        while time.monotonic() < deadline:
            last = self.window()
            try:
                if predicate(last): return last
            except (KeyError, IndexError, TypeError) as exc: error = exc
            time.sleep(0.08)
        palette = (last or {}).get('palette', {})
        detail = f"palette={{visible:{palette.get('visible')}, subpage:{palette.get('subpage')!r}, query:{palette.get('query')!r}, rows:{palette.get('rows', [])[:6]}}}"
        raise AssertionError(f'Expected {description}; {detail}' + (f'; {error!r}' if error else ''))

    def wait(self, seconds): time.sleep(seconds)

    def key(self, name, modifiers=None):
        code = scenarios.KEY[name]
        text = ARROWS.get(name) or TEXT.get(name) or name
        self.op('key', keyCode=code, text=text, **({'modifiers': modifiers} if modifiers else {}))

    def type(self, text):
        self.op('text', text=text); time.sleep(0.2)

    def open_palette(self):
        if not self.window()['palette']['visible']:
            self.key('p', ['command', 'shift'])
        self.expect(lambda w: w['palette']['visible'], 'palette open')

    def set_query(self, text):
        self.op('key', keyCode=0, text='a', modifiers=['command'])
        self.type(text)
        self.expect(lambda w: w['palette']['query'] == text, f'query {text!r}')

    def palette(self, command):
        self.open_palette()
        self.set_query(command)
        self.expect(lambda w: w['palette']['rows'][:1] and w['palette']['rows'][0].rstrip('…') == command.rstrip('…'),
                    f'{command!r} listed first')
        self.key('return'); time.sleep(0.35)

    def close_palette(self):
        for _ in range(4):
            if not self.window()['palette']['visible']: return
            self.key('escape'); time.sleep(0.15)
        self.expect(lambda w: not w['palette']['visible'], 'palette closed')

    def cd_fixture(self):
        self.type(f'cd {FIXTURE}/fixture && clear\n')
        time.sleep(0.6)

    def wait_settings(self):
        self.expect(lambda w: bool(w['settingsWindow']), 'settings window open')
        time.sleep(0.8)

    def wait_server_settings(self):
        """A page the server keeps (Integrations, Scheduled Tasks, Remote Hosts): open, on the
        scenario's scratch server, and everything read once (no loading line in the capture)."""
        self.expect(lambda w: bool(w['settingsWindow']), 'settings window open')
        self.expect(lambda w: w['serverSettings']['runsOnServer'], 'the instance runs on its scratch server')
        self.expect(lambda w: w['serverSettings']['connected'] and w['serverSettings']['hasReadEverything'],
                    "the server's settings read", timeout=15)
        time.sleep(0.8)

    def settle(self, timeout=6):
        """Every terminal shows its prompt and nothing changed between two reads 0.3 s apart."""
        deadline, previous = time.monotonic() + timeout, None
        while time.monotonic() < deadline:
            panes = json.dumps([p.get('viewport', '') for p in self.window()['panes']])
            if panes == previous and panes.count('$') >= len(self.window()['panes']): return
            previous = panes; time.sleep(0.3)
        raise AssertionError('terminals did not settle (prompt shown, output still)')

    def foreground(self, target='window'):
        """A window that lost focus draws grey buttons and a hollow cursor. Bring it back before a
        capture, and fail by name when something else keeps the front."""
        def ready(w): return w['active'] and (target != 'window' or w['key'])
        for attempt in range(3):
            deadline = time.monotonic() + 1.5
            while time.monotonic() < deadline:
                if ready(self.window()): return
                time.sleep(0.1)
            if self.pid: subprocess.run([str(ROOT / '.cache/debug/activate-fugue-debug'), str(self.pid)], capture_output=True, timeout=5)
        raise AssertionError('the window is not frontmost: another app kept the focus during the run')

    def shot(self, name, target='window'):
        if target == 'window': self.settle()
        self.foreground(target)
        result = self.call({'op': 'screenshot', 'window': self.window_id, **({'value': target} if target in ('settings', 'settingsSheet') else {})})
        actual = self.out / 'actual' / f'{name}.png'
        actual.parent.mkdir(parents=True, exist_ok=True)
        # The window as composited on screen: the in-app render (result['path']) misses Settings'
        # content and translucent materials. It stays as the fallback without screen recording access.
        time.sleep(0.25)
        captured = subprocess.run(['screencapture', '-x', '-o', '-l', str(result['windowNumber']), str(actual)], capture_output=True)
        if captured.returncode != 0 or not actual.exists():
            shutil.copy(result['path'], actual)
        else:
            # Keep the window's own content area; a panel at the edge can widen the capture by a few pixels.
            from PIL import Image
            image = Image.open(actual)
            width, height = result['width'], result['height']
            if image.size != (width, height) and image.width >= width and image.height >= height:
                image.crop((0, 0, width, height)).save(actual, icc_profile=image.info.get('icc_profile'))
        baseline = BASELINES / f'{name}.png'
        if self.record:
            BASELINES.mkdir(parents=True, exist_ok=True); shutil.copy(actual, baseline)
            self.shots.append({'name': name, 'status': 'recorded'}); return
        if not baseline.exists():
            self.shots.append({'name': name, 'status': 'missing-baseline'}); return
        self.shots.append({'name': name, **compare(actual, baseline, self.out / 'diff' / f'{name}.png')})


def srgb(image):
    """A capture carries its display's colour profile; compare colours, not that display's numbers."""
    import io
    from PIL import ImageCms
    profile = image.info.get('icc_profile')
    image = image.convert('RGB')
    if not profile: return image
    return ImageCms.profileToProfile(image, ImageCms.ImageCmsProfile(io.BytesIO(profile)), ImageCms.createProfile('sRGB'), outputMode='RGB')


def compare(actual, baseline, diff_path):
    from PIL import Image, ImageChops
    a, b = srgb(Image.open(actual)), srgb(Image.open(baseline))
    if a.size != b.size:
        return {'status': 'failed', 'reason': f'size {a.size} vs baseline {b.size}'}
    changed_mask = ImageChops.difference(a, b).convert('L').point(lambda v: 255 if v > CHANNEL_DELTA else 0)
    changed = changed_mask.histogram()[255]
    if changed <= CHANGED_PIXELS:
        return {'status': 'passed', 'changedPixels': changed}
    diff_path.parent.mkdir(parents=True, exist_ok=True)
    overlay = Image.composite(Image.new('RGB', a.size, (255, 0, 64)), a, changed_mask)
    sheet = Image.new('RGB', (a.width * 3, a.height), 'white')
    for index, image in enumerate([b, a, overlay]): sheet.paste(image, (index * a.width, 0))
    sheet.resize((sheet.width // 2, sheet.height // 2)).save(diff_path)
    box = changed_mask.getbbox()
    return {'status': 'failed', 'changedPixels': changed, 'region': box, 'diff': str(diff_path)}


def stop(session, process):
    if session is not None:
        try: dbg.exchange(session, {'op': 'quit'}, timeout=3)
        except Exception: pass
    if process is not None:
        try: process.wait(timeout=5)
        except Exception: process.kill()


def prepare_fixture():
    if FIXTURE.exists(): shutil.rmtree(FIXTURE)
    for name in ['home', 'fixture/alpha', 'fixture/beta', 'fixture/gamma']:
        (FIXTURE / name).mkdir(parents=True)


def prepare(driver):
    """A fresh instance in a fixed state: size, appearance, motion, cursor, session name, cwd."""
    driver.expect(lambda w: w['visible'] and w['panes'] and '$' in json.dumps(w['panes']), 'window visible, shell prompt shown', timeout=15)
    driver.op('resize', width=1280, height=800)
    driver.op('appearance', value='light')
    driver.op('animation', value='off')
    driver.op('toggle', value='language:en')  # English baselines whatever the Mac's language is
    driver.op('tabStyle', value='above')
    driver.type(f'cd {FIXTURE}/home && clear\n')
    driver.palette('Change Cursor Blink Interval')
    driver.set_query('Off'); driver.key('return')
    driver.palette('Rename Session')
    driver.type('regression'); driver.key('return')
    driver.expect(lambda w: w['workspaceName'] == 'regression' and not w['palette']['visible'], 'session renamed, palette closed')
    time.sleep(0.4)


def frontmost_app():
    """The app in front before the scenarios take the focus, as (pid, bundle path); None if unknown."""
    try:
        front = subprocess.run(['lsappinfo', 'front'], capture_output=True, text=True, timeout=5).stdout.strip()
        info = subprocess.run(['lsappinfo', 'info', '-only', 'pid', '-only', 'bundlepath', front],
                              capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError): return None
    pid, path = re.search(r'"pid"=(\d+)', info), re.search(r'"LSBundlePath"="(.+)"', info)
    return (int(pid.group(1)), path.group(1)) if pid and path else None


def give_focus_back(app):
    """Back to the app that was in front, if it is still running. It never starts an app: this used
    to activate Ghostty by name, which launched it on a machine where the run began elsewhere."""
    if app is None: return
    pid, path = app
    try: os.kill(pid, 0)
    except OSError: return
    subprocess.run(['open', '-a', path], capture_output=True)


def run_scenarios(selected, out, record):
    results = []
    previous_front = frontmost_app()
    prepare_fixture()
    for item in selected:
        shots, started = [], time.monotonic()
        entry = {'name': item['name'], 'area': item['area'], 'doc': item['doc']}
        session = process = None
        state_dirs = []
        try:
            # Launch and preparation get one retry (a slow cold start is not a regression);
            # the scenario's own steps never do.
            for attempt in (1, 2):
                try:
                    # Short: the scratch server's sockets go in it.
                    state_dirs.append(Path(tempfile.mkdtemp(prefix='fgreg-', dir='/tmp')))
                    session, process = dbg.launch(build=False, defaults=SYSTEM_DEFAULTS,
                                                  environment=isolated_environment(state_dirs[-1], item.get('server', False)))
                    state = dbg.exchange(session, {'op': 'state'})
                    driver = Driver(session, state['windows'][0]['id'], out, record, shots, process.pid)
                    prepare(driver)
                    break
                except Exception as exc:
                    stop(session, process); session = process = None
                    if attempt == 2: raise
                    entry['retriedPreparation'] = f'{type(exc).__name__}: {exc}'
            item['run'](driver)
            failed = [s for s in shots if s['status'] in ('failed', 'missing-baseline')]
            entry['status'] = 'failed' if failed else 'passed'
        except Exception as exc:
            entry['status'] = 'failed'
            entry['error'] = f'{type(exc).__name__}: {exc}'
            entry['trace'] = traceback.format_exc(limit=3)
        finally:
            stop(session, process)
            for state_dir in state_dirs: stop_scratch_servers(state_dir)
        entry['shots'], entry['seconds'] = shots, round(time.monotonic() - started, 1)
        results.append(entry)
        mark = 'PASS' if entry['status'] == 'passed' else 'FAIL'
        print(f"[{mark}] {item['name']} ({entry['seconds']} s)" + (f" — {entry.get('error', '')}" if mark == 'FAIL' else ''), flush=True)
        for shot in shots:
            if shot['status'] != 'passed' and shot['status'] != 'recorded':
                print(f"       shot {shot['name']}: {shot['status']} {shot.get('changedPixels', '')} {shot.get('reason', '')}", flush=True)
    give_focus_back(previous_front)
    return results


def run_units(out, filter_=None):
    log = out / 'swift-test.log'
    command = ['swift', 'test'] + (['--filter', filter_] if filter_ else [])
    print('Running ' + ('swift test --filter ' + filter_ if filter_ else 'the whole swift test suite (several minutes)') + '…', flush=True)
    with open(log, 'w') as handle:
        code = subprocess.run(command, cwd=ROOT / 'apps/macos', stdout=handle, stderr=subprocess.STDOUT, env=isolated_environment()).returncode
    text = log.read_text(errors='replace')
    summary = [line.strip() for line in text.splitlines() if line.strip().startswith('Executed ')]
    failures = sorted({line.split('error: -[')[1].split(']')[0] for line in text.splitlines() if 'error: -[' in line})
    return {'status': 'passed' if code == 0 and not failures else 'failed', 'exitCode': code, 'filter': filter_ or '',
            'summary': summary[-1] if summary else '', 'failures': failures, 'log': str(log)}


def write_report(out, units, results, record):
    info = {'date': datetime.datetime.now().isoformat(timespec='seconds'), 'machine': machine(), 'record': record}
    manifest = BASELINES / 'manifest.json'
    if record:
        BASELINES.mkdir(parents=True, exist_ok=True)
        manifest.write_text(json.dumps({'recorded': info['date'], 'machine': info['machine'],
                                        'channelDelta': CHANNEL_DELTA, 'changedPixels': CHANGED_PIXELS}, indent=2) + '\n')
    elif manifest.exists():
        recorded = json.loads(manifest.read_text()).get('machine', {})
        if recorded != info['machine']:
            info['warning'] = f'Baselines were recorded on {recorded}; this machine is {info["machine"]}. Expect font and scale differences.'
    (out / 'results.json').write_text(json.dumps({'info': info, 'units': units, 'scenarios': results}, indent=2, default=str) + '\n')
    lines = [f"# Fugue full regression — {info['date']}", '']
    if info.get('warning'): lines += [f"> {info['warning']}", '']
    if units:
        scope = f" (filtered: `{units['filter']}`; not a full regression)" if units['filter'] else ''
        lines += ['## Unit and integration tests (`swift test`)', '', f"- Result: **{units['status']}** — {units['summary']}{scope}"]
        lines += [f'- Failed: `{name}`' for name in units['failures']] + [f"- Log: `{units['log']}`", '']
    passed = sum(r['status'] == 'passed' for r in results)
    lines += ['## Scenarios (UI, appearance, interaction)', '', f'{passed} of {len(results)} passed.', '',
              '| Scenario | Area | Result | Notes |', '|---|---|---|---|']
    for r in results:
        notes = r.get('error', '')
        bad = [s for s in r['shots'] if s['status'] not in ('passed', 'recorded')]
        notes += ' '.join(f"{s['name']}: {s['status']} ({s.get('changedPixels', s.get('reason', ''))} px)" for s in bad)
        lines.append(f"| {r['name']} | {r['area']} | {r['status']} | {notes.replace('|', '/')} |")
    lines += ['', 'Screenshots: `actual/`; differences (baseline | actual | changed pixels in red): `diff/`.']
    (out / 'summary.md').write_text('\n'.join(lines) + '\n')
    return out / 'summary.md'


def main():
    parser = argparse.ArgumentParser(description='Fugue full regression (UI, appearance, interaction, all tests)')
    parser.add_argument('--skip-units', action='store_true', help='Skip swift test')
    parser.add_argument('--skip-scenarios', action='store_true')
    parser.add_argument('--units-filter', help='Run only these swift test classes (checking the runner itself; a full regression runs all)')
    parser.add_argument('--only', action='append', default=[], help='Scenario name (repeatable)')
    parser.add_argument('--area', action='append', default=[], help='appearance, interaction, palette, settings')
    parser.add_argument('--record', action='store_true', help='Write baselines from this run (after an intended visual change)')
    parser.add_argument('--no-build', action='store_true', help='Use the existing FugueDebug.app')
    parser.add_argument('--list', action='store_true')
    args = parser.parse_args()
    if args.list:
        for item in scenarios.SCENARIOS: print(f"{item['area']:<12} {item['name']:<28} {item['doc']}")
        return 0
    selected = [s for s in scenarios.SCENARIOS if (not args.only or s['name'] in args.only) and (not args.area or s['area'] in args.area)]
    if args.only and len(selected) != len(set(args.only)):
        unknown = set(args.only) - {s['name'] for s in selected}
        print('Unknown scenarios: ' + ', '.join(sorted(unknown)), file=sys.stderr); return 2
    out = ROOT / 'reports/full-regression' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    out.mkdir(parents=True)
    units = None
    if not args.skip_units and not args.record:
        units = run_units(out, args.units_filter)
        print(f"swift test: {units['status']} — {units['summary']}", flush=True)
    results = []
    if not args.skip_scenarios:
        if not args.no_build: subprocess.run(['sh', 'scripts/build.sh', '--debug'], cwd=ROOT, check=True)
        results = run_scenarios(selected, out, args.record)
    report = write_report(out, units, results, args.record)
    print(f'Report: {report}')
    ok = (units is None or units['status'] == 'passed') and all(r['status'] == 'passed' for r in results)
    return 0 if ok else 1


if __name__ == '__main__': sys.exit(main())
