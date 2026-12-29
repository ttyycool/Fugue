#!/usr/bin/env python3
"""How the Mac app draws a program's output bursts: torn frames, keystroke echo, fast output.

Starts a FugueDebug (passive: drawn, behind other apps, never focused) on a scratch fugue-server of
its own, and measures in its renderer (the `renderProbe` debug operation, Debug builds only):
  ink        a program that redraws as Cursor's agent does (Ink: each frame erases the lines it drew
             and writes them all again in one write, 30 times a second, no synchronized output;
             scripts/web-phone.py's stub): of the frames the app drew, how many showed one half
             drawn (erased lines, or lines of two frames). With --load, again with every core busy.
  echo       keystrokes to the shell: the time from each key to the first drawn frame showing it.
  flood      `seq 1 300000` and `cat` of a 5 MB file: the time until the end is in the terminal and
             until a drawn frame shows it, and the frames drawn meanwhile.
Writes report.json under reports/terminal-bursts/<timestamp>/ (or --out) and prints it.

Usage:
  sh scripts/build.sh --debug
  python3 scripts/terminal-bursts.py [--only ink|echo|flood ...] [--load] [--frames 240]
"""
import argparse, datetime, importlib.util, json, os, re, subprocess, sys, tempfile, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location('fugue_full_regression', ROOT / 'scripts/full-regression.py')
fr = importlib.util.module_from_spec(_spec)
_argv, sys.argv = sys.argv, [sys.argv[0]]
_spec.loader.exec_module(fr)
sys.argv = _argv
dbg = fr.dbg
CLI = ROOT / '.cache/debug/FugueDebug.app/Contents/Resources/bin/fugue'


def web_phone_constant(name):
    """A constant of scripts/web-phone.py (the Ink stub), read without running that script."""
    source = (ROOT / 'scripts/web-phone.py').read_text()
    match = re.search(rf"^{name} = (r'''.*?''')$", source, re.S | re.M)
    return eval(match.group(1))


class App:
    def __init__(self):
        self.state_dir = Path(tempfile.mkdtemp(prefix='fgtb-', dir='/tmp'))
        self.env = fr.isolated_environment(self.state_dir, True)
        self.session, self.process = dbg.launch(build=False, defaults=fr.SYSTEM_DEFAULTS, environment=self.env, passive=True)
        self.window = dbg.exchange(self.session, {'op': 'state'})['windows'][0]['id']

    def op(self, op, timeout=8, **fields):
        return dbg.exchange(self.session, {'op': op, 'window': self.window, **fields}, timeout=timeout)

    def pane(self):
        window = dbg.exchange(self.session, {'op': 'state', 'text': 'capture'})['windows'][0]
        return next(p for p in window['panes'] if p['focused'])

    def wait_text(self, needle, timeout=15):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            pane = self.pane()
            if needle in pane.get('viewport', ''): return pane
            time.sleep(0.1)
        raise AssertionError(f'{needle!r} did not show: {self.pane().get("viewport", "")[-400:]}')

    def cli(self, *args):
        env = {k: v for k, v in self.env.items() if k != 'FUGUE_USE_LOCAL_PTY'}
        env['FUGUE_SERVER_SOCKET'] = str(self.state_dir / 'server.sock')
        env['FUGUE_REMOTES_FILE'] = str(self.state_dir / 'remotes-guard.json')
        result = subprocess.run([str(CLI), *args], env=env, capture_output=True, text=True, timeout=30, cwd='/tmp')
        if result.returncode: raise RuntimeError(f'fugue {" ".join(args)}: {result.stderr.strip() or result.stdout.strip()}')
        return result.stdout

    def send(self, text, enter=True):
        self.cli('send', '-b', 'block:' + self.pane()['id'].upper(), *(['--enter'] if enter else []), text)

    def down(self):
        fr.stop(self.session, self.process)
        fr.stop_scratch_servers(self.state_dir)


