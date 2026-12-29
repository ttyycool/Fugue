#!/usr/bin/env python3
"""The Web Shell page on a phone: scenarios at 390x844 with touch, on a scratch server.

The sibling of web-parity.py (it borrows that script's helpers and its Debug fugue-server). It
starts a scratch fugue-server (own state folder under /tmp/fgph-*, every FUGUE_* variable and
NO_COLOR removed), turns on that server's Web Shell, and opens the page in a headless browser
(agent-browser) driven over CDP with phone emulation: 390x844, device pixel ratio 1, mobile, touch
with five points, an iPhone user agent. Gestures are real touch events (taps, drags, long presses).
Each scenario checks what it is about and takes screenshots into reports/web-phone/<timestamp>/
(or --out); report.json has the results. Everything it started is stopped at the end.

Scenarios:
  scroll-back-type   scrolled back, new output shows a "↓ N new lines" pill; typing from the bar
                     brings the view back to the bottom and runs the command (Compose + Return)
  paste              a two-line paste into zsh is bracketed (nothing runs until Return); into a
                     program without bracketed paste it asks first
  compose-busy       Compose + Return into a busy agent stand-in (it reads its input 0.6 s late and
                     holds an Enter that comes in the same read as a paste's end, as Cursor CLI
                     does): the page's old way (paste, Return 50 ms later) leaves it unsent; the
                     server's submitInput sends it once
  keys               the fixed 8-key row, the extra keys, a sticky Ctrl + typed "c" sends ^C
  keyboard           a 336 px keyboard inset keeps the grid (page rows and the PTY's rows) and
                     slides the screen up instead
  exited             a program that exits shows the exited row; reloading its page shows it again
                     (no redirect loop)
  copy               a long press opens the Text sheet; find, Copy screen; dragging still scrolls
  landscape          844x390: keys beside the field in one row, the extra keys in two rows
  titlebar           the tab screen's header: back, the tab's title (session · path), ⋯ ending with
                     Settings, the dot, no mode switch, no HUD pills; an exited pane's title says
                     "Exited N", also after a reload
  sheet              the tabs screen: search, title before path, Waiting / Exited badges, 36 px session
                     buttons, no floating New Tab, the launch step from a session's ＋; an exited tab
                     opens on its last screen
  actions            a long press on a tab row: rename, copy link, move, split, close pane and tab
  switch             tabs switch in the page and the box keeps its text; the split pager, swipes on
                     the terminal (panes) and on the chip (tabs)
  screens            the two screens (as Agents mode's): the tabs and one tab; a tap opens a tab's
                     screen; back, the browser's back and the edge swipe return once; the hidden
                     terminal paused with its socket open; the mode switch from the tabs; reloads;
                     reduced motion; in an iOS browser tab no edge strip, and a drag from the left
                     edge left to the browser's own swipe; captures
  ping               no false alarm while idle; a stopped server shows the banner, then recovers
  tap-keyboard       a tap near the cursor row opens the keyboard, a tap far from it closes it
  closed-elsewhere   the tab on screen closed elsewhere: the page moves to another tab
  perf               load, tab switch, tabs sheet, scrolling and typing at CPU 1x and 4x
  tour               screenshots of the views this work changes (for before / after)
  settings           the settings panel (⋯ › Settings): its sections and rows (no Larger Screens on a phone); device rows (key bar, Return key, text size)
                     stay in this browser and work; none reaches the server
  settings-local     settings are this browser's own: a change on the phone applies at once, stays
                     across a reload (fugue.wt.prefs.local.phone) and reaches neither the server nor
                     a second browser; the desktop layout keeps its own set; the Mac's defaults
                     still show where the browser has none; language (cookie), titles and
                     autobalance go with the page's requests; Reset clears this layout's set
  settings-perf      phone load (first contentful paint) and the panel's open time
  settings-look      the panel's look and behaviour settings, in the app's Settings sections: each
                     one changed on the phone takes effect there, is kept by the server and reaches
                     a desktop-size page; light and dark captures
  names              the program names the app shows (Claude Code for a stub `claude`, "log" for
                     `tail`) in the phone's title bar, pager and tabs sheet
  hosts              remote hosts (a second scratch fugue-server and an address nobody serves): the
                     sheet groups sessions under "This Mac" and each connected host, lists the host
                     not connected; a remote tab opens in the page and runs what is typed there
  floating           a pane floated elsewhere stays in its tab's pager; a tap shows it; docking keeps both
  history            the Text sheet's find also lists the server's history matches beyond the phone's
                     3,000 lines (History Matches); a tap copies one
  pane-actions       a long press on a pager chip: the pane's actions (rename, zoom, float / dock, move
                     to a new tab reach the server); captures portrait / landscape, light / dark
  screen-menu        the title bar's ⋯ (find, prompts, clear; Tab › and Session ›); Close Other Tabs
  pages              Go to Directory (into a folder, a new tab there) and Relay to Agent as phone sheets
  agents             ⋯ › New Tab with…: the launch step with program icons; a stub agent starts
  activity           the tabs screen's Activity button, by priority and by session; a tap opens the pane
  landscape-sheet    844x390: the tabs screen fills the page, at least four rows show
  offline-input      Return while the link is down keeps the text and says so; nothing runs later
  symbols            a powerline prompt's Nerd Font icons: the app's Symbols Nerd Font, fetched on first use
  resize-bottom      a desktop-size page at the end of the output stays there through pins (larger and
                     smaller than the page), taking the grid back (zsh, an Ink-style full redraw) and
                     a window resize; a view scrolled back keeps its line
  ink-redraw         a desktop-size page on a program that redraws as Cursor's agent does (Ink: erase
                     the last frame, write the next, in one write, 30 times a second; now and then
                     clear the screen and write it all again): no render shows a frame half drawn
  settings-hosts     the settings panel's Remote Hosts: list, a host's page, edit, remove, disconnect,
                     reconnect, add
  deck-hidden        no desktop Deck switch on the phone; Deck mode left on shows Deck's phone layout,
                     its Terminal switch gives the terminal back
  themes-empty       no theme catalogue: the Theme row says Default (no blank swatches)

Usage:
  python3 scripts/web-phone.py                         # every scenario
  python3 scripts/web-phone.py --only paste --only exited
  python3 scripts/web-phone.py --page clients/fugue-web/index.html   # serve the page source
  python3 scripts/web-phone.py --server server/target/debug/fugue-server --cli server/target/debug/fugue

Notes:
- --page needs a Debug fugue-server (FUGUE_DEBUG_WEB_SHELL_PAGE). The default server is the one
  in the Debug app (`sh scripts/build.sh --debug`); --server names another.
- Shells run `zsh -f` (no rc files, no history file), and shells the page starts get an empty ZDOTDIR
  in the scratch folder, so nothing reaches the user's history.
- Not covered: a real soft keyboard (the inset is simulated through visualViewport), the iOS paste
  prompt, real WebGL scaling at 2x/3x (runs at 1x).
"""
import argparse, datetime, importlib.util, json, os, re, shutil, signal, socket, subprocess, sys, tempfile, time, traceback, urllib.request
from pathlib import Path

# The headless browser stays silent: the Web Shell pages play Fugue's activity sounds (a turn
# done, a question waiting), which would come out of the speakers of whoever runs the checks
# (2026-12-19: nearly nonstop "done" sounds while checks ran). agent-browser passes
# AGENT_BROWSER_ARGS to Chrome; newline-separated.
_browser_args = os.environ.get('AGENT_BROWSER_ARGS', '')
if '--mute-audio' not in _browser_args:
    os.environ['AGENT_BROWSER_ARGS'] = (_browser_args + '\n' if _browser_args else '') + '--mute-audio'

ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location('fugue_web_parity', ROOT / 'scripts/web-parity.py')
wp = importlib.util.module_from_spec(_spec)
_argv, sys.argv = sys.argv, [sys.argv[0]]
_spec.loader.exec_module(wp)
sys.argv = _argv
fr = wp.fr

UA = ('Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 '
      '(KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1')

# A small CDP helper (Node's built-in WebSocket): keeps phone emulation and touch on one session and
# turns HTTP commands into touch gestures. Written into the scratch folder at run time.
CDP_HELPER = r"""
import http from 'node:http'; import fs from 'node:fs';
const [browserWs, port] = [process.argv[2], +process.argv[3]];
let ws, id = 0, sid = null; const pending = new Map();
const send = (method, params = {}, s = sid) => new Promise((res, rej) => {
  const m = { id: ++id, method, params }; if (s) m.sessionId = s; pending.set(m.id, { res, rej }); ws.send(JSON.stringify(m)); });
const sleep = ms => new Promise(r => setTimeout(r, ms));
const tp = (x, y) => [{ x, y, radiusX: 4, radiusY: 4, force: 1, id: 1 }];
const touch = (type, pts) => send('Input.dispatchTouchEvent', { type, touchPoints: pts });
async function emulate(w, h, scale) {
  await send('Emulation.setFocusEmulationEnabled', { enabled: true });
  await send('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 5 });
  await send('Emulation.setDeviceMetricsOverride', { width: w, height: h, deviceScaleFactor: scale || 1, mobile: true,
    screenOrientation: w > h ? { type: 'landscapePrimary', angle: 90 } : { type: 'portraitPrimary', angle: 0 } });
  await send('Emulation.setUserAgentOverride', { userAgent: process.env.UA, platform: 'iPhone' });
}
async function handle(c) {
  switch (c.cmd) {
    case 'emulate': return emulate(c.width, c.height, c.scale);
    case 'nav': return send('Page.navigate', { url: c.url });
    case 'reload': return send('Page.reload', { ignoreCache: true });
    case 'init': return (await send('Page.addScriptToEvaluateOnNewDocument', { source: c.source })).identifier;
    case 'uninit': return send('Page.removeScriptToEvaluateOnNewDocument', { identifier: c.id });
    case 'cpu': return send('Emulation.setCPUThrottlingRate', { rate: c.rate });
    case 'media': return send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: c.scheme || '' }, { name: 'prefers-reduced-motion', value: c.motion || '' }] });
    case 'desktop': await send('Emulation.setTouchEmulationEnabled', { enabled: false });
      await send('Emulation.setDeviceMetricsOverride', { width: c.width, height: c.height, deviceScaleFactor: c.scale || 1, mobile: false });
      return send('Emulation.setUserAgentOverride', { userAgent: c.ua, platform: 'MacIntel' });
    case 'tap': await touch('touchStart', tp(c.x, c.y)); await sleep(60); return touch('touchEnd', []);
    case 'long': await touch('touchStart', tp(c.x, c.y)); await sleep(c.ms || 800); return touch('touchEnd', []);
    // A long press the browser itself makes out, as on a phone: its own menu comes up (`long`, raw touches, ends in a click).
    case 'hold': return send('Input.synthesizeTapGesture', { x: c.x, y: c.y, duration: c.ms || 900, tapCount: 1, gestureSourceType: 'touch' });
    case 'swipe': { await touch('touchStart', tp(c.x1, c.y1)); const n = c.steps || 20;
      for (let i = 1; i <= n; i++) { await sleep((c.ms || 300) / n); await touch('touchMove', tp(c.x1 + (c.x2 - c.x1) * i / n, c.y1 + (c.y2 - c.y1) * i / n)); }
      return touch('touchEnd', []); }
    // One step of a finger: `type` is CDP's (touchStart, touchMove, touchEnd).
    case 'touch': return touch(c.type, c.type === 'touchEnd' ? [] : tp(c.x, c.y));
    case 'text': return send('Input.insertText', { text: c.text });
    // A mouse button's press, move or release (desktop pages): `type` is CDP's (mousePressed, mouseMoved, mouseReleased).
    case 'mouse': return send('Input.dispatchMouseEvent', { type: c.type, x: c.x, y: c.y, button: 'left',
      buttons: c.type === 'mouseReleased' ? 0 : (c.held ? 1 : 0), clickCount: c.type === 'mouseMoved' ? 0 : 1 });
    case 'wheel': return send('Input.dispatchMouseEvent', { type: 'mouseWheel', x: c.x, y: c.y, deltaX: c.dx || 0, deltaY: c.dy || 0, modifiers: c.ctrl ? 2 : 0 });
    // The right button, where it is pressed and let go.
    case 'rightclick': for (const type of ['mouseMoved', 'mousePressed', 'mouseReleased'])
        await send('Input.dispatchMouseEvent', { type, x: c.x, y: c.y, button: type === 'mouseMoved' ? 'none' : 'right', buttons: type === 'mousePressed' ? 2 : 0, clickCount: type === 'mouseMoved' ? 0 : 1 });
      return;
    case 'key': await send('Input.dispatchKeyEvent', { type: 'keyDown', key: c.key, code: c.key, windowsVirtualKeyCode: c.vk });
      return send('Input.dispatchKeyEvent', { type: 'keyUp', key: c.key, code: c.key, windowsVirtualKeyCode: c.vk });
    case 'eval': { const r = await send('Runtime.evaluate', { expression: c.expr, awaitPromise: true, returnByValue: true });
      if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails).slice(0, 400)); return r.result.value; }
    case 'shot': { const r = await send('Page.captureScreenshot', { format: 'png' }); fs.writeFileSync(c.path, Buffer.from(r.data, 'base64')); return c.path; }
    // An expression in a child frame whose URL contains `match` (in a world of its own: the frame's DOM, not its globals).
    case 'frameEval': { const { frameTree } = await send('Page.getFrameTree'); const all = [];
      (function walk(n) { all.push(n.frame); (n.childFrames || []).forEach(walk); })(frameTree);
      const f = all.find(x => x.parentId && x.url.indexOf(c.match || '') >= 0);
      if (!f) throw new Error('no frame with ' + c.match + ' among ' + all.map(x => x.url).join(' '));
      const w = await send('Page.createIsolatedWorld', { frameId: f.id, worldName: 'harness' });
      const r = await send('Runtime.evaluate', { expression: c.expr, contextId: w.executionContextId, awaitPromise: true, returnByValue: true });
      if (r.exceptionDetails) throw new Error(JSON.stringify(r.exceptionDetails).slice(0, 400)); return r.result.value; }
  }
  throw new Error('bad cmd ' + c.cmd);
}
ws = new WebSocket(browserWs);
ws.onmessage = ev => { const m = JSON.parse(ev.data); const p = m.id && pending.get(m.id);
  if (p) { pending.delete(m.id); m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result); } };
ws.onopen = async () => {
  const { targetInfos } = await send('Target.getTargets', {}, null);
  const t = targetInfos.find(t => t.type === 'page');
  sid = (await send('Target.attachToTarget', { targetId: t.targetId, flatten: true }, null)).sessionId;
  await send('Page.enable'); await send('Page.bringToFront'); await emulate(390, 844);
  http.createServer((req, res) => { let b = ''; req.on('data', d => b += d); req.on('end', async () => {
    try { res.end(JSON.stringify({ ok: true, r: await handle(JSON.parse(b)) })); }
    catch (e) { res.end(JSON.stringify({ ok: false, e: String(e) })); } }); }).listen(port, '127.0.0.1', () => console.log('ready'));
};
ws.onclose = () => process.exit(0);
"""


def free_port():
    with socket.socket() as s:
        s.bind(('127.0.0.1', 0)); return s.getsockname()[1]


class Phone:
    """A scratch fugue-server, its Web Shell, and a headless phone browser on it."""

    def __init__(self, out, page=None, server=None, cli=None):
        self.out, self.page = out, page
        self.server_bin = Path(server) if server else wp.SERVER_BINARY
        self.cli_bin = cli
        self.state_dir = self.server = self.helper = self.browser = None
        self.previous_handlers = {}

    def up(self):
        # A runner timeout or a closed shell should unwind through the caller's finally.
        # The scratch server runs in its own session and won't receive the same signal.
        def interrupted(signum, frame):
            raise SystemExit(128 + signum)

        for sig in (signal.SIGTERM, signal.SIGHUP):
            self.previous_handlers[sig] = signal.signal(sig, interrupted)
        self.state_dir = Path(tempfile.mkdtemp(prefix='fgph-', dir='/tmp'))
        env = {k: v for k, v in os.environ.items() if not k.startswith('FUGUE_') and k != 'NO_COLOR'}
        if self.page: env['FUGUE_DEBUG_WEB_SHELL_PAGE'] = str(Path(self.page).resolve())
        # Shells the page starts itself (New Tab, Split) are zsh with an empty ZDOTDIR: no rc files,
        # and history (macOS's /etc/zshrc names one) goes to the scratch folder.
        (self.state_dir / 'zdot').mkdir()
        env.update(SHELL='/bin/zsh', ZDOTDIR=str(self.state_dir / 'zdot'))
        # Stub agents first in the server's PATH (its own folders come before the login shell's), so
        # an agent the page starts is never a real one: `claude` prints FAKE-CLAUDE and waits.
        stubs = self.state_dir / 'stubs'
        stubs.mkdir()
        for name in ('claude', 'codex'):
            (stubs / name).write_text(f'#!/bin/sh\nprintf "FAKE-{name.upper()}[%s]\\n" "$*"\nexec cat\n')
            (stubs / name).chmod(0o755)
        # The user's own folders stay out of the server's PATH and HOME: the server looks agents up
        # in HOME's install folders (~/.local/bin, ~/.nvm, …) and on PATH, and the model catalog
        # runs what it finds there. With the user's HOME or PATH a check ran the real traex, agy,
        # cursor-agent… to list their models, and read the user's own agent logs.
        real_home = os.path.realpath(os.environ.get('HOME', '/nonexistent'))
        kept = [d for d in env.get('PATH', '/usr/bin:/bin').split(':')
                if d and not os.path.realpath(d).startswith(real_home + os.sep)]
        env['PATH'] = ':'.join([str(stubs)] + kept)
        scratch_home = self.state_dir / 'home'
        scratch_home.mkdir()
        env['HOME'] = str(scratch_home)
        # A harness built on this one may give the server more (web-deck.py: its own scratch HOME).
        env.update(getattr(self, 'extra_env', None) or {})
        # ssh hosts: the server (a Debug build) dials them with this config only, never the user's
        # ssh setup. It reaches nothing until a scenario copies a scratch sshd's config over it.
        self.ssh_config = self.state_dir / 'ssh_config'
        self.ssh_config.write_text(f'Host *\n  HostName 127.0.0.1\n  Port {free_port()}\n  IdentityFile /dev/null\n  IdentitiesOnly yes\n'
                                   '  IdentityAgent none\n  UserKnownHostsFile /dev/null\n  GlobalKnownHostsFile /dev/null\n')
        env['FUGUE_SSH_CONFIG'] = str(self.ssh_config)
        self.port = free_port()
        with open(self.state_dir / 'server.log', 'w') as log:
            self.server = subprocess.Popen([str(self.server_bin), '--state-dir', str(self.state_dir), '--socket', str(self.sock),
                                            '--http-bind', f'127.0.0.1:{self.port}'], env=env, stdout=log, stderr=subprocess.STDOUT,
                                           cwd='/tmp', start_new_session=True)
        for _ in range(100):
            if self.sock.exists(): break
            time.sleep(0.1)
        # The link opens a running terminal, or starts the default shell (which could write the
        # user's history): give it a `zsh -f` first.
        self.cli('api', 'call', 'session.create', json.dumps({'label': 'scratch', 'cwd': '/tmp', 'command': ['/bin/zsh', '-f']}))
        self.url = json.loads(self.cli('api', 'call', 'webshell.set_enabled', '{"enabled":true}'))['url']
        self.browser = f'fgph{os.getpid()}'
        subprocess.run(['agent-browser', '--session', self.browser, 'open', 'about:blank'], capture_output=True, timeout=60, check=True)
        cdp = subprocess.run(['agent-browser', '--session', self.browser, 'get', 'cdp-url'], capture_output=True, text=True, timeout=30).stdout.strip()
        script = self.state_dir / 'cdp.mjs'
        script.write_text(CDP_HELPER)
        self.helper_port = free_port()
        self.helper = subprocess.Popen(['node', str(script), cdp, str(self.helper_port)], env={**os.environ, 'UA': UA},
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if self.helper.stdout.readline().strip() != 'ready': raise RuntimeError('CDP helper did not start')
        # The link sets the Web Shell session cookie; every page after it is opened by its path.
        self.do(cmd='nav', url=self.url)
        self.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1')
        return self

    @property
    def sock(self):
        return self.state_dir / 'server.sock'

    def cli(self, *args):
        """The fugue CLI, always on the scratch server's socket (checked)."""
        assert str(self.sock).startswith('/tmp/fgph-') and self.sock.exists(), self.sock
        env = {k: v for k, v in os.environ.items() if not k.startswith('FUGUE_') and k != 'NO_COLOR'}
        env.update(FUGUE_SERVER_SOCKET=str(self.sock), FUGUE_STATE_DIR=str(self.state_dir))
        result = subprocess.run([self.cli_bin or wp.cli_path(), *args], env=env, capture_output=True, text=True, timeout=30, cwd='/tmp')
        if result.returncode != 0: raise RuntimeError(f'fugue {" ".join(args)}: {result.stderr.strip() or result.stdout.strip()}')
        return result.stdout

    def down(self):
        try:
            if self.helper: self.helper.kill()
            if self.browser: subprocess.run(['agent-browser', '--session', self.browser, 'close'], capture_output=True, timeout=30)
        finally:
            try:
                if self.server: self.server.terminate()
                if self.state_dir: fr.stop_scratch_servers(self.state_dir)
            finally:
                for sig, previous in self.previous_handlers.items():
                    signal.signal(sig, previous)
                self.previous_handlers.clear()

    # The page

    def do(self, **command):
        req = urllib.request.Request(f'http://127.0.0.1:{self.helper_port}/', data=json.dumps(command).encode(), method='POST')
        reply = json.loads(urllib.request.urlopen(req, timeout=60).read())
        if not reply['ok']: raise RuntimeError(f"{command.get('cmd')}: {reply['e']}")
        return reply.get('r')

    def ev(self, expression):
        value = self.do(cmd='eval', expr=f'(async function(){{return JSON.stringify(await ({expression}));}})()')
        return json.loads(value) if value is not None else None

    def fev(self, expression, match=''):
        """`expression` in the page's child frame whose URL contains `match` (its DOM), as JSON."""
        value = self.do(cmd='frameEval', match=match, expr=f'(async function(){{return JSON.stringify(await ({expression}));}})()')
        return json.loads(value) if value is not None else None

    def open(self, block):
        self.do(cmd='nav', url=f"http://127.0.0.1:{self.port}/s/{block.split(':')[-1].lower()}")
        self.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1')
        time.sleep(0.8)

    def wait(self, expression, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                if self.ev(f'!!({expression})'): return True
            except RuntimeError: pass
            time.sleep(0.1)
        raise AssertionError(f'timed out waiting for {expression}')

    def tap(self, selector, pause=0.3):
        r = self.ev(f"(function(){{var e=document.querySelector({json.dumps(selector)});if(!e)return null;var r=e.getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2]}})()")
        assert r, f'nothing at {selector}'
        self.do(cmd='tap', x=round(r[0]), y=round(r[1])); time.sleep(pause)

    def type(self, text):
        self.do(cmd='text', text=text); time.sleep(0.2)

    def enter(self, pause=0.8):
        self.do(cmd='key', key='Enter', vk=13); time.sleep(pause)


    def row(self, title):
        """The centre of the tabs sheet's row for the tab called `title` (the sheet must be open)."""
        r = self.ev("(function(){var t=Array.from(document.querySelectorAll('#nav-panel .nav-item')).filter(function(i){var n=i.querySelector('.dp-l1 b');return n&&n.textContent===%s})[0];"
                    "if(!t)return null;var row=t.querySelector('.dw-row');row.scrollIntoView({block:'center'});var r=row.getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2]})()" % json.dumps(title))
        assert r, f'no row for {title}'
        return round(r[0]), round(r[1])

    def sheet(self, show=True):
        """The tabs screen (back from the tab on screen), or (show=False) the tab's screen again."""
        if show:
            if not self.ev('document.body.classList.contains("ph-list")'): self.tap('#nav-back', 0.2)
            self.wait('document.body.classList.contains("ph-list")&&document.querySelector("#nav-panel .nav-item")')
            time.sleep(0.4)
        else:
            if self.ev('document.body.classList.contains("ph-list")'):
                self.ev('(function(){window._wbTermScreen("tab",{});return 1})()')
            time.sleep(0.45)

    def listed(self):
        return self.ev('document.body.classList.contains("ph-list")')

    def shot(self, name):
        path = self.out / f'{name}.png'
        self.do(cmd='shot', path=str(path))
        return str(path)

    def term(self):
        return self.ev('(function(){var t=window._wbPrimarySession.term,b=t.buffer.active,bar=document.getElementById("mobile-input-bar"),'
                       'pill=document.getElementById("jump-latest");return {rows:t.rows,cols:t.cols,vy:b.viewportY,base:b.baseY,'
                       'pill:pill.classList.contains("show")?pill.textContent:null,exited:bar.classList.contains("exited"),'
                       'shift:t.element.style.transform||""}})()')

    def screen_text(self):
        return self.ev('(function(){var b=window._wbPrimarySession.term.buffer.active,o=[];for(var i=0;i<b.length;i++)o.push(b.getLine(i).translateToString(true));return o.join("\\n")})()')

    def capture(self, block):
        return self.cli('capture', '-b', block)

    def window(self, label, session, *command):
        return json.loads(self.cli('window', 'new', label, '-s', session, '--', *command))['block_id']


ZSH = ['/bin/zsh', '-f']


def fixture(p):
    """A session with a zsh (300 lines of output) and a plain `cat` (no bracketed paste)."""
    s = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'web-api', 'cwd': '/tmp', 'command': ZSH})))
    shell = s['windows'][0]['blocks'][0]['block_id']
    p.cli('send', '-b', shell, '--enter', "PS1='%# '; for i in {1..300}; do echo \"build step $i: compiling crate_$((i%40)) ... ok\"; done")
    cat = p.window('cat', s['session_id'], '/bin/cat')
    p.cli('window', 'rename', s['windows'][0]['window_id'], 'build log')
    # An agent waiting for an answer (activity "blocked", reported with OSC 7501), a second session
    # with a split tab (vim | top) and a tab whose program already exited.
    waiting = p.window('agent: parser fix', s['session_id'], '/bin/sh', '-c',
                       "printf '\\033]7501;state=blocked:app=claude-code\\007Do you want to apply this edit? [y/n] '; read x; echo \"answer-$x\"; sleep 600")
    s2 = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'infra-deploy', 'cwd': '/tmp', 'command': ZSH})))
    split = p.window('edit + top', s2['session_id'], *ZSH)
    right = json.loads(p.cli('api', 'call', 'block.split', json.dumps({'block_id': split, 'direction': 'right', 'command': ZSH})))['block_id']
    p.cli('block', 'rename', split, 'vim'); p.cli('block', 'rename', right, 'top')
    p.cli('send', '-b', split, '--enter', "PS1='vim%# '; echo left-pane-$((20+1))")
    p.cli('send', '-b', right, '--enter', "PS1='top%# '; echo right-pane-$((30+2))")
    retry = p.window('agent: retry', s2['session_id'], '/bin/sh', '-c', 'echo "retry failed"; exit 1')
    time.sleep(1.0)
    return {'session': s['session_id'], 'shell': shell, 'cat': cat, 'waiting': waiting, 'session2': s2['session_id'],
            'shell2': s2['windows'][0]['blocks'][0]['block_id'], 'split': split, 'right': right, 'retry': retry}


SCENARIOS = {}


def scenario(name):
    def register(function):
        SCENARIOS[name] = function
        return function
    return register


@scenario('scroll-back-type')
def scroll_back_type(p, f):
    p.open(f['shell'])
    p.do(cmd='swipe', x1=200, y1=200, x2=200, y2=650, ms=300, steps=20); time.sleep(1.5)
    p.cli('send', '-b', f['shell'], '--enter', 'seq 1 40'); time.sleep(1.0)
    back = p.term()
    assert back['vy'] < back['base'], back
    assert back['pill'] and '40' in back['pill'] or (back['pill'] and 'new' in back['pill']), back
    p.shot('scroll-back-pill')
    p.tap('#mobile-input'); p.type('echo marker-$((6*7))'); p.enter(1.2)
    after = p.term()
    assert after['vy'] == after['base'] and not after['pill'], after
    assert 'marker-42' in p.capture(f['shell']), 'the command did not run'
    p.shot('scroll-back-typed')
    # An agent that draws its part of the screen again (cursor up, the lines, a line feed after each)
    # adds nothing: the pill keeps to "Latest" until lines go into the history, and counts those.
    p.cli('send', '-b', f['shell'], '--enter', "for i in {1..60}; do for j in 1 2 3 4 5; do printf 'frame %s line %s\\033[K\\n' $i $j; done; printf '\\033[5A'; sleep .1; done; printf '\\033[5B'; seq 1 7")
    time.sleep(1.0)
    p.do(cmd='swipe', x1=200, y1=200, x2=200, y2=650, ms=300, steps=20); time.sleep(2.0)
    drawn = p.term()
    assert drawn['vy'] < drawn['base'] and drawn['pill'] and not re.search(r'\d', drawn['pill']), drawn
    time.sleep(5.5)
    more = p.term(); grown = more['base'] - drawn['base']
    assert grown >= 7 and re.search(r'\d+', more['pill']).group() == str(grown), (drawn, more)
    return {'scrolled': back, 'typed': after, 'redrawn': drawn, 'then': more}


@scenario('paste')
def paste(p, f):
    p.open(f['shell'])
    p.ev('(function(){navigator.clipboard.readText=function(){return Promise.resolve("echo one-$((1+1))\\necho two-$((2+2))")};window.__conf=[];window.confirm=function(m){window.__conf.push(m);return true};return 1})()')
    p.ev('(function(){document.querySelector("[data-sk=paste]").click();return 1})()'); time.sleep(1.0)
    shown = p.capture(f['shell'])
    assert 'one-2' not in shown and 'two-4' not in shown, 'a line ran before Return'
    assert p.ev('window.__conf.length') == 0, 'zsh takes bracketed paste: no question'
    p.shot('paste-bracketed')
    p.tap('#mobile-input'); p.enter(1.2)
    ran = p.capture(f['shell'])
    assert 'one-2' in ran and 'two-4' in ran, ran[-400:]
    p.open(f['cat'])
    p.ev('(function(){navigator.clipboard.readText=function(){return Promise.resolve("first line\\nsecond line")};window.__conf=[];window.confirm=function(m){window.__conf.push(m);return false};return 1})()')
    p.ev('(function(){document.querySelector("[data-sk=paste]").click();return 1})()'); time.sleep(1.0)
    asked = p.ev('window.__conf')
    assert len(asked) == 1 and '2' in asked[0], asked
    assert 'first line' not in p.capture(f['cat']), 'declined paste was sent'
    return {'asked': asked[0]}


# A busy agent's terminal UI: input raw, bracketed paste on (said again with every draw). Each read
# waits 0.6 s first, then takes all that waits. A bracketed paste goes into its input; an Enter in
# the same read as a paste's end is held, with what follows, until the next read (Cursor CLI keeps
# what follows ESC[201~ in its chunk); otherwise Enter submits, appending SUBMIT:<input> to argv[1].
BUSY_TUI_PY = r'''import os, select, sys, time, tty
record = sys.argv[1]
tty.setraw(0)
buf, held = b"", b""
def draw():
    os.write(1, b"\x1b[?2004h\x1b[H\x1b[2Jbusy\r\n\xe2\x80\xba " + buf.replace(b"\n", b"\r\n  "))
draw()
S, E = b"\x1b[200~", b"\x1b[201~"
while True:
    select.select([0], [], [])
    time.sleep(0.6)
    data = os.read(0, 65536)
    if not data:
        break
    data, held = held + data, b""
    i, paste, ended = 0, False, False
    while i < len(data):
        if data.startswith(S, i):
            paste, i = True, i + len(S); continue
        if data.startswith(E, i):
            paste, ended, i = False, True, i + len(E); continue
        b = data[i]; i += 1
        if paste:
            buf += b"\n" if b == 13 else bytes([b]); continue
        if b == 13 and ended:
            held = data[i - 1:]; break
        if b == 13:
            with open(record, "a") as f:
                f.write("SUBMIT:" + buf.decode("utf-8", "replace").replace("\n", "\u23ce") + "\n")
            buf = b""
        elif b == 0x15:
            buf = b""
        else:
            buf += bytes([b])
    draw()
'''


@scenario('compose-busy')
def compose_busy(p, f):
    script, record = p.state_dir / 'busy_tui.py', p.state_dir / 'busy-record.txt'
    script.write_text(BUSY_TUI_PY)
    block = p.window('agent: busy', f['session'], '/usr/bin/python3', '-u', str(script), str(record))
    records = lambda: record.read_text().splitlines() if record.exists() else []
    p.open(block)
    p.wait('window._wbPrimarySession.term.modes.bracketedPasteMode')
    p.ev('(function(){localStorage.setItem("fugue.wt.device.inputMode","compose");window.__nav=[];var f=window.fetch;'
         'window.fetch=function(u,o){if(o&&o.body)window.__nav.push(JSON.parse(o.body));return f.apply(this,arguments)};return 1})()')
    # The page's old way (as on a server without submitInput): the paste, Return 50 ms later.
    p.ev('(function(){window.__submit=window._wbSubmitInput;window._wbSubmitInput=null;return 1})()')
    p.tap('#mobile-input'); p.type('run the tests'); p.enter(2.0)
    assert records() == [], f'the old Return was not held: {records()}'
    p.shot('compose-busy-held')
    p.cli('send', '-b', block, '\x15'); time.sleep(1.5)
    assert records() == ['SUBMIT:run the tests'], f'held until the next key: {records()}'
    # The server's way: it pastes, waits for the screen, presses Return.
    p.ev('(function(){window._wbSubmitInput=window.__submit;return 1})()')
    p.tap('#mobile-input'); p.type('fix the lint'); p.enter(0.3)
    deadline = time.monotonic() + 8
    while len(records()) < 2 and time.monotonic() < deadline:
        time.sleep(0.2)
    assert records() == ['SUBMIT:run the tests', 'SUBMIT:fix the lint'], records()
    asked = [x for x in p.ev('window.__nav') if x.get('action') == 'submitInput']
    assert asked == [{'action': 'submitInput', 'pane': block.split(':')[-1].lower(), 'text': 'fix the lint', 'bracketed': True}], asked
    assert p.ev('document.getElementById("mobile-input").value') == '', 'the box was emptied'
    p.shot('compose-busy-sent')
    return {'records': records()}


@scenario('keys')
def keys(p, f):
    p.open(f['shell'])
    keys = p.ev('Array.from(document.querySelectorAll("#mobile-bar-keys button")).map(function(b){var r=b.getBoundingClientRect();return [b.textContent,Math.round(r.x),Math.round(r.y),Math.round(r.width)]})')
    assert len(keys) == 8 and len({k[2] for k in keys}) == 1 and all(k[1] + k[3] <= 390 for k in keys), keys
    p.shot('keys-row')
    p.tap('#mobile-more', 0.5)
    assert p.ev('document.getElementById("mobile-input-bar").classList.contains("extra-open")')
    p.shot('keys-extra')
    p.tap('#mobile-more')
    p.cli('send', '-b', f['shell'], '--enter', 'sleep 30'); time.sleep(0.5)
    p.tap('[data-mod=ctrl]')
    assert p.ev('document.querySelector("[data-mod=ctrl]").classList.contains("mod-on")')
    p.shot('keys-ctrl-armed')
    p.tap('#mobile-input'); p.type('c'); time.sleep(1.0)
    assert p.ev('document.getElementById("mobile-input").value') == '', 'the c went into the box'
    assert not p.ev('document.querySelector("[data-mod=ctrl]").classList.contains("mod-on")'), 'Ctrl stayed armed'
    assert '^C' in p.capture(f['shell'])[-300:], 'no ^C reached the shell'
    return {'keys': [k[0] for k in keys]}


@scenario('keyboard')
def keyboard(p, f):
    p.open(f['shell'])
    p.cli('send', '-b', f['shell'], '--enter', 'clear; seq 1 100'); time.sleep(1.0)
    rows_pty = lambda: json.loads(p.cli('block', 'inspect', f['shell'], '--json'))['rows']
    before = p.term(); pty0 = rows_pty()
    p.ev('(function(){var vv=window.visualViewport;Object.defineProperty(vv,"height",{configurable:true,get:function(){return window.innerHeight-336}});vv.dispatchEvent(new Event("resize"));return 1})()')
    time.sleep(1.2)
    open_ = p.term(); pty1 = rows_pty()
    p.shot('keyboard-open')
    p.ev('(function(){var vv=window.visualViewport;delete vv.height;vv.dispatchEvent(new Event("resize"));return 1})()')
    time.sleep(1.2)
    closed = p.term(); pty2 = rows_pty()
    assert before['rows'] == open_['rows'] == closed['rows'], (before, open_, closed)
    assert pty0 == pty1 == pty2, (pty0, pty1, pty2)
    assert open_['shift'] and not closed['shift'], (open_, closed)
    return {'rows': before['rows'], 'pty_rows': pty0, 'shift': open_['shift']}


@scenario('exited')
def exited(p, f):
    block = p.window('agent: finished', f['session'], '/bin/sh', '-c', 'echo "agent: all done"; read x; echo "bye-$x"; exit 3')
    time.sleep(0.5)
    p.open(block)
    p.tap('#mobile-input'); p.type('ok'); p.enter(1.5)
    p.wait('document.getElementById("mobile-input-bar").classList.contains("exited")')
    text = p.ev('document.getElementById("mobile-exit-text").textContent')
    assert '3' in text, text
    assert 'bye-ok' in p.screen_text()
    p.shot('exited')
    p.do(cmd='reload'); time.sleep(2.5)
    href = p.ev('location.href')
    assert block.split(':')[-1].lower() in href, href
    p.wait('document.getElementById("mobile-input-bar").classList.contains("exited")')
    assert not p.listed(), 'the tabs screen took over'
    p.shot('exited-reloaded')
    return {'text': text, 'reloaded': href}


@scenario('copy')
def copy(p, f):
    p.open(f['shell'])
    p.cli('send', '-b', f['shell'], '--enter', 'for i in {1..30}; do echo "find-$((i*2))-me"; done; echo copy-marker-$((3*3))'); time.sleep(0.8)
    p.do(cmd='long', x=200, y=400, ms=800); time.sleep(0.6)
    assert p.ev('document.getElementById("text-sheet").classList.contains("open")'), 'long press did not open the Text sheet'
    assert 'copy-marker-9' in p.ev('document.getElementById("ts-text").textContent')
    p.shot('copy-sheet')
    count = p.ev('(function(){var f=document.getElementById("ts-find");f.value="-me";f.dispatchEvent(new Event("input"));return document.getElementById("ts-count").textContent})()')
    assert count == '31/31', count  # 30 lines and the command line
    p.shot('copy-find')
    p.ev('(function(){window.__copied=null;navigator.clipboard.writeText=function(t){window.__copied=t;return Promise.resolve()};document.getElementById("ts-screen").click();return 1})()')
    time.sleep(0.3)
    assert 'copy-marker-9' in (p.ev('window.__copied') or ''), 'Copy screen'
    p.ev('(function(){document.getElementById("ts-close").click();return 1})()')
    before = p.term()
    p.do(cmd='swipe', x1=200, y1=200, x2=200, y2=600, ms=300, steps=20); time.sleep(1.2)
    after = p.term()
    assert after['vy'] < before['vy'], 'a drag no longer scrolls'
    assert not p.ev('document.getElementById("text-sheet").classList.contains("open")')
    return {'find': count}


@scenario('history')
def history(p, f):
    """A line the phone's 3,000 lines no longer hold: the Text sheet's find counts none in the
    buffer and lists it under History Matches (the server's scrollback); a tap copies it."""
    p.open(f['shell'])
    p.cli('send', '-b', f['shell'], '--enter', 'echo phone-needle-back; seq 1 3400')
    p.wait("(function(){var b=window._wbPrimarySession.term.buffer.active;for(var i=b.length-1;i>=Math.max(0,b.length-80);i--){var l=b.getLine(i);if(l&&l.translateToString(true).trim()==='3400')return true;}return false})()", 20)
    p.do(cmd='long', x=200, y=400, ms=800); time.sleep(0.6)
    assert p.ev('document.getElementById("text-sheet").classList.contains("open")'), 'long press did not open the Text sheet'
    count = p.ev('(function(){var f=document.getElementById("ts-find");f.value="phone-needle";f.dispatchEvent(new Event("input"));return document.getElementById("ts-count").textContent})()')
    p.wait("!!document.querySelector('#text-sheet .hi-panel .hi-row')", 10)
    rows = p.ev("[].map.call(document.querySelectorAll('#text-sheet .hi-panel .hi-m'),function(r){return r.textContent})")
    title = p.ev("document.querySelector('#text-sheet .hi-panel .hi-title').textContent")
    assert any(r.strip() == 'phone-needle-back' for r in rows), rows
    p.shot('history-sheet')
    p.ev('(function(){window.__copied=null;navigator.clipboard.writeText=function(t){window.__copied=t;return Promise.resolve()};return 1})()')
    row = p.ev("(function(){var r=[].filter.call(document.querySelectorAll('#text-sheet .hi-panel .hi-row'),function(x){return x.textContent.trim()==='phone-needle-back'})[0].getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2]})()")
    p.do(cmd='tap', x=round(row[0]), y=round(row[1])); time.sleep(0.4)
    copied = p.ev('window.__copied')
    assert copied == 'phone-needle-back', copied
    p.ev('(function(){document.getElementById("ts-close").click();return 1})()')
    assert not p.ev("!!document.querySelector('#text-sheet .hi-panel')"), 'the list stays after closing'
    return {'bufferCount': count, 'rows': rows, 'title': title}


@scenario('landscape')
def landscape(p, f):
    p.do(cmd='emulate', width=844, height=390); time.sleep(0.5)
    try:
        p.open(f['shell'])
        state = p.term()
        keys = p.ev('Array.from(document.querySelectorAll("#mobile-bar-keys button")).map(function(b){return Math.round(b.getBoundingClientRect().y)})')
        bar = p.ev('document.getElementById("mobile-input-bar").getBoundingClientRect().height')
        assert state['rows'] >= 10 and len(set(keys)) == 1, (state, keys)
        p.shot('landscape')
        # The keys sit beside the field (one row); the extra keys take two rows.
        field = p.ev('Math.round(document.getElementById("mobile-input").getBoundingClientRect().y)')
        assert bar <= 64 and abs(field - keys[0]) <= 8, (bar, field, keys)
        p.tap('#mobile-more', 0.4)
        extra = p.ev('Array.from(document.querySelectorAll("#mobile-extra button")).map(function(b){return Math.round(b.getBoundingClientRect().y)})')
        assert len(set(extra)) == 2, extra
        p.shot('landscape-extra'); p.tap('#mobile-more')
        return {'rows': state['rows'], 'cols': state['cols'], 'bar': bar, 'extra_rows': len(set(extra))}
    finally:
        p.do(cmd='emulate', width=390, height=844); time.sleep(0.5)


def href_pane(p):
    return p.ev('location.pathname').rstrip('/').split('/')[-1]


def pid(block):
    return block.split(':')[-1].lower()