def busy_cores():
    return [subprocess.Popen(['/usr/bin/yes'], stdout=subprocess.DEVNULL) for _ in range(os.cpu_count() or 4)]


def ink(app, frames, load):
    stub = app.state_dir / 'ink_stub.py'
    stub.write_text(web_phone_constant('INK_STUB'))
    size = app.state_dir / 'size'
    app.send(f'clear; stty size > {size}')
    deadline = time.monotonic() + 5
    while not (size.exists() and size.read_text().strip()) and time.monotonic() < deadline: time.sleep(0.05)
    rows, cols = map(int, size.read_text().split())
    lines = max(4, min(60, rows - 6))
    app.send(f'/usr/bin/python3 {stub} 30 {frames} 40')
    app.wait_text('ink stub: press Return')
    app.op('renderProbe', value='start', text=str(lines))
    hogs = busy_cores() if load else []
    try:
        app.send('')
        deadline = time.monotonic() + frames / 20 + 30
        while time.monotonic() < deadline:
            probe = app.op('renderProbe', value='read')['probe']
            if probe.get('done'): break
            time.sleep(0.25)
    finally:
        for hog in hogs: hog.kill()
    probe = app.op('renderProbe', value='stop')['probe']
    app.send('')  # the stub waits for Return before it exits
    app.wait_text('$')
    return {'grid': [cols, rows], 'lines': lines, 'load': load, **probe}


def echo(app):
    app.send('clear')
    time.sleep(0.5)
    text = 'echolatencyprobe'
    result = app.op('renderProbe', value='echo', text=text, timeout=60)['echoMs']
    app.send('\x15', enter=False)  # ^U: drop the typed line
    good = sorted(v for v in result if v is not None)
    return {'keys': len(text), 'shown': len(good), 'medianMs': good[len(good) // 2] if good else None,
            'maxMs': good[-1] if good else None, 'ms': result}


def flood(app):
    big = app.state_dir / 'big.txt'
    big.write_text(''.join(f'line {i:07d} of a large file, some text to fill the row a little more\n' for i in range(70000)))
    out = {}
    for name, command in (('seq', 'seq 1 300000; echo BURST-END-$((6*7))'), ('cat', f'cat {big}; echo BURST-END-$((6*7))')):
        app.send('clear')
        time.sleep(0.5)
        reply = app.op('renderProbe', value='run', text=command, timeout=90)
        out[name] = {k: reply[k] for k in ('arrivedMs', 'shownMs', 'framesDrawn')}
    return out


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--only', action='append', choices=['ink', 'echo', 'flood'])
    parser.add_argument('--load', action='store_true', help='also run ink with every core busy')
    parser.add_argument('--frames', type=int, default=240)
    parser.add_argument('--front', action='store_true',
                        help='order the window in front of the others (not activated, input stays where it is), so it '
                             'draws with Metal as a window on screen does; without it a window behind others draws '
                             'with CoreGraphics, when AppKit draws it')
    parser.add_argument('--out')
    args = parser.parse_args()
    which = args.only or ['ink', 'echo', 'flood']
    out = Path(args.out) if args.out else ROOT / 'reports/terminal-bursts' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    out.mkdir(parents=True, exist_ok=True)
    app = App()
    report = {}
    try:
        app.op('resize', width=1600, height=1000)
        app.op('animation', value='off')
        if args.front:
            app.op('renderProbe', value='front')
            time.sleep(0.5)
        app.wait_text('$')
        state = dbg.exchange(app.session, {'op': 'state'})['windows'][0]
        report['window'] = {k: state.get(k) for k in ('visible', 'occlusionVisible', 'active', 'key')}
        if 'ink' in which:
            report['ink'] = ink(app, args.frames, False)
            if args.load: report['inkLoaded'] = ink(app, args.frames, True)
        if 'echo' in which: report['echo'] = echo(app)
        if 'flood' in which: report['flood'] = flood(app)
    finally:
        app.down()
    (out / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))
    print(f'report: {out / "report.json"}')


if __name__ == '__main__':
    main()