@scenario('titlebar')
def titlebar(p, f):
    """The tab screen's header, as Agents mode's thread header: back, the tile and title (session · path),
    ⋯ (Settings last), the dot; no mode switch there (it is on the lists) and no HUD pills."""
    p.open(f['shell'])
    bar = p.ev('(function(){var o=document.getElementById("nav-open").getBoundingClientRect(),s=document.getElementById("status"),b=document.getElementById("nav-back").getBoundingClientRect(),'
               'm=document.getElementById("nav-more").getBoundingClientRect();'
               'return {chip:[Math.round(o.width),Math.round(o.height)],title:document.querySelector(".nc-t").textContent,sub:document.querySelector(".nc-s").textContent,'
               'hud:getComputedStyle(document.getElementById("hud-bar")).display,dotInBar:s.parentNode.id,dot:s.className,dotW:s.getBoundingClientRect().width,'
               'gear:!!document.getElementById("nav-gear"),modeInBar:!!document.querySelector("#nav-bar .mode-seg"),'
               'back:[Math.round(b.left),Math.round(b.width),Math.round(b.height)],backFirst:b.right<=o.left,moreAfter:m.left>=o.right-1,'
               'backHit:document.elementFromPoint(b.left+b.width/2,b.top+b.height/2).closest("#nav-back")!==null}})()')
    assert bar['chip'][1] >= 44 and bar['chip'][0] > 120, bar
    assert bar['title'] == 'build log' and 'web-api' in bar['sub'] and '/tmp' in bar['sub'], bar
    assert bar['hud'] == 'none' and bar['dotInBar'] == 'nav-bar' and bar['dot'] == 'ok' and bar['dotW'] == 8, bar
    assert bar['back'][0] <= 4 and bar['back'][1] >= 40 and bar['back'][2] >= 44 and bar['backFirst'] and bar['moreAfter'] and bar['backHit'], bar
    assert not bar['modeInBar'], 'the mode switch is on the lists only (as in Agents mode)'
    assert not bar['gear'], 'Settings moved into ⋯ (as in Agents mode): no ⚙ in the title bar'
    p.shot('titlebar')
    # ⋯ ends with Settings, which opens the settings panel.
    p.ev('(function(){window.__settings=0;window._wbOpenSettings=function(){window.__settings++};return 1})()')
    p.tap('#nav-more', 0.2)
    p.wait('window._wbPhone&&window._wbPhone.state().menu')
    items = menu_items(p)
    assert items[-1] == 'Settings', items
    p.shot('titlebar-more')
    menu_pick(p, 'Settings', pause=0.3)
    assert p.ev('window.__settings') == 1
    # An exited pane: the chip says so, also after a reload (not "terminal closed").
    p.open(f['retry']); time.sleep(0.5)
    sub = p.ev('document.querySelector(".nc-s").textContent')
    assert 'Exited 1' in sub, sub
    p.do(cmd='reload')
    p.wait('document.querySelector(".nc-s")&&document.querySelector(".nc-s").textContent.indexOf("Exited 1")>=0')
    title = p.ev('document.querySelector(".nc-t").textContent')
    assert title == 'agent: retry', title
    p.shot('titlebar-exited')
    return {'bar': bar, 'more': items, 'exited': sub}


SHEET_JS = r"""(function(){var rows={};Array.from(document.querySelectorAll("#nav-panel .nav-item")).forEach(function(i){
  var r=i.querySelector(".dw-row"),b=r.querySelector(".dp-st"),t=r.querySelector(".dp-l1 b"),s=r.querySelector(".dp-l2 .p"),n=i.nextElementSibling;
  rows[t.textContent]={sub:s&&s.textContent,badge:b&&b.textContent,dots:!!r.querySelector(".nav-working-dots"),exited:r.classList.contains("exited"),
    titleAbove:!s||t.getBoundingClientRect().bottom<=s.getBoundingClientRect().top+1,
    chips:n&&n.classList.contains("ph-chips")?Array.from(n.children).map(function(c){return c.textContent}):null}});
  var btns=Array.from(document.querySelectorAll("#nav-panel .dw-ghead button")).map(function(b){var q=b.getBoundingClientRect();return [Math.round(q.width),Math.round(q.height)]});
  var inner=document.getElementById("nav-sheet-inner"),panel=document.getElementById("nav-panel");
  return {rows:rows,btns:btns,heads:Array.from(document.querySelectorAll("#nav-panel .dw-ghead .gn")).map(function(e){return e.textContent}),
    fab:!!inner.querySelector(".dp-fab"),end:parseFloat(getComputedStyle(panel).paddingBottom),plus:document.querySelectorAll("#nav-panel .dw-ghead [data-act=newtab]").length,
    search:!!document.querySelector("#nav-ltop #nav-psearch input"),current:Array.from(document.querySelectorAll("#nav-panel .dw-row[aria-current] .dp-l1 b")).map(function(e){return e.textContent})}})()"""


@scenario('sheet')
def sheet(p, f):
    """The tabs screen: search, title before path, badges, 36 px session buttons, no floating New Tab
    (each session has its ＋), the tab on screen marked, the launch step."""
    p.open(f['shell'])
    p.sheet()
    info = p.ev(SHEET_JS)
    r = info['rows']
    assert info['search'] and not info['fab'] and info['end'] < 40 and info['plus'] == len(info['heads']), info
    assert info['current'] == ['build log'], info['current']
    assert info['btns'] and all(w >= 36 and h >= 36 for w, h in info['btns']), info['btns']
    assert r['build log']['titleAbove'] and r['build log']['sub'].startswith(('~', '/')), r['build log']
    assert r['agent: parser fix']['badge'] in ('Waiting for you', '等你回复'), r['agent: parser fix']
    assert r['agent: retry']['badge'] == 'Exited 1' and r['agent: retry']['exited'], r['agent: retry']
    assert r['edit + top']['chips'] == ['vim', 'top'], r['edit + top']
    p.shot('sheet')
    # Search: only the matching tabs.
    p.tap('#nav-psearch input'); p.type('retry'); time.sleep(0.3)
    found = p.ev('Array.from(document.querySelectorAll("#nav-panel .dp-l1 b")).map(function(e){return e.textContent})')
    assert found == ['agent: retry'], found
    p.shot('sheet-search')
    p.ev('(function(){var i=document.querySelector("#nav-psearch input");i.value="";i.dispatchEvent(new Event("input"));i.blur();return 1})()'); time.sleep(0.3)
    # A long press on a session's ＋: the launch step, with a way back.
    b = p.ev('(function(){var r=document.querySelector("#nav-panel .dw-ghead [data-act=newtab]").getBoundingClientRect();return [Math.round(r.x+r.width/2),Math.round(r.y+r.height/2)]})()')
    p.do(cmd='long', x=b[0], y=b[1], ms=800); time.sleep(0.4)
    launch = p.ev('(function(){var h=document.querySelector("#nav-panel .ph-head.l");return h&&{title:h.textContent,rows:Array.from(document.querySelectorAll("#nav-panel .dw-row .dp-l1 b")).map(function(e){return e.textContent})}})()')
    assert launch and launch['rows'], launch
    p.shot('sheet-launch')
    p.tap('#nav-panel .ph-head.l button'); time.sleep(0.3)
    assert p.ev('!!document.querySelector("#nav-panel .nav-item")'), 'Back did not return to the tabs'
    # An exited tab opens (its last screen) instead of failing.
    x, y = p.row('agent: retry'); p.do(cmd='tap', x=x, y=y); time.sleep(1.2)
    assert href_pane(p) == pid(f['retry']), href_pane(p)
    p.wait('document.getElementById("mobile-input-bar").classList.contains("exited")')
    assert 'retry failed' in p.screen_text()
    p.shot('sheet-opened-exited')
    return {'rows': r, 'launch': launch}


@scenario('actions')
def actions(p, f):
    """M8: a long press on a tab row opens its actions: rename, copy link, move, split, close."""
    tab = p.window('actions-tab', f['session'], *ZSH); time.sleep(0.5)
    p.open(f['shell'])
    p.ev('(function(){window.prompt=function(){return "renamed-tab"};window.confirm=function(){return true};window.__copied=null;'
         'navigator.clipboard.writeText=function(t){window.__copied=t;return Promise.resolve()};return 1})()')

    def menu(title):
        if not p.listed(): p.sheet()
        x, y = p.row(title); p.do(cmd='long', x=x, y=y, ms=800); time.sleep(0.4)
        assert p.ev('document.getElementById("ph-menu").classList.contains("show")'), 'no action sheet'
        return p.ev('Array.from(document.querySelectorAll("#ph-menu .pm-box button")).map(function(b){return b.textContent})')

    def pick(*words):
        label = p.ev('(function(w){var b=Array.from(document.querySelectorAll("#ph-menu .pm-box button")).filter(function(b){return w.some(function(x){return b.textContent.indexOf(x)>=0})})[0];'
                     'if(!b)return null;b.click();return b.textContent})(%s)' % json.dumps(list(words)))
        assert label, (words, p.ev('Array.from(document.querySelectorAll("#ph-menu .pm-box button")).map(function(b){return b.textContent})'))
        time.sleep(1.0)
        return label

    def groups():
        if not p.listed(): p.sheet()
        return p.ev('(function(){var o={};Array.from(document.querySelectorAll("#nav-panel .dw-group")).forEach(function(g){o[g.querySelector(".dw-ghead .gn").textContent]='
                    'Array.from(g.querySelectorAll(".dp-l1 b")).map(function(e){return e.textContent})});return o})()')

    items = menu('actions-tab')
    p.shot('actions-sheet')
    for want in (('Rename', '重命名'), ('Split Right', '向右'), ('Split Down', '向下'), ('Copy Web Shell Link', '链接'), ('Move Tab to', '移到'), ('Close Tab', '关闭标签页')):
        assert any(w in i for i in items for w in want), (want, items)
    # The row takes its new words in place: it is still the node a finger may be on.
    p.ev('(function(){Array.from(document.querySelectorAll("#nav-panel .dw-row")).forEach(function(r){r.__was=r.querySelector(".dp-l1 b").textContent});return 1})()')
    pick('Rename', '重命名')
    assert 'renamed-tab' in groups()['web-api'], groups()
    kept = p.ev('Array.from(document.querySelectorAll("#nav-panel .dw-row")).filter(function(r){return r.querySelector(".dp-l1 b").textContent==="renamed-tab"}).map(function(r){return r.__was||null})')
    assert kept == ['actions-tab'], ('the row was drawn again', kept)
    menu('renamed-tab'); pick('Link', '链接')
    link = p.ev('window.__copied') or ''
    assert '/w?token=' in link and 'pane=' + pid(tab) in link, link
    menu('renamed-tab'); pick('Move Tab to', '移到')
    sub = p.ev('Array.from(document.querySelectorAll("#ph-menu .pm-box button")).map(function(b){return b.textContent})')
    p.shot('actions-move')
    pick('infra-deploy')
    assert 'renamed-tab' in groups()['infra-deploy'], groups()
    menu('renamed-tab'); pick('Split Right', '向右')
    split_pane = href_pane(p)
    assert split_pane != pid(tab) and p.ev('document.body.classList.contains("ph-split")'), split_pane
    p.shot('actions-split')
    menu('renamed-tab'); pick('Close Pane', '关闭窗格')
    p.wait('!document.body.classList.contains("ph-split")')
    assert href_pane(p) == pid(tab), (href_pane(p), pid(tab))
    menu('renamed-tab'); pick('Close Tab', '关闭标签页')
    p.wait('(function(){return location.pathname.indexOf(%s)<0})()' % json.dumps(pid(tab)))
    return {'items': items, 'move_to': sub, 'link': link}


@scenario('switch')
def switch(p, f):
    """M14: tabs switch in the page (no load) and the box keeps its text; a split tab's pager and swipes."""
    p.open(f['shell'])
    p.ev('(function(){window.__same=1;return 1})()')
    p.tap('#mobile-input'); p.type('kept text'); p.ev('(function(){document.activeElement.blur();return 1})()')
    p.sheet(); x, y = p.row('cat'); p.do(cmd='tap', x=x, y=y); time.sleep(1.0)
    assert p.ev('window.__same') == 1, 'the page was loaded again'
    assert href_pane(p) == pid(f['cat']) and p.ev('document.querySelector(".nc-t").textContent') == 'cat'
    assert p.ev('document.getElementById("mobile-input").value') == 'kept text'
    p.ev('(function(){document.getElementById("mobile-input").value="";return 1})()')
    p.tap('#mobile-input'); p.type('typed-into-cat'); p.enter(1.0)
    assert 'typed-into-cat' in p.capture(f['cat'])
    p.shot('switch-cat')
    p.sheet(); x, y = p.row('edit + top'); p.do(cmd='tap', x=x, y=y); time.sleep(1.0)
    pager = p.ev('Array.from(document.querySelectorAll("#nav-pager button")).map(function(b){return [b.textContent,b.classList.contains("on")]})')
    assert p.ev('document.body.classList.contains("ph-split")') and [t for t, _ in pager] == ['vim', 'top'], pager
    shown = p.ev('(function(){var r=document.querySelector("#nav-pager button").getBoundingClientRect(),t=document.getElementById("terminal").getBoundingClientRect();return r.height>=28&&r.bottom<=t.top})()')
    assert shown, 'the pager is not shown above the terminal'
    p.shot('switch-pager')
    p.do(cmd='swipe', x1=320, y1=400, x2=80, y2=405, ms=200, steps=10); time.sleep(1.0)
    assert href_pane(p) == pid(f['right']), 'a left swipe did not show the next pane'
    assert 'right-pane-32' in p.screen_text()
    p.shot('switch-swiped')
    p.tap('#nav-pager button'); time.sleep(1.0)
    assert href_pane(p) == pid(f['split']) and 'left-pane-21' in p.screen_text()
    # A swipe on the chip: the session's next tab.
    p.open(f['shell'])
    r = p.ev('(function(){var r=document.getElementById("nav-open").getBoundingClientRect();return [r.x,r.y,r.width,r.height]})()')
    p.do(cmd='swipe', x1=round(r[0] + r[2] * .8), y1=round(r[1] + r[3] / 2), x2=round(r[0] + r[2] * .2), y2=round(r[1] + r[3] / 2), ms=200, steps=10); time.sleep(1.0)
    assert href_pane(p) == pid(f['cat']), href_pane(p)
    assert not p.listed(), 'the swipe also went to the tabs'
    return {'pager': pager}


# What is on screen in the phone layout: the screen's state, where each part is, and what a finger at
# the middle of the page would touch (elementFromPoint), so a part that is "hidden" in state only
# but still drawn over the other screen fails.
SCREENS_JS = r"""(function(){var b=document.body,inner=document.getElementById("nav-sheet-inner"),bar=document.getElementById("nav-bar"),st=document.getElementById("pane-stage"),
  kb=document.getElementById("mobile-input-bar"),edge=document.getElementById("ph-edge"),w=innerWidth,h=innerHeight;
  function hit(x,y){var e=document.elementFromPoint(x,y);return !e?null:e.closest("#nav-sheet-inner")?"list":e.closest("#pane-stage,#nav-bar,#mobile-input-bar")?"tab":e.closest("#deck")?"deck":e.id||e.tagName}
  function r(e){var q=e.getBoundingClientRect();return [Math.round(q.left),Math.round(q.top),Math.round(q.width),Math.round(q.height)]}
  var core=window._wbPrimarySession&&window._wbPrimarySession.term&&window._wbPrimarySession.term._core,rs=core&&core._renderService;
  var seg=document.querySelector("#nav-ltop .mode-seg");
  return {list:b.classList.contains("ph-list"),state:history.state&&history.state.fugueTerm||null,len:history.length,alive:!!window.__alive,path:location.pathname,
    hitMid:hit(w/2,h/2),hitTop:hit(w/2,30),hitLeft:hit(30,h/2),
    listVis:getComputedStyle(inner).visibility,listRect:r(inner),barVis:getComputedStyle(bar).visibility,barRect:r(bar),stageRect:r(st),stageVis:getComputedStyle(st).visibility,
    keysRect:r(kb),keysVis:getComputedStyle(kb).visibility,edge:getComputedStyle(edge).display,edgeRect:r(edge),
    seg:seg?r(seg):null,segVis:seg?getComputedStyle(seg).visibility:null,
    title:(document.querySelector(".nc-t")||{}).textContent,current:Array.from(document.querySelectorAll("#nav-panel .dw-row[aria-current] .dp-l1 b")).map(function(e){return e.textContent}),
    paused:rs?!!rs._isPaused:null,ws:window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState,
    anim:b.classList.contains("ph-anim"),deck:!!(window._wbDeck&&window._wbDeck.state().on)}})()"""


def screens(p):
    return p.ev(SCREENS_JS)


def on_list(p, why=''):
    """The tabs screen is what shows: state, geometry and a finger's hit all say so."""
    p.wait('document.body.classList.contains("ph-list")&&!document.body.classList.contains("ph-anim")', 10)
    time.sleep(0.15)
    v = screens(p)
    assert v['list'] and v['listVis'] == 'visible' and v['listRect'][0] == 0 and v['listRect'][1] == 0, (why, v)
    assert v['hitMid'] == 'list' and v['hitTop'] == 'list' and v['hitLeft'] == 'list', (why, v)
    w = p.ev('innerWidth')
    assert v['barVis'] == 'hidden' and v['stageVis'] == 'hidden' and v['barRect'][0] >= w and v['stageRect'][0] >= w, (why, v)
    assert v['keysVis'] == 'hidden' and v['keysRect'][0] >= w and v['edge'] == 'none', (why, v)
    return v


def on_tab(p, why=''):
    """The tab screen is what shows, the tabs screen hidden under it."""
    p.wait('!document.body.classList.contains("ph-list")&&!document.body.classList.contains("ph-anim")', 10)
    time.sleep(0.15)
    v = screens(p)
    assert not v['list'] and v['listVis'] == 'hidden', (why, v)
    assert v['hitMid'] == 'tab' and v['hitTop'] == 'tab', (why, v)
    assert v['barVis'] == 'visible' and v['barRect'][0] == 0 and v['stageRect'][0] == 0 and v['keysRect'][0] == 0, (why, v)
    return v


@scenario('screens')
def screens_scenario(p, f):
    """The phone's two screens, as Agents mode's: the tab screen (back, title, ⋯) over the tabs screen
    (the mode switch and ⋯, search and Activity, the tabs). A tap on a tab opens its screen;
    back, the browser's back and the edge swipe each return to the tabs, once (no second back);
    the hidden terminal keeps its socket and draws nothing; the mode switch works from the list."""
    out = {}
    p.open(f['shell'])
    p.ev('(function(){window.__alive=1;return 1})()')
    # The page opens on the tab it names (as before).
    v = on_tab(p, 'landing'); out['landing'] = v
    assert v['title'] == 'build log' and v['state'] is None and v['edge'] == 'block' and v['edgeRect'][2] == 18, v
    # The first touch gives the tab screen its history entry (one made without a gesture is skipped
    # by Chrome's back button).
    p.do(cmd='tap', x=200, y=300); time.sleep(0.3)
    v = screens(p); assert v['state'] == 'tab', v
    p.shot('screens-tab')
    # 1. Back: the tabs; the tab on screen marked; the terminal paused, its socket open.
    p.tap('#nav-back', 0.1)
    v = on_list(p, 'back button'); out['back'] = v
    assert v['state'] == 'list' and v['current'] == ['build log'] and v['paused'] is True and v['ws'] == 1, v
    assert v['seg'] and v['seg'][0] == 12 and v['segVis'] == 'visible', v
    time.sleep(0.6)
    v = screens(p); assert v['alive'] and v['list'] and v['state'] == 'list', ('a second back', v)
    p.shot('screens-list')
    # 2. A tap on a tab: its screen, live again.
    x, y = p.row('cat'); p.do(cmd='tap', x=x, y=y)
    v = on_tab(p, 'tap a tab'); out['opened'] = v
    assert v['title'] == 'cat' and v['state'] == 'tab' and href_pane(p) == pid(f['cat']), v
    p.wait('!window._wbPrimarySession.term._core._renderService._isPaused', 5)
    # Output that came while the tabs showed is on the screen when it comes back.
    p.sheet()
    p.cli('send', '-b', f['cat'], '--enter', 'while-hidden-marker'); time.sleep(0.8)
    x, y = p.row('cat'); p.do(cmd='tap', x=x, y=y); on_tab(p, 'reopen')
    assert 'while-hidden-marker' in p.screen_text(), p.screen_text()[-300:]
    # 3. The browser's back: the tabs at once (no slide: iOS draws its own), and no second back.
    p.ev('(function(){history.back();return 1})()')
    v = on_list(p, 'history back'); out['historyBack'] = v
    time.sleep(0.6)
    v = screens(p); assert v['alive'] and v['list'] and v['state'] == 'list', ('a second back', v)
    # 4. The edge swipe (a home-screen app's own; the page's strip): both screens follow the finger.
    x, y = p.row('build log'); p.do(cmd='tap', x=x, y=y); on_tab(p, 'reopen')
    p.do(cmd='swipe', x1=6, y1=420, x2=110, y2=424, ms=900, steps=12); time.sleep(0.2)
    v = on_tab(p, 'a short slow swipe puts the screen back'); out['shortSwipe'] = v
    p.do(cmd='swipe', x1=6, y1=420, x2=300, y2=424, ms=260, steps=12)
    v = on_list(p, 'edge swipe'); out['edgeSwipe'] = v
    time.sleep(0.6)
    v = screens(p); assert v['alive'] and v['list'] and v['state'] == 'list', ('a second back', v)
    p.shot('screens-after-swipe')
    # Mid-swipe: the tab screen moved by the finger, the tabs visible under it.
    x, y = p.row('build log'); p.do(cmd='tap', x=x, y=y); on_tab(p, 'reopen')
    mid = p.ev('(function(){var e=document.getElementById("ph-edge");function t(type,x){var tc=new Touch({identifier:7,target:e,clientX:x,clientY:420});'
               'e.dispatchEvent(new TouchEvent(type,{touches:type==="touchend"?[]:[tc],changedTouches:[tc],bubbles:true,cancelable:true}))}'
               't("touchstart",5);t("touchmove",150);var bar=document.getElementById("nav-bar").getBoundingClientRect(),inner=document.getElementById("nav-sheet-inner");'
               'var r={bar:Math.round(bar.left),list:getComputedStyle(inner).visibility,hit:(document.elementFromPoint(60,420)||{}).closest?!!document.elementFromPoint(60,420).closest("#nav-sheet-inner"):null};'
               'return new Promise(function(res){requestAnimationFrame(function(){t("touchcancel",150);res(r)})})})()')
    assert mid['bar'] == 145 and mid['list'] == 'visible' and mid['hit'], mid
    v = on_tab(p, 'touchcancel puts the screens back, no navigation'); out['midSwipe'] = mid
    assert v['state'] == 'tab', v
    # 5. The mode switch on the tabs: Agents mode's list over them, its switch at the same place;
    # back to Terminal gives the tabs again.
    p.sheet()
    seg = screens(p)['seg']
    p.tap('#nav-ltop .mode-seg button[data-mode=deck]', 0.2)
    p.wait('window._wbDeck&&window._wbDeck.state().on', 15); time.sleep(0.5)
    v = screens(p)
    dseg = p.ev('(function(){var q=document.querySelector("#deck .dp-r1 .mode-seg").getBoundingClientRect();return [Math.round(q.left),Math.round(q.top),Math.round(q.width),Math.round(q.height)]})()')
    assert v['hitMid'] == 'deck' and v['hitTop'] == 'deck' and dseg == seg, (v, dseg, seg)
    p.shot('screens-deck')
    p.tap('#deck .dp-r1 .mode-seg button[data-mode=terminal]', 0.2)
    p.wait('!window._wbDeck.state().on', 10)
    v = on_list(p, 'back from Agents mode'); out['modeBack'] = v
    assert v['ws'] == 1, v
    # 6. A reload keeps the screen it was on (its history entry says which).
    p.do(cmd='reload'); p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1'); time.sleep(0.8)
    on_list(p, 'reload on the tabs')
    x, y = p.row('build log'); p.do(cmd='tap', x=x, y=y); on_tab(p, 'open')
    p.do(cmd='reload'); p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1'); time.sleep(0.8)
    on_tab(p, 'reload on the tab')
    p.ev('(function(){window.__alive=1;history.back();return 1})()')
    v = on_list(p, 'back after a reload'); assert v['alive'], v
    # 7. Reduced motion: no slide either way.
    p.do(cmd='media', motion='reduce'); time.sleep(0.2)
    try:
        anims = p.ev('(function(){var o=[];var b=document.body;var m=new MutationObserver(function(){if(b.classList.contains("ph-anim"))o.push(1)});m.observe(b,{attributes:true});window.__anims=o;return 1})()')
        x, y = p.row('cat'); p.do(cmd='tap', x=x, y=y); on_tab(p, 'reduced motion open')
        p.tap('#nav-back', 0.1); on_list(p, 'reduced motion back')
        assert p.ev('window.__anims.length') == 0, 'a slide ran with reduced motion'
    finally:
        p.do(cmd='media'); time.sleep(0.2)
    # 8. An iOS browser tab (navigator.standalone false): no strip; Safari's own swipe goes back
    # through history (the history back above).
    ident = p.do(cmd='init', source='Object.defineProperty(navigator,"standalone",{get:function(){return false}});')
    try:
        p.open(f['shell'])
        assert p.ev('getComputedStyle(document.getElementById("ph-edge")).display') == 'none'
        assert p.ev('document.getElementById("ph-edge").className') == 'off'
        # Safari gives its swipe up when the page prevents the touch's moves: a rightward drag from
        # the left edge over the terminal is left alone; one from the middle, or up and down from
        # the edge, is still the terminal's.
        p.ev('(function(){window.__mv=[];window.addEventListener("touchmove",function(e){setTimeout(function(){window.__mv.push(e.defaultPrevented)},0)},{capture:true,passive:true});return 1})()')
        def moves(x1, y1, x2, y2):
            p.ev('(window.__mv=[],1)')
            p.do(cmd='swipe', x1=x1, y1=y1, x2=x2, y2=y2, ms=260, steps=12); time.sleep(0.3)
            return p.ev('window.__mv')
        edge, middle, updown = moves(4, 420, 200, 424), moves(120, 420, 300, 424), moves(4, 300, 6, 480)
        out['browserSwipe'] = {'edge': edge, 'middle': middle, 'upDown': updown}
        assert len(edge) > 3 and not any(edge), ('the edge drag is kept from the browser', edge)
        assert any(middle) and any(updown), ('a drag of the terminal went to the browser', middle, updown)
    finally:
        p.do(cmd='uninit', id=ident)
    # Light and dark, portrait and landscape: both screens.
    out['captures'] = shots4(p, 'screens-list', lambda: p.sheet(), f['shell']) + shots4(p, 'screens-tab', lambda: None, f['split'])
    p.open(f['shell'])
    return out


@scenario('floating')
def floating(p, f):
    """Phase 4a: a pane floated on the desktop (or a page) is still one of its tab's panes on the
    phone: the pager lists it, a tap shows it, and docking it keeps both."""
    p.cli('api', 'call', 'block.float', json.dumps({'block_id': f['right']}))
    p.open(f['split'])
    time.sleep(0.6)
    pager = p.ev('Array.from(document.querySelectorAll("#nav-pager button")).map(function(b){return b.textContent})')
    assert pager == ['vim', 'top'], pager
    p.shot('floating-pager')
    p.tap('#nav-pager button:nth-child(2)'); time.sleep(1.0)
    assert href_pane(p) == pid(f['right']) and 'right-pane-32' in p.screen_text(), href_pane(p)
    p.cli('api', 'call', 'block.dock', json.dumps({'block_id': f['right']})); time.sleep(1.0)
    after = p.ev('Array.from(document.querySelectorAll("#nav-pager button")).map(function(b){return b.textContent})')
    assert after == ['vim', 'top'], after
    return {'pager': pager, 'afterDock': after}


@scenario('ping')
def ping(p, f):
    """M11: an idle link is pinged (no false alarm); a stalled server shows the banner, then recovers."""
    p.open(f['shell'])
    seq = p.ev('window._wbPrimarySession.connSeq')
    time.sleep(14)
    idle = p.ev('(function(){return {seq:window._wbPrimarySession.connSeq,status:document.getElementById("status").className,banner:document.body.classList.contains("conn-down")}})()')
    assert idle['seq'] == seq and idle['status'] == 'ok' and not idle['banner'], idle
    os.kill(p.server.pid, signal.SIGSTOP)
    started = time.monotonic()
    try:
        while time.monotonic() - started < 25 and not p.ev('document.body.classList.contains("conn-down")'):
            time.sleep(0.5)
        seen_after = round(time.monotonic() - started, 1)
        stalled = p.ev('(function(){return {status:document.getElementById("status").className,banner:getComputedStyle(document.getElementById("conn-banner")).display}})()')
        p.shot('ping-stalled')
    finally:
        os.kill(p.server.pid, signal.SIGCONT)
    assert stalled['status'] != 'ok' and stalled['banner'] != 'none', stalled
    p.wait('document.getElementById("status").className==="ok"&&!document.body.classList.contains("conn-down")', 40)
    p.shot('ping-recovered')
    return {'idle': idle, 'stalled': stalled, 'banner_after_s': seen_after}


@scenario('tap-keyboard')
def tap_keyboard(p, f):
    """M15: a tap near the cursor's row opens the keyboard; a tap far from it closes it."""
    p.open(f['shell'])
    p.cli('send', '-b', f['shell'], '--enter', 'clear'); time.sleep(0.8)
    cur = p.ev('(function(){var t=window._wbPrimarySession.term,b=t.buffer.active,r=t.element.querySelector(".xterm-screen").getBoundingClientRect(),h=r.height/t.rows;'
               'return [Math.round(r.x+40),Math.round(r.top+(b.cursorY+.5)*h),Math.round(r.top+r.height*.8)]})()')
    focused = lambda: p.ev('document.activeElement===document.getElementById("mobile-input")')
    p.do(cmd='tap', x=cur[0], y=cur[2]); time.sleep(0.5)
    assert not focused(), 'a tap far from the cursor opened the keyboard'
    p.do(cmd='tap', x=cur[0], y=cur[1]); time.sleep(0.5)
    assert focused(), 'a tap on the cursor row did not open the keyboard'
    p.do(cmd='tap', x=cur[0], y=cur[2]); time.sleep(0.5)
    assert not focused(), 'a tap far from the cursor did not close the keyboard'
    return {'cursor_y': cur[1]}


@scenario('closed-elsewhere')
def closed_elsewhere(p, f):
    """P-16: the tab on screen closed elsewhere: the page moves to another tab of the session (no "closed" box)."""
    doomed = p.window('doomed', f['session'], *ZSH); time.sleep(0.5)
    p.open(doomed)
    p.ev('(function(){window.__same=1;return 1})()')
    p.cli('block', 'close', doomed)
    p.wait('location.pathname.indexOf(%s)<0' % json.dumps(pid(doomed)), 10)
    time.sleep(1.0)
    state = p.ev('(function(){return {same:window.__same,notice:document.getElementById("boot-error").classList.contains("show"),title:document.querySelector(".nc-t").textContent,'
                 'ws:window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState}})()')
    assert state['same'] == 1 and not state['notice'] and state['title'] != 'doomed' and state['ws'] == 1, state
    p.shot('closed-elsewhere')
    return state


# Timing instrumentation, installed on every new document: the wall time of the first frame drawn
# after each socket's first PTY bytes (localStorage pf.frame, so it survives a page load) and, per
# document, that frame's time from navigation start (window.__ff).
PERF_JS = r"""(function(){var OW=window.WebSocket;function W(u,p){var ws=p===undefined?new OW(u):new OW(u,p),got=0;
ws.addEventListener('message',function(e){if(got||typeof e.data==='string')return;got=1;requestAnimationFrame(function(){requestAnimationFrame(function(){
if(!window.__ff)window.__ff=performance.now();try{localStorage.setItem('pf.frame',String(Date.now()));}catch(_e){}});});});return ws;}
W.prototype=OW.prototype;W.CONNECTING=0;W.OPEN=1;W.CLOSING=2;W.CLOSED=3;window.WebSocket=W;})();"""


def med(values):
    v = sorted(values)
    return v[len(v) // 2] if v else None


@scenario('perf')
def perf(p, f):
    """Load, tab switch, tabs sheet, scrolling and typing, at CPU 1x and 4x (headless, localhost)."""
    ident = p.do(cmd='init', source=PERF_JS)
    out = {}
    try:
        for rate in (1, 4):
            p.do(cmd='cpu', rate=rate)
            r = out[f'cpu{rate}x'] = {}
            p.open(f['shell'])
            loads = []
            for _ in range(5):
                p.do(cmd='reload'); p.wait('window.__ff', 20); loads.append(round(p.ev('window.__ff')))
            r['load_first_frame_ms'] = {'median': med(loads), 'runs': loads}
            time.sleep(0.8)
            switches = []
            for target in ['cat', 'build log'] * 3:
                p.sheet()
                x, y = p.row(target)
                t0 = p.ev('(function(){localStorage.setItem("pf.frame","0");return Date.now()})()')
                p.do(cmd='tap', x=x, y=y)
                deadline = time.monotonic() + 20
                while time.monotonic() < deadline:
                    try:
                        v = int(p.ev('localStorage.getItem("pf.frame")') or 0)
                        if v > t0: switches.append(v - t0); break
                    except RuntimeError: pass
                    time.sleep(0.02)
                time.sleep(0.8)
                p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1')
                if p.listed(): p.sheet(False)
            r['tab_switch_ms'] = {'median': med(switches), 'runs': switches}
            p.open(f['shell'])
            opens = []
            for _ in range(5):
                opens.append(p.ev('new Promise(function(res){var t=performance.now();document.getElementById("nav-back").click();var s=performance.now()-t;'
                                  'requestAnimationFrame(function(){requestAnimationFrame(function(){res([Math.round(s*10)/10,Math.round((performance.now()-t)*10)/10])})})})'))
                p.sheet(False)
            r['sheet_open_ms'] = {'script_median': med([o[0] for o in opens]), 'to_frame_median': med([o[1] for o in opens]), 'runs': opens}
            p.cli('send', '-b', f['shell'], '--enter', 'clear; seq 1 1500 | sed "s/^/scroll line /"'); time.sleep(1.5)
            p.ev('(function(){window.__fr=[];var t0=performance.now();function fr(t){window.__fr.push(t);if(t-t0<2600)requestAnimationFrame(fr)}requestAnimationFrame(fr);'
                 'window.__vy0=window._wbPrimarySession.term.buffer.active.viewportY;window.__lt=[];try{new PerformanceObserver(function(l){l.getEntries().forEach(function(e){window.__lt.push(Math.round(e.duration))})}).observe({type:"longtask"})}catch(e){};return 1})()')
            p.do(cmd='swipe', x1=200, y1=200, x2=200, y2=650, ms=300, steps=20); time.sleep(2.8)
            r['scroll'] = p.ev('(function(){var a=window.__fr,d=[];for(var i=1;i<a.length;i++)d.push(a[i]-a[i-1]);d.sort(function(x,y){return x-y});var n=d.length,sum=d.reduce(function(s,x){return s+x},0);'
                               'return {frames:n,fps:Math.round(1000*n/sum),p95:+d[Math.floor(n*.95)].toFixed(1),over33:d.filter(function(x){return x>33.4}).length,longtasks:window.__lt,lines:window.__vy0-window._wbPrimarySession.term.buffer.active.viewportY}})()')
            p.ev('(function(){localStorage.setItem("fugue.wt.device.inputMode","direct");return 1})()')
            p.do(cmd='reload'); p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1'); time.sleep(1.0)
            p.ev('(function(){var s=window._wbPrimarySession,ws=s.ws,t=s.term;window.__lat=[];var pend=null;var o=ws.send.bind(ws);ws.send=function(d){if(String(d).indexOf(\'"input"\')>=0)pend=performance.now();return o(d)};'
                 't.onWriteParsed(function(){if(pend!==null){var q=pend;pend=null;requestAnimationFrame(function(){window.__lat.push(Math.round(performance.now()-q));});}});return 1})()')
            p.tap('#mobile-input')
            for c in 'abcdefghijkl':
                p.do(cmd='text', text=c); time.sleep(0.25)
            time.sleep(0.5)
            lat = sorted(p.ev('window.__lat'))
            r['typing_ms'] = {'n': len(lat), 'p50': lat[len(lat) // 2] if lat else None, 'p90': lat[int(len(lat) * .9)] if lat else None, 'max': lat[-1] if lat else None}
            p.cli('send', '-b', f['shell'], '\x15')  # Ctrl+U clears what was typed
            p.ev('(function(){localStorage.setItem("fugue.wt.device.inputMode","compose");return 1})()')
    finally:
        p.do(cmd='cpu', rate=1)
        p.do(cmd='uninit', id=ident)
        p.open(f['shell'])
    return out


@scenario('tour')
def tour(p, f):
    """Screenshots of the views this batch changes, without checks (for before / after)."""
    p.open(f['shell']); time.sleep(0.5)
    p.shot('tour-main')
    p.sheet(); p.shot('tour-sheet')
    x, y = p.row('cat'); p.do(cmd='long', x=x, y=y, ms=800); time.sleep(0.5); p.shot('tour-longpress')
    p.open(f['split']); p.shot('tour-split')
    p.open(f['retry']); time.sleep(0.5); p.shot('tour-exited')
    p.sheet(); p.shot('tour-sheet-exited'); p.sheet(False)
    p.open(f['shell'])
    p.do(cmd='emulate', width=844, height=390); time.sleep(0.8)
    try:
        p.open(f['shell']); p.tap('#mobile-more', 0.4); p.shot('tour-landscape-extra'); p.tap('#mobile-more')
    finally:
        p.do(cmd='emulate', width=390, height=844); time.sleep(0.5)
    p.open(f['shell'])
    os.kill(p.server.pid, signal.SIGSTOP)
    try:
        time.sleep(18)
        state = p.ev('(function(){var s=document.getElementById("status");return {status:s.textContent,cls:s.className}})()')
        p.shot('tour-stalled')
    finally:
        os.kill(p.server.pid, signal.SIGCONT)
    p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1', 40)
    return {'stalled': state}
# The settings panel (⚙, mobile plan §3): "This phone" rows stay in this browser; the rest are the
# server-kept preferences every web client shares.
def settings_open(p):
    t0 = time.monotonic()
    # The title bar's ⋯ › Settings on owner pages; the HUD's ⚙ on read-only links (which keep the HUD).
    if p.listed(): p.sheet(False)
    if p.ev('!!document.getElementById("nav-more")&&document.getElementById("nav-more").offsetWidth>0'):
        p.tap('#nav-more', 0.1)
        p.wait('window._wbPhone&&window._wbPhone.state().menu&&(window._wbPhone.state().menu.indexOf("Settings")>=0||window._wbPhone.state().menu.indexOf("设置")>=0)', timeout=10)
        menu_pick(p, 'Settings', '设置', pause=0)
    else:
        p.tap('#settings-btn', 0.1)
    p.wait('window._wbSettingsPanel&&window._wbSettingsPanel.isOpen()', timeout=10)
    ms = round((time.monotonic() - t0) * 1000)
    time.sleep(0.45)
    return ms


def settings_rows(p):
    return p.ev("[].map.call(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-row'),function(r){var v=r.querySelector('.ss-v'),t=r.querySelector('.ss-tog');"
                "return [r.querySelector('.ss-l').textContent,v?v.textContent:(t?(t.classList.contains('on')?'on':'off'):''),r.classList.contains('off')]})")


def settings_tap_row(p, label):
    p.ev(f"(function(){{var rows=document.querySelectorAll('#set-sheet .ss-page:last-child .ss-row');for(var i=0;i<rows.length;i++)"
         f"if(rows[i].querySelector('.ss-l').textContent==={json.dumps(label)}){{rows[i].setAttribute('data-wp','1');rows[i].scrollIntoView({{block:'center'}});return 1}}return 0}})()")
    p.tap('#set-sheet .ss-page:last-child .ss-row[data-wp="1"]', 0.45)


def settings_close(p):
    p.tap('#set-sheet .ss-done', 0.4)


@scenario('settings')
def settings(p, f):
    p.open(f['shell'])
    first = settings_open(p)
    sections = p.ev("[].map.call(document.querySelectorAll('#set-sheet .ss-sec'),function(s){return s.textContent})")
    rows = settings_rows(p)
    labels = [r[0] for r in rows]
    for want in ['Text size', 'Terminal size', 'Key bar', 'Return key', 'Input mode', 'Keep size when keyboard opens',
                 'Color scheme', 'Interface style', 'Theme', 'Cursor style', 'Advanced', 'Customize pane behavior', 'Language', 'Confirm multi-line paste']:
        assert want in labels, (want, labels)
    # Terminal mode on a phone: no desktop-only rows (Larger Screens).
    for gone in ['Tab style', 'Pane style', 'Pane headers', 'Terminal font size']:
        assert gone not in labels, (gone, labels)
    p.shot('settings-panel')
    # Device rows: the key bar layout, the Return key, the text size; none reaches the server.
    before = json.loads(p.cli('api', 'call', 'webshell.get_prefs', '{}'))
    settings_tap_row(p, 'Key bar'); settings_tap_row(p, 'Agent')
    keys = p.ev('Array.from(document.querySelectorAll("#mobile-bar-keys button")).map(function(b){return b.textContent})')
    assert keys == ['Esc', '⇧Tab', '↑', '↓', '⏎', '^C', 'Ctrl', '⋯'], keys
    p.tap('#set-sheet .ss-back', 0.45)
    settings_tap_row(p, 'Return key'); settings_tap_row(p, 'Insert only')
    p.tap('#set-sheet .ss-back', 0.45)
    p.ev("(function(){var r=[].filter.call(document.querySelectorAll('#set-sheet .ss-row'),function(x){return x.querySelector('.ss-l').textContent==='Text size'})[0];"
         "r.querySelectorAll('.ss-steps button')[1].click();return 1})()")
    time.sleep(0.5)
    device_rows = settings_rows(p)
    p.shot('settings-device-rows')
    stored = p.ev("(function(){var o={};Object.keys(localStorage).forEach(function(k){if(k.indexOf('fugue.wt.device.')===0)o[k]=localStorage.getItem(k)});return o})()")
    assert stored.get('fugue.wt.device.keyBar') == 'agent' and stored.get('fugue.wt.device.returnKey') == 'insert' and stored.get('fugue.wt.device.fontSize'), stored
    after = json.loads(p.cli('api', 'call', 'webshell.get_prefs', '{}'))
    assert after['web'] == before['web'], ('a device row reached the server', before['web'], after['web'])
    font = p.ev('window._wbPrimarySession.term.options.fontSize')
    assert abs(font - float(stored['fugue.wt.device.fontSize'])) < 0.01, (font, stored)
    settings_close(p)
    # Insert only: Return puts the line in without running it.
    p.tap('#mobile-input'); p.type('echo inserted-$((5*5))'); p.enter(1.0)
    shown = p.capture(f['shell'])
    assert 'echo inserted-$((5*5))' in shown and 'inserted-25' not in shown, shown[-300:]
    p.cli('send', '-b', f['shell'], '--enter', '')
    # Back to the defaults for the other scenarios.
    p.ev("(function(){['keyBar','returnKey','fontSize'].forEach(function(k){localStorage.removeItem('fugue.wt.device.'+k)});return 1})()")
    p.do(cmd='reload'); time.sleep(2.0)
    p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1')
    again = settings_open(p)
    settings_close(p)
    return {'firstOpenMs': first, 'openMs': again, 'sections': sections, 'rows': rows, 'deviceRows': device_rows, 'stored': stored}


DESKTOP_UA = ('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) '
              'Chrome/126.0.0.0 Safari/537.36')
OWN_JS = ("(function(){var o={};['phone','desktop'].forEach(function(l){o[l]=JSON.parse(localStorage.getItem('fugue.wt.prefs.local.'+l)||'null')});"
          "o.cookie=(document.cookie.match(/(?:^|; )fugue_wt_lang=([^;]*)/)||[])[1]||null;return o})()")


def reload_page(p):
    p.do(cmd='reload'); time.sleep(1.5)
    p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1', 20)


@scenario('settings-local')
def settings_local(p, f):
    """Settings are this browser's own, kept apart for the phone and the desktop layout: a change made
    on the phone applies there at once and stays across a reload; it reaches neither the server nor
    a second browser; the desktop layout (the same browser made desktop-size) keeps its own set; the
    Mac's defaults (the server's desktop layer) still show live where this browser has no value; the
    page's language (a cookie the server renders by), titles and autobalance go with its requests;
    Reset clears this layout's set only."""
    p.open(f['shell'])
    other = f'fgph2{os.getpid()}'
    ab = lambda *a: subprocess.run(['agent-browser', '--session', other, *a], capture_output=True, text=True, timeout=60)
    look = "({scheme:window._wbPrefs.get('colorScheme'),cursor:window._wbPrimarySession.term.options.cursorStyle,paste:window._wbPrefs.get('confirmPaste'),lang:document.documentElement.lang})"
    checks = {}
    try:
        ab('open', 'about:blank'); ab('set', 'viewport', '1280', '800')
        ab('open', p.url)
        js = lambda e: json.loads(json.loads(ab('eval', f'(async function(){{return JSON.stringify(await ({e}));}})()').stdout.strip() or 'null') or 'null')
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and not js('!!(window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1)'):
            time.sleep(0.2)
        server_before = json.loads(p.cli('api', 'call', 'webshell.get_prefs', '{}'))
        other_before = js(look)
        mine_before = p.ev(look)
        want = ('light', 'Light') if mine_before['scheme'] != 'light' else ('dark', 'Dark')

        # The panel says where its settings apply; a change applies at once on this page.
        settings_open(p)
        scope = p.ev("document.querySelector('#set-sheet .ss-page:last-child .ss-scope').textContent")
        assert scope == 'Applies to this browser only, in the phone layout.', scope
        badges = p.ev("document.querySelectorAll('#set-sheet .ss-badge').length")
        assert badges == 0, 'no "all web clients" badges any more'
        settings_tap_row(p, 'Color scheme'); settings_tap_row(p, want[1]); settings_back(p)
        settings_tap_row(p, 'Cursor style'); settings_tap_row(p, 'Bar'); settings_back(p)
        p.shot('settings-local-panel')
        settings_close(p)
        mine = p.ev(look)
        assert mine['scheme'] == want[0] and mine['cursor'] == 'bar', mine
        own = p.ev(OWN_JS)
        assert own['phone'] == {'colorScheme': want[0], 'cursorStyle': 'bar'} and own['desktop'] is None, own
        # Not on the server, not in the other browser.
        time.sleep(1.0)
        server_after = json.loads(p.cli('api', 'call', 'webshell.get_prefs', '{}'))
        assert server_after == server_before, ('a change reached the server', server_before, server_after)
        other_after = js(look)
        assert other_after == other_before, ('a change reached another browser', other_before, other_after)
        checks['phoneChange'] = {'mine': mine, 'own': own, 'otherBrowser': other_after, 'serverRev': server_after.get('rev')}
        # Kept across a reload.
        reload_page(p)
        kept = p.ev(look)
        assert kept['scheme'] == want[0] and kept['cursor'] == 'bar', kept
        checks['afterReload'] = kept

        # The desktop layout has its own set: none yet, so the server's values; a change there stays there.
        p.do(cmd='desktop', width=1280, height=800, scale=1, ua=DESKTOP_UA)
        p.wait("document.body.classList.contains('desktop-workspace')", 10); time.sleep(0.8)
        desk = p.ev("({layout:window._wbPrefs.layout(),scheme:window._wbPrefs.get('colorScheme'),cursor:window._wbPrimarySession.term.options.cursorStyle})")
        assert desk == {'layout': 'desktop', 'scheme': mine_before['scheme'], 'cursor': mine_before['cursor']}, (desk, mine_before)
        p.ev("(function(){window._wbOpenSettings();return 1})()")
        p.wait("window._wbSettingsPanel&&window._wbSettingsPanel.isOpen()", 10); time.sleep(0.5)
        desk_scope = p.ev("document.querySelector('#set-sheet .ss-page:last-child .ss-scope').textContent")
        desk_reset = p.ev("Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-reset .ss-l')).map(function(n){return n.textContent})")
        assert desk_scope == 'Applies to this browser only, in the desktop layout.' and desk_reset == ["Reset this browser's settings"], (desk_scope, desk_reset)
        p.shot('settings-local-desktop-panel')
        p.ev("(function(){window._wbSettingsPanel.close();window._wbPrefs.set({cursorStyle:'underline'});return 1})()"); time.sleep(0.4)
        own = p.ev(OWN_JS)
        assert own['phone'] == {'colorScheme': want[0], 'cursorStyle': 'bar'} and own['desktop'] == {'cursorStyle': 'underline'}, own
        assert p.ev("window._wbPrimarySession.term.options.cursorStyle") == 'underline'
        p.do(cmd='emulate', width=390, height=844)
        p.wait("!document.body.classList.contains('desktop-workspace')", 10); time.sleep(0.8)
        back = p.ev("({layout:window._wbPrefs.layout(),cursor:window._wbPrimarySession.term.options.cursorStyle})")
        assert back == {'layout': 'phone', 'cursor': 'bar'}, back
        checks['layouts'] = {'desktop': desk, 'own': own, 'backOnPhone': back}

        # The Mac's settings (the server's desktop layer) still show, live, where this browser has
        # no value of its own; its own value wins.
        p.cli('api', 'call', 'webshell.set_appearance', json.dumps({'themes': [], 'desktop_theme_id': 'merino-dark',
                                                                    'defaults': {'confirmPaste': False, 'cursorStyle': 'underline'}}))
        p.wait("window._wbPrefs.get('confirmPaste')===false", 10)
        mac = p.ev(look)
        assert mac['paste'] is False and mac['cursor'] == 'bar', mac
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and js("window._wbPrefs.get('confirmPaste')") is not False: time.sleep(0.2)
        assert js("window._wbPrefs.get('confirmPaste')") is False and js("window._wbPrimarySession.term.options.cursorStyle") == 'underline'
        checks['macDefaults'] = mac

        # What the server does for the page goes with its requests: titles, autobalance.
        p.ev("(function(){window.__navReq=[];var f=window.fetch;window.fetch=function(u,o){if(/\\/nav(\\?|$)/.test(String(u)))window.__navReq.push([String(u).split('/nav')[1],o&&o.body?JSON.parse(o.body):null]);return f.apply(this,arguments)};"
             "window._wbPrefs.set({preferGeneratedTitles:false,autobalance:false});return 1})()")
        time.sleep(0.8)
        block = p.window('local-split', f['session2'], *ZSH); time.sleep(0.6)
        ratio = p.ev("(function(){var P=window._wbPal;return P.api('POST',{action:'splitPane',pane:%s,direction:'right'}).then(function(){return P.refresh();}).then(function(){"
                     "var t=P.tree(),tab=null;t.sessions.forEach(function(s){s.tabs.forEach(function(x){if(x.panes.some(function(q){return q.id===%s}))tab=x;});});"
                     "return P.api('POST',{action:'splitPane',pane:tab.layout.second.pane,direction:'right'});}).then(function(){return P.refresh();}).then(function(){"
                     "var t=P.tree(),tab=null;t.sessions.forEach(function(s){s.tabs.forEach(function(x){if(x.panes.some(function(q){return q.id===%s}))tab=x;});});return tab.layout.ratio;});})()"
                     % (json.dumps(pid(block)), json.dumps(pid(block)), json.dumps(pid(block))))
        reqs = p.ev('window.__navReq')
        gets = [r[0] for r in reqs if r[1] is None]
        splits = [r[1] for r in reqs if r[1] and r[1].get('action') == 'splitPane']
        assert gets and all(g == '?generated=0' for g in gets), gets
        assert len(splits) == 2 and all(x.get('autobalance') is False for x in splits) and abs(ratio - 0.5) < 0.01, (splits, ratio)
        p.ev("(function(){window._wbPrefs.set({preferGeneratedTitles:null,autobalance:null});return 1})()")
        checks['requests'] = {'gets': gets[:3], 'splitBodies': splits, 'rootRatio': ratio}

        # Language: rendered by the server from this browser's cookie; the other browser keeps its own.
        p.ev("(function(){window._wbPrefs.set({language:'zh-Hans'});return 1})()")
        p.wait("document.documentElement.lang.indexOf('zh')===0&&window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1", 20)
        time.sleep(0.8)
        own = p.ev(OWN_JS)
        assert own['cookie'] == 'zh-Hans' and own['phone'].get('language') == 'zh-Hans', own
        assert js('document.documentElement.lang') == other_before['lang'], js('document.documentElement.lang')
        p.sheet()
        zh_bar = p.ev("Array.from(document.querySelectorAll('#nav-ltop .mode-seg button')).map(function(b){return b.getAttribute('aria-label')})")
        assert zh_bar == ['终端', '对话'], zh_bar
        p.shot('settings-local-zh')
        p.sheet(False)
        checks['language'] = {'cookie': own['cookie'], 'otherLang': other_before['lang'], 'bar': zh_bar}

        # Reset this phone's settings: this layout's set and the device rows go; the desktop's stays.
        p.ev("(function(){localStorage.setItem('fugue.wt.device.keyBar','agent');window.confirm=function(){return true};return 1})()")
        settings_open(p)
        settings_tap_row(p, '重置本机设置')
        time.sleep(1.5)
        p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1', 20)
        time.sleep(0.8)
        own = p.ev(OWN_JS)
        after = p.ev(look)
        device = p.ev("localStorage.getItem('fugue.wt.device.keyBar')")
        assert own['phone'] is None and own['desktop'] == {'cursorStyle': 'underline'} and own['cookie'] is None and device is None, (own, device)
        assert after['scheme'] == mine_before['scheme'] and after['cursor'] == 'underline' and after['lang'] == other_before['lang'], after
        checks['reset'] = {'own': own, 'after': after}
        return checks
    finally:
        ab('close')
        p.cli('api', 'call', 'webshell.set_appearance', json.dumps({'themes': [], 'desktop_theme_id': 'merino-dark', 'defaults': {}}))
        try:
            p.do(cmd='emulate', width=390, height=844)
            p.ev("(function(){['phone','desktop'].forEach(function(l){localStorage.removeItem('fugue.wt.prefs.local.'+l)});document.cookie='fugue_wt_lang=; Path=/; Max-Age=0';return 1})()")
            reload_page(p)
        except Exception: pass


@scenario('settings-perf')
def settings_perf(p, f):
    """Phone load (first contentful paint after a reload) and the settings panel's open time."""
    loads, opens = [], []
    for _ in range(3):
        p.open(f['shell'])
        p.do(cmd='reload'); time.sleep(1.5)
        p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1')
        loads.append(p.ev("(function(){var e=performance.getEntriesByName('first-contentful-paint')[0],n=performance.getEntriesByType('navigation')[0];"
                          "return {fcp:e?Math.round(e.startTime):null,dcl:n?Math.round(n.domContentLoadedEventEnd):null}})()"))
        # In the page: from the call to the first frame that shows the sheet open (the asset is
        # loaded first, on the first run only).
        if p.ev('typeof window._wbLoadPalette==="function"'):
            opens.append(p.ev("new Promise(function(r){var t=performance.now();window._wbLoadPalette(function(){window._wbSettingsPanel.open();"
                              "requestAnimationFrame(function(){requestAnimationFrame(function(){r(Math.round((performance.now()-t)*10)/10)})})})})"))
            time.sleep(0.4); settings_close(p)
    return {'loads': loads, 'settingsOpenMs': opens}


def settings_step(p, label, button, times=1):
    """Clicks a stepper row's − (0) or + (1) button `times` times."""
    for _ in range(times):
        p.ev("(function(){var r=[].filter.call(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-row'),function(x){return x.querySelector('.ss-l').textContent===%s})[0];"
             "r.querySelectorAll('.ss-steps button')[%d].click();return 1})()" % (json.dumps(label), button))
        time.sleep(0.12)


def settings_back(p):
    p.tap('#set-sheet .ss-back', 0.45)


# What the settings-look scenario sets on the phone, with the app's keys (PREF_SCHEMA).
LOOK_CHANGED = {'interfaceStyle': 'classic', 'tint': False, 'tabIconCount': 0, 'tabIconColor': 'never', 'sidebarTextSize': 13,
                'activeBorder': True, 'activeBorderColor': 'custom', 'activeBorderHex': '#FF2D55',
                'autobalance': True, 'lineHeight': -50, 'ligatures': False, 'boldItalic': 'neither', 'textContrast': False,
                'cursorStyle': 'underline', 'cursorBlink': 'custom', 'blinkMs': 550, 'forceCursor': True, 'copyOnSelect': True,
                'selectionFg': 'cellBackground', 'selectionBg': 'cellForeground', 'preferGeneratedTitles': False}


@scenario('settings-look')
def settings_look(p, f):
    """The look and behaviour settings in the phone's panel, grouped as the app's Settings window
    groups them, with its labels: each change takes effect on the phone page (its chrome, tabs
    sheet, title-bar chip, the pane on screen, the terminal, the Text sheet) and is kept in this
    browser's phone settings; the server keeps none of it and a desktop-size page in another
    browser shows none of it."""
    other = f'fgph3{os.getpid()}'
    ab = lambda *a: subprocess.run(['agent-browser', '--session', other, *a], capture_output=True, text=True, timeout=60)
    css = lambda e, prop, pseudo='null': p.ev(f"getComputedStyle({e},{pseudo}).getPropertyValue({json.dumps(prop)})")
    term = 'window._wbPrimarySession.term'
    checks = {}
    # A ligature font, so Ligatures has something to join (Menlo has none).
    p.cli('api', 'call', 'webshell.set_prefs', json.dumps({'changes': {'fontFamily': 'JetBrains Mono', 'colorScheme': 'light'}}))
    try:
        ab('open', 'about:blank'); ab('set', 'viewport', '1280', '800'); ab('open', p.url)
        js = lambda e: json.loads(json.loads(ab('eval', f'(async function(){{return JSON.stringify(await ({e}));}})()').stdout.strip() or 'null') or 'null')
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and not js('!!(window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1)'):
            time.sleep(0.2)
        p.open(f['split'])
        settings_open(p)
        sections = p.ev("[].map.call(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-sec'),function(s){return s.firstChild.textContent})")
        want_sections = ['This Phone', 'Appearance', 'Tabs', 'Window', 'Panes', 'Typography', 'Colors', 'Cursor', 'Selection', 'Titles', 'Behaviour']
        # Larger Screens acts only in the desktop layout: a phone's panel leaves it out.
        assert sections[:len(want_sections)] == want_sections and sections[-1] == 'About' and 'Larger Screens' not in sections, sections
        labels = [r[0] for r in settings_rows(p)]
        order = ['Color scheme', 'Interface style', 'Tint with theme', 'Theme', 'Show tab icons', 'Use color for tab icons', 'Sidebar text size',
                 'Customize pane behavior', 'Advanced', 'Improve text contrast', 'Cursor style', 'Blink speed', 'Force style',
                 'Copy on selection', 'Foreground', 'Background', 'Prefer generated titles', 'Language']
        assert [l for l in labels if l in order] == order, labels
        for gone in ('Focus follows mouse', 'Fade panes for inactive windows', 'Option key', 'Fade inactive panes', 'Smooth scrolling'):
            assert gone not in labels, gone
        p.shot('settings-look-main-light')
        p.ev("(function(){document.querySelector('#set-sheet .ss-page:last-child').scrollTop=99999;return 1})()"); time.sleep(0.2)
        p.shot('settings-look-main-light-end')

        # Appearance: Interface style (Glass: the app's neutral chrome and pane), Tint with theme.
        settings_tap_row(p, 'Interface style'); settings_tap_row(p, 'Glass')
        glass = {'win': css('document.documentElement', '--wt-win').strip(), 'cls': p.ev('document.body.classList.contains("wb-glass")'),
                 'pane': p.ev(f'{term}.options.theme.background')}
        assert glass == {'win': '#ececee', 'cls': True, 'pane': '#f8f8fa'}, glass
        settings_tap_row(p, 'Classic'); settings_back(p)
        settings_tap_row(p, 'Tint with theme')
        tint = {'fg': css('document.documentElement', '--wt-fg').strip(), 'win': css('document.documentElement', '--wt-win').strip()}
        assert tint == {'fg': '#282828', 'win': '#ececee'}, tint
        checks['appearance'] = {'glass': glass, 'untinted': tint}

        # Tabs and Window: on the phone, the tabs sheet's rows and the title bar's chip.
        settings_step(p, 'Show tab icons', 0, 2)
        one = p.ev('document.body.classList.contains("wb-tic-1")')
        settings_step(p, 'Show tab icons', 0, 1)
        settings_tap_row(p, 'Use color for tab icons'); settings_tap_row(p, 'Never'); settings_back(p)
        settings_tap_row(p, 'Sidebar text size'); settings_tap_row(p, '13 pt'); settings_back(p)
        rows_now = dict((r[0], r[1]) for r in settings_rows(p))
        assert rows_now['Show tab icons'] == '0' and rows_now['Use color for tab icons'] == 'Never' and rows_now['Sidebar text size'] == '13 pt', rows_now
        settings_close(p)
        chip = p.ev("(function(){var s=document.querySelector('#nav-icon .nav-icon-stack');return s?getComputedStyle(s).display:'gone'})()")
        p.sheet()
        sheet = p.ev("(function(){var r=document.querySelector('#nav-panel .dw-row'),s=r.querySelector('.dp-av'),t=r.querySelector('.dp-l1 b');"
                     "return {stack:getComputedStyle(s).display,title:getComputedStyle(t).fontSize}})()")
        assert one and chip == 'none' and sheet == {'stack': 'none', 'title': '13px'}, (one, chip, sheet)
        p.shot('settings-look-sheet-light')
        p.sheet(False)
        # Icons back (one), to see the colour rule: Never greys them.
        p.ev("(function(){window._wbPrefs.set({tabIconCount:3});return 1})()")
        time.sleep(0.6)
        grey = p.ev("getComputedStyle(document.querySelector('#nav-icon .nav-icon-tile')).filter")
        assert grey == 'grayscale(1)', grey
        p.ev("(function(){window._wbPrefs.set({tabIconCount:0});return 1})()")
        checks['tabs'] = {'oneIcon': one, 'chip': chip, 'sheet': sheet, 'never': grey}

        # Panes › Customize pane behavior: the active pane's border on the pane on screen; Fade
        # on the next pane; Autobalance splits done by the server after a phone's split.
        settings_open(p)
        settings_tap_row(p, 'Customize pane behavior')
        pb = [r[0] for r in settings_rows(p)]
        # Padding is the desktop layout's (its panes' insets): not on a phone.
        assert pb == ['Highlight active pane edges', 'Autobalance splits'], pb
        settings_tap_row(p, 'Highlight active pane edges')
        settings_tap_row(p, 'Color'); settings_tap_row(p, 'Custom'); settings_back(p)
        p.ev("(function(){var i=document.querySelector('#set-sheet .ss-page:last-child .ss-color');i.value='#ff2d55';i.dispatchEvent(new Event('change'));return 1})()")
        time.sleep(0.5)
        pb = [r[0] for r in settings_rows(p)]
        assert pb == ['Highlight active pane edges', 'Color', 'Custom color', 'Transition', 'Autobalance splits'], pb
        p.shot('settings-look-pane-behavior-light')
        settings_tap_row(p, 'Autobalance splits')
        off = p.ev('window._wbPrefs.get("autobalance")')
        settings_tap_row(p, 'Autobalance splits')
        settings_close(p)
        border = p.ev("(function(){var s=getComputedStyle(document.getElementById('primary-pane-card'),'::before');return [s.borderTopWidth,s.borderTopStyle,s.borderTopColor]})()")
        assert border[0] == '2px' and border[1] == 'solid' and border[2].startswith('rgba(255, 45, 85'), border
        p.tap('#nav-pager button:nth-child(2)'); time.sleep(0.05)
        faded_in = p.ev('document.body.classList.contains("wb-border-in")')
        time.sleep(1.0)
        assert faded_in and href_pane(p) == pid(f['right']), (faded_in, href_pane(p))
        p.shot('settings-look-border-light')
        # Autobalance: a phone splits a fresh tab's pane, then the new right pane, from its pane
        # actions' nav call (which carries this browser's setting); balanced, the first pane keeps a third.
        def split_twice(balance):
            p.ev("(function(){window._wbPrefs.set({autobalance:%s});return 1})()" % json.dumps(balance))
            block = p.window(f'balance-{balance}', f['session2'], *ZSH)
            time.sleep(0.6)
            got = p.ev("(function(){var P=window._wbPal;return P.api('POST',{action:'splitPane',pane:%s,direction:'right'}).then(function(j){return P.refresh().then(function(){"
                       "var t=P.tree(),pane=null;t.sessions.forEach(function(s){s.tabs.forEach(function(x){if(x.panes.some(function(q){return q.id===%s}))pane=x;});});"
                       "var right=pane.layout.second.pane;return P.api('POST',{action:'splitPane',pane:right,direction:'right'});}).then(function(){return P.refresh();}).then(function(){"
                       "var t=P.tree(),tab=null;t.sessions.forEach(function(s){s.tabs.forEach(function(x){if(x.panes.some(function(q){return q.id===%s}))tab=x;});});return tab.layout.ratio;});});})()"
                       % (json.dumps(pid(block)), json.dumps(pid(block)), json.dumps(pid(block))))
            return got
        unbalanced, balanced = split_twice(False), split_twice(True)
        assert off is False and abs(unbalanced - 0.5) < 0.01 and abs(balanced - 1 / 3) < 0.02, (off, unbalanced, balanced)
        checks['panes'] = {'border': border, 'fadeOnNextPane': faded_in, 'rootRatioUnbalanced': unbalanced, 'rootRatioBalanced': balanced}
        p.open(f['split'])

        # Typography › Advanced: line height to -50 %, Ligatures, Bold and italic.
        joined_before = p.ev('window._wbPrimarySession._wbJoiner')
        settings_open(p)
        settings_tap_row(p, 'Advanced')
        settings_step(p, 'Line height', 0, 10)
        settings_tap_row(p, 'Ligatures')
        settings_tap_row(p, 'Bold and italic'); settings_tap_row(p, 'Neither'); settings_back(p)
        adv = settings_rows(p)
        note = p.ev("document.querySelector('#set-sheet .ss-page:last-child .ss-note').textContent")
        assert [r[:2] for r in adv] == [['Character spacing', '0 px'], ['Line height', '-50%'], ['Ligatures', 'off'], ['Bold and italic', 'Neither']], adv
        assert note == 'Bold and italic text draw like regular text.', note
        p.shot('settings-look-advanced-light')
        settings_back(p)
        typo = p.ev(f"({{lh:{term}._core.optionsService.rawOptions.lineHeight,joiner:window._wbPrimarySession._wbJoiner,bold:{term}.options.fontWeightBold,noItalic:window._wbPrimarySession._wbNoItalic}})")
        assert typeof_int(joined_before) and typo == {'lh': 0.5, 'joiner': None, 'bold': 'normal', 'noItalic': True}, (joined_before, typo)
        checks['typography'] = typo

        # Colors, Cursor.
        settings_tap_row(p, 'Improve text contrast')
        settings_tap_row(p, 'Cursor style'); settings_tap_row(p, 'Underline'); settings_back(p)
        settings_tap_row(p, 'Blink speed'); settings_tap_row(p, 'Slow'); slow = p.ev('window._wbLook.blinkMs()')
        settings_tap_row(p, 'Custom'); settings_back(p)
        settings_step(p, 'Blink interval', 1, 1)
        chosen_shape = p.ev(f'{term}.options.cursorStyle')
        # A program's DECSCUSR (steady bar) changes the shape until Force style is on.
        p.cli('send', '-b', f['split'], '--enter', "printf '\\033[6 q'")
        time.sleep(0.6)
        program_shape = p.ev(f'{term}.options.cursorStyle')
        settings_tap_row(p, 'Force style')
        restored_shape = p.ev(f'{term}.options.cursorStyle')
        p.cli('send', '-b', f['split'], '--enter', "printf '\\033[6 q'")
        time.sleep(0.6)
        cur = p.ev(f"({{contrast:{term}.options.minimumContrastRatio,style:{term}.options.cursorStyle,blink:window._wbLook.blinkMs()}})")
        assert slow == 750 and cur == {'contrast': 1, 'style': 'underline', 'blink': 550}, (slow, cur)
        assert (chosen_shape, program_shape, restored_shape) == ('underline', 'bar', 'underline'), (chosen_shape, program_shape, restored_shape)
        forced_shape = cur['style']
        checks['cursor'] = {**cur, 'slowMs': slow, 'programShapeUnforced': program_shape, 'forceStyleRestores': restored_shape, 'programShapeForced': forced_shape}

        # Selection: the terminal's colours, and the Text sheet's; copy on selection there.
        settings_tap_row(p, 'Copy on selection')
        settings_tap_row(p, 'Foreground'); settings_tap_row(p, 'Cell Background'); settings_back(p)
        settings_tap_row(p, 'Background'); settings_tap_row(p, 'Cell Foreground'); settings_back(p)
        # Titles: Prefer generated titles off (the server then names panes by the titles shells set).
        settings_tap_row(p, 'Prefer generated titles')
        p.shot('settings-look-main-changed-light')
        settings_close(p)
        theme = p.ev(f"(function(){{var t={term}.options.theme;return [t.selectionBackground,t.foreground,t.selectionForeground,t.background]}})()")
        assert theme[0] == theme[1] and theme[2] == theme[3], theme
        p.ev("(function(){window.__copied=[];navigator.clipboard.writeText=function(t){window.__copied.push(t);return Promise.resolve();};window._wbOpenTextSheet();return 1})()")
        time.sleep(0.4)
        sel = p.ev("(function(){var pre=document.getElementById('ts-text');pre.dispatchEvent(new TouchEvent('touchstart',{bubbles:true,touches:[]}));"
                   "var r=document.createRange(),n=pre.firstChild;r.setStart(n,0);r.setEnd(n,Math.min(12,n.length));var s=getSelection();s.removeAllRanges();s.addRange(r);"
                   "var c=getComputedStyle(pre,'::selection');return [c.backgroundColor,c.color,getComputedStyle(pre).color,String(s)]})()")
        time.sleep(0.8)
        copied = p.ev('window.__copied')
        p.shot('settings-look-text-sheet-light')
        p.ev("(function(){document.getElementById('ts-close')&&document.getElementById('ts-close').click();return 1})()")
        assert sel[0] == sel[2] and copied == [sel[3]] and sel[3], (sel, copied)
        checks['selection'] = {'terminalTheme': theme, 'textSheet': sel, 'copied': copied}

        # Kept in this browser's phone settings; not on the server, not in another browser.
        time.sleep(0.8)
        own = p.ev("JSON.parse(localStorage.getItem('fugue.wt.prefs.local.phone')||'{}')")
        kept = {k: own.get(k) for k in LOOK_CHANGED}
        assert kept == LOOK_CHANGED, {k: (kept[k], v) for k, v in LOOK_CHANGED.items() if kept[k] != v}
        server = json.loads(p.cli('api', 'call', 'webshell.get_prefs', '{}'))['web']
        assert not any(k in server for k in LOOK_CHANGED), ('reached the server', {k: server[k] for k in LOOK_CHANGED if k in server})
        desk_prefs = js('(function(){var o={};%s.forEach(function(k){o[k]=window._wbPrefs.get(k)});return o})()' % json.dumps(list(LOOK_CHANGED)))
        assert not any(desk_prefs.get(k) == v for k, v in LOOK_CHANGED.items() if k not in ('autobalance',)), ('reached another browser', desk_prefs)
        time.sleep(1.0)
        desk = js("(function(){var b=document.body,t=window._wbPrimarySession.term;return {border:b.classList.contains('wb-border'),icons0:b.classList.contains('wb-tic-0'),"
                  "never:b.classList.contains('wb-tcol-never'),cursor:t.options.cursorStyle}})()")
        assert desk == {'border': False, 'icons0': False, 'never': False, 'cursor': 'block'}, desk
        ab('screenshot', str(p.out / 'settings-look-desktop-page.png'))
        checks['desktopPage'] = desk

        # Dark captures of the panel.
        p.cli('api', 'call', 'webshell.set_prefs', json.dumps({'changes': {'colorScheme': 'dark'}}))
        time.sleep(0.8)
        settings_open(p)
        p.shot('settings-look-main-dark')
        settings_tap_row(p, 'Customize pane behavior'); p.shot('settings-look-pane-behavior-dark'); settings_back(p)
        settings_tap_row(p, 'Advanced'); p.shot('settings-look-advanced-dark'); settings_back(p)
        settings_close(p)
        p.shot('settings-look-border-dark')
        return {'sections': sections, 'checks': checks}
    finally:
        ab('close')
        p.cli('api', 'call', 'webshell.set_prefs', json.dumps({'changes': {k: None for k in [*LOOK_CHANGED, 'fontFamily', 'colorScheme']}}))
        p.ev("(function(){localStorage.removeItem('fugue.wt.prefs.local.phone');return 1})()")
        p.do(cmd='reload'); time.sleep(1.5)


def typeof_int(v):
    return isinstance(v, int) and v >= 0


@scenario('names')
def names(p, f):
    """The names the app shows for programs, on the phone: a stub agent (`sleep` started through a
    link named claude and reading its input raw, as an agent's terminal UI does: the server takes
    it for Claude Code, never a real agent) shows "Claude Code"
    and a plain program (`tail -f /dev/null`, "log" in the app's catalogue) "log", in the title bar's chip, the
    pane pager and the tabs sheet (tab rows and pane chips), not the process names."""
    d = p.state_dir / 'names'
    d.mkdir(exist_ok=True)
    if not (d / 'claude').exists(): (d / 'claude').symlink_to('/bin/sleep')
    s = json.loads(p.cli('api', 'call', 'session.create', json.dumps(
        {'label': 'names', 'cwd': '/tmp', 'command': ['/bin/sh', '-c', 'stty -icanon -echo; exec "$0" 3600', str(d / 'claude')]})))
    agent = s['windows'][0]['blocks'][0]['block_id']
    program = json.loads(p.cli('api', 'call', 'block.split', json.dumps({'block_id': agent, 'direction': 'right', 'command': ['/usr/bin/tail', '-f', '/dev/null']})))['block_id']
    alone = p.window('', s['session_id'], '/usr/bin/tail', '-f', '/dev/null')
    time.sleep(2.5)
    listed = json.loads(p.cli('api', 'call', 'session.list', '{}'))['sessions']
    server = {b['block_id']: [b['program_name'], b['title'], b.get('agent')] for x in listed
              for w in x['windows'] for b in w['blocks'] if b['block_id'] in (agent, program, alone)}
    # The split tab is named after its focused pane (the server's), as in the app.
    focused = next(w['focused_block_id'] for x in listed for w in x['windows'] if any(b['block_id'] == agent for b in w['blocks']))
    split_title = {agent: 'Claude Code', program: 'log'}[focused]
    p.open(agent)
    chip = p.ev('document.querySelector(".nc-t").textContent')
    pager = p.ev('Array.from(document.querySelectorAll("#nav-pager button")).map(function(b){return b.textContent})')
    p.sheet()
    rows = p.ev("[].map.call(document.querySelector('#nav-panel .dw-ghead[data-session=\"%s\"]').parentNode.querySelectorAll('.nav-item'),function(i){var c=i.nextElementSibling;"
                "return [i.querySelector('.dp-l1 b').textContent,c&&c.classList.contains('ph-chips')?[].map.call(c.querySelectorAll('button'),function(b){return b.textContent}):[]]})"
                % pid(s['session_id']))
    p.shot('names-sheet')
    p.sheet(False)
    p.shot('names-titlebar')
    assert server[agent][0] == 'sleep' and server[agent][2] == 'claude' and server[program][0] == 'tail', server
    assert chip == ('Claude Code' if split_title == 'Claude Code' else 'log · Claude Code'), (chip, split_title)
    assert pager == ['Claude Code', 'log'], pager
    assert rows == [[split_title, ['Claude Code', 'log']], ['log', []]], rows
    return {'server': server, 'chip': chip, 'pager': pager, 'sheet': rows}


@scenario('hosts')
def hosts(p, f):
    """Remote hosts in the tabs sheet, an ssh host among them (a scratch sshd: devbox-a's server over
    ssh), and a remote tab that opens in the page and takes typing."""
    from scratch_sshd import ScratchSshd
    remote_dir = Path(tempfile.mkdtemp(prefix='fgph-r-', dir='/tmp'))
    (remote_dir / 'zdot').mkdir()
    (remote_dir / 'home').mkdir()  # never the user's HOME: its agent CLIs and logs stay out
    port, token = free_port(), 'phone' + os.urandom(6).hex()
    env = {'HOME': str(remote_dir / 'home'), 'PATH': '/usr/bin:/bin', 'SHELL': '/bin/zsh', 'ZDOTDIR': str(remote_dir / 'zdot'), 'HISTFILE': '/dev/null'}
    log = open(remote_dir / 'server.log', 'w')
    remote = subprocess.Popen([str(p.server_bin), '--state-dir', str(remote_dir), '--socket', str(remote_dir / 's.sock'),
                               '--http-bind', f'127.0.0.1:{port}', '--auth-token', token], env=env, stdout=log, stderr=subprocess.STDOUT,
                              cwd='/tmp', start_new_session=True)
    log.close()
    ids = []
    sshd = None
    try:
        sshd = ScratchSshd()
        shutil.copy(sshd.config, p.ssh_config)
        sshd.serve(remote_dir / 's.sock')
        for _ in range(100):
            if (remote_dir / 's.sock').exists(): break
            time.sleep(0.1)
        time.sleep(0.3)
        far = wp.socket_rpc(remote_dir / 's.sock', 'session.create', {'label': 'Far', 'cwd': '/tmp', 'command': ZSH})
        raw = far['windows'][0]['blocks'][0]['block_id']
        wp.socket_rpc(remote_dir / 's.sock', 'block.write', {'block_id': raw, 'data': "PS1='far%# '; clear\r"})
        for name, address, tok in (('devbox-a', f'http://127.0.0.1:{port}', token), ('devbox-b', f'http://127.0.0.1:{free_port()}', 'nobody-listens')):
            ids.append(wp.socket_rpc(p.sock, 'remote_hosts.add', {'name': name, 'address': address, 'token': tok})['host']['id'])
        ids.append(wp.socket_rpc(p.sock, 'remote_hosts.add', {'name': 'devbox-ssh', 'address': sshd.address()})['host']['id'])
        p.open(f['shell'])
        p.sheet()
        p.wait("document.querySelectorAll('#nav-panel .dw-host').length>=4&&document.querySelector('#nav-panel .dw-hostoff')&&!document.querySelector('#nav-panel .dw-host.connecting')", 40)
        heads = p.ev("Array.from(document.querySelectorAll('#nav-panel .dw-host .hn')).map(function(h){return h.textContent})")
        offline = p.ev("Array.from(document.querySelectorAll('#nav-panel .dw-hostoff')).map(function(h){return h.previousElementSibling.querySelector('.hn').textContent+' · '+h.firstChild.textContent+' · '+h.lastChild.textContent})")
        listed = p.ev("(window._wbPal.tree().hosts||[]).map(function(h){return [h.name,h.kind,h.state]})")
        assert heads == ['This Mac', 'devbox-a', 'devbox-b', 'devbox-ssh'], heads
        assert offline == ['devbox-b · Connection refused · Reconnect'], offline
        assert listed == [['devbox-a', 'http', 'connected'], ['devbox-b', 'http', 'disconnected'], ['devbox-ssh', 'ssh', 'connected']], listed
        p.shot('hosts-sheet')
        # New Session at the right of a host's name, in both modes: a session there in Terminal mode, a
        # draft there in Agents mode.
        spot = lambda box: p.ev("Array.from(document.querySelectorAll('%s .dw-host [data-act=hostnew]')).map(function(b){var r=b.getBoundingClientRect(),h=b.parentNode.getBoundingClientRect();return [b.parentNode.getAttribute('data-host'),Math.round(h.right-r.right),Math.round(r.width)]})" % box)
        press = lambda box, host: (p.ev("(function(){document.querySelector('%s .dw-host[data-host=\"%s\"]').scrollIntoView({block:'center'});return 1})()" % (box, host)), time.sleep(0.3), p.tap('%s .dw-host[data-host="%s"] [data-act=hostnew]' % (box, host), 0.6))
        new_session = {'terminal': spot('#nav-panel')}
        count = lambda host: p.ev("window._wbPal.tree().sessions.filter(function(s){return (s.host||null)===%s}).length" % json.dumps(host))
        for host in (None, ids[0]):
            n = count(host); press('#nav-panel', host or 'local')
            p.wait("window._wbPal.tree().sessions.filter(function(s){return (s.host||null)===%s}).length===%d" % (json.dumps(host), n + 1), 15)
            p.wait('!document.body.classList.contains("ph-list")', 15); time.sleep(0.5); p.sheet()
        p.tap('#nav-ltop .mode-seg button[data-mode=deck]', 0.5)
        p.wait("document.querySelectorAll('#deck.phone .dw-host [data-act=hostnew]').length>=3", 20)
        new_session['agents'] = spot('#deck'); drafts = []
        for host in ('local', ids[0]):
            press('#deck', host); p.wait("window._wbDeck.state().screen==='thread'", 10); time.sleep(0.6)
            drafts.append(p.ev("(function(){var d=window._wbDeck.state();return [d.draft,d.screen]})()")); p.shot('hosts-draft-' + ('local' if host == 'local' else 'remote'))
            p.ev("(function(){history.back();return 1})()"); time.sleep(0.8)
        new_session['drafts'] = drafts
        assert drafts == [[True, 'thread']] * 2, drafts
        assert new_session['terminal'] == new_session['agents'] and len(new_session['agents']) == 3, new_session
        p.tap('#deck .dp-r1 .mode-seg button[data-mode=terminal]', 0.6)
        p.wait("document.querySelector('#nav-panel .dw-host')", 20)
        # The launch step on devbox-a's session offers devbox-a's own shell and agents.
        p.wait("(function(){var h=(window._wbPal.tree().hosts||[]).filter(function(h){return h.name==='devbox-a'})[0];return h&&h.launch&&h.launch.length>0})()", 30)
        host_launch = p.ev("(window._wbPal.tree().hosts||[]).filter(function(h){return h.name==='devbox-a'})[0].launch.map(function(l){return l.title})")
        plus = p.ev("(function(){var b=document.querySelector('#nav-panel .dw-ghead[data-session*=\"@\"] [data-act=newtab]');b.scrollIntoView({block:'center'});var r=b.getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2]})()")
        p.do(cmd='long', x=round(plus[0]), y=round(plus[1]), ms=700); time.sleep(0.6)
        launch_rows = p.ev("[].map.call(document.querySelectorAll('#nav-panel .dw-row .dp-l1 b'),function(r){return r.textContent})")
        assert launch_rows == host_launch and launch_rows[0] == 'Shell', (launch_rows, host_launch)
        p.shot('hosts-launch')
        p.ev("(function(){document.querySelector('#nav-panel .ph-head button').click();return 1})()"); time.sleep(0.4)
        p.ev("(function(){var n=document.querySelector('#nav-panel .dw-hostoff');n.scrollIntoView({block:'end'});return 1})()"); time.sleep(0.3)
        p.shot('hosts-sheet-hosts')
        r = p.ev("(function(){var g=document.querySelector('#nav-panel .dw-ghead[data-session*=\"@\"]').parentNode.querySelector('.dw-row');g.scrollIntoView({block:'center'});var r=g.getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2]})()")
        started = time.monotonic()
        p.do(cmd='tap', x=round(r[0]), y=round(r[1]))
        p.wait("location.pathname.indexOf('@')>=0&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1&&/far%/.test(window._wbPrimarySession.term.buffer.active.getLine(0).translateToString(true))", 10)
        opened_ms = round(1000 * (time.monotonic() - started))
        p.tap('#mobile-input'); p.type('echo phone-remote'); p.enter(1.0)
        deadline = time.monotonic() + 8
        while 'phone-remote' not in wp.socket_rpc(remote_dir / 's.sock', 'block.capture', {'block_id': raw})['output']:
            assert time.monotonic() < deadline, 'the line never reached devbox-a'
            time.sleep(0.1)
        p.ev('(function(){document.activeElement.blur();return 1})()')
        p.shot('hosts-remote-tab')
        return {'heads': heads, 'offline': offline, 'hosts': listed, 'remoteTabOpenMs': opened_ms, 'hostLaunch': launch_rows, 'newSession': new_session}
    finally:
        for host in ids:
            try: wp.socket_rpc(p.sock, 'remote_hosts.remove', {'id': host})
            except Exception: pass
        remote.terminate()
        fr.stop_scratch_servers(remote_dir)
        if sshd: sshd.stop()


# ── Phase 7: the phone's paths to the desktop's functions ──
# Two themes for the light / dark captures: a scratch server has no catalogue unless the app sends
# one (webshell.set_appearance). Hand-made stand-ins for Merino Dark and Merino Light.
THEMES = [
    {'id': 'merino-dark', 'n': 'Merino Dark', 'a': 'd',
     'c': ['#1a1b26', '#a9b1d6', '#c0caf5', '#33467c', '#ffffff', '#14151f', '#1a1b26', '#24283b', '#16161e', '#242c47', '#3b4261', '#9aa5ce', '#565f89', '#7aa2f7', '#1a1b26'],
     'x': ['#15161e', '#f7768e', '#9ece6a', '#e0af68', '#7aa2f7', '#bb9af7', '#7dcfff', '#a9b1d6', '#414868', '#f7768e', '#9ece6a', '#e0af68', '#7aa2f7', '#bb9af7', '#7dcfff', '#c0caf5']},
    {'id': 'merino-light', 'n': 'Merino Light', 'a': 'l',
     'c': ['#fbfaf7', '#2b2b30', '#3a3a40', '#cfe0ff', '#1c1c20', '#f3f1ec', '#fbfaf7', '#ffffff', '#efede8', '#e4e9f5', '#d6d3cc', '#5c5c66', '#8e8e98', '#2f6fde', '#ffffff'],
     'x': ['#2b2b30', '#c4384b', '#3f8a3a', '#a86a00', '#2f6fde', '#8a4fc2', '#1f8a9a', '#d9d6cf', '#6b6b74', '#d64a5d', '#4a9e44', '#c07c00', '#4a84ea', '#9c61d6', '#2a9fb0', '#f5f3ee']},
]
SIZES = [('portrait', 390, 844), ('landscape', 844, 390)]


def seed_themes(p):
    p.cli('api', 'call', 'webshell.set_appearance', json.dumps({'themes': THEMES, 'desktop_theme_id': 'merino-dark'}))


def scheme(p, name):
    p.cli('api', 'call', 'webshell.set_prefs', json.dumps({'changes': {'colorScheme': name}}))
    p.wait('window._wbThemeState&&window._wbThemeState().appearance===%s' % json.dumps('l' if name == 'light' else 'd'), 10)


def shots4(p, name, show, block):
    """Captures of a view at 390x844 and 844x390, light and dark; `show()` opens it on `block`."""
    seed_themes(p)
    out = []
    try:
        for appearance in ('light', 'dark'):
            for label, w, h in SIZES:
                p.do(cmd='emulate', width=w, height=h); time.sleep(0.3)
                p.open(block); scheme(p, appearance); time.sleep(0.3)
                show()
                time.sleep(0.45)
                out.append(p.shot(f'{name}-{label}-{appearance}'))
                p.ev('(function(){var m=document.getElementById("ph-menu");if(m)m.classList.remove("show");if(window._wbPalette&&window._wbPalette.isOpen())window._wbPalette.close(false);'
                     'if(window._wbSettingsPanel&&window._wbSettingsPanel.isOpen())window._wbSettingsPanel.close();var t=document.getElementById("text-sheet");if(t)t.classList.remove("open");return 1})()')
                p.sheet(False)
    finally:
        p.do(cmd='emulate', width=390, height=844); time.sleep(0.3)
        p.cli('api', 'call', 'webshell.set_prefs', json.dumps({'changes': {'colorScheme': None}}))
        p.cli('api', 'call', 'webshell.set_appearance', json.dumps({'themes': [], 'desktop_theme_id': 'merino-dark'}))
    return out


def menu_items(p):
    return p.ev('window._wbPhone&&window._wbPhone.state().menu')


def menu_pick(p, *words, pause=1.0):
    label = p.ev('(function(w){var b=Array.from(document.querySelectorAll("#ph-menu .pm-box>button")).filter(function(b){var l=b.querySelector(".pm-l");return l&&w.indexOf(l.textContent)>=0})[0];'
                 'if(!b||b.disabled)return null;b.click();return b.querySelector(".pm-l").textContent})(%s)' % json.dumps(list(words)))
    assert label, (words, menu_items(p))
    time.sleep(pause)
    return label


def tree(p):
    return p.ev('window._wbPal.tree()')


def find_tab(p, title):
    for s in tree(p)['sessions']:
        for t in s['tabs']:
            if t['title'] == title: return t, s
    return None, None


def long_press_center(p, selector, ms=800):
    r = p.ev("(function(){var e=document.querySelector(%s);if(!e)return null;e.scrollIntoView({block:'center'});var r=e.getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2]})()" % json.dumps(selector))
    assert r, f'nothing at {selector}'
    p.do(cmd='long', x=round(r[0]), y=round(r[1]), ms=ms); time.sleep(0.5)


PANE_ITEMS_SCREEN = ['Find…', 'Jump to Previous Prompt', 'Jump to Next Prompt', 'Rename Pane…', 'Go to Directory…', 'Relay to Agent…',
                     'Split Right', 'Split Down', 'Float Pane', 'Zoom Pane', 'Move Pane to New Tab',
                     'Clear Terminal', 'Reset Terminal', 'Copy Web Shell Link', 'Close Other Panes', 'Close Pane']


@scenario('pane-actions')
def pane_actions(p, f):
    """A long press on a pager chip opens that pane's actions (the desktop's pane menu); rename, zoom,
    float / dock and move the pane to a new tab reach the server."""
    s = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'pane-acts', 'cwd': '/tmp', 'command': ZSH})))
    left = s['windows'][0]['blocks'][0]['block_id']
    right = json.loads(p.cli('api', 'call', 'block.split', json.dumps({'block_id': left, 'direction': 'right', 'command': ZSH})))['block_id']
    p.cli('block', 'rename', left, 'lefty'); p.cli('block', 'rename', right, 'righty'); time.sleep(0.6)
    p.open(left)
    p.ev('(function(){window.prompt=function(){return "renamed-pane"};window.confirm=function(){return true};return 1})()')
    p.wait('document.querySelectorAll("#nav-pager button").length===2')
    long_press_center(p, '#nav-pager button:nth-child(1)')
    p.wait('window._wbPhone&&window._wbPhone.state().menu')
    items = menu_items(p)
    assert items == PANE_ITEMS_SCREEN, items
    p.shot('pane-actions-sheet')
    # The other pane (not on screen): no terminal-only rows.
    p.ev('(function(){document.querySelector("#ph-menu .pm-x").click();return 1})()'); time.sleep(0.3)
    long_press_center(p, '#nav-pager button:nth-child(2)')
    other = menu_items(p)
    assert 'Find…' not in other and 'Clear Terminal' not in other and 'Rename Pane…' in other and 'Zoom Pane' in other, other
    menu_pick(p, 'Rename Pane…')
    p.wait('(function(){var a=window._wbPal.locateId(%s);return a&&a.pane.title==="renamed-pane"})()' % json.dumps(pid(right)), 10)
    # Zoom (the window's state on the server) and back.
    long_press_center(p, '#nav-pager button:nth-child(1)'); menu_pick(p, 'Zoom Pane')
    p.wait('(function(){var a=window._wbPal.locateId(%s);return a&&a.tab.zoomed===%s})()' % (json.dumps(pid(left)), json.dumps(pid(left))), 10)
    long_press_center(p, '#nav-pager button:nth-child(1)')
    zoomed_items = menu_items(p)
    assert 'Restore Pane' in zoomed_items, zoomed_items
    menu_pick(p, 'Restore Pane')
    p.wait('(function(){var a=window._wbPal.locateId(%s);return a&&!a.tab.zoomed})()' % json.dumps(pid(left)), 10)
    # Float, then dock.
    long_press_center(p, '#nav-pager button:nth-child(2)'); menu_pick(p, 'Float Pane')
    p.wait('(function(){var a=window._wbPal.locateId(%s);return a&&a.tab.floating&&a.tab.floating.length===1})()' % json.dumps(pid(right)), 10)
    long_press_center(p, '#nav-pager button:nth-child(2)')
    floated = menu_items(p)
    assert 'Dock Pane' in floated, floated
    menu_pick(p, 'Dock Pane')
    p.wait('(function(){var a=window._wbPal.locateId(%s);return a&&!(a.tab.floating&&a.tab.floating.length)})()' % json.dumps(pid(right)), 10)
    # Move the right pane to a new tab: the session has two tabs, the pager goes.
    long_press_center(p, '#nav-pager button:nth-child(2)'); menu_pick(p, 'Move Pane to New Tab')
    p.wait('(function(){var t=window._wbPal.tree().sessions.filter(function(s){return s.name==="pane-acts"})[0];return t&&t.tabs.length===2})()', 10)
    p.wait('!document.body.classList.contains("ph-split")', 10)
    assert href_pane(p) == pid(left), href_pane(p)
    # The pager (portrait) or, where it is hidden (landscape), the title bar's ⋯.
    caps = shots4(p, 'pane-actions', lambda: (long_press_center(p, '#nav-pager button:nth-child(1)') if p.ev('document.getElementById("nav-pager").offsetHeight>0') else p.tap('#nav-more')), f['split'])
    return {'items': items, 'otherPane': other, 'zoomed': zoomed_items, 'floated': floated, 'captures': caps}


@scenario('screen-menu')
def screen_menu(p, f):
    """The title bar's ⋯: the pane on screen (find, prompts, clear), then its tab and session; the tab's
    long press lists its panes and Close Other Tabs."""
    p.open(f['shell'])
    p.cli('send', '-b', f['shell'], '--enter', 'echo screen-menu-line'); time.sleep(0.6)
    p.tap('#nav-more', 0.2)
    p.wait('window._wbPhone&&window._wbPhone.state().menu')
    items = menu_items(p)
    for want in ('Find…', 'Jump to Previous Prompt', 'Rename Pane…', 'Go to Directory…', 'Relay to Agent…', 'Clear Terminal', 'Reset Terminal', 'Close Pane'):
        assert want in items, (want, items)
    assert items[-3].startswith('Tab · ') and items[-2].startswith('Session · ') and items[-1] == 'Settings', items
    p.shot('screen-menu')
    menu_pick(p, 'Clear Terminal', pause=0.5)
    shown = p.ev('(function(){var b=window._wbPrimarySession.term.buffer.active,o=[];for(var i=0;i<b.length;i++){var l=b.getLine(i).translateToString(true);if(l.trim())o.push(l)}return o})()')
    assert len(shown) <= 1, shown
    # Find… opens the Text sheet.
    p.tap('#nav-more', 0.4); menu_pick(p, 'Find…', pause=0.5)
    assert p.ev('document.getElementById("text-sheet").classList.contains("open")'), 'Find did not open the Text sheet'
    p.tap('#ts-close', 0.3)
    # Tab › and Session ›: submenus with a way back.
    p.tap('#nav-more', 0.4)
    tab_label = [i for i in menu_items(p) if i.startswith('Tab · ')][0]
    menu_pick(p, tab_label, pause=0.4)
    tab_items = menu_items(p)
    for want in ('Rename Tab…', 'Mute Tab', 'Move Tab Up', 'Move Tab Down', 'Move Tab to', 'Close Other Tabs', 'Close Tab'):
        assert want in tab_items, (want, tab_items)
    p.shot('screen-menu-tab')
    p.ev('(function(){document.querySelector("#ph-menu .pm-title button").click();return 1})()'); time.sleep(0.3)
    sess_label = [i for i in menu_items(p) if i.startswith('Session · ')][0]
    menu_pick(p, sess_label, pause=0.4)
    sess_items = menu_items(p)
    for want in ('New Tab in Session', 'New Tab with…', 'Rename Session…', 'Move Session Up', 'Move Session Down', 'Close Session'):
        assert want in sess_items, (want, sess_items)
    p.ev('(function(){document.querySelector("#ph-menu .pm-x").click();return 1})()'); time.sleep(0.3)
    # Close Other Tabs from a tab's long press (a session of its own, three tabs).
    s = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'others', 'cwd': '/tmp', 'command': ZSH})))
    p.window('keep-me', s['session_id'], *ZSH); p.window('drop-me', s['session_id'], *ZSH); time.sleep(0.6)
    p.ev('(function(){window.confirm=function(){return true};return 1})()')
    p.sheet(); x, y = p.row('keep-me'); p.do(cmd='long', x=x, y=y, ms=800); time.sleep(0.5)
    long_items = menu_items(p)
    assert 'Close Other Tabs' in long_items and 'Panes' not in long_items, long_items
    menu_pick(p, 'Close Other Tabs', pause=1.5)
    left = [t['title'] for t in [x for x in tree(p)['sessions'] if x['name'] == 'others'][0]['tabs']]
    assert left == ['keep-me'], left
    caps = shots4(p, 'screen-menu', lambda: p.tap('#nav-more', 0.2), f['shell'])
    return {'items': items, 'tab': tab_items, 'session': sess_items, 'longPress': long_items, 'captures': caps}


@scenario('pages')
def pages(p, f):
    """Go to Directory and Relay to Agent as phone sheets (the palette's pages): folders to tap or go
    into, a new tab at the folder; the relay rows and roles."""
    os.makedirs('/tmp/fgph-dirs/alpha/inner', exist_ok=True); os.makedirs('/tmp/fgph-dirs/beta', exist_ok=True)
    s = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'dirs', 'cwd': '/tmp/fgph-dirs', 'command': ZSH})))
    shell = s['windows'][0]['blocks'][0]['block_id']; time.sleep(0.6)
    p.open(shell)
    p.tap('#nav-more', 0.3); menu_pick(p, 'Go to Directory…', pause=0.8)
    p.wait('window._wbPhone.state().page&&window._wbPhone.state().page.rows.indexOf("alpha")>=0', 10)
    page = p.ev('window._wbPhone.state().page')
    # The folder itself first (the desktop's page), then its folders.
    assert page['id'] == 'goToDirectory' and page['rows'] == ['fgph-dirs', 'alpha', 'beta'], page
    p.shot('pages-directory')
    # › goes into alpha; its row lists inner.
    p.ev('(function(){var r=Array.from(document.querySelectorAll("#ph-page .pp-row")).filter(function(r){return r.querySelector(".pp-t").textContent==="alpha"})[0];r.querySelector(".pp-in").click();return 1})()')
    p.wait('window._wbPhone.state().page.rows.indexOf("inner")>=0', 10)
    into = p.ev('window._wbPhone.state().page')
    p.shot('pages-directory-into')
    p.ev('(function(){var r=Array.from(document.querySelectorAll("#ph-page .pp-row")).filter(function(r){return r.querySelector(".pp-t").textContent==="inner"})[0];r.click();return 1})()')
    p.wait('(function(){var s=window._wbPal.tree().sessions.filter(function(x){return x.name==="dirs"})[0];return s&&s.tabs.length===2})()', 10)
    p.wait('!document.getElementById("ph-page").classList.contains("show")', 5)
    new_tab = [x for x in tree(p)['sessions'] if x['name'] == 'dirs'][0]['tabs'][1]
    assert new_tab['panes'][0]['path'].endswith('alpha/inner'), new_tab
    # Relay to Agent: sections and roles; a role stays on the page with its check.
    p.open(shell)
    p.tap('#nav-more', 0.3); menu_pick(p, 'Relay to Agent…', pause=0.8)
    relay = p.ev('window._wbPhone.state().page')
    assert relay['id'] == 'relay' and 'Compare Claude Code & Codex Side-by-Side' in relay['rows'] and any(r.startswith('Role: ') for r in relay['rows']), relay
    secs = p.ev('Array.from(document.querySelectorAll("#ph-page .pp-sec")).map(function(e){return e.textContent})')
    p.shot('pages-relay')
    p.ev('(function(){var r=Array.from(document.querySelectorAll("#ph-page .pp-row")).filter(function(r){return r.querySelector(".pp-t").textContent==="Role: Review & Verify"})[0];r.click();return 1})()'); time.sleep(0.4)
    role = p.ev('(function(){var r=Array.from(document.querySelectorAll("#ph-page .pp-row")).filter(function(r){return r.querySelector(".pp-t").textContent==="Role: Review & Verify"})[0];return r.querySelector(".pp-d").textContent})()')
    assert role.startswith('✓'), role
    assert p.ev('document.getElementById("ph-page").classList.contains("show")'), 'a role row closed the page'
    p.ev('(function(){localStorage.removeItem("fugue.wt.device.relayRole");return 1})()')
    p.tap('#ph-page .pp-head button', 0.4)
    assert not p.ev('document.getElementById("ph-page").classList.contains("show")'), 'Cancel did not close the page'
    caps = shots4(p, 'pages-directory', lambda: (p.tap('#nav-more', 0.3), menu_pick(p, 'Go to Directory…', pause=0.8)), shell)
    subprocess.run(['rm', '-rf', '/tmp/fgph-dirs'], check=False)
    return {'directory': page, 'into': into, 'newTab': new_tab['panes'][0]['path'], 'relay': relay, 'relaySections': secs, 'captures': caps}


def launch_step(p):
    p.tap('#nav-lmore', 0.4)
    p.wait('window._wbPhone&&window._wbPhone.state().menu')
    menu_pick(p, 'New Tab with…', '选择程序新建标签页…', pause=0.5)


@scenario('agents')
def agents(p, f):
    """Agents from the tabs screen: ⋯ › New Tab with… (or a long press on New Tab) opens the launch step
    (the shell and the agents, with their program icons from /_assets); a stub agent starts in a new
    tab, whose screen opens."""
    p.open(f['shell'])
    p.sheet()
    launch_step(p)
    p.wait('document.querySelector("#nav-panel .ph-head.l")')
    rows = p.ev('Array.from(document.querySelectorAll("#nav-panel .ph-launch .dw-row")).map(function(r){'
                'return {title:r.querySelector(".dp-l1 b").textContent,icon:Array.from(r.querySelectorAll(".dp-av img")).map(function(i){return new URL(i.src).pathname})}})')
    titles = [r['title'] for r in rows]
    assert titles[0] == 'Shell' and 'Claude Code' in titles, rows
    launch = tree(p)['launch']
    # Each row's icon is the server's program icon for the tree's icon name (the same source as tabs).
    for row, item in zip(rows, launch):
        assert row['title'] == item['title'] and row['icon'] and ('/icon-' + (item.get('icon') or 'terminal') + '-') in row['icon'][0], (row, item)
    p.shot('agents-launch')
    before = len(find_tab(p, 'build log')[1]['tabs'])
    p.ev('(function(){var r=Array.from(document.querySelectorAll("#nav-panel .ph-launch .dw-row")).filter(function(r){return r.querySelector(".dp-l1 b").textContent==="Claude Code"})[0];r.click();return 1})()')
    p.wait('(function(){var s=window._wbPal.tree().sessions.filter(function(x){return x.name==="web-api"})[0];return s.tabs.length===%d})()' % (before + 1), 10)
    # The launcher types the agent's line at the shell's first prompt (5 s without shell integration).
    deadline = time.monotonic() + 15
    while 'FAKE-CLAUDE' not in p.screen_text() and time.monotonic() < deadline: time.sleep(0.3)
    text = p.screen_text()
    assert 'FAKE-CLAUDE' in text, text[-400:]
    assert p.ev('document.querySelector(".nc-t").textContent') != 'build log', 'the page did not show the new tab'
    assert not p.listed(), 'the new tab\'s screen did not open'
    p.shot('agents-started')
    caps = shots4(p, 'agents-launch', lambda: (p.sheet(), launch_step(p)), f['shell'])
    return {'rows': rows, 'launch': [{k: l.get(k) for k in ('id', 'title', 'icon')} for l in launch], 'captures': caps}


@scenario('activity')
def activity(p, f):
    """The tabs sheet's Activity switch: the panes reporting activity, by priority then by session;
    a tap opens one."""
    p.open(f['shell'])
    p.sheet()
    # The dot says something is new, whether Activity shows or not; the button keeps its width.
    eye = 'document.querySelector("#nav-pact i").offsetWidth+" "+document.getElementById("nav-pact").offsetWidth'
    dot = p.ev(eye); assert dot.startswith('7 '), dot
    p.tap('#nav-pact', 0.3)
    p.wait('document.querySelector("#nav-panel .ph-act-g")&&document.getElementById("nav-pact").classList.contains("on")', 10)
    def read():
        return p.ev('(function(){var o=[];Array.from(document.querySelectorAll("#nav-panel>*")).forEach(function(e){'
                    'if(e.classList.contains("dw-agroup"))o.push(["head",e.textContent]);else if(e.classList.contains("dw-row"))o.push(["row",e.querySelector(".dp-l1 b").textContent,e.getAttribute("data-pane")])});return o})()')
    by_priority = read()
    # Rows are panes, as in the list.
    assert ['head', 'Blocked'] in by_priority and any(r[0] == 'row' and r[2] == pid(f['waiting']) for r in by_priority), by_priority
    p.shot('activity-priority')
    assert p.ev(eye) == dot, (dot, p.ev(eye))
    p.ev('(function(){document.querySelectorAll("#nav-panel .ph-act-g button")[1].click();return 1})()'); time.sleep(0.4)
    by_session = read()
    assert ['head', 'web-api'] in by_session, by_session
    p.shot('activity-session')
    p.ev('(function(){document.querySelector("#nav-panel .dw-row[data-pane=\'%s\']").click();return 1})()' % pid(f['waiting']))
    p.wait('location.pathname.indexOf(%s)>=0' % json.dumps(pid(f['waiting'])), 10)
    p.ev('(function(){localStorage.removeItem("fugue.wt.device.actGroup");return 1})()')
    def show():
        p.sheet()
        if not p.ev('document.getElementById("nav-pact").classList.contains("on")'): p.tap('#nav-pact', 0.3)
    caps = shots4(p, 'activity', show, f['shell'])
    p.open(f['shell'])
    return {'byPriority': by_priority, 'bySession': by_session, 'captures': caps}


@scenario('landscape-sheet')
def landscape_sheet(p, f):
    """844x390: the tabs screen fills the page, its mode switch and ⋯ in a 36 px row, search and Activity
    in one row, and at least three tab rows show (Agents mode's rows, 68 px each)."""
    p.do(cmd='emulate', width=844, height=390); time.sleep(0.5)
    try:
        p.open(f['shell']); p.sheet()
        geo = p.ev('(function(){var inner=document.getElementById("nav-sheet-inner").getBoundingClientRect(),panel=document.getElementById("nav-panel").getBoundingClientRect(),'
                   's=document.getElementById("nav-psearch").getBoundingClientRect(),g=document.getElementById("nav-pact").getBoundingClientRect(),m=document.querySelector("#nav-ltop .mode-seg").getBoundingClientRect();'
                   'var rows=Array.from(document.querySelectorAll("#nav-panel .nav-item")).filter(function(i){var r=i.getBoundingClientRect();return r.top>=panel.top-1&&r.bottom<=panel.bottom+1}).length;'
                   'return {inner:[Math.round(inner.top),Math.round(inner.height),Math.round(inner.width)],panel:Math.round(panel.height),rows:rows,oneRow:Math.abs(s.top-g.top)<2,seg:[Math.round(m.left),Math.round(m.top)]}})()')
        assert geo['inner'][0] == 0 and geo['inner'][1] >= 388 and geo['inner'][2] >= 840 and geo['rows'] >= 3 and geo['oneRow'], geo
        p.shot('landscape-sheet')
    finally:
        p.do(cmd='emulate', width=390, height=844); time.sleep(0.4)
    caps = shots4(p, 'landscape-sheet', lambda: p.sheet(), f['shell'])
    return {'geometry': geo, 'captures': caps}


@scenario('offline-input')
def offline_input(p, f):
    """Typing while the link is down: Return sends nothing and keeps the text in the box, the banner
    says so; nothing runs later. After the link is back the same Return runs it."""
    p.open(f['shell'])
    p.cli('send', '-b', f['shell'], '--enter', 'clear'); time.sleep(0.6)
    os.kill(p.server.pid, signal.SIGSTOP)
    try:
        time.sleep(6)  # silent for more than 5 s: the page asks the link first
        p.tap('#mobile-input'); p.type('echo offline-$((6*7))'); p.enter(0.3)
        held = p.ev('document.getElementById("mobile-input").value')
        p.wait('document.body.classList.contains("conn-refused")||document.body.classList.contains("conn-down")', 8)
        state = p.ev('(function(){return {box:document.getElementById("mobile-input").value,banner:document.getElementById("conn-banner").textContent,'
                     'shown:getComputedStyle(document.getElementById("conn-banner")).display}})()')
        p.shot('offline-refused')
        # Known down: refused at once.
        p.enter(0.3)
        again = p.ev('(function(){return {box:document.getElementById("mobile-input").value,refused:document.body.classList.contains("conn-refused")}})()')
    finally:
        os.kill(p.server.pid, signal.SIGCONT)
    assert state['box'] == 'echo offline-$((6*7))' and state['shown'] != 'none' and 'nothing sent' in state['banner'], state
    assert again['box'] == 'echo offline-$((6*7))' and again['refused'], again
    p.wait('document.getElementById("status").className==="ok"&&!document.body.classList.contains("conn-down")', 40)
    time.sleep(2.0)
    assert 'offline-42' not in p.capture(f['shell']), 'the refused line ran after the link came back'
    p.shot('offline-back')
    p.tap('#mobile-input'); p.enter(1.2)
    assert 'offline-42' in p.capture(f['shell']), p.capture(f['shell'])[-300:]
    assert p.ev('document.getElementById("mobile-input").value') == ''
    return {'whileProbing': held, 'refused': state, 'again': again}


@scenario('settings-hosts')
def settings_hosts(p, f):
    """The settings panel's Remote Hosts (owner pages): the hosts with their state; a host's page
    reconnects, edits, disconnects and removes it; Add Remote Host opens the editor."""
    remote_dir = Path(tempfile.mkdtemp(prefix='fgph-r-', dir='/tmp'))
    (remote_dir / 'zdot').mkdir()
    (remote_dir / 'home').mkdir()  # never the user's HOME: its agent CLIs and logs stay out
    port, token = free_port(), 'phone' + os.urandom(6).hex()
    env = {'HOME': str(remote_dir / 'home'), 'PATH': '/usr/bin:/bin', 'SHELL': '/bin/zsh', 'ZDOTDIR': str(remote_dir / 'zdot'), 'HISTFILE': '/dev/null'}
    log = open(remote_dir / 'server.log', 'w')
    remote = subprocess.Popen([str(p.server_bin), '--state-dir', str(remote_dir), '--socket', str(remote_dir / 's.sock'),
                               '--http-bind', f'127.0.0.1:{port}', '--auth-token', token], env=env, stdout=log, stderr=subprocess.STDOUT,
                              cwd='/tmp', start_new_session=True)
    log.close()
    ids = []
    try:
        for _ in range(100):
            if (remote_dir / 's.sock').exists(): break
            time.sleep(0.1)
        time.sleep(0.3)
        wp.socket_rpc(remote_dir / 's.sock', 'session.create', {'label': 'Far', 'cwd': '/tmp', 'command': ZSH})
        for name, address, tok in (('devbox-a', f'http://127.0.0.1:{port}', token), ('devbox-b', f'http://127.0.0.1:{free_port()}', 'nobody-listens')):
            ids.append(wp.socket_rpc(p.sock, 'remote_hosts.add', {'name': name, 'address': address, 'token': tok})['host']['id'])
        p.open(f['shell'])
        p.ev('(function(){window.confirm=function(){return true};return 1})()')
        settings_open(p)
        p.wait("Array.from(document.querySelectorAll('#set-sheet .ss-sec')).some(function(s){return s.textContent==='Remote Hosts'})", 10)
        p.wait("(function(){var r=Array.from(document.querySelectorAll('#set-sheet .ss-row')).filter(function(r){return r.querySelector('.ss-l').textContent==='devbox-a'})[0];return r&&r.querySelector('.ss-v').textContent==='Connected'})()", 20)
        def host_rows():
            return p.ev("(function(){var s=Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-sec')).filter(function(s){return s.textContent==='Remote Hosts'})[0];"
                        "return Array.from(s.nextElementSibling.querySelectorAll('.ss-row')).map(function(r){var v=r.querySelector('.ss-v');return [r.querySelector('.ss-l').textContent,v?v.textContent:'']})})()")
        listed = host_rows()
        assert listed[0] == ['devbox-a', 'Connected'] and listed[1][0] == 'devbox-b' and listed[-1][0] == 'Add Remote Host…', listed
        p.ev("(function(){var s=Array.from(document.querySelectorAll('#set-sheet .ss-sec')).filter(function(s){return s.textContent==='Remote Hosts'})[0];s.scrollIntoView({block:'start'});return 1})()"); time.sleep(0.3)
        p.shot('settings-hosts')
        # devbox-b: not connected; its page offers Reconnect, Edit, Remove.
        settings_tap_row(p, 'devbox-b')
        b_rows = settings_rows(p)
        labels = [r[0] for r in b_rows]
        assert 'Reconnect' in labels and 'Edit Host…' in labels and 'Remove Host' in labels and 'Disconnect Host' not in labels, b_rows
        p.shot('settings-host-offline')
        settings_tap_row(p, 'Edit Host…'); time.sleep(0.4)
        card = p.ev('(function(){var c=document.querySelector(".hd-card");if(!c)return null;var r=c.getBoundingClientRect();return {w:Math.round(r.width),left:Math.round(r.left),z:getComputedStyle(c).zIndex,'
                    'fields:Array.from(c.querySelectorAll("input")).map(function(i){return i.value})}})()')
        assert card and card['w'] <= 370 and card['left'] >= 8 and int(card['z']) > 420 and card['fields'][0] == 'devbox-b', card
        p.shot('settings-host-edit')
        p.ev('(function(){var i=document.querySelector(".hd-card input");i.value="devbox-b2";i.dispatchEvent(new Event("input"));'
             'Array.from(document.querySelectorAll(".hd-card .hd-btn")).filter(function(b){return b.classList.contains("primary")})[0].click();return 1})()')
        p.wait('!document.querySelector(".hd-card")', 10)
        p.wait("(function(){var h=(window._wbPal.tree().hosts||[]).filter(function(h){return h.id===%s})[0];return h&&h.name==='devbox-b2'})()" % json.dumps(ids[1]), 10)
        p.wait("document.querySelector('#set-sheet .ss-title').textContent==='devbox-b2'", 10)
        settings_tap_row(p, 'Remove Host'); time.sleep(1.0)
        listed_server = [h['name'] for h in wp.socket_rpc(p.sock, 'remote_hosts.list', {})['hosts']]
        assert listed_server == ['devbox-a'], listed_server
        p.wait("document.querySelector('#set-sheet .ss-title').textContent==='Settings'", 10)
        # devbox-a: connected; Disconnect, then Reconnect.
        settings_tap_row(p, 'devbox-a')
        a_rows = [r[0] for r in settings_rows(p)]
        assert 'New Session' in a_rows and 'Disconnect Host' in a_rows, a_rows
        settings_tap_row(p, 'Disconnect Host')
        p.wait("(function(){var h=(window._wbPal.tree().hosts||[]).filter(function(h){return h.name==='devbox-a'})[0];return h&&h.state!=='connected'})()", 15)
        p.wait("Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-row .ss-l')).some(function(e){return e.textContent==='Reconnect'})", 10)
        p.shot('settings-host-disconnected')
        settings_tap_row(p, 'Reconnect')
        p.wait("(function(){var h=(window._wbPal.tree().hosts||[]).filter(function(h){return h.name==='devbox-a'})[0];return h&&h.state==='connected'})()", 20)
        p.tap('#set-sheet .ss-back', 0.45)
        # Add Remote Host…: the editor, over the page (the panel closes).
        settings_tap_row(p, 'Add Remote Host…'); time.sleep(0.4)
        add = p.ev('(function(){var c=document.querySelector(".hd-card");return c&&{title:c.querySelector(".hd-title").textContent,panel:window._wbSettingsPanel.isOpen()}})()')
        assert add and add['title'] == 'Add Remote Host' and not add['panel'], add
        p.shot('settings-host-add')
        p.ev('(function(){Array.from(document.querySelectorAll(".hd-card .hd-btn"))[0].click();return 1})()'); time.sleep(0.3)
        def show():
            settings_open(p)
            p.ev("(function(){var s=Array.from(document.querySelectorAll('#set-sheet .ss-sec')).filter(function(s){return s.textContent==='Remote Hosts'})[0];if(s)s.scrollIntoView({block:'start'});return 1})()")
        caps = shots4(p, 'settings-hosts', show, f['shell'])
        return {'listed': listed, 'offlineHost': b_rows, 'editor': card, 'onlineHost': a_rows, 'serverAfterRemove': listed_server, 'captures': caps}
    finally:
        for host in ids:
            try: wp.socket_rpc(p.sock, 'remote_hosts.remove', {'id': host})
            except Exception: pass
        remote.terminate()
        fr.stop_scratch_servers(remote_dir)


@scenario('symbols')
def symbols(p, f):
    """A powerline prompt's Nerd Font icons (folder, branch, separators) on the phone: the terminal's
    font stack names the app's Symbols Nerd Font after its own fonts, the page fetches it only once
    such a glyph shows (unloaded before), and its glyphs are drawn: each icon's ink differs from the
    missing-glyph box the browser drew without it."""
    p.open(f['shell'])
    family = p.ev('window._wbPrimarySession.term.options.fontFamily')
    face = "(function(){var s=null;document.fonts.forEach(function(x){if(x.family.replace(/\"/g,'')==='SymbolsNF')s=x.status;});return s})()"
    before = p.ev(face)
    p.cli('send', '-b', f['shell'], '--enter', "clear; printf ' \\356\\227\\277 ~/repos/Fugue \\356\\202\\260 \\356\\202\\240 main \\342\\206\\2231 \\342\\234\\224\\n'")
    p.wait("(function(){var s=null;document.fonts.forEach(function(x){if(x.family.replace(/\"/g,'')==='SymbolsNF')s=x.status;});return s==='loaded'})()")
    time.sleep(0.6)
    # Each icon against U+10FFFF, which no font has: the same size, other ink once the font draws it.
    widths = p.ev("(function(){var c=document.createElement('canvas').getContext('2d');c.font='13px '+window._wbPrimarySession.term.options.fontFamily;"
                  "return ['\\ue5ff','\\ue0a0','\\ue0b0','\\udbff\\udfff'].map(function(ch){return Math.round(c.measureText(ch).width*100)/100})})()")
    p.shot('symbols-prompt')
    assert "'Fira Code',SymbolsNF,monospace" in family, family
    assert before == 'unloaded', f'the font was fetched before any icon showed: {before}'
    assert widths[0] != widths[3] and widths[1] != widths[3], widths
    return {'fontFamily': family, 'before': before, 'widths': widths}


# Cursor's agent (2026.12.14) draws with Ink's non-incremental log-update and no synchronized
# output: each frame erases the lines it drew (EL2 + CUU each) and writes them all again in one
# write(2), at most 30 times a second; when the lines to redraw outgrow the screen it clears it
# (ED2 ED3 CUP) and writes its whole history again. Every line here names its frame.
INK_STUB = r'''import os, sys, time, shutil
fps, frames, clear_every = float(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
def put(s):
    b = s.encode()
    while b:
        b = b[os.write(1, b):]
header = ''.join('\x1b[2mhistory line %02d\x1b[0m\r\n' % i for i in range(3))
put('ink stub: press Return\r\n')
sys.stdin.readline()
cols, rows = shutil.get_terminal_size((120, 40))
n = max(4, min(60, rows - 6))
put('\x1b[?25l\x1b[2J\x1b[H' + header)
prev = 0
for f in range(frames):
    lines = []
    for i in range(n):
        tag = 'F%05d L%02d ' % (f, i)
        width = cols - len(tag) - 1
        body = ''.join('\x1b[38;5;%dm%s' % (16 + (f + i + k) % 200, 'abcdefgh') for k in range(width // 8))
        lines.append(tag + body + '\x1b[0m')
    frame = '\n'.join(lines) + '\n'
    if clear_every and f and f % clear_every == 0:
        out = '\x1b[2J\x1b[3J\x1b[H' + header + frame
    else:
        out = ''.join('\x1b[2K' + ('\x1b[1A' if i < prev - 1 else '') for i in range(prev)) + ('\x1b[G' if prev else '') + frame
    put(out)
    prev = n + 1
    time.sleep(1.0 / fps)
put('\x1b[?25h\x1b[2J\x1b[HINK-STUB-DONE\r\n')
sys.stdin.readline()
'''

# After each render of the page's terminal: whether the screen shows one whole frame of the stub
# (its n lines, one frame number, in order) or one half drawn (lines erased or from two frames).
INK_PROBE = r'''(function(){var t=window._wbPrimarySession.term,st=window.__ink={renders:0,whole:0,torn:0,examples:[]};
if(window.__inkSub)window.__inkSub.dispose();
window.__inkSub=t.onRender(function(){var b=t.buffer.active,tags={},idx=[],done=false;
  for(var y=0;y<t.rows;y++){var l=b.getLine(b.viewportY+y);if(!l)continue;var s=l.translateToString(true);
    if(s.indexOf('INK-STUB-DONE')>=0)done=true;var m=/^F(\d{5}) L(\d{2})/.exec(s);if(m){tags[m[1]]=1;idx.push(+m[2]);}}
  if(done){st.done=true;return;}var k=Object.keys(tags);if(!k.length&&!st.whole)return;
  var whole=k.length===1&&idx.length===st.n&&idx.every(function(v,i){return v===i;});
  st.renders++;if(whole)st.whole++;else{st.torn++;if(st.examples.length<5)st.examples.push({frames:k,lines:idx.length});}});
return 1})()'''


def ink_run(p, block, frames, rate):
    p.ev(INK_PROBE)
    rows = p.ev('window._wbPrimarySession.term.rows')
    p.ev(f'(function(){{window.__ink.n={max(4, min(60, rows - 6))};return 1}})()')
    p.do(cmd='cpu', rate=rate)
    try:
        p.cli('send', '-b', block, '--enter', '')
        p.wait('window.__ink.done', timeout=frames / 20 + 20)
    finally:
        p.do(cmd='cpu', rate=1)
    return p.ev('window.__ink')


@scenario('ink-redraw')
def ink_redraw(p, f):
    """Cursor's agent on a desktop-size page: the program's frames reach the page whole (one socket
    message per write), so no render shows one half drawn, at CPU 1x and 4x. The terminal reads a
    write in 1 KiB pieces on macOS; sent one message each they straddled the page's animation
    frames and it drew erased lines and two frames at once (flicker)."""
    stub = p.state_dir / 'ink_stub.py'
    stub.write_text(INK_STUB)
    desktop_ua = ('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) '
                  'Chrome/131.0.0.0 Safari/537.36')
    p.do(cmd='desktop', width=1600, height=1000, scale=1, ua=desktop_ua)
    out = {}
    try:
        for rate in (1, 4):
            block = p.window(f'ink {rate}x', f['session'], '/usr/bin/python3', str(stub), '30', '240', '40')
            p.open(block)
            p.wait('window._wbPrimarySession.term.buffer.active.getLine(0).translateToString(true).indexOf("ink stub")>=0||'
                   'window._wbPrimarySession.term.buffer.active.length>0', timeout=10)
            time.sleep(0.5)
            got = ink_run(p, block, 240, rate)
            size = p.ev('[window._wbPrimarySession.term.cols,window._wbPrimarySession.term.rows]')
            out[f'cpu{rate}x'] = {'grid': size, 'renders': got['renders'], 'whole': got['whole'], 'torn': got['torn'], 'examples': got['examples']}
            p.cli('send', '-b', block, '--enter', '')
    finally:
        p.do(cmd='emulate', width=390, height=844)
    p.shot('ink-redraw')
    counts = {rate: f'{r["torn"]} of {r["renders"]} renders half drawn' for rate, r in out.items()}
    assert all(r['renders'] >= 60 for r in out.values()), out
    assert all(r['torn'] == 0 for r in out.values()), f'{counts}; e.g. {[r["examples"][:2] for r in out.values()]}'
    return out


VIEW = ('(function(){var s=window._wbPrimarySession,t=s.term,b=t.buffer.active,h=s.hostEl;'
        'return {vy:b.viewportY,base:b.baseY,type:b.type,cols:t.cols,rows:t.rows,fixed:!!s.fixedSize,'
        'top:(b.getLine(b.viewportY)||{translateToString:function(){return""}}).translateToString(true).trim(),'
        'hostTop:h.scrollTop,hostMax:h.scrollHeight-h.clientHeight}})()')


# A program that redraws itself whole when its terminal is resized, as Ink apps do (Claude Code,
# Cursor's agent): it clears the screen and its scrollback (ED2 ED3) and writes its history again.
REDRAW_STUB = r'''import os, signal, sys, time, shutil
def put(s):
    b = s.encode()
    while b:
        b = b[os.write(1, b):]
def draw(*_):
    cols, rows = shutil.get_terminal_size((80, 24))
    hist = ''.join('ink history line %d of the conversation\r\n' % i for i in range(1, 1501))
    put('\x1b[2J\x1b[3J\x1b[H' + hist + '\x1b[1m> prompt box %dx%d\x1b[0m\r\n  footer line' % (cols, rows))
signal.signal(signal.SIGWINCH, draw)
draw()
while True:
    time.sleep(3600)
'''


def view_ok(v):
    """At the end of the output: xterm's view, and the box of a pinned grid taller than the page."""
    return v['vy'] == v['base'] and (not v['fixed'] or v['hostTop'] >= v['hostMax'] - 2)


@scenario('resize-bottom')
def resize_bottom(p, f):
    """A desktop-size page at the end of the output stays at the end through every size change, as
    the app does: another client pinning the grid larger or smaller than the page (its box scrolls
    when taller), the page taking the grid back (grid_take, fit, the PTY's resize and the program's
    redraw: a zsh, and an Ink-style program that clears its scrollback and writes it again), and a
    window resize. A view scrolled back keeps its line through the same steps."""
    desktop_ua = ('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) '
                  'Chrome/131.0.0.0 Safari/537.36')
    p.do(cmd='desktop', width=1400, height=900, scale=1, ua=desktop_ua)
    log, bad = [], []
    stub = p.state_dir / 'redraw_stub.py'
    stub.write_text(REDRAW_STUB)

    def note(tag, stage, want_end=True, line=None):
        v = p.ev(VIEW)
        log.append([tag, stage, v])
        if want_end and not view_ok(v):
            bad.append([tag, stage, v])
        if line is not None:
            shown = p.ev('(function(){var t=window._wbPrimarySession.term,b=t.buffer.active,o=[];for(var y=0;y<t.rows;y++){var l=b.getLine(b.viewportY+y);'
                         'if(l)o.push(l.translateToString(true).trim());}return o})()')
            if v['vy'] >= v['base'] or line not in shown:
                bad.append([tag, stage, 'lost its line', line, v])
        return v

    try:
        for prog, pin, back in (('ink', (325, 90), False), ('ink', (100, 30), False), ('zsh', (325, 90), False),
                                ('zsh', (100, 30), False), ('zsh', (325, 90), True)):
            tag = f'{prog} pin {pin[0]}x{pin[1]}' + (' scrolled back' if back else '')
            if prog == 'ink':
                block = p.window('rb', f['session'], '/usr/bin/python3', str(stub))
            else:
                block = p.window('rb', f['session'], *ZSH)
            p.open(block)
            if prog == 'zsh':
                p.cli('send', '-b', block, '--enter', "PS1='%# '; for i in {1..2000}; do echo \"history line $i\"; done")
            p.wait('window._wbPrimarySession.term.buffer.active.baseY>=1400', timeout=20)
            time.sleep(1.0)
            line = None
            if back:
                line = p.ev('(function(){var t=window._wbPrimarySession.term;t.scrollLines(-300);var b=t.buffer.active;'
                            'return b.getLine(b.viewportY+5).translateToString(true).trim()})()')
            note(tag, 'filled', not back, line)
            p.cli('api', 'call', 'block.resize', json.dumps({'block_id': block, 'cols': pin[0], 'rows': pin[1]}))
            time.sleep(1.5)
            note(tag, 'pinned', not back, line)
            p.ev('(function(){window._wbPrimarySession.takeGrid();return 1})()')
            time.sleep(2.0)
            note(tag, 'taken', not back, line)
        # The last tab was scrolled back: at its end again, then the window shrinks.
        p.ev('(function(){window._wbPrimarySession.term.scrollToBottom();return 1})()')
        time.sleep(0.3)
        note('window', 'before')
        p.do(cmd='desktop', width=1100, height=700, scale=1, ua=desktop_ua)
        time.sleep(1.5)
        note('window', 'resized')
        p.shot('resize-bottom')
    finally:
        p.do(cmd='emulate', width=390, height=844)
    assert not bad, bad
    return {'log': log}


@scenario('deck-hidden')
def deck_hidden(p, f):
    """Deck mode on the phone is its own layout (web-phone-deck.py checks it): the desktop's switch stays
    hidden, a browser that left Deck mode on gets Deck's phone list over the terminal, and Terminal mode
    (the list's switch) gives the terminal back as it was."""
    p.ev("(function(){localStorage.setItem('fugue.wt.mode','deck');return 1})()")
    try:
        p.open(f['shell'])
        p.wait("window._wbDeck&&window._wbDeck.state().on", 15)
        time.sleep(0.5)
        got = p.ev("[getComputedStyle(document.getElementById('mode-switch')).display,document.getElementById('deck').classList.contains('phone'),"
                   "window._wbDeck.state().screen,window._wbPrimarySession.ws.readyState]")
        p.shot('deck-hidden')
        p.ev("(function(){document.querySelector('#deck .dp-r1 .mode-seg button[data-mode=terminal]').click();return 1})()")
        time.sleep(0.5)
        back = p.ev("[document.getElementById('deck').hidden,getComputedStyle(document.getElementById('workspace-shell')).visibility,localStorage.getItem('fugue.wt.mode')]")
    finally:
        p.ev("(function(){localStorage.removeItem('fugue.wt.mode');return 1})()")
    assert got == ['none', True, 'list', 1], got
    assert back == [True, 'visible', 'terminal'], back
    return {'switch_display': got[0], 'deck_phone': got[1], 'terminal_after': back[1]}


@scenario('themes-empty')
def themes_empty(p, f):
    """A server the app never handed a theme catalogue to (or handed an empty one) falls back to the
    app's catalogue it ships itself: the settings panel's Theme row names the theme and shows its two
    swatches, with no "Themes appear…" note."""
    p.cli('api', 'call', 'webshell.set_appearance', json.dumps({'themes': [], 'desktop_theme_id': 'merino-dark'}))
    p.open(f['shell'])
    settings_open(p)
    row = [r for r in settings_rows(p) if r[0] == 'Theme'][0]
    swatches = p.ev("(function(){var r=Array.from(document.querySelectorAll('#set-sheet .ss-row')).filter(function(r){return r.querySelector('.ss-l').textContent==='Theme'})[0];return Array.from(r.querySelectorAll('.ss-sw i')).map(function(i){return i.style.background})})()")
    note = p.ev("Array.from(document.querySelectorAll('#set-sheet .ss-note')).map(function(n){return n.textContent})")
    assert row[1] != 'Default' and not row[2] and len(swatches) == 2 and all(swatches), (row, swatches)
    assert not any('Themes appear' in n for n in note), note
    p.shot('themes-empty')
    settings_close(p)
    return {'row': row, 'swatches': swatches}

def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--only', action='append', choices=list(SCENARIOS))
    parser.add_argument('--page', help='serve this file as the page (Debug fugue-server only)')
    parser.add_argument('--server', help='fugue-server binary (default: the Debug app\'s)')
    parser.add_argument('--cli', help='fugue CLI binary (default: the Debug app\'s)')
    parser.add_argument('--out')
    args = parser.parse_args()
    out = Path(args.out) if args.out else ROOT / 'reports/web-phone' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    out.mkdir(parents=True, exist_ok=True)
    phone = Phone(out, args.page, args.server, args.cli)
    results, failed = {}, 0
    try:
        phone.up()
        f = fixture(phone)
        for name in args.only or list(SCENARIOS):
            started = time.monotonic()
            try:
                results[name] = {'ok': True, **(SCENARIOS[name](phone, f) or {})}
            except Exception as e:
                failed += 1
                results[name] = {'ok': False, 'error': f'{type(e).__name__}: {e}', 'trace': traceback.format_exc()}
                try: phone.shot(f'{name}-FAILED')
                except Exception: pass
            mark = 'OK  ' if results[name]['ok'] else 'FAIL'
            print(f"[{mark}] {name} ({time.monotonic() - started:.1f} s){'' if results[name]['ok'] else ' ' + results[name]['error']}", flush=True)
    finally:
        phone.down()
        (out / 'report.json').write_text(json.dumps(results, indent=2, ensure_ascii=False))
    print(f'Report: {out}')
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
