#!/usr/bin/env python3
"""Desktop against web: the Mac app and its Web Shell page, side by side, on one scratch server.

Each scenario starts a fresh FugueDebug on a scratch fugue-server of its own (private state folder,
no menu bar helper, never the user's server or sockets), prepares it like the full regression
(1280x800, light, no animation, steady cursor, session "regression"), turns on that server's Web
Shell, opens the page in a headless browser (agent-browser) at 1280x800 and 2x, does the same
thing on both sides, and captures both in light and dark. It writes, under
reports/web-parity/<timestamp>/ (or --out):
  desktop/<scenario>-<appearance>.png   the window as the app draws it (2560x1600)
  web/<scenario>-<appearance>.png       the page (2560x1600)
  side/<scenario>-<appearance>.png      desktop | web | difference, half size, with the share of
                                        pixels that differ (report.json has the numbers)
and stops the app, the browser and every scratch server afterwards.

Usage:
  python3 scripts/web-parity.py                          # every scenario, light and dark
  python3 scripts/web-parity.py --only main --only split-three --appearance dark
  python3 scripts/web-parity.py --page clients/fugue-web/index.html   # serve the page source
  python3 scripts/web-parity.py --hosts                  # add two scratch remote hosts first
  python3 scripts/web-parity.py --list
  python3 scripts/web-parity.py up [--page P] [--hosts]  # leave one pair running; prints JSON
  python3 scripts/web-parity.py down                     # stop what `up` started
  python3 scripts/web-parity.py perf [--page P]          # load, typing, output burst, sidebar, tab switch
  python3 scripts/web-parity.py mobile [--page P]        # the phone layout alone (390x844), light and dark

Notes:
- Build the app first (`sh scripts/build.sh --debug`); it bundles the worktree's fugue-server.
- --page needs that Debug fugue-server: it reads FUGUE_DEBUG_WEB_SHELL_PAGE (Debug builds only)
  and serves the file on every request, so an edit shows on reload without a rebuild.
- The app runs in --debug-passive mode by default: its window is drawn but stays behind other
  apps and never takes the focus, so the run does not disturb whoever uses the Mac. (The
  --debug-background mode has no visual capture at all.) A passive window takes no native input,
  so preparation types through the CLI, and it is never key, so its cursor is hollow and the
  inactive-window fade is turned off (`-fadeInactiveWindows NO`). --interactive brings the window
  to the front and prepares it exactly like the full regression. Both capture the window from
  the screen (`screencapture -l`, needs Screen Recording access) and fall back to the app's own
  render.
- Headless Chrome does not composite xterm's WebGL canvas into screenshots (and its canvas
  renderer draws at the wrong scale under 2x emulation), so captures run the page on xterm's DOM
  renderer: an init script hides the two renderer addons. --renderer chooses another.
- Web-only settings the scenarios need (tab style, cursor blink) are set in the page's
  localStorage before it loads.
"""
import argparse, atexit, datetime, importlib.util, json, os, shutil, signal, subprocess, sys, tempfile, time, traceback
from pathlib import Path

# The headless browser stays silent: the Web Shell pages play Fugue's activity sounds (a turn
# done, a question waiting), which would come out of the speakers of whoever runs the checks
# (2026-12-19: nearly nonstop "done" sounds while checks ran). agent-browser passes
# AGENT_BROWSER_ARGS to Chrome; newline-separated.
_browser_args = os.environ.get('AGENT_BROWSER_ARGS', '')
if '--mute-audio' not in _browser_args:
    os.environ['AGENT_BROWSER_ARGS'] = (_browser_args + '\n' if _browser_args else '') + '--mute-audio'

ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location('fugue_full_regression', ROOT / 'scripts/full-regression.py')
fr = importlib.util.module_from_spec(_spec)
_argv, sys.argv = sys.argv, [sys.argv[0]]
_spec.loader.exec_module(fr)
sys.argv = _argv
dbg = fr.dbg

CLI_CANDIDATES = [ROOT / '.cache/debug/FugueDebug.app/Contents/Resources/bin/fugue',
                  Path('/Applications/Fugue.app/Contents/Resources/bin/fugue')]
SERVER_BINARY = ROOT / '.cache/debug/FugueDebug.app/Contents/Helpers/fugue-server'
RUN_FILE = ROOT / '.cache/web-parity-run.json'
WIDTH, HEIGHT, SCALE = 1280, 800, 2
# Headless Chrome leaves xterm's WebGL canvas out of screenshots, and under its 2x emulation the
# canvas renderer draws glyphs at twice their size. With neither addon the page uses xterm's DOM
# renderer, which captures exactly (same font, same cell grid).
def hide_addons(*names):
    """An init script that keeps xterm renderer addons from loading (their UMD bundles assign
    window.<Name>, which becomes a no-op)."""
    return ("(function(){" + json.dumps(list(names)) + ".forEach(function(n){Object.defineProperty(window,n,"
            "{configurable:true,get:function(){return undefined},set:function(){}});});})();\n")


RENDERER_SCRIPTS = {'dom': hide_addons('WebglAddon', 'CanvasAddon'), 'canvas': hide_addons('WebglAddon'), 'webgl': None}


DEBUG_DOMAIN = 'local.fugue.debug'


# `perf`: what the page costs, measured in the page. Injected before the page's own scripts:
# the first frame that shows terminal text (ms since navigation start, and as an epoch for a tab
# switch that loads another page), and every long task.
PERF_PROBE = r"""(function(){
  window.__wpLong=[];
  try{new PerformanceObserver(function(l){l.getEntries().forEach(function(e){window.__wpLong.push([e.startTime,e.duration]);});}).observe({type:'longtask',buffered:true});}catch(e){}
  function tick(){
    var s=window._wbPrimarySession,t=s&&s.term;
    var shown=t&&t.buffer&&t.buffer.active.getLine(0)&&t.buffer.active.getLine(0).translateToString(true).length>0;
    if(shown){requestAnimationFrame(function(){window.__wpFirstFrame=performance.now();window.__wpFirstFrameEpoch=Date.now();});return;}
    requestAnimationFrame(tick);
  }
  requestAnimationFrame(tick);
  window.__wpFrames=null;
  window.__wpRecord=function(){window.__wpFrames=[];window.__wpLong=[];var f=function(ts){if(!window.__wpFrames)return;window.__wpFrames.push(ts);requestAnimationFrame(f);};requestAnimationFrame(f);};
  window.__wpStop=function(){var fr=window.__wpFrames||[];window.__wpFrames=null;var gaps=[];for(var i=1;i<fr.length;i++)gaps.push(fr[i]-fr[i-1]);gaps.sort(function(a,b){return a-b;});
    var lt=window.__wpLong.reduce(function(a,e){return a+e[1];},0);
    return {frames:fr.length,span:fr.length?fr[fr.length-1]-fr[0]:0,maxGap:gaps.length?gaps[gaps.length-1]:0,p95:gaps.length?gaps[Math.floor(gaps.length*0.95)]:0,
      slowFrames:gaps.filter(function(g){return g>32;}).length,longTaskMs:lt,longTasks:window.__wpLong.length};};
})();
"""


def debug_remote_hosts():
    """FugueDebug keeps its remote host list in its own defaults domain, shared by every debug
    instance whatever its state folder (RemoteHostManager uses UserDefaults.standard), and hands
    it to each new server it attaches to. A run with scratch hosts would leave them there for the
    next debug instance: read the value before, put it back after."""
    import plistlib
    out = subprocess.run(['defaults', 'export', DEBUG_DOMAIN, '-'], capture_output=True).stdout
    try: return plistlib.loads(out).get('remoteHosts') if out else None
    except Exception: return None


def restore_debug_remote_hosts(value):
    """Puts `value` back (None: no key) and reads it back; False when the read differs."""
    if value is None:
        subprocess.run(['defaults', 'delete', DEBUG_DOMAIN, 'remoteHosts'], capture_output=True)
    else:
        subprocess.run(['defaults', 'write', DEBUG_DOMAIN, 'remoteHosts', '-data', bytes(value).hex()], capture_output=True)
    now = debug_remote_hosts()
    return (None if now is None else bytes(now)) == (None if value is None else bytes(value))


# The list as it was before this run touched anything, taken once: a pair's own reading could
# already hold another pair's scratch hosts if that pair's restore lost a race.
_ORIGINAL_REMOTE_HOSTS = {}


def original_debug_remote_hosts():
    if 'value' not in _ORIGINAL_REMOTE_HOSTS:
        _ORIGINAL_REMOTE_HOSTS['value'] = debug_remote_hosts()
        atexit.register(check_debug_remote_hosts_at_exit)
    return _ORIGINAL_REMOTE_HOSTS['value']


def check_debug_remote_hosts_at_exit():
    """Last check as the script exits: a debug app that wrote its list after a pair's restore
    would otherwise leave the scratch hosts for the next debug instance."""
    value = _ORIGINAL_REMOTE_HOSTS.get('value')
    now = debug_remote_hosts()
    if (None if now is None else bytes(now)) == (None if value is None else bytes(value)): return
    ok = restore_debug_remote_hosts(value)
    print(f"web-parity: {DEBUG_DOMAIN} remoteHosts had changed at exit; restored{'' if ok else ' (FAILED: check it by hand)'}",
          file=sys.stderr, flush=True)


def wait_for_exit(pid, process=None, timeout=15.0):
    """Waits until the debug app `pid` has fully exited (its last defaults write is done), killing
    it after `timeout`. `process`: our own child (reaped with wait), else polled by pid."""
    if process is not None:
        try: process.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=10)
        return
    def alive():
        try: os.kill(pid, 0)
        except ProcessLookupError: return False
        except PermissionError: return True
        return True
    deadline = time.monotonic() + timeout
    while alive() and time.monotonic() < deadline: time.sleep(0.1)
    if alive():
        try: os.kill(pid, signal.SIGKILL)
        except ProcessLookupError: return
        deadline = time.monotonic() + 10
        while alive() and time.monotonic() < deadline: time.sleep(0.1)


# A stand-in agent reads its input raw (no line editing, no echo), as an agent's terminal UI does:
# the server names a pane's agent only once its program has, so an agent's program that only
# prints (`codex update`, `claude --version`) is none. In Python, a stub's first lines:
RAW_INPUT_PY = ('import termios\n_mode = termios.tcgetattr(0); _mode[3] &= ~(termios.ICANON | termios.ECHO); '
                'termios.tcsetattr(0, termios.TCSANOW, _mode)\n')


def raw_input_command(*command):
    """`command` as one shell line that runs it reading its input raw (see `RAW_INPUT_PY`): the
    program keeps its name and arguments (`exec`). For paths and words without quotes or spaces."""
    return "sh -c 'stty -icanon -echo; exec %s'" % ' '.join(str(word) for word in command)


def selected_tab(window):
    """The desktop window's selected tab: `{id, panes, focused}` (its `panes` list holds every tab's)."""
    return next((t for t in window['tabs'] if t['id'] == window.get('selectedTab')), window['tabs'][0])


def cli_path():
    for candidate in CLI_CANDIDATES:
        if candidate.exists(): return str(candidate)
    raise RuntimeError('No fugue CLI: build the debug app first')


class Pair:
    """One FugueDebug on a scratch server, and a headless browser on that server's Web Shell."""

    def __init__(self, out, page=None, passive=True, renderer='dom', hosts=False, local_storage=None, perf=False, viewport=None, ssh=False):
        self.out, self.page, self.passive, self.renderer, self.perf = out, page, passive, renderer, perf
        # ssh: a scratch sshd (scripts/scratch_sshd.py) and two ssh hosts besides the scratch hosts;
        # the app and its server both dial them through FUGUE_SSH_CONFIG (Debug builds only).
        self.ssh, self.sshd = ssh, None
        self.viewport = viewport
        self.hosts, self.local_storage = hosts, dict(local_storage or {})
        self.session = self.process = self.driver = None
        self.state_dir = self.url = None
        self.extra_dirs = []
        self.browser = None
        self.theme_follows = []

    # Scratch instance and its server

    def up(self):
        # Short: the scratch server's sockets go in it.
        self.state_dir = Path(tempfile.mkdtemp(prefix='fgwp-', dir='/tmp'))
        self.saved_remote_hosts = original_debug_remote_hosts()
        self.env = fr.isolated_environment(self.state_dir, True)
        if self.page: self.env['FUGUE_DEBUG_WEB_SHELL_PAGE'] = str(Path(self.page).resolve())
        # The Feishu scenarios give the scratch server a fake bot (`feishu.debug_fake`, debug
        # builds only): it posts nowhere.
        if getattr(self, 'fake_feishu', False): self.env['FUGUE_DEBUG_FAKE_FEISHU'] = '1'
        if self.ssh:
            from scratch_sshd import ScratchSshd
            self.sshd = ScratchSshd()
            self.env['FUGUE_SSH_CONFIG'] = str(self.sshd.config)
        # Passive: the window is real and drawn but ordered behind other apps, never activated.
        # A window that is not key fades its panes; that fade is turned off so the capture shows
        # the active look (a page in a browser has no such fade).
        defaults = {**fr.SYSTEM_DEFAULTS, **({'fadeInactiveWindows': 'NO'} if self.passive else {})}
        self.session, self.process = dbg.launch(build=False, defaults=defaults, environment=self.env,
                                                passive=self.passive)
        window = dbg.exchange(self.session, {'op': 'state'})['windows'][0]['id']
        self.driver = fr.Driver(self.session, window, self.out, False, [], self.process.pid)
        fr.prepare_fixture()
        prepare(self)
        if self.hosts: self.add_scratch_hosts()
        reply = json.loads(self.cli('web', 'on', '--json'))
        self.url = reply['url']
        # The app runs without animation for steady captures, and the page follows the app's
        # settings (server-kept preferences): give the page its own Snappy motion back, as before.
        server_call(self, 'webshell.set_prefs', {'changes': {'animation': 'snappy'}})
        self.browser = f'fgwp{self.process.pid}'
        args = []
        if RENDERER_SCRIPTS[self.renderer]:
            script = self.state_dir / 'renderer.js'
            script.write_text(RENDERER_SCRIPTS[self.renderer])
            args += ['--init-script', str(script)]
        if getattr(self, 'init_js', None):
            script = self.state_dir / 'scenario.js'
            script.write_text(self.init_js)
            args += ['--init-script', str(script)]
        if self.perf:
            script = self.state_dir / 'perf-probe.js'
            script.write_text(PERF_PROBE)
            args += ['--init-script', str(script)]
        self.ab(*args, 'open', 'about:blank')
        # perf runs at 1x, the canvas renderer's correct scale under emulation.
        if self.viewport:
            self.ab('set', 'viewport', *[str(v) for v in self.viewport])
        else:
            self.ab('set', 'viewport', str(WIDTH), str(HEIGHT), str(1 if self.perf else SCALE))
        self.open_page()
        return self

    def cli_env(self):
        # The CLI's server-level commands (`remote …`) look for /tmp/fugue-<uid>/server.sock unless
        # told otherwise: always name the scratch server's socket.
        env = {k: v for k, v in self.env.items() if k != 'FUGUE_USE_LOCAL_PTY'}
        env['FUGUE_SERVER_SOCKET'] = str(self.state_dir / 'server.sock')
        # `fugue remote …` falls back to ~/.config/fugue/remotes.json when it cannot reach the
        # server: never let that be the user's file.
        env['FUGUE_REMOTES_FILE'] = str(self.state_dir / 'remotes-guard.json')
        return env

    def cli(self, *args):
        result = subprocess.run([cli_path(), *args], env=self.cli_env(), capture_output=True, text=True, timeout=30, cwd='/tmp')
        if result.returncode != 0: raise RuntimeError(f'fugue {" ".join(args)}: {result.stderr.strip() or result.stdout.strip()}')
        return result.stdout

    def add_scratch_hosts(self):
        """devbox-a: another scratch fugue-server on a free port, with a session "Far"; devbox-b: an
        address nobody serves. Saved through the scratch server's RPC (not `fugue remote add`, whose
        fallback writes ~/.config/fugue/remotes.json when it cannot reach a server)."""
        import socket
        def free_port():
            with socket.socket() as s:
                s.bind(('127.0.0.1', 0)); return s.getsockname()[1]
        remote_dir = Path(tempfile.mkdtemp(prefix='fgwr-', dir='/tmp'))
        self.extra_dirs.append(remote_dir)
        port, token = free_port(), 'webparity' + os.urandom(8).hex()
        # Its shells keep their history in the scratch folder (macOS's /etc/zshrc puts it in ZDOTDIR).
        env = {'HOME': os.environ['HOME'], 'PATH': '/usr/bin:/bin', 'SHELL': '/bin/zsh', 'ZDOTDIR': str(remote_dir), 'HISTFILE': '/dev/null'}
        log = open(remote_dir / 'harness.log', 'w')
        subprocess.Popen([str(SERVER_BINARY), '--state-dir', str(remote_dir), '--socket', str(remote_dir / 's.sock'),
                          '--control-socket', str(remote_dir / 'c.sock'), '--http-bind', f'127.0.0.1:{port}',
                          '--auth-token', token, '--node-name', 'devbox-a'], env=env, stdout=log, stderr=subprocess.STDOUT,
                         cwd='/tmp', start_new_session=True)
        log.close()
        self.remote_sock = remote_dir / 's.sock'
        deadline = time.monotonic() + 10
        while not self.remote_sock.exists() and time.monotonic() < deadline: time.sleep(0.1)
        time.sleep(0.3)
        socket_rpc(self.remote_sock, 'session.create', {'label': 'Far', 'cwd': str(fr.FIXTURE / 'home'), 'command': ['/bin/bash', '--norc', '--noprofile']})
        a = server_call(self, 'remote_hosts.add', {'name': 'devbox-a', 'address': f'http://127.0.0.1:{port}', 'token': token})
        b = server_call(self, 'remote_hosts.add', {'name': 'devbox-b', 'address': f'http://127.0.0.1:{free_port()}', 'token': 'nobody-listens'})
        self.host_ids = {'devbox-a': a['host']['id'], 'devbox-b': b['host']['id']}
        if self.sshd:
            # devbox-ssh: a third scratch server, with a session "Over SSH", reached over ssh (its
            # socket where the app's probe looks); devbox-ssh-x: an ssh port nobody serves.
            ssh_dir = Path(tempfile.mkdtemp(prefix='fgws-', dir='/tmp'))
            self.extra_dirs.append(ssh_dir)
            log = open(ssh_dir / 'harness.log', 'w')
            subprocess.Popen([str(SERVER_BINARY), '--state-dir', str(ssh_dir), '--socket', str(ssh_dir / 's.sock'),
                              '--control-socket', str(ssh_dir / 'c.sock'), '--http-bind', 'none', '--node-name', 'devbox-ssh'],
                             env={**env, 'ZDOTDIR': str(ssh_dir)}, stdout=log, stderr=subprocess.STDOUT, cwd='/tmp', start_new_session=True)
            log.close()
            self.ssh_sock = ssh_dir / 's.sock'
            deadline = time.monotonic() + 10
            while not self.ssh_sock.exists() and time.monotonic() < deadline: time.sleep(0.1)
            time.sleep(0.3)
            socket_rpc(self.ssh_sock, 'session.create', {'label': 'Over SSH', 'cwd': str(fr.FIXTURE / 'home'), 'command': ['/bin/bash', '--norc', '--noprofile']})
            self.sshd.serve(self.ssh_sock)
            c = server_call(self, 'remote_hosts.add', {'name': 'devbox-ssh', 'address': self.sshd.address()})
            x = server_call(self, 'remote_hosts.add', {'name': 'devbox-ssh-x', 'address': self.sshd.address(free_port())})
            self.host_ids.update({'devbox-ssh': c['host']['id'], 'devbox-ssh-x': x['host']['id']})
        saved = json.loads((self.state_dir / 'remote-hosts.json').read_text())
        assert {h['name'] for h in saved['hosts']} >= {'devbox-a', 'devbox-b'}, 'hosts went to another server'

    def down(self):
        if self.browser:
            subprocess.run(['agent-browser', '--session', self.browser, 'close'], capture_output=True, timeout=30)
        fr.stop(self.session, self.process)
        # The app writes its remote host list as it quits: restore only once it is gone.
        if self.process is not None: wait_for_exit(self.process.pid, self.process)
        for directory in [self.state_dir, *self.extra_dirs]:
            if directory: fr.stop_scratch_servers(directory)
        if self.sshd: self.sshd.stop()
        if self.state_dir and not restore_debug_remote_hosts(self.saved_remote_hosts):
            print(f'web-parity: could not restore {DEBUG_DOMAIN} remoteHosts', file=sys.stderr, flush=True)

    # The browser

    def ab(self, *args, timeout=60):
        result = subprocess.run(['agent-browser', '--session', self.browser, *args], capture_output=True, text=True, timeout=timeout)
        if result.returncode != 0: raise RuntimeError(f'agent-browser {" ".join(args[:2])}: {result.stderr.strip() or result.stdout.strip()}')
        return result.stdout.strip()

    def js(self, expression):
        """Evaluates an expression in the page; the value comes back through JSON."""
        out = self.ab('eval', f'(async function(){{return JSON.stringify(await ({expression}));}})()')
        value = json.loads(out) if out else None
        return json.loads(value) if isinstance(value, str) else value

    def open_page(self, pane=None):
        """The Web Shell link, then the desktop's selected pane, with the scenario's localStorage."""
        self.ab('open', self.url)
        if self.local_storage:
            items = ';'.join(f'localStorage.setItem({json.dumps(k)},{json.dumps(v)})' for k, v in self.local_storage.items())
            self.js(f'(function(){{{items};return 1}})()')
        self.follow_desktop()

    def follow_desktop(self):
        """Shows the desktop's selected tab and focused pane in the page, then waits for it to settle."""
        tab = selected_tab(self.driver.window())
        focused = self.page_pane(tab['focused'].lower())
        here = self.js('location.pathname').rstrip('/').split('/')[-1]
        if here != focused:
            # The page's own navigation: a ticket for the pane, then the pane's page.
            ticket = self.js(f'''(function(){{var x=new XMLHttpRequest();x.open('POST',location.pathname.replace(/\\/+$/,'')+'/nav',false);
                x.setRequestHeader('X-Fugue-Token',NAV);x.setRequestHeader('Content-Type','application/json');
                x.send(JSON.stringify({{action:'open',pane:{json.dumps(focused)}}}));return JSON.parse(x.responseText)}})()''')
            if ticket.get('pane') and ticket.get('ticket'):
                base = self.js('location.pathname').rstrip('/').rsplit('/', 1)[0]
                self.ab('open', self.url.split('/w?')[0] + f"{base}/{ticket['pane']}?ticket={ticket['ticket']}")
        else:
            self.ab('reload')
        self.wait_settled()

    def page_pane(self, pane):
        """The page's name for a desktop pane: a remote host's pane is `<pane>@<host>` there."""
        if not getattr(self, 'host_ids', None): return pane
        find = f"""(function(){{var t=window._wbPal&&window._wbPal.tree();if(!t)return null;
            for(var s of t.sessions)for(var x of s.tabs)for(var p of x.panes)if(p.id.split('@')[0]==={json.dumps(pane)})return p.id;
            return (t.hosts||[]).some(function(h){{return h.state==='connecting'}})?null:''}})()"""
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            try: found = self.js(find)
            except RuntimeError: found = None
            if found: return found
            if found == '': break
            time.sleep(0.2)
        return pane

    def wait_settled(self, timeout=15):
        """Connected, the workspace tree read, every pane's terminal open and its output still."""
        deadline, previous = time.monotonic() + timeout, None
        probe = '''(function(){var st=document.getElementById('status');
            var t=document.querySelectorAll('.xterm-screen').length;
            var rows=[].map.call(document.querySelectorAll('.xterm'),function(x){return x.textContent.length});
            return {status:st?st.textContent:'',terms:t,nav:!!document.querySelector('#nav-panel .nav-session-group,.tab-strip .tab-cap'),
              text:(window._wbPrimarySession?window._wbPrimarySession.term.buffer.active.getLine(0).translateToString(true):'')}})()'''
        while time.monotonic() < deadline:
            state = self.js(probe)
            window = self.driver.window()
            # Panes on screen: a minimized floating pane is not drawn (it waits in the taskbar).
            hidden = {p['id'] for p in window.get('panes', []) if p.get('minimized')}
            shown = 1 if window.get('zoomed') else len([p for p in selected_tab(window)['panes'] if p not in hidden])
            if state['status'] == 'connected' and state['terms'] >= shown and state == previous:
                time.sleep(0.4); return state
            previous = state; time.sleep(0.4)
        raise AssertionError(f'web page did not settle: {previous}')

    def set_appearance(self, appearance):
        """Desktop appearance, then the page once the server has the desktop's new theme. An open
        page that follows it without a reload (the server's `theme` message) is timed in
        `self.theme_follows`; otherwise the page is reloaded until it has it."""
        want = 'l' if appearance == 'light' else 'd'
        self.js('(function(){window.__wpNoReload=1;return 1})()')
        started = time.monotonic()
        self.driver.op('appearance', value=appearance)
        while time.monotonic() - started < 3:
            if self.js('window._wbThemeState?window._wbThemeState().appearance:""') == want:
                self.theme_follows.append({'appearance': appearance, 'ms': round(1000 * (time.monotonic() - started)),
                                           'reloaded': not self.js('window.__wpNoReload||0')})
                self.follow_desktop()
                return
            time.sleep(0.03)
        self.theme_follows.append({'appearance': appearance, 'ms': None, 'reloaded': True})
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            time.sleep(1.0)
            self.ab('reload')
            if self.js('window._wbThemeState?window._wbThemeState().appearance:""') == want: break
        else: raise AssertionError(f'the page did not pick up the desktop {appearance} theme')
        self.follow_desktop()

    # Captures

    def capture(self, name, appearance):
        desktop = self.out / 'desktop' / f'{name}-{appearance}.png'
        web = self.out / 'web' / f'{name}-{appearance}.png'
        side = self.out / 'side' / f'{name}-{appearance}.png'
        for path in (desktop, web, side): path.parent.mkdir(parents=True, exist_ok=True)
        self.driver.settle()
        if not self.passive: self.driver.foreground()
        result = self.driver.call({'op': 'screenshot', 'window': self.driver.window_id})
        # The window as composited on screen (a passive window is behind other apps, which
        # `screencapture -l` does not mind); the app's own render is the fallback.
        time.sleep(0.25)
        # A popover is a window of its own: `screencapture -l` of it gives the window group, the
        # main window at its top left (scenarios that show one set `capture_group`).
        number = (getattr(self, 'capture_group', False) and group_window(self.process.pid, result['windowNumber'])) or result['windowNumber']
        captured = subprocess.run(['screencapture', '-x', '-o', '-l', str(number), str(desktop)], capture_output=True)
        if captured.returncode != 0 or not desktop.exists():
            shutil.copy(result['path'], desktop)
        self.wait_settled()
        self.ab('screenshot', str(web))
        return {'name': name, 'appearance': appearance, 'desktop': str(desktop), 'web': str(web), **side_by_side(desktop, web, side)}


def group_window(pid, main):
    """Another on-screen window of the app (a popover over `main`), or None."""
    try:
        import Quartz
    except ImportError:
        return None
    windows = Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionOnScreenOnly, Quartz.kCGNullWindowID) or []
    others = [w['kCGWindowNumber'] for w in windows if w.get('kCGWindowOwnerPID') == pid and w['kCGWindowNumber'] != main
              and w.get('kCGWindowLayer', 0) == 0]
    return others[0] if others else None


def prepare(pair):
    """full-regression's prepare(). A --debug-passive window takes no native input, so there the
    typing goes through the CLI instead: same cwd, same session name. The cursor is not set to
    steady there; a passive window is never key, so its cursor is hollow and never blinks."""
    driver = pair.driver
    if not pair.passive:
        fr.prepare(driver); return
    driver.expect(lambda w: w['panes'] and '$' in json.dumps(w['panes']), 'shell prompt shown', timeout=15)
    driver.op('resize', width=WIDTH, height=HEIGHT)
    driver.op('appearance', value='light')
    driver.op('animation', value='off')
    driver.op('toggle', value='language:en')
    driver.op('tabStyle', value='above')
    block = driver.window()['panes'][0]['id']
    pair.cli('send', '-b', block, '--enter', f'cd {fr.FIXTURE}/home && clear')
    pair.cli('session', 'rename', pair.cli('session', 'ls').split()[0], 'regression')
    driver.expect(lambda w: w['workspaceName'] == 'regression', 'session renamed')
    time.sleep(0.6)


def side_by_side(desktop, web, out):
    """desktop | web | difference at half size; the share of pixels where a channel moves by more than 24."""
    from PIL import Image, ImageChops, ImageDraw
    a, b = fr.srgb(Image.open(desktop)), fr.srgb(Image.open(web))
    size = (WIDTH * SCALE, HEIGHT * SCALE)
    a = a.crop((0, 0, *size)) if a.size != size and a.width >= size[0] and a.height >= size[1] else a.resize(size)
    b = b.resize(size) if b.size != size else b
    mask = ImageChops.difference(a, b).convert('L').point(lambda v: 255 if v > fr.CHANNEL_DELTA else 0)
    changed = mask.histogram()[255]
    overlay = Image.composite(Image.new('RGB', size, (255, 0, 64)), Image.blend(b, Image.new('RGB', size, 'white'), 0.6), mask)
    label_h = 56
    sheet = Image.new('RGB', (size[0] * 3, size[1] + label_h), 'white')
    draw = ImageDraw.Draw(sheet)
    for index, (image, label) in enumerate([(a, 'desktop'), (b, 'web'), (overlay, f'differs: {100 * changed / (size[0] * size[1]):.1f}% of pixels')]):
        sheet.paste(image, (index * size[0], label_h))
        draw.text((index * size[0] + 24, 12), label, fill='black', font_size=32)
    sheet.resize((sheet.width // 2, sheet.height // 2)).save(out)
    return {'side': str(out), 'changedPixels': changed, 'changedShare': round(changed / (size[0] * size[1]), 4)}


# Scenarios: the same state on both sides. `web` holds the page's localStorage for it (web-only
# settings such as the tab style); the desktop steps run before the page follows.

SCENARIOS = []


def scenario(name, web=None, page=None):
    """`page(pair)`: steps in the page after it shows the desktop's state (it returns the checks
    it made, for the report)."""
    def register(function):
        SCENARIOS.append({'name': name, 'doc': (function.__doc__ or '').strip(), 'run': function, 'web': web or {}, 'page': page})
        return function
    return register


@scenario('main', web={'fugue.wt.tabStyle': 'above'})
def main_window(d):
    """One tab, one pane, tabs above (the desktop default)."""


@scenario('tabs-three', web={'fugue.wt.tabStyle': 'above'})
def tabs_three(d):
    """Three tabs, the first selected: the tab strip."""
    d.op('newTab'); d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 3, 'three tabs')
    first = d.window()['tabs'][0]['id']
    d.op('selectTab', tab=first)
    d.expect(lambda w: w['selectedTab'] == first, 'first tab selected')


@scenario('tabs-left', web={'fugue.wt.tabStyle': 'left'})
def tabs_left(d):
    """Three tabs in the left sidebar."""
    tabs_three(d)
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left' and w['sidebarVisible'], 'left sidebar shown')


@scenario('tabs-right', web={'fugue.wt.tabStyle': 'right'})
def tabs_right(d):
    """One tab in the right sidebar."""
    d.op('tabStyle', value='right')
    d.expect(lambda w: w['tabStyle'] == 'right', 'right sidebar')


@scenario('sidebar-hidden', web={'fugue.wt.tabStyle': 'left', 'fugue.wt.sidebarOpen': '0'})
def sidebar_hidden(d):
    """Side tab style with the sidebar hidden."""
    d.op('tabStyle', value='left')
    d.op('sidebar', value='hidden')
    d.expect(lambda w: not w['sidebarVisible'], 'sidebar hidden')


@scenario('split-three', web={'fugue.wt.tabStyle': 'above'})
def split_three(d):
    """Split right, then split the right pane down: three panes, the last focused."""
    d.op('split', axis='columns'); d.op('split', axis='rows')
    d.expect(lambda w: len(w['panes']) == 3, 'three panes')


@scenario('zoomed', web={'fugue.wt.tabStyle': 'above'})
def zoomed(d):
    """Two panes, the focused one zoomed."""
    d.op('split', axis='columns'); d.op('zoom')
    d.expect(lambda w: w['zoomed'] != '', 'a pane is zoomed')


@scenario('hosts-left', web={'fugue.wt.tabStyle': 'left'})
def hosts_left(d):
    """Two remote hosts saved on the server: "This Mac", devbox-a's section with its session "Far"
    (the app connects to it, the page reaches it through this Mac's server), devbox-b's
    Disconnected row."""
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left', 'left sidebar shown')
    # The hosts were saved by another client after the app attached to its server: the app
    # connects them at once, as the server does for the page (no Reconnect).
    d.expect(lambda w: 'Far' in w['sessionNames'], "the app connected devbox-a without Reconnect", timeout=20)


def hosts_remote_page(pair):
    """The page shows devbox-a's pane (as the desktop does); a line typed in the page runs there."""
    pane = pair.js('location.pathname').rstrip('/').split('/')[-1]
    assert pane.endswith('@' + pair.host_ids['devbox-a'].lower()), f'the page shows {pane}, not a devbox-a pane'
    raw = 'block:' + pane.split('@')[0].upper()
    pair.js('(function(){window._wbPrimarySession.term.focus();return 1})()')
    started = time.monotonic()
    pair.ab('keyboard', 'type', 'echo typed-in-the-web')
    pair.ab('press', 'Enter')
    deadline = time.monotonic() + 10
    while 'typed-in-the-web\n' not in socket_rpc(pair.remote_sock, 'block.capture', {'block_id': raw})['output'].replace('\r', ''):
        assert time.monotonic() < deadline, 'the line never ran on devbox-a'
        time.sleep(0.05)
    ran_ms = round(1000 * (time.monotonic() - started))
    pair.js("(function(){window._wbPrimarySession.term.blur();return 1})()")
    size = socket_rpc(pair.remote_sock, 'block.inspect', {'block_id': raw})
    return {'pane': pane, 'typedToRunMs': ran_ms, 'hostGrid': [size['cols'], size['rows']]}


@scenario('hosts-remote-tab', web={'fugue.wt.tabStyle': 'left'}, page=hosts_remote_page)
def hosts_remote_tab(d):
    """devbox-a's session "Far" selected on both sides, and a line typed into it from the page."""
    hosts_left(d)
    d.op('selectSession', value='Far')
    d.expect(lambda w: w['workspaceName'] == 'Far', 'Far selected')


def host_pal(pair, name, query=None):
    pair.js('(function(){if(window._wbPalette&&window._wbPalette.isOpen())window._wbPalette.close(false);return 1})()')
    time.sleep(0.25)
    pair.js(f"(function(){{window._wbLoadPalette(function(){{window._wbHosts.page({json.dumps(name)});}});return 1}})()")
    wait_page(pair, '!!(window._wbPalette&&window._wbPalette.isOpen()&&document.querySelector("#pal.open"))', what='palette open')
    if query is not None: pal_type(pair, query)
    wait_page(pair, "!document.querySelector('#pal .pal-sub')||/127\\.0\\.0\\.1|ssh:/.test(document.querySelector('#pal .pal-rows').textContent)", what='rows')
    time.sleep(0.4)
    return pal_state(pair)


def hosts_palette_page(pair):
    st = host_pal(pair, 'newSessionOnHost')
    assert st['chip'] == 'New Session on Host' and st['rows'] == ['This Mac', 'devbox-a', 'devbox-b', 'Add Remote Host…'], st
    return {'rows': st['rows'], 'details': st['details']}


@scenario('hosts-palette', web={'fugue.wt.tabStyle': 'left'}, page=hosts_palette_page)
def hosts_palette(d):
    """New Session on Host… on both sides: This Mac, each host with its state and address, Add Remote Host…"""
    hosts_left(d)
    desktop_palette(d, page='newSessionOnHost')


def hosts_add_page(pair):
    st = host_pal(pair, 'addRemoteHost', 'me@devbox.invalid:2222')
    assert st['rows'] == ['Add Remote Host “me@devbox.invalid:2222”'], st
    pal_type(pair, 'ssh://')
    invalid = pal_state(pair)['empty']
    assert invalid == 'Enter a valid SSH address, such as ssh://user@host.', invalid
    pal_type(pair, 'me@devbox.invalid:2222')
    time.sleep(0.3)
    return {'rows': st['rows'], 'invalid': invalid}


@scenario('hosts-palette-add', web={'fugue.wt.tabStyle': 'left'}, page=hosts_add_page)
def hosts_palette_add(d):
    """Add Remote Host… with an ssh address typed: the one row, its kind and normalized address."""
    hosts_left(d)
    desktop_palette(d, page='addRemoteHost', query='me@devbox.invalid:2222')


def host_lists(pair):
    """The hosts as each side lists them, in order: name, state, reason and the sessions under it
    (the app's from its debug state, the page's from its tree)."""
    desktop = [(h['name'], h['state'], h.get('reason'), sorted(h['sessions'])) for h in pair.driver.window().get('remoteHosts', [])]
    tree = pair.js('window._wbPal&&window._wbPal.tree()') or {}
    web = [(h['name'], h['state'], h.get('reason'), sorted(s['name'] for s in tree.get('sessions', []) if s.get('host') == h['id']))
           for h in tree.get('hosts', [])]
    return desktop, web


def hosts_ssh_page(pair):
    """Both sides list the same hosts, ssh ones included: devbox-ssh connected over ssh with the
    session it serves, devbox-ssh-x refused with the app's words, in the registry's order."""
    settled = lambda hosts: len(hosts) == 4 and all(h[1] not in ('connecting', 'reconnecting') for h in hosts)
    deadline = time.monotonic() + 40
    while True:
        desktop, web = host_lists(pair)
        if settled(desktop) and settled(web) and desktop == web: break
        if time.monotonic() > deadline: break
        time.sleep(0.5)
    names = [h[0] for h in desktop]
    assert names == ['devbox-a', 'devbox-b', 'devbox-ssh', 'devbox-ssh-x'], names
    ssh = dict((h[0], h) for h in desktop)
    assert ssh['devbox-ssh'][1] == 'connected' and ssh['devbox-ssh'][3] == ['Over SSH'], (desktop, web)
    assert (ssh['devbox-ssh-x'][2] or '').startswith('Failed to launch fugue-server: ssh: connect to host 127.0.0.1'), ssh['devbox-ssh-x']
    assert desktop == web, f'desktop {desktop} != web {web}'
    return {'desktop': desktop, 'web': web}


@scenario('hosts-ssh', web={'fugue.wt.tabStyle': 'left'}, page=hosts_ssh_page)
def hosts_ssh(d):
    """devbox-a, devbox-b and two ssh hosts (a scratch sshd): devbox-ssh, a scratch server with the
    session "Over SSH", and devbox-ssh-x, refused. Same hosts, states, reasons and sessions on both sides."""
    hosts_left(d)
    d.expect(lambda w: any(h['name'] == 'devbox-ssh' and h['state'] == 'connected' for h in w.get('remoteHosts', [])),
             'the app connected devbox-ssh over ssh', timeout=30)


def hosts_session_menu_page(pair):
    """devbox-a's session header menu has the app's host items (New Session on devbox-a, Edit Host…,
    Disconnect Host, Remove Host) with their symbols; Escape after a nested host page (New Session
    on Host ▸ Add Remote Host…) returns to the root list with the root's query."""
    wait_page(pair, "!!(window._wbPalette||(window._wbLoadPalette(),false))", timeout=8)
    head = pair.js("""(function(){var h=[].filter.call(document.querySelectorAll('#nav-panel .nav-head'),function(x){return /Far/.test(x.textContent)})[0];
      var r=h.getBoundingClientRect();h.dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,clientX:r.left+20,clientY:r.top+r.height/2}));return 1})()""")
    wait_page(pair, "!!document.querySelector('.mk-menu')", what='no session header menu')
    labels = menu_labels(pair)[0]
    icons = menu_icons(pair)[0]
    want = ['New Tab in Session', '-', 'Rename Session…', '-', 'Move Session Up', 'Move Session Down', '-',
            'New Session on devbox-a', 'Edit Host…', 'Disconnect Host', 'Remove Host', '-', 'Close Session']
    assert [l.replace(' [off]', '') for l in labels] == want, labels
    assert icons == [None, None, 'up', 'down', 'stack', 'pencil', 'bolt', 'trash', None], icons
    page_key(pair, 'Escape'); time.sleep(0.2)
    pal_open(pair); pal_type(pair, 'New Session on Host')
    pal_key(pair, 'Enter'); time.sleep(0.4)
    pal_key(pair, 'ArrowUp'); pal_key(pair, 'Enter'); time.sleep(0.3)
    nested = pal_state(pair)['chip']
    pal_key(pair, 'Escape'); time.sleep(0.2)
    back = pal_state(pair)
    assert nested == 'Add Remote Host' and back['chip'] is None and back['query'] == 'New Session on Host', (nested, back)
    pair.js('(function(){window._wbPalette.close(false);return 1})()')
    context_again = pair.js("""(function(){var h=[].filter.call(document.querySelectorAll('#nav-panel .nav-head'),function(x){return /Far/.test(x.textContent)})[0];
      var r=h.getBoundingClientRect();h.dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,clientX:r.left+20,clientY:r.top+r.height/2}));return 1})()""")
    return {'items': labels, 'icons': icons, 'nestedEscape': [nested, back['query']]}


def hosts_session_menu_again(pair):
    if not pair.js("document.querySelectorAll('.mk-menu').length"):
        pair.js("""(function(){var h=[].filter.call(document.querySelectorAll('#nav-panel .nav-head'),function(x){return /Far/.test(x.textContent)})[0];
          var r=h.getBoundingClientRect();h.dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,clientX:r.left+20,clientY:r.top+r.height/2}));return 1})()""")


@scenario('hosts-session-menu', web={'fugue.wt.tabStyle': 'left'}, page=hosts_session_menu_page)
def hosts_session_menu(d):
    """devbox-a's session "Far": the page's session header menu with its host items (the app's is a native menu)."""
    hosts_left(d)


def capsule_menu_page(pair):
    """The session capsule's menu: the app's items and symbols; New Window and Close Window are
    shown disabled (a browser page cannot open or close the app's windows)."""
    wait_page(pair, "!!(window._wbPalette||(window._wbLoadPalette(),false))", timeout=8)
    context_at(pair, '#nav-session-btn')
    labels = menu_labels(pair)[0]
    icons = menu_icons(pair)[0]
    want = ['New Tab', 'Change Session…', 'New Session', '-', 'Rename Session…', 'Close Session', '-',
            'New Window [off]', 'Close Window [off]', '-', 'Customize View']
    assert labels == want, labels
    assert icons == ['plus', 'swap', 'stack', 'pencil', 'xsq', 'winPlus', 'xrect', None], icons
    return {'items': labels, 'icons': icons}


def capsule_menu_again(pair):
    if not pair.js("document.querySelectorAll('.mk-menu').length"): context_at(pair, '#nav-session-btn')


@scenario('menu-capsule', web={'fugue.wt.tabStyle': 'above'}, page=capsule_menu_page)
def menu_capsule(d):
    """Tabs above; the page's session capsule menu (the app's is a native menu)."""


def hosts_palette_again(pair):
    if not pair.js('!!(window._wbPalette&&window._wbPalette.isOpen())'): host_pal(pair, 'newSessionOnHost')


def hosts_add_again(pair):
    if not pair.js('!!(window._wbPalette&&window._wbPalette.isOpen())'): host_pal(pair, 'addRemoteHost', 'me@devbox.invalid:2222')


# Motion. The app's default layout animation is the Snappy spring (Appearance.swift): mass 1,
# stiffness 800, critically damped, so a motion's progress after t seconds is
# 1 - (1 + wt)e^(-wt) with w = sqrt(800). The page plays its motions with the Web Animations API;
# a hook records them, and `freeze` pauses every one at the same time to read the drawn values
# (and capture the frame).
import math
SPRING_W = math.sqrt(800)
MOTION_TIMES = (16, 48, 96, 160, 240)


def spring_progress(ms):
    t = ms / 1000
    return 1 - (1 + SPRING_W * t) * math.exp(-SPRING_W * t)


ANIM_HOOK = """(function(){if(!window.__wpAnims){window.__wpAnims=[];var a=Element.prototype.animate;
  Element.prototype.animate=function(k,o){var x=a.call(this,k,o);window.__wpAnims.push({el:this,anim:x});return x;};}
  window.__wpAnims.length=0;window.__wpNoReload=1;return 1})()"""

# Every recorded card motion paused at `T` ms: what moves (opacity, or the scale it moves from) and
# its progress as drawn: opacity itself, or how far the scale has gone from its first keyframe.
FREEZE = """(function(T){window.__wpAnims.forEach(function(r){r.anim.pause();r.anim.currentTime=T;});
  return window.__wpAnims.filter(function(r){return r.el.classList.contains('pane-card');}).map(function(r){
  var a=r.anim;var cs=getComputedStyle(r.el),m=new DOMMatrix(cs.transform==='none'?undefined:cs.transform);
  var kf=a.effect.getKeyframes(),first=kf[0],out={pane:r.el.getAttribute('data-pane')||'primary',opacity:+cs.opacity,scaleX:m.a,scaleY:m.d};
  if(first.opacity!==undefined){out.kind=+first.opacity===0?'enter':(+first.opacity===1&&+kf[kf.length-1].opacity===0?'leave':'opacity');
    out.progress=out.kind==='leave'?1-out.opacity:out.opacity;}
  else if(first.width!==undefined){var last=kf[kf.length-1],b=null;['left','top','width','height'].forEach(function(n){var a0=parseFloat(first[n]),a1=parseFloat(last[n]);
    if(!b||Math.abs(a0-a1)>b.d)b={n:n,a0:a0,a1:a1,d:Math.abs(a0-a1)};});
    out.kind='move';out.frame=[b.n,b.a0,b.a1];out.progress=b.d>1e-3?(b.a0-parseFloat(cs[b.n]))/(b.a0-b.a1):1;}
  else{var s=/scale\\(([-\\d.]+),\\s*([-\\d.]+)\\)/.exec(first.transform||'');var sx=s?+s[1]:1,sy=s?+s[2]:1;
    out.kind='move';out.from=[sx,sy];var d=Math.abs(sx-1)>Math.abs(sy-1)?[sx,m.a]:[sy,m.d];
    out.progress=Math.abs(d[0]-1)>1e-4?(d[0]-d[1])/(d[0]-1):1;}
  return out;});})"""
RELEASE = "(function(){window.__wpAnims.forEach(function(r){try{r.anim.finish();}catch(e){}});return window.__wpAnims.length})()"


def wait_page(pair, expression, timeout=6, what=None):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = pair.js(expression)
        if value: return value
        time.sleep(0.03)
    raise AssertionError(f'page: {what or expression}')


def sample_motion(pair, name):
    """Pauses the page's motion at MOTION_TIMES, captures each frame (motion/<name>-<T>ms.png) and
    compares every card's progress with the app's spring. Then lets it finish."""
    wait_page(pair, "window.__wpAnims.filter(function(r){return r.el.classList.contains('pane-card')}).length", what='no motion started')
    samples, worst = [], 0.0
    for t in MOTION_TIMES:
        cards = pair.js(FREEZE + f'({t})')
        shot = pair.out / 'motion' / f'{name}-{t}ms.png'
        shot.parent.mkdir(parents=True, exist_ok=True)
        pair.ab('screenshot', str(shot))
        want = spring_progress(t)
        for card in cards:
            card['expected'] = round(want, 4)
            worst = max(worst, abs(card['progress'] - want))
        samples.append({'ms': t, 'expected': round(want, 4), 'cards': cards, 'frame': str(shot)})
    pair.js(RELEASE)
    return {'motion': samples, 'maxProgressError': round(worst, 4), 'kinds': sorted({c['kind'] for s in samples for c in s['cards']})}


# Tab rows (the strip's caps, the sidebar's rows and headers) paused at `T` ms: a new row fades in,
# a gone one fades out, a moved one translates back to its place.
ROW_FREEZE = """(function(T){window.__wpAnims.forEach(function(r){r.anim.pause();r.anim.currentTime=T;});
  return window.__wpAnims.filter(function(r){return r.el.matches('.tab-cap,.nav-item,.nav-head');}).map(function(r){
  var kf=r.anim.effect.getKeyframes(),first=kf[0],cs=getComputedStyle(r.el),m=new DOMMatrix(cs.transform==='none'?undefined:cs.transform);
  var out={row:(r.el.getAttribute('data-tab')||'').slice(0,8),cls:r.el.className,duration:r.anim.effect.getTiming().duration};
  if(first.opacity!==undefined&&+first.opacity===0){out.kind='enter';out.progress=+cs.opacity;}
  else if(first.opacity!==undefined){out.kind='leave';out.progress=1-cs.opacity;}
  else{var t=/translate(?:X)?\\(([-\\d.]+)px(?:,\\s*([-\\d.]+)px)?/.exec(first.transform||'');var x0=t?+t[1]:0,y0=t&&t[2]?+t[2]:0;
    var d=Math.abs(y0)>Math.abs(x0)?[y0,m.f]:[x0,m.e];out.kind='move';out.from=d[0];out.progress=Math.abs(d[0])>1e-3?1-d[1]/d[0]:1;}
  return out;});})"""
# How closely the recorded keyframes follow the spring itself, at their own offsets.
ROW_KEYFRAMES = """(function(){return window.__wpAnims.filter(function(r){return r.el.matches('.tab-cap,.nav-item,.nav-head');}).map(function(r){
  var kf=r.anim.effect.getKeyframes(),D=r.anim.effect.getTiming().duration,first=kf[0];
  return kf.map(function(k){var p;if(k.opacity!==undefined)p=+first.opacity===0?+k.opacity:1-k.opacity;
    else{var t=/translate(?:X)?\\(([-\\d.]+)px(?:,\\s*([-\\d.]+)px)?/,a=t.exec(first.transform),b=t.exec(k.transform),i=a[2]&&Math.abs(+a[2])>Math.abs(+a[1])?2:1;p=Math.abs(+a[i])>1e-3?1-(+b[i])/(+a[i]):1;}
    return [k.offset*D,p];});});})()"""


def sample_rows(pair, name, want_kinds):
    wait_page(pair, "window.__wpAnims.filter(function(r){return r.el.matches('.tab-cap,.nav-item,.nav-head')}).length", what='no row motion started')
    keyframes = pair.js(ROW_KEYFRAMES)
    kf_worst = max((abs(p - spring_progress(ms)) for rows in keyframes for ms, p in rows), default=1)
    samples, worst = [], 0.0
    for t in MOTION_TIMES:
        rows = pair.js(ROW_FREEZE + f'({t})')
        shot = pair.out / 'motion' / f'{name}-{t}ms.png'
        shot.parent.mkdir(parents=True, exist_ok=True)
        pair.ab('screenshot', str(shot))
        want = spring_progress(t)
        for row in rows:
            row['expected'] = round(want, 4)
            worst = max(worst, abs(row['progress'] - want))
        samples.append({'ms': t, 'expected': round(want, 4), 'rows': rows, 'frame': str(shot)})
    pair.js(RELEASE)
    kinds = sorted({r['kind'] for s in samples for r in s['rows']})
    assert set(want_kinds) <= set(kinds), kinds
    return {'motion': samples, 'kinds': kinds, 'maxProgressError': round(worst, 4), 'keyframeMaxError': round(kf_worst, 5),
            'durations': sorted({r['duration'] for s in samples for r in s['rows']})}


def load_palette(pair):
    """fugue-palette.js (the lists' motion, the server-lost alert) as it is once the page is idle."""
    pair.js("(function(){window._wbLoadPalette();return 1})()")
    wait_page(pair, '!!window._wbLook', what='palette loaded')


def tab_motion_page(pair):
    """A tab added by the app, then one closed by it: on the page the new row fades in on the
    layout spring, the closed one fades where it was and the rows under it slide up. Also the
    attention bounce's keyframes (TabPill's two springs)."""
    d = pair.driver
    load_palette(pair)
    pair.js(ANIM_HOOK)
    d.op('newTab')
    added = sample_rows(pair, 'tab-add', ['enter'])
    assert added['maxProgressError'] < 0.02 and added['keyframeMaxError'] < 0.0013, added
    first = d.window()['tabs'][0]['id']
    wait_page(pair, "document.querySelectorAll('#nav-panel .nav-item[data-tab]').length===3", what='three rows')
    time.sleep(0.6)
    pair.js(ANIM_HOOK)
    d.op('selectTab', tab=first); d.op('closePane')
    closed = sample_rows(pair, 'tab-close', ['leave', 'move'])
    assert closed['maxProgressError'] < 0.02 and closed['keyframeMaxError'] < 0.0013, closed
    bounce = pair.js("""(function(){var L=window._wbLook,v=[];for(var i=0;i<=80;i++)v.push(L.bounceAt(i/100));
      var css=[].map.call(document.styleSheets,function(s){try{return [].map.call(s.cssRules,function(r){return r.cssText}).join('')}catch(e){return ''}}).join('');
      return {min:Math.min.apply(null,v),max:Math.max.apply(null,v),seconds:L.bounceSeconds,keyframes:(css.match(/@keyframes dk-bounce \\{/g)||[]).length}})()""")
    # The two springs added: up to 4.52 pt, back past rest by 0.91 pt (Python model below).
    def step(k, c, t):
        w = math.sqrt(k); z = c / (2 * w); wd = w * math.sqrt(1 - z * z)
        return 0 if t <= 0 else 1 - math.exp(-z * w * t) * (math.cos(wd * t) + z * w / wd * math.sin(wd * t))
    model = [(-3.5 * step(380, 14, t) if t < 0.16 else 3.5 * (step(340, 18, t - 0.16) - step(380, 14, t))) for t in [i / 100 for i in range(81)]]
    assert abs(bounce['min'] - min(model)) < 1e-6 and abs(bounce['max'] - max(model)) < 1e-6 and bounce['keyframes'] >= 1, bounce
    return {'added': added, 'closed': closed, 'bounce': bounce}


@scenario('tab-motion', web={'fugue.wt.tabStyle': 'left'}, page=tab_motion_page)
def tab_motion(d):
    """Left sidebar, two tabs; the page records the motion of a tab the app adds and closes."""
    d.op('tabStyle', value='left'); d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2 and w['tabStyle'] == 'left', 'two tabs, left')


def activity_swap_page(pair):
    """⌘. in the page with a sidebar: the list on screen fades out over 0.1 s, the Activity list
    fades in from 0.13 s over 0.14 s (ease out), and the selected row glides over 0.25 s (listSwap,
    activityGlide); then the app shows Activity too, for the captures."""
    load_palette(pair)
    pair.js(ANIM_HOOK)
    pair.js("(function(){document.dispatchEvent(new KeyboardEvent('keydown',{key:'.',metaKey:true,bubbles:true,cancelable:true}));return 1})()")
    wait_page(pair, "window._wbPal.activityShown()", what='activity list')
    anims = pair.js("""window.__wpAnims.filter(function(r){return r.el.matches('.lk-swap,#nav-panel,.lk-ghost.dk-act-row,.lk-ghost.nav-item');}).map(function(r){
      var t=r.anim.effect.getTiming();return {what:r.el.id||r.el.className,duration:t.duration,delay:t.delay,easing:t.easing};})""")
    by = {('glide' if 'lk-ghost' in a['what'] else a['what']): a for a in anims}
    assert by.get('lk-swap', {}).get('duration') == 100 and by['lk-swap']['easing'] == 'cubic-bezier(0, 0, 0.58, 1)', anims
    assert by.get('nav-panel', {}).get('duration') == 140 and by['nav-panel']['delay'] == 130, anims
    assert by.get('glide', {}).get('duration') == 250 and by['glide']['easing'] == 'cubic-bezier(0.25, 0.46, 0.45, 0.94)', anims
    time.sleep(0.5)
    pair.driver.op('toggle', value='activity')
    return {'animations': anims}


@scenario('activity-swap', web={'fugue.wt.tabStyle': 'left'}, page=activity_swap_page)
def activity_swap(d):
    """Left sidebar, two tabs reporting (the selected one working): Show Activity from the page."""
    d.op('tabStyle', value='left'); d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2 and w['tabStyle'] == 'left', 'two tabs, left')


def icons_page(pair):
    """The page's tab icons are the app's: the glyph ids the app picks for each pane, stacked in
    the app's order, drawn from /_assets/icon-*."""
    w = pair.driver.window()
    tab = next(t for t in w['tabs'] if t['id'] == w['selectedTab'])
    want = [p['programIcon'] for pid in tab['iconPanes'] for p in w['panes'] if p['id'] == pid]
    expr = """(function(){var t=window._wbPal.locate().tab;return JSON.stringify(t.icons.slice(0,3))})()"""
    got = wait_page(pair, f"(function(){{var v={expr};return v==={json.dumps(json.dumps(want, separators=(',', ':')))}?v:''}})()", timeout=10,
                    what=f'page icons {pair.js(expr)} != app {want}')
    tiles = pair.js("""[].map.call(document.querySelectorAll('#nav-panel .nav-row.current .nav-icon-tile'),function(i){return [i.getAttribute('src').split('/').pop(),i.complete&&i.naturalWidth>0]})""")
    assert len(tiles) == len(want) and all(ok for _, ok in tiles), tiles
    return {'app': want, 'page': json.loads(got), 'tiles': tiles}


@scenario('icons-stacked', web={'fugue.wt.tabStyle': 'left'}, page=icons_page)
def icons_stacked(d):
    """Left sidebar, one tab of two panes running Codex and Claude Code (`sleep` started through
    links named after them: both sides take the name it was started by): the program glyphs, stacked."""
    pair = CURRENT['pair']
    d.op('tabStyle', value='left'); d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')
    links = pair.state_dir / 'bin'
    links.mkdir(exist_ok=True)
    for name in ('codex', 'claude'):
        if not (links / name).exists(): (links / name).symlink_to('/bin/sleep')
    for pane, name in zip(d.window()['panes'], ('codex', 'claude')):
        server_call(pair, 'block.write', {'block_id': server_block(pane['id']), 'data': f'clear; echo "$ {name}"; {raw_input_command(links / name, 3600)}\r'})
    d.expect(lambda w: sorted(p['programIcon'] for p in w['panes']) == ['claude', 'codex'], 'the app shows both glyphs', timeout=15)


def icons_focus_page(pair):
    """One stack on both sides, whichever side was clicked last (the server's focus order): the
    tab's three icons in the app's order after the app's clicks; then a pane focused in the page
    goes first in the page's stack and in the app's; then a pane focused in the app goes first in
    both again."""
    checks = {'appFocus': icons_page(pair)}
    w = pair.driver.window()
    tab = next(t for t in w['tabs'] if t['id'] == w['selectedTab'])
    def app_icons(w):
        t = next(t for t in w['tabs'] if t['id'] == w['selectedTab'])
        return [p['programIcon'] for pid in t['iconPanes'] for p in w['panes'] if p['id'] == pid][:3]
    expr = "JSON.stringify(window._wbPal.locate().tab.icons.slice(0,3))"
    def both_lead(icon, what):
        got = wait_page(pair, f"(function(){{var v={expr};return JSON.parse(v)[0]==={json.dumps(icon)}?v:''}})()", timeout=8,
                        what=f'{what}: page stack {pair.js(expr)}')
        pair.driver.expect(lambda w: app_icons(w) == json.loads(got), f'{what}: the app stacks as the page {got}', timeout=8)
        return {'focused': icon, 'page': json.loads(got), 'app': app_icons(pair.driver.window())}
    last = tab['iconPanes'][-1].lower()
    icon = next(p['programIcon'] for p in w['panes'] if p['id'].lower() == last)
    pair.js("(function(){window._wbPal.focusPane(%s);return 1})()" % json.dumps(pair.page_pane(last)))
    checks['pageFocus'] = both_lead(icon, 'focused in the page')
    # Clicked in the app: a pane that is not first now (the second icon's).
    w = pair.driver.window()
    second = next(t for t in w['tabs'] if t['id'] == w['selectedTab'])['iconPanes'][1]
    if second.lower() == next(t for t in w['tabs'] if t['id'] == w['selectedTab'])['focused'].lower():
        second = next(t for t in w['tabs'] if t['id'] == w['selectedTab'])['iconPanes'][2]
    pair.driver.op('focus', pane=second)
    checks['appFocusAgain'] = both_lead(next(p['programIcon'] for p in w['panes'] if p['id'] == second), 'focused in the app')
    # Back to the scenario's order for the captures: the app's first pane, focused in the page.
    first = tab['iconPanes'][0].lower()
    pair.js("(function(){window._wbPal.focusPane(%s);return 1})()" % json.dumps(pair.page_pane(first)))
    checks['captureOrder'] = both_lead(next(p['programIcon'] for p in w['panes'] if p['id'].lower() == first), 'back to the first')
    time.sleep(0.4)
    return checks


@scenario('icons-focus-order', web={'fugue.wt.tabStyle': 'left'}, page=icons_focus_page)
def icons_focus_order(d):
    """Left sidebar, one tab of three panes (Codex and Claude Code as links to `sleep`, and `sleep`):
    focused in the app last-to-first, so the app stacks the icons by recent focus, not by place."""
    pair = CURRENT['pair']
    d.op('tabStyle', value='left'); d.op('split', axis='columns'); d.op('split', axis='rows')
    d.expect(lambda w: len(w['panes']) == 3, 'three panes')
    links = pair.state_dir / 'bin'
    links.mkdir(exist_ok=True)
    for name in ('codex', 'claude'):
        if not (links / name).exists(): (links / name).symlink_to('/bin/sleep')
    panes = selected_tab(d.window())['panes']
    for pane, name in zip(panes, ('codex', 'claude', 'sleep')):
        command = 'sleep 3600' if name == 'sleep' else raw_input_command(links / name, 3600)
        shown = 'sleep 3600' if name == 'sleep' else f'{name} 3600'
        server_call(pair, 'block.write', {'block_id': server_block(pane), 'data': f'clear; echo "$ {shown}"; {command}\r'})
    d.expect(lambda w: sorted(p['programIcon'] for p in w['panes']) == ['claude', 'codex', 'sleep'], 'the app shows the three glyphs', timeout=15)
    for pane in (panes[1], panes[2], panes[0]):
        d.op('focus', pane=pane)
        time.sleep(0.3)
    d.expect(lambda w: [p['programIcon'] for pid in selected_tab(w)['iconPanes'] for p in w['panes'] if p['id'] == pid] == ['codex', 'sleep', 'claude'],
             'the app stacks by recent focus', timeout=5)


def hold_lists(pair):
    """The ⌘N badges on each side: the app's (its state, `shortcutHint` per tab of the session) and
    the page's (the badges drawn, by tab), both as {tab: '⌘N'}."""
    app = {t['id'].lower(): f"⌘{t['shortcutHint']}" for t in pair.driver.window()['tabs'] if t.get('shortcutHint')}
    page = {x['tab'].lower(): x['hint'] for x in pair.js('window._wbHold?window._wbHold.list():[]')}
    return app, page


def hold_both(pair):
    """⌘ held on both sides: the app's window through the debug channel (`holdCommand`), the page
    with a real key held in the browser (agent-browser keydown, CDP)."""
    load_palette(pair)
    pair.driver.op('holdCommand', value='down')
    pair.ab('keydown', 'Meta')
    wait_page(pair, 'window._wbHold.shown()', what='page badges')
    pair.driver.expect(lambda w: w.get('shortcutHintsShown'), 'app badges', timeout=4)
    time.sleep(0.3)
    app, page = hold_lists(pair)
    assert app == page and app, (app, page)
    return {'app': app, 'page': page}


HOLD_KEY = """(function(type,key,code,m,s,a,c){var e=new KeyboardEvent(type,{key:key,code:code,metaKey:m,shiftKey:s,altKey:a,ctrlKey:c,bubbles:true,cancelable:true});
  (document.activeElement||document.body).dispatchEvent(e);return e.defaultPrevented})"""


def hold_page(pair):
    """Hold ⌘: the page's badges are the app's (same tabs, same numbers, ⌘9 on the last tab); they
    wait 0.16 s; another modifier, another key, a click, leaving the window take them away; ⌘2
    keeps them and shows the second tab."""
    checks = {'held': hold_both(pair)}
    pair.ab('keyup', 'Meta')
    pair.driver.op('holdCommand', value='up')
    wait_page(pair, '!window._wbHold.shown()', what='badges gone on keyup')
    # The delay, and what takes the badges away (synthetic keys: the page's listeners alone).
    key = lambda *a: pair.js(f"{HOLD_KEY}({','.join(json.dumps(x) for x in a)})")
    timing = pair.js("""new Promise(function(res){var k=%s;k('keydown','Meta','MetaLeft',true,false,false,false);var out={};
      setTimeout(function(){out.at80=window._wbHold.shown();},80);setTimeout(function(){out.at260=window._wbHold.shown();res(out);},260);})""" % HOLD_KEY)
    assert timing == {'at80': False, 'at260': True}, timing
    checks['delay'] = timing
    gone = {}
    key('keydown', 'Shift', 'ShiftLeft', True, True, False, False); gone['shift'] = pair.js('window._wbHold.shown()')
    key('keyup', 'Shift', 'ShiftLeft', True, False, False, False); time.sleep(0.3); gone['shiftReleased'] = pair.js('window._wbHold.shown()')
    key('keydown', 'x', 'KeyX', True, False, False, False); gone['otherKey'] = pair.js('window._wbHold.shown()')
    key('keydown', 'Meta', 'MetaLeft', True, False, False, False); time.sleep(0.3)
    pair.js("(function(){document.body.dispatchEvent(new MouseEvent('mousedown',{button:0,bubbles:true}));return 1})()"); gone['click'] = pair.js('window._wbHold.shown()')
    key('keydown', 'Meta', 'MetaLeft', True, False, False, False); time.sleep(0.3)
    pair.js("(function(){window.dispatchEvent(new Event('blur'));return 1})()"); gone['blur'] = pair.js('window._wbHold.shown()')
    assert gone == {'shift': False, 'shiftReleased': True, 'otherKey': False, 'click': False, 'blur': False}, gone
    checks['gone'] = gone
    # ⌘2 while held: the badges stay and the session's second tab shows (Go to Tab).
    key('keydown', 'Meta', 'MetaLeft', True, False, False, False); time.sleep(0.3)
    tabs = [t['id'].lower() for t in pair.driver.window()['tabs']]
    caught = key('keydown', '2', 'Digit2', True, False, False, False)
    wait_page(pair, f"window._wbPal.locate()&&window._wbPal.locate().tab.id==={json.dumps(tabs[1])}", what='⌘2 did not show the second tab')
    checks['cmd2'] = {'caught': caught, 'stillShown': pair.js('window._wbHold.shown()')}
    assert caught and checks['cmd2']['stillShown'], checks['cmd2']
    key('keydown', '9', 'Digit9', True, False, False, False)
    wait_page(pair, f"window._wbPal.locate()&&window._wbPal.locate().tab.id==={json.dumps(tabs[-1])}", what='⌘9 did not show the last tab')
    key('keyup', 'Meta', 'MetaLeft', False, False, False, False)
    # Back to the app's tab for the captures.
    pair.follow_desktop()
    return checks


def hold_again(pair):
    hold_both(pair)


@scenario('hold-command', web={'fugue.wt.tabStyle': 'above'}, page=hold_page)
def hold_command(d):
    """Tabs above, ten tabs, the first selected: ⌘ held shows ⌘1…⌘8 on the first eight and ⌘9 on
    the last."""
    for _ in range(9): d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 10, 'ten tabs')
    first = d.window()['tabs'][0]['id']
    d.op('selectTab', tab=first)
    d.expect(lambda w: w['selectedTab'] == first, 'first tab selected')


@scenario('hold-command-left', web={'fugue.wt.tabStyle': 'left'}, page=lambda pair: {'held': hold_both(pair)})
def hold_command_left(d):
    """Left sidebar, three tabs: ⌘ held shows the badges on the session's rows."""
    d.op('tabStyle', value='left'); d.op('newTab'); d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 3 and w['tabStyle'] == 'left', 'three tabs, left')


def fullscreen_page(pair):
    """Toggle Full Screen: ⌃⌘F (a real key, which also counts as the user's gesture) fills the screen
    and locks the keyboard where the browser has navigator.keyboard; the row then reads Exit Full
    Screen. While locked the browser's keys reach the page and do what the app's do: ⌘T a new tab,
    ⌃⇥ the next tab, ⌘1 the first, ⌘W closes the pane, ⌘L nothing. ⌃⌘F leaves and unlocks.
    (Headless Chromium hands the page every key whether locked or not: this checks the page's side,
    not which keys a real browser keeps.)"""
    load_palette(pair)
    out = {}
    # After the page's own capture listeners on window (same target: stopPropagation does not hide it).
    pair.js("""(function(){window.__wpKeys=[];window.addEventListener('keydown',function(e){window.__wpKeys.push([e.key,e.code,e.defaultPrevented]);},true);return 1})()""")
    state = "({fs:!!document.fullscreenElement,locked:!!(window._wbFullScreen&&window._wbFullScreen.locked),kb:!!(navigator.keyboard&&navigator.keyboard.lock)})"
    pair.js('(function(){window._wbPal.focusActivePaneTerm();return 1})()')
    pair.ab('press', 'Control+Meta+f')
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline and not pair.js(state)['fs']: time.sleep(0.1)
    time.sleep(0.4)
    out['entered'] = pair.js(state)
    assert out['entered']['fs'], out
    pal_open(pair); pal_type(pair, 'Full Screen')
    out['rowInFullScreen'] = pal_state(pair)['rows']
    assert 'Exit Full Screen' in out['rowInFullScreen'], out
    pair.js('(function(){window._wbPalette.close(false);return 1})()')
    pair.js('(function(){window._wbPal.focusActivePaneTerm();return 1})()')
    tabs = len(pair.driver.window()['tabs'])
    pair.ab('press', 'Meta+t')
    pair.driver.expect(lambda w: len(w['tabs']) == tabs + 1, '⌘T made a tab on both sides', timeout=8)
    wait_page(pair, f"window._wbPal.currentSession().tabs.length==={tabs + 1}", what='page tabs after ⌘T')
    page_tab = "(window._wbPal.locate()||{tab:{}}).tab.id"
    ids = [t['id'].lower() for t in pair.driver.window()['tabs']]
    pair.ab('press', 'Meta+1')
    wait_page(pair, f"{page_tab}==={json.dumps(ids[0])}", what='⌘1 did not show the first tab')
    pair.ab('press', 'Control+Tab')
    wait_page(pair, f"{page_tab}==={json.dumps(ids[1])}", what='⌃⇥ did not show the next tab')
    # The keypad's 1 with ⌘ (code Numpad1) is ⌘1 too, as in the app (it compares the typed
    # character); a real Chrome sends that code for keypad digits.
    pair.js("(function(){document.dispatchEvent(new KeyboardEvent('keydown',{key:'1',code:'Numpad1',metaKey:true,bubbles:true,cancelable:true}));return 1})()")
    wait_page(pair, f"{page_tab}==={json.dumps(ids[0])}", what='keypad ⌘1 did not show the first tab')
    pair.ab('press', 'Control+Tab')
    wait_page(pair, f"{page_tab}==={json.dumps(ids[1])}", what='⌃⇥ did not show the next tab again')
    pair.ab('press', 'Meta+l')
    out['cmdL'] = pair.js("window.__wpKeys.filter(function(k){return k[1]==='KeyL'}).map(function(k){return k[2]})")
    # ⌘W: Close, the focused pane (the last tab's only pane: the tab closes on both sides).
    pair.js('(function(){window._wbPal.focusActivePaneTerm();return 1})()')
    pair.ab('press', 'Meta+9')
    wait_page(pair, f"{page_tab}==={json.dumps(ids[-1])}", what='⌘9 did not show the last tab')
    pair.js('(function(){window._wbPal.focusActivePaneTerm();return 1})()')
    pair.ab('press', 'Meta+w')
    pair.driver.expect(lambda w: len(w['tabs']) == tabs, '⌘W closed the new tab on both sides', timeout=8)
    out['keys'] = pair.js('window.__wpKeys.map(function(k){return k[1]+(k[2]?"!":"")})')
    pair.ab('press', 'Control+Meta+f')
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline and pair.js(state)['fs']: time.sleep(0.1)
    out['left'] = pair.js(state)
    assert not out['left']['fs'] and not out['left']['locked'], out
    pal_open(pair); pal_type(pair, 'Full Screen')
    out['rowAfter'] = pal_state(pair)['rows']
    assert 'Enter Full Screen' in out['rowAfter'], out
    pair.js('(function(){window._wbPalette.close(false);return 1})()')
    pair.follow_desktop()
    return out


@scenario('fullscreen-keys', web={'fugue.wt.tabStyle': 'above'}, page=fullscreen_page)
def fullscreen_keys(d):
    """Tabs above, two tabs: full screen and the browser's keys in the page (headless Chromium)."""
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
    first = d.window()['tabs'][0]['id']
    d.op('selectTab', tab=first)
    d.expect(lambda w: w['selectedTab'] == first, 'first tab selected')


# A browser that lets the page notify (headless Chromium does not): notifications are recorded.
# With localStorage wp.delayPalette set, fugue-palette.js is added that many ms late, so a program's
# notification can arrive before it has run.
NOTIFY_FAKE = r"""(function(){
  var notes=window.__wpNotes=[];
  function N(title,o){notes.push({title:title,body:(o||{}).body||'',palette:!!window._wbPalette,at:performance.now()});this.close=function(){};}
  N.permission='granted';N.requestPermission=function(){return Promise.resolve('granted');};
  Object.defineProperty(window,'Notification',{configurable:true,value:N});
  var delay=+(localStorage.getItem('wp.delayPalette')||0);
  if(delay){var add=Node.prototype.appendChild;Node.prototype.appendChild=function(n){
    if(n&&n.tagName==='SCRIPT'&&/fugue-palette/.test(n.src||'')){var self=this;window.__wpPaletteHeld=performance.now();setTimeout(function(){add.call(self,n);},delay);return n;}
    return add.call(this,n);};}
})();
"""


def notify_page(pair):
    """Terminal Notifications on (the app's default) in a browser that may notify: the server marks
    the preferences `early: "notify"` and the page loads fugue-palette.js at once, not after its
    idle wait; and a notification that arrives before that file has run waits for it and is shown."""
    out = {'early': pair.js('window._wbPrefs.state().early')}
    assert out['early'] == 'notify', out
    started = pair.js("(function(){var e=performance.getEntriesByType('resource').filter(function(r){return /fugue-palette/.test(r.name)})[0];return e?Math.round(e.startTime):null})()")
    out['paletteRequestedAtMs'] = started
    assert started is not None and started < 1500, out
    # The file held back 2.5 s: a notification in the meantime is kept, then shown.
    pair.js("(function(){localStorage.setItem('wp.delayPalette','2500');return 1})()")
    pair.ab('reload'); pair.wait_settled()
    before = pair.js("({palette:!!window._wbPalette,ctl:typeof window._wbCtl,held:!!window.__wpPaletteHeld})")
    out['beforeNotify'] = before
    assert before == {'palette': False, 'ctl': 'undefined', 'held': True}, before
    pane = selected_tab(pair.driver.window())['focused'].lower()
    server_call(pair, 'block.write', {'block_id': server_block(pane), 'data': "printf '\\033]9;Early hello\\007'; clear\r"})
    wait_page(pair, "window.__wpNotes.some(function(n){return n.title==='Early hello'||n.body==='Early hello'})", timeout=10, what='the early notification was dropped')
    out['notes'] = pair.js('window.__wpNotes')
    pair.js("(function(){localStorage.removeItem('wp.delayPalette');return 1})()")
    return out


@scenario('notify-early', web={'fugue.wt.tabStyle': 'above'}, page=notify_page)
def notify_early(d):
    """Tabs above, one pane: a program's notification in the page's first seconds."""


def activity_counts(pair):
    """The app's Activity rows (its projection, `activityEntryCount`) and the page's (its Activity
    list, all groups), once the page has the app's settings."""
    app = pair.driver.window()['activityEntryCount']
    page = pair.js("(function(){window._wbLoadPalette&&window._wbLoadPalette(function(){});return window._wbPal.activityEntries('').reduce(function(n,g){return n+g.rows.length},0)})()")
    return app, page


def activity_settings_page(pair):
    """Activity's rows as the app's settings make them, counted on both sides after each change
    made in the app: each process (three rows), then Hide Each Process in Tabs (one row per tab),
    then a pane reporting idle itself (a fourth process row while Include Idle Processes is on),
    then Exclude Idle Processes. Then Enable Terminal Notifications from the page's palette."""
    steps = []
    def settle(name, want_app=None):
        deadline, got = time.monotonic() + 8, None
        while time.monotonic() < deadline:
            got = activity_counts(pair)
            if got[0] == got[1] and (want_app is None or got[0] == want_app): break
            time.sleep(0.3)
        steps.append({'step': name, 'app': got[0], 'page': got[1]})
        assert got[0] == got[1] and (want_app is None or got[0] == want_app), steps
    wait_page(pair, "!!window._wbActRows", timeout=10, what='palette asset')
    settle('each process', 3)
    pair.driver.op('toggle', value='lookSetting:showProcessesInActivity=false')
    settle('one row per tab', 2)
    pair.driver.op('toggle', value='lookSetting:showProcessesInActivity=true')
    settle('each process again', 3)
    idle = pair.idle_pane
    server_call(pair, 'block.write', {'block_id': server_block(idle), 'data': "printf '\\033]7501;state=idle:app=claude-code\\007'; clear\r"})
    settle('a pane reports idle', 4)
    pair.driver.op('toggle', value='lookSetting:includeIdleProcesses=false')
    settle('idle excluded', 3)
    pair.driver.op('toggle', value='lookSetting:includeIdleProcesses=true')
    settle('idle included', 4)
    # Terminal Notifications from the page's palette (the web layer), then back to the app's.
    pal_command(pair, 'Disable Terminal Notifications')
    pal_key(pair, 'Enter'); time.sleep(0.5)
    off = pair.js("window._wbPrefs.get('terminalNotifications')")
    pal_command(pair, 'Enable Terminal Notifications')
    pal_key(pair, 'Enter'); time.sleep(0.5)
    on = pair.js("window._wbPrefs.get('terminalNotifications')")
    assert off is False and on is True, (off, on)
    server_call(pair, 'webshell.set_prefs', {'changes': {'terminalNotifications': None}})
    return {'steps': steps, 'terminalNotifications': {'afterDisable': off, 'afterEnable': on}}


@scenario('activity-settings', web={'fugue.wt.tabStyle': 'left'}, page=activity_settings_page)
def activity_settings(d):
    """Left sidebar; a tab of two panes (one blocked, one working) and a tab of two panes (one
    working, one a shell that later reports idle itself), all through the server."""
    pair = CURRENT['pair']
    d.op('tabStyle', value='left'); d.op('split', axis='columns')
    d.op('newTab'); d.op('split', axis='columns')
    d.expect(lambda w: len(w['tabs']) == 2 and len(w['panes']) == 4, 'two tabs of two panes')
    first, second = d.window()['tabs']
    report_activity(pair, first['panes'][0].lower(), 'blocked', 'Approve running tests?')
    report_activity(pair, first['panes'][1].lower(), 'working', 'Running tests')
    report_activity(pair, second['panes'][0].lower(), 'working', 'Building')
    pair.idle_pane = second['panes'][1].lower()
    d.expect(lambda w: w['activityEntryCount'] == 3, 'three processes in Activity', timeout=8)


def app_names(pair):
    """What the app shows, from its state: each pane's title (its header and hover card row,
    `pane.displayTitle`), and each tab's (strip and sidebar row: the focused pane's title; no tab
    here has a name of its own)."""
    w = pair.driver.window()
    titles = {p['id'].lower(): p['title'] for p in w['panes']}
    tabs = [{'id': t['id'].lower(), 'title': titles[t['focused'].lower()], 'panes': [titles[p.lower()] for p in t['panes']]} for t in w['tabs']]
    return {'panes': titles, 'tabs': tabs, 'session': w['workspaceName']}


def names_check(pair, appearance):
    """The page's names against the app's, as lists: the workspace tree, the sidebar rows, the
    selected tab's pane headers, the hover card's title and pane rows, the tab strip (tabs above),
    the session switcher and Activity."""
    app = app_names(pair)
    want_tabs = [t['title'] for t in app['tabs']]
    tree = pair.js("""(function(){var t=window._wbPal.tree(),o=[];t.sessions.forEach(function(s){s.tabs.forEach(function(x){o.push([x.title,x.panes.map(function(p){return p.title})])})});return o})()""")
    assert tree == [[t['title'], t['panes']] for t in app['tabs']], (tree, app['tabs'])
    rows = pair.js("[].map.call(document.querySelectorAll('#nav-panel .nav-item .nav-title'),function(e){return e.textContent})")
    assert rows == want_tabs, (rows, want_tabs)
    sel = selected_tab(pair.driver.window())
    headers = pair.js("[].map.call(document.querySelectorAll('#pane-stage .pane-card .pane-hdr-title'),function(e){return e.textContent})")
    assert sorted(headers) == sorted(app['panes'][p.lower()] for p in sel['panes']), (headers, sel['panes'], app['panes'])
    # The hover card of the split tab (the sidebar row of the second tab).
    pair.js("(function(){var r=document.querySelectorAll('#nav-panel .nav-item .nav-row')[1];r.setAttribute('data-wp-hover','1');return 1})()")
    real_hover(pair, '#nav-panel .nav-row[data-wp-hover]', 1.1)
    hover = pair.js("(function(){var h=document.getElementById('dk-hover');return h?[h.querySelector('.hc-title').textContent,[].map.call(h.querySelectorAll('.hc-pt'),function(e){return e.textContent})]:null})()")
    pair.ab('mouse', 'move', '700', '400'); time.sleep(0.8)
    second = app['tabs'][1]
    assert hover == [second['title'], second['panes']], (hover, second)
    # The tab strip: the page's tabs above for a moment, then left again (as the app).
    pair.js("(function(){window._wbPrefs.set({tabStyle:'above'});return 1})()")
    wait_page(pair, "document.body.getAttribute('data-tab-style')==='above'&&document.querySelectorAll('.tab-strip .tab-cap .cap-title').length>=2", what='tab strip')
    strip = pair.js("[].map.call(document.querySelectorAll('.tab-strip .tab-cap .cap-title'),function(e){return e.textContent})")
    pair.js("(function(){window._wbPrefs.set({tabStyle:'left'});return 1})()")
    wait_page(pair, "document.body.getAttribute('data-tab-style')==='left'&&document.querySelectorAll('#nav-panel .nav-item .nav-title').length>=2", what='sidebar back')
    assert strip == want_tabs, (strip, want_tabs)
    # The session switcher (⌘K) and Activity (⌘.).
    doc_key = lambda key: pair.js("(function(){document.dispatchEvent(new KeyboardEvent('keydown',{key:%s,metaKey:true,bubbles:true,cancelable:true}));return 1})()" % json.dumps(key))
    pair.js("(function(){document.activeElement&&document.activeElement.blur&&document.activeElement.blur();return 1})()")
    doc_key('k'); wait_page(pair, "!!document.querySelector('.dk-card .dk-row .dk-name')", what='switcher')
    switcher = pair.js("[].map.call(document.querySelectorAll('.dk-card .dk-row'),function(r){var n=r.querySelector('.dk-name');return n?n.textContent:''}).filter(function(x){return x})")
    pair.js("(function(){document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}));return 1})()"); time.sleep(0.5)
    assert switcher[0] == app['session'], (switcher, app['session'])
    doc_key('.'); wait_page(pair, "!!document.querySelector('#nav-panel .dk-act-title')", what='activity')
    activity = pair.js("[].map.call(document.querySelectorAll('#nav-panel .dk-act-title'),function(e){return e.textContent})")
    doc_key('.'); time.sleep(0.6)
    claude = next(t for p, t in app['panes'].items() if p == pair.names_agent)
    assert activity == [claude], (activity, claude)
    result = {'app': app, 'tree': tree, 'sidebar': rows, 'headers': headers, 'hover': hover, 'strip': strip, 'switcher': switcher, 'activity': activity}
    pair.names_checks[appearance] = result
    return result


def names_page(pair):
    # The report keeps this dict: the dark check (names_again) adds to it.
    pair.names_checks = {}
    names_check(pair, 'light')
    return pair.names_checks


def names_again(pair):
    if pair.js('window._wbThemeState?window._wbThemeState().appearance:""') == 'd' and 'dark' not in pair.names_checks:
        names_check(pair, 'dark')


def pane_icons_check(pair, appearance):
    """Each pane header of the selected tab against the app's, as a list of [title, glyph]: the
    page's header glyph (the mask it tints) is the glyph the app draws in that header; every mask
    loads and is the app's glyph (Python through the luma filter, as the app tints its luminance)."""
    sel = selected_tab(pair.driver.window())
    panes = {p['id']: p for p in pair.driver.window()['panes']}
    want = sorted([panes[p]['title'], panes[p]['programIcon']] for p in sel['panes'])
    expr = r"""(function(){return JSON.stringify([].map.call(document.querySelectorAll('#pane-stage .pane-card .pane-header'),function(h){
        var g=h.querySelector('.pane-hdr-glyph'),m=g?(g.style.maskImage||g.style.webkitMaskImage):'',id=(/hdr-([a-z0-9_-]+)\.svg/.exec(m)||[])[1]||'';
        return [h.querySelector('.pane-hdr-title').textContent,id]}).sort())})()"""
    got = wait_page(pair, f"(function(){{var v={expr};return v==={json.dumps(json.dumps(want, separators=(',', ':')))}?v:''}})()", timeout=12,
                    what=f'page headers {pair.js(expr)} != app {want}')
    masks = pair.js(r"""Promise.all([].map.call(document.querySelectorAll('#pane-stage .pane-hdr-glyph'),function(g){
        var u=(/url\("?([^")]+)"?\)/.exec(g.style.maskImage||g.style.webkitMaskImage)||[])[1];
        return fetch(u).then(function(r){return r.text().then(function(t){return [u.split('/').pop(),r.status,/^<svg/.test(t)&&/data:image\//.test(t),/filter='url\(#l\)'/.test(t),g.getBoundingClientRect().width]})})}))""")
    assert all(status == 200 and ok and width == 14 for _, status, ok, _, width in masks), masks
    assert all(lum == name.startswith(('hdr-python', 'hdr-node')) for name, _, _, lum, _ in masks), masks
    return {'appearance': appearance, 'app': want, 'page': json.loads(got), 'masks': masks}


def pane_icons_page(pair):
    """Prefer generated titles on (the app's default): the shell's own title gives way to "bash" on
    both sides; then turned off in the app, the page shows the shell's title too; then on again."""
    checks = [pane_icons_check(pair, 'light')]
    pair.driver.op('toggle', value='lookSetting:preferGeneratedTitles=false')
    pair.driver.expect(lambda w: any(p['title'] == 'shell says hi' for p in w['panes']), "the app shows the shell's title", timeout=10)
    checks.append(pane_icons_check(pair, 'light, Prefer generated titles off'))
    pair.driver.op('toggle', value='lookSetting:preferGeneratedTitles=true')
    pair.driver.expect(lambda w: not any(p['title'] == 'shell says hi' for p in w['panes']), 'the app names the shell again', timeout=10)
    checks.append(pane_icons_check(pair, 'light'))
    pair.pane_icon_checks = checks
    return checks


def pane_icons_again(pair):
    if pair.js('window._wbThemeState?window._wbThemeState().appearance:""') == 'd':
        pair.pane_icon_checks.append(pane_icons_check(pair, 'dark'))


@scenario('pane-icons', web={'fugue.wt.tabStyle': 'left'}, page=pane_icons_page)
def pane_icons(d):
    """One tab of three panes: `python3`, a link to a copy of `sleep` named `fgsleeper` (a file the
    app does not know: it is named by argv[0], "Python"); `python3`, a link to `/bin/sleep` (a
    program the app knows: still "sleep"); and the shell (bash), which titled itself "shell says hi". Each
    header shows its program's glyph in the header's ink, as the app's; titles as the app's."""
    pair = CURRENT['pair']
    d.op('tabStyle', value='left'); d.op('split', axis='columns'); d.op('split', axis='rows')
    d.expect(lambda w: len(w['panes']) == 3, 'three panes')
    root = pair.state_dir / 'links'
    for sub in ('a', 'b'): (root / sub).mkdir(parents=True, exist_ok=True)
    if not (root / 'fgsleeper').exists():
        # A copy of a platform binary is killed at exec unless signed again (ad hoc).
        shutil.copy('/bin/sleep', root / 'fgsleeper')
        subprocess.run(['codesign', '-s', '-', '-f', str(root / 'fgsleeper')], check=True, capture_output=True)
    if not (root / 'a/python3').exists(): (root / 'a/python3').symlink_to(root / 'fgsleeper')
    if not (root / 'b/python3').exists(): (root / 'b/python3').symlink_to('/bin/sleep')
    a, b, shell = selected_tab(d.window())['panes']
    time.sleep(1.0)
    server_call(pair, 'block.write', {'block_id': server_block(a), 'data': f'clear; echo "$ python3"; {root / "a/python3"} 3600\r'})
    server_call(pair, 'block.write', {'block_id': server_block(b), 'data': f'clear; echo "$ python3"; {root / "b/python3"} 3600\r'})
    server_call(pair, 'block.write', {'block_id': server_block(shell), 'data': "clear; printf '\\033]0;shell says hi\\007'\r"})
    want = {a: ['Python', 'python'], b: ['sleep', 'sleep'], shell: ['bash', 'terminal']}
    deadline, seen = time.monotonic() + 20, None
    while time.monotonic() < deadline:
        seen = {p['id']: [p['title'], p['programIcon']] for p in d.window()['panes']}
        if seen == want: break
        time.sleep(0.3)
    assert seen == want, f'the app shows {seen}, not {want}; first pane: {pair.cli("capture", "-b", server_block(a))[-300:]!r}'


def swap_tabs_page(pair):
    """The page's tabs hold the panes the app's do, after the control API swapped panes of two tabs
    (`fugue swap`): the tree's pane lists and the selected tab's headers, as lists."""
    w = pair.driver.window()
    want = [[p.lower() for p in t['panes']] for t in w['tabs']]
    expr = """(function(){var t=window._wbPal.tree(),o=[];t.sessions.forEach(function(s){s.tabs.forEach(function(x){o.push(x.panes.map(function(p){return p.id.split('@')[0]}))})});return JSON.stringify(o)})()"""
    got = wait_page(pair, f"(function(){{var v={expr};return v==={json.dumps(json.dumps(want, separators=(',', ':')))}?v:''}})()", timeout=10,
                    what=f'page tabs {pair.js(expr)} != app {want}')
    return {'app': want, 'page': json.loads(got), 'swap': pair.swap_reply}


@scenario('swap-tabs', web={'fugue.wt.tabStyle': 'left'}, page=swap_tabs_page)
def swap_tabs(d):
    """Two tabs (a split, then one pane): the control API swaps the first tab's second pane with
    the second tab's pane. The app moves them; the server (and so the page) takes the same swap."""
    pair = CURRENT['pair']
    d.op('tabStyle', value='left'); d.op('split', axis='columns'); d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2 and len(w['panes']) == 3, 'two tabs, three panes')
    first, second = d.window()['tabs']
    a, b = first['panes'][1], second['panes'][0]
    pair.swap_reply = pair.cli('swap', a, b).strip()
    d.expect(lambda w: [t['panes'] for t in w['tabs']] == [[first['panes'][0], b], [a]], 'the app swapped them', timeout=10)


def close_last_page(pair):
    """Close Tab on the only tab of the only session, from the page's menu path (the server used to
    refuse it): the session ends on the server, the app closes its window (as when its own last
    tab closes), and the page shows its terminal closed with an empty sidebar. The permanent link
    then starts a new session; the app shows it when its Dock icon is clicked (debug `reopen`)."""
    sess = pair.driver.call({'op': 'state'})
    assert len(sess['windows']) == 1, sess
    tab = pair.js('window._wbPal.locate().tab.id')
    pair.js("""(function(){var x=new XMLHttpRequest();x.open('POST',location.pathname.replace(/\\/+$/,'')+'/nav',false);
        x.setRequestHeader('X-Fugue-Token',NAV);x.setRequestHeader('Content-Type','application/json');
        x.send(JSON.stringify({action:'closeTab',tab:%s,confirm:true}));window.__closeLast=JSON.parse(x.responseText);return 1})()""" % json.dumps(tab))
    answer = pair.js('window.__closeLast')
    assert answer.get('ok') and not answer.get('pane'), answer
    sessions = server_call(pair, 'session.list', {})['sessions']
    assert sessions == [], sessions
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline and pair.driver.call({'op': 'state'})['windows']: time.sleep(0.2)
    app_windows = len(pair.driver.call({'op': 'state'})['windows'])
    assert app_windows == 0, 'the app kept a window for the closed session'
    pair.js("(function(){window._wbPal&&window._wbPal.refresh&&window._wbPal.refresh();return 1})()")
    page = wait_page(pair, """(function(){var s=document.querySelector('.term-stop,.wt-stopped,#stopped');var t=window._wbPal.tree();
        var rows=document.querySelectorAll('#nav-panel .nav-item').length;return t&&t.sessions.length===0&&rows===0?{rows:rows,text:document.body.innerText.slice(0,4000)}:null})()""",
                     timeout=10, what='the page did not empty its sidebar')
    closed = 'Terminal window closed' in page['text'] or '终端窗口已关闭' in page['text']
    assert closed, page['text'][-600:]
    # The permanent link: a new session, on both sides.
    pair.ab('open', pair.url)
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline and not server_call(pair, 'session.list', {})['sessions']: time.sleep(0.2)
    pair.driver.call({'op': 'reopen'})
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline and not pair.driver.call({'op': 'state'})['windows']: time.sleep(0.3)
    windows = pair.driver.call({'op': 'state'})['windows']
    assert windows, 'the app did not show the new session'
    pair.driver.window_id = windows[0]['id']
    return {'answer': answer, 'serverSessions': sessions, 'appWindowsAfter': app_windows, 'pageClosedMessage': closed,
            'newSessionWindows': len(windows)}


@scenario('close-last', web={'fugue.wt.tabStyle': 'left'}, page=close_last_page)
def close_last(d):
    """One session, one tab: closed from the page."""
    d.op('tabStyle', value='left')


@scenario('names', web={'fugue.wt.tabStyle': 'left'}, page=names_page)
def names(d):
    """Left sidebar, two tabs: a plain program (`tail -f /dev/null`, which the app's catalogue
    calls "log"), then a split of a stub agent (`sleep` started through a link named claude: Claude
    Code, never a real agent) beside `sleep`. The page names each as the app does in every place (list
    checks in light and dark), not by its process name; the agent works, so Activity lists it."""
    pair = CURRENT['pair']
    d.op('tabStyle', value='left')
    links = pair.state_dir / 'bin'
    links.mkdir(exist_ok=True)
    if not (links / 'claude').exists(): (links / 'claude').symlink_to('/bin/sleep')
    first = d.window()['panes'][0]['id']
    d.op('newTab'); d.op('split', axis='columns')
    d.expect(lambda w: len(w['tabs']) == 2 and len(w['panes']) == 3, 'two tabs, three panes')
    # The agent in the new (focused) pane, so the tab is named after it too.
    plain, agent = selected_tab(d.window())['panes']
    time.sleep(1.0)
    server_call(pair, 'block.write', {'block_id': server_block(first), 'data': 'clear; echo "$ tail -f /dev/null"; tail -f /dev/null\r'})
    server_call(pair, 'block.write', {'block_id': server_block(agent), 'data': f'clear; echo "$ claude"; {raw_input_command(links / "claude", 3600)}\r'})
    server_call(pair, 'block.write', {'block_id': server_block(plain), 'data': 'clear; echo "$ sleep 3600"; sleep 3600\r'})
    want = {first: 'log', agent: 'Claude Code', plain: 'sleep'}
    deadline, seen = time.monotonic() + 20, None
    while time.monotonic() < deadline:
        seen = {p['id']: [p['title'], p['program']] for p in d.window()['panes']}
        if {k: v[0] for k, v in seen.items()} == want: break
        time.sleep(0.3)
    assert {k: v[0] for k, v in seen.items()} == want, f'the app names the programs {seen}, not {want}; first pane: {pair.cli("capture", "-b", server_block(first))[-400:]!r}'
    pair.names_agent = agent.lower()
    server_call(pair, 'block.report_activity', {'block_id': server_block(agent), 'source': 'app_server', 'provider': 'claude',
                                                'thread_id': 't-' + agent[:8], 'phase': 'working', 'message': 'Thinking',
                                                'lease_ms': 600000})
    time.sleep(0.8)


def server_lost_page(pair):
    """The scratch server stalls (SIGSTOP): after its idle ping goes unanswered the page shows the
    app's server-lost alert (presentServerUnavailable: title, text, Cancel / Try Again), and it
    goes once the server answers again (SIGCONT). The app's own alert is a modal NSAlert, outside
    the window capture, and Debug builds never show it."""
    pid = int(subprocess.run(['pgrep', '-f', f'fugue-server --state-dir {pair.state_dir}'], capture_output=True, text=True).stdout.split()[0])
    load_palette(pair)
    os.kill(pid, signal.SIGSTOP)
    try:
        started = time.monotonic()
        wait_page(pair, 'window._wbLook.lostShown()', timeout=30, what='server-lost alert')
        shown_s = round(time.monotonic() - started, 1)
        alert = pair.js("""(function(){var a=document.querySelector('#lk-lost');return {title:a.querySelector('h2').textContent,text:a.querySelector('p').textContent,
          buttons:[].map.call(a.querySelectorAll('button'),function(b){return b.textContent}),focused:document.activeElement&&document.activeElement.textContent}})()""")
        shot = pair.out / 'motion' / 'server-lost.png'
        shot.parent.mkdir(parents=True, exist_ok=True)
        pair.ab('screenshot', str(shot))
    finally:
        os.kill(pid, signal.SIGCONT)
    assert alert['title'] in ('Fugue Server is not running', 'Fugue Server 未运行') and len(alert['buttons']) == 2, alert
    started = time.monotonic()
    wait_page(pair, '!window._wbLook.lostShown()', timeout=20, what='alert cleared on reconnect')
    return {'alert': alert, 'shownAfterStallS': shown_s, 'clearedAfterResumeS': round(time.monotonic() - started, 1), 'frame': str(shot)}


@scenario('server-lost', web={'fugue.wt.tabStyle': 'above'}, page=server_lost_page)
def server_lost(d):
    """Tabs above, one tab: the page's server-lost alert while the server stalls (captured after
    it recovered, so both sides show the live window)."""


def page_split(pair):
    """Split Right from the focused pane's header in the page: the new pane enters, the old slides."""
    pair.js(ANIM_HOOK)
    pair.js("(function(){document.querySelector('.pane-card.focused .pane-act').click();return 1})()")
    checks = sample_motion(pair, 'split')
    pair.driver.expect(lambda w: len(w['panes']) == 2, 'the app shows the split', timeout=6)
    checks['noReload'] = bool(pair.js('window.__wpNoReload||0'))
    assert checks['kinds'] == ['enter', 'move'], checks['kinds']
    assert checks['maxProgressError'] < 0.05, checks['maxProgressError']
    return checks


def zoom_state(pair):
    return pair.js("(function(){var r=document.querySelector('.pane-root');return r&&r.classList.contains('zoomed')?1:0})()")


def page_zoom(pair):
    """Zoom Pane from the page's header: the pane springs to the whole stage, the other fades to
    90 %; the app shows the same pane zoomed."""
    pair.js(ANIM_HOOK)
    pair.js("""(function(){var b=[].filter.call(document.querySelectorAll('.pane-card.focused .pane-act'),function(x){return /^(Zoom|放大)/.test(x.getAttribute('aria-label')||'')})[0];b.click();return 1})()""")
    checks = sample_motion(pair, 'zoom-web')
    pair.driver.expect(lambda w: w['zoomed'] != '', 'the app shows the zoom', timeout=6)
    checks['noReload'] = bool(pair.js('window.__wpNoReload||0'))
    assert checks['kinds'] == ['leave', 'move'], checks['kinds']
    assert checks['maxProgressError'] < 0.05, checks['maxProgressError']
    return checks


def page_zoom_from_desktop(pair):
    """Zoom Pane in the app: the open page zooms the same pane, with the same motion."""
    pair.js(ANIM_HOOK)
    started = time.monotonic()
    pair.driver.op('zoom')
    wait_page(pair, "(function(){var r=document.querySelector('.pane-root');return r&&r.classList.contains('zoomed')?1:0})()", what='the page did not zoom')
    shown = round(1000 * (time.monotonic() - started))
    checks = sample_motion(pair, 'zoom-desktop')
    checks.update(shownAfterMs=shown, noReload=bool(pair.js('window.__wpNoReload||0')))
    assert checks['kinds'] == ['leave', 'move'], checks['kinds']
    return checks


def page_divider(pair):
    """Drag the divider 200 px left in the page: the app's panes take the same ratio."""
    pair.js("(function(){window.__wpNoReload=1;return 1})()")
    widths = pair.js("""(function(){var d=document.querySelector('.pane-root .split-divider'),b=d.getBoundingClientRect(),x=b.left+b.width/2,y=b.top+b.height/2;
      function pe(t,x){d.dispatchEvent(new PointerEvent(t,{bubbles:true,clientX:x,clientY:y,pointerId:1,button:0,buttons:1}));}
      pe('pointerdown',x);pe('pointermove',x-100);pe('pointermove',x-200);pe('pointerup',x-200);
      var c=[].map.call(document.querySelectorAll('.pane-root .pane-card'),function(c){return c.getBoundingClientRect().width});return c})()""")
    web_ratio = widths[0] / (widths[0] + widths[1])
    def desktop_ratio(w):
        tab = selected_tab(w)
        frames = [p['actual'] for p in w['panes'] if p['id'] in tab['panes'] and p.get('actual')]
        frames.sort(key=lambda f: f['x'])
        return frames[0]['width'] / (frames[0]['width'] + frames[1]['width']) if len(frames) == 2 else None
    pair.driver.expect(lambda w: desktop_ratio(w) and abs(desktop_ratio(w) - web_ratio) < 0.01, 'the app takes the ratio', timeout=6)
    return {'webRatio': round(web_ratio, 4), 'desktopRatio': round(desktop_ratio(pair.driver.window()), 4),
            'noReload': bool(pair.js('window.__wpNoReload||0'))}


def page_tab_switch(pair):
    """Click the second tab in the page's strip: shown in the same page, at once."""
    pair.js("(function(){window.__wpNoReload=1;return 1})()")
    tabs = pair.driver.window()['tabs']
    want = tabs[1]['focused'].lower()
    took = pair.js(f"""(function(){{var c=document.querySelectorAll('.tab-strip .tab-cap');var t=performance.now();c[1].click();
      return new Promise(function(res){{var f=function(){{var s=window._wbPrimarySession,l=s&&s.term.buffer.active.getLine(0);
        if(location.pathname.indexOf({json.dumps(want)})>=0&&l&&l.translateToString(true).length){{res(performance.now()-t);return;}}requestAnimationFrame(f);}};f();}});}})()""")
    checks = {'switchMs': round(took, 1), 'noReload': bool(pair.js('window.__wpNoReload||0')),
              'selectedInStrip': pair.js("document.querySelectorAll('.tab-strip .tab-cap')[1].classList.contains('sel')")}
    assert checks['noReload'] and checks['selectedInStrip'], checks
    # The app selects the same tab, for the captures.
    pair.driver.op('selectTab', tab=tabs[1]['id'])
    pair.driver.expect(lambda w: w['selectedTab'] == tabs[1]['id'], 'second tab selected')
    return checks


def page_theme_follow(pair):
    """The app goes dark and back: the open page follows each time, without a reload."""
    pair.set_appearance('dark')
    pair.set_appearance('light')
    follows = pair.theme_follows[-2:]
    assert all(f['ms'] is not None and not f['reloaded'] for f in follows), follows
    return {'follows': follows}


@scenario('split-animation', web={'fugue.wt.tabStyle': 'above'}, page=page_split)
def split_animation(d):
    """One pane; the page splits it right: motion frames, then both sides with two panes."""


@scenario('zoom-from-web', web={'fugue.wt.tabStyle': 'above'}, page=page_zoom)
def zoom_from_web(d):
    """Two panes; the page zooms the focused one: motion frames, the app zoomed too."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


@scenario('zoom-from-desktop', web={'fugue.wt.tabStyle': 'above'}, page=page_zoom_from_desktop)
def zoom_from_desktop(d):
    """Two panes; the app zooms the focused one: the open page zooms it too, with the motion."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


@scenario('divider-drag', web={'fugue.wt.tabStyle': 'above'}, page=page_divider)
def divider_drag(d):
    """Two panes; the page drags the divider 200 px left: the app follows."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


@scenario('tab-switch', web={'fugue.wt.tabStyle': 'above'}, page=page_tab_switch)
def tab_switch(d):
    """Three tabs; the page shows the second one without loading a page."""
    tabs_three(d)


# The page's terminal for the focused pane: its PTY grid, whether it is pinned, and what it sent and
# was told since `GRID_SPY` was installed (resizes, takes, grid_owner/grid_pin).
GRID_SPY = """(function(){var s=window._wbPrimarySession;if(!s||!s.ws)return 0;if(s.__wpSpy)return 1;s.__wpSpy={sent:{},told:{}};
  var send=s.ws.send.bind(s.ws);s.ws.send=function(d){try{var t=JSON.parse(d).type;s.__wpSpy.sent[t]=(s.__wpSpy.sent[t]||0)+1;}catch(e){}return send(d);};
  var ctl=s._handleControlMessage.bind(s);s._handleControlMessage=function(c){s.__wpSpy.told[c.type]=(s.__wpSpy.told[c.type]||0)+1;return ctl(c);};return 1})()"""
GRID_STATE = """(function(){var s=window._wbPrimarySession;return {pane:location.pathname.split('/').pop(),cols:s.term.cols,rows:s.term.rows,
  pinned:!!s.fixedSize,spy:s.__wpSpy||null,focus:document.hasFocus()}})()"""


def grid_of(pair, pane):
    """`pane`'s PTY grid on the scratch server, and the app's grid and owner for it."""
    raw = 'block:' + pane.split(':')[-1].upper()
    pty = socket_rpc(pair.state_dir / 'server.sock', 'block.inspect', {'block_id': raw})
    app = next(p for p in pair.driver.window()['panes'] if p['id'].split(':')[-1].lower() == pane.split(':')[-1].lower())
    return {'pty': [pty['cols'], pty['rows']], 'app': app['grid'], 'appOwner': app['gridOwner']}


def grid_steady(pair, pane, seconds=3.0):
    """Samples the PTY, the app and the page for `seconds`: every sample the same (no flapping),
    and the page sent no resize meanwhile."""
    pair.js("(function(){var s=window._wbPrimarySession;if(s.__wpSpy)s.__wpSpy={sent:{},told:{}};return 1})()")
    samples, deadline = [], time.monotonic() + seconds
    while time.monotonic() < deadline:
        page = pair.js(GRID_STATE)
        samples.append({**grid_of(pair, pane), 'page': [page['cols'], page['rows']], 'pinned': page['pinned']})
        time.sleep(0.25)
    spy = pair.js(GRID_STATE)['spy']
    distinct = {json.dumps(x, sort_keys=True) for x in samples}
    assert len(distinct) == 1, f'the grid moved while nobody used either side: {samples}'
    told = {k: v for k, v in spy['told'].items() if k.startswith('grid')}
    assert not spy['sent'].get('resize') and not spy['sent'].get('grid_take') and not told, f'messages while idle: {spy}'
    return {'samples': len(samples), 'state': samples[-1]}


def page_grid_take(pair):
    """The app (900x560) shows and sizes tab B; the page (on tab A) switches to B: the PTY takes the
    page's size and the page holds the grid. The app's window becoming key takes it back; a click
    on the page's pane, then the browser window coming back to the front, give it to the page
    again. Nothing moves while neither side is used."""
    d = pair.driver
    tabs = d.window()['tabs']
    b_tab, b = tabs[1]['id'], tabs[1]['focused'].split(':')[-1].lower()
    d.op('selectTab', tab=b_tab)
    d.expect(lambda w: w['selectedTab'] == b_tab, 'the app shows tab B')
    deadline = time.monotonic() + 6
    while (g := grid_of(pair, b))['pty'] != g['app'] or g['appOwner'] != 'desktop':
        assert time.monotonic() < deadline, f'the app did not size tab B: {g}'
        time.sleep(0.1)
    app_grid = g['app']
    assert pair.js('location.pathname').rstrip('/').split('/')[-1] != b, 'the page already shows tab B'
    checks = {'appGrid': app_grid}

    def page_owns(what):
        deadline = time.monotonic() + 8
        while True:
            page, g = pair.js(GRID_STATE), grid_of(pair, b)
            if page['pane'] == b and not page['pinned'] and g['pty'] == [page['cols'], page['rows']] and g['appOwner'] == 'server': break
            assert time.monotonic() < deadline, f'{what}: the page did not take the grid: {page} {g}'
            time.sleep(0.1)
        assert page['cols'] > app_grid[0], f'{what}: the page is not wider than the app: {page} {app_grid}'
        return [page['cols'], page['rows']]

    def app_owns(what):
        d.op('claimSizes')
        deadline = time.monotonic() + 8
        while True:
            page, g = pair.js(GRID_STATE), grid_of(pair, b)
            if g['pty'] == app_grid and g['appOwner'] == 'desktop' and page['pinned'] and [page['cols'], page['rows']] == app_grid: break
            assert time.monotonic() < deadline, f'{what}: the app did not take the grid back: {page} {g}'
            time.sleep(0.1)

    # 1. The page's user picks tab B in its strip.
    pair.js("(function(){window.__wpNoReload=1;document.querySelectorAll('.tab-strip .tab-cap')[1].click();return 1})()")
    wait_page(pair, GRID_SPY, what='tab B open in the page')
    checks['pageGrid'] = page_owns('tab picked')
    checks['afterTake'] = grid_steady(pair, b)
    # 2. The app's window becomes key: it takes the size back.
    app_owns('window made key')
    checks['afterAppKey'] = grid_steady(pair, b)
    # 3. A click on the page's pane takes it again; the app takes it back once more.
    pair.js("(function(){var c=document.querySelector('.pane-card.focused');c.dispatchEvent(new PointerEvent('pointerdown',{bubbles:true,pointerId:1,button:0,buttons:1}));c.dispatchEvent(new PointerEvent('pointerup',{bubbles:true,pointerId:1,button:0}));return 1})()")
    page_owns('pane clicked')
    app_owns('window made key again')
    # 4. The browser window back in front (a focus event while the document has the focus).
    if pair.js(GRID_STATE)['focus']:
        pair.js("(function(){window.dispatchEvent(new Event('focus'));return 1})()")
        page_owns('window focused')
        checks['windowFocus'] = 'took'
        app_owns('window made key, last')
    else:
        checks['windowFocus'] = 'not checked: the headless page has no focus'
    checks['noReload'] = bool(pair.js('window.__wpNoReload||0'))
    assert checks['noReload'], checks
    # Back to 1280x800 for the captures (the app's resize sizes tab B; the page follows it).
    d.op('resize', width=WIDTH, height=HEIGHT)
    time.sleep(0.8)
    return checks


@scenario('grid-take', web={'fugue.wt.tabStyle': 'above'}, page=page_grid_take)
def grid_take(d):
    """Two tabs in a 900x560 app window, the first shown (the page opens on it)."""
    d.op('resize', width=900, height=560)
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
    first = d.window()['tabs'][0]['id']
    d.op('selectTab', tab=first)
    d.expect(lambda w: w['selectedTab'] == first, 'first tab selected')


# A program that redraws itself whole on SIGWINCH as Ink apps do (Cursor's agent, Claude Code):
# it clears the screen and its scrollback (ED2 ED3) and writes its history again, then its input
# box and a footer, the last line, where the cursor stays.
GRID_BOTTOM_STUB = r"""import os, signal, sys, time, shutil
def put(s):
    b = s.encode()
    while b:
        b = b[os.write(1, b):]
def draw(*_):
    cols, rows = shutil.get_terminal_size((80, 24))
    hist = ''.join('ink history line %d of the conversation\r\n' % i for i in range(1, 301))
    put('\x1b[2J\x1b[3J\x1b[H' + hist + '\x1b[1m> prompt box %dx%d\x1b[0m\r\n  footer line' % (cols, rows))
signal.signal(signal.SIGWINCH, draw)
draw()
while True:
    time.sleep(3600)
"""


def app_pane(pair, pane):
    """The app's state for `pane`, with the text its view shows."""
    return next(p for p in pair.driver.window()['panes'] if p['id'].lower() == pane.lower())


def at_end(p):
    s = p.get('scrollbar') or {}
    return s.get('offset', 0) + s.get('visible', 0) >= s.get('total', 0)


def page_grid_bottom(pair):
    """The app (900x560) shows a terminal the page (1280x800, a larger grid) takes: the app keeps
    showing the end of it (the program's input box and last line), not its top cut off at the
    pane's bottom edge. The app takes the grid back: still at the end. A view the user left
    scrolled back keeps its line through both. Ink-style program and a shell with 2,000 lines."""
    d = pair.driver
    stub = pair.state_dir / 'grid_bottom_stub.py'
    stub.write_text(GRID_BOTTOM_STUB)
    tabs = d.window()['tabs']
    ink, zsh = tabs[0]['focused'], tabs[1]['focused']
    checks, bad = {}, []
    shots = pair.out / 'grid-bottom'
    shots.mkdir(parents=True, exist_ok=True)

    def shot(name):
        result = d.call({'op': 'screenshot', 'window': d.window_id})
        path = shots / f'{name}.png'
        time.sleep(0.25)
        if subprocess.run(['screencapture', '-x', '-o', '-l', str(result['windowNumber']), str(path)], capture_output=True).returncode != 0 or not path.exists():
            shutil.copy(result['path'], path)
        return str(path)

    def wait_for(what, predicate, timeout=10):
        deadline, last = time.monotonic() + timeout, None
        while time.monotonic() < deadline:
            try:
                last = predicate()
                if last: return last
            except (KeyError, StopIteration, TypeError): pass
            time.sleep(0.15)
        raise AssertionError(f'{what}: {last}')

    def show(tab, pane):
        d.op('selectTab', tab=tab)
        d.expect(lambda w: w['selectedTab'] == tab, 'tab shown')
        pair.follow_desktop()
        wait_for('the page shows the pane', lambda: pair.js('location.pathname').rstrip('/').split('/')[-1].lower() == pane.lower())
        app_grid = wait_for('the app sized the pane', lambda: (g := grid_of(pair, pane))['pty'] == g['app'] and g['appOwner'] == 'desktop' and g['app'])
        return app_grid

    def page_takes(pane):
        pair.js('(function(){window._wbPrimarySession.takeGrid();return 1})()')
        def owned():
            page, g = pair.js(GRID_STATE), grid_of(pair, pane)
            return g['appOwner'] == 'server' and not page['pinned'] and g['pty'] == [page['cols'], page['rows']] and g['pty']
        return wait_for('the page took the grid', owned)

    def app_takes(pane, app_grid):
        d.op('claimSizes')
        wait_for('the app took the grid back', lambda: (g := grid_of(pair, pane))['pty'] == app_grid and g['appOwner'] == 'desktop')

    def record(tag, pane, want_end=True, line=None, must=()):
        p = app_pane(pair, pane)
        shown = p.get('shownText', '')
        rows = [r.strip() for r in shown.split('\n')]
        entry = {'grid': p['grid'], 'owner': p['gridOwner'], 'viewRows': p.get('viewRows'), 'firstShownRow': p.get('firstShownRow'),
                 'scrollbar': p.get('scrollbar'), 'lastShown': [r for r in rows if r][-2:], 'firstShown': rows[:1]}
        checks[tag] = entry
        print(f'  grid-bottom {tag}: {json.dumps(entry)}', flush=True)
        if want_end and not at_end(p): bad.append([tag, 'the view left the end of the output', entry])
        for text in must:
            if not any(text in r for r in rows): bad.append([tag, f'{text!r} not shown', entry])
        if line is not None and line not in rows: bad.append([tag, f'lost its line {line!r}', entry])
        return entry

    # 1. Ink-style program: at the end in the app; the page takes the grid; the app takes it back.
    app_grid = show(tabs[0]['id'], ink)
    pair.cli('send', '-b', ink.upper(), '--enter', f'python3 {stub}')
    wait_for('the program drew', lambda: f'prompt box {app_grid[0]}x{app_grid[1]}' in app_pane(pair, ink).get('shownText', ''))
    record('ink before', ink, must=['footer line'])
    page_grid = page_takes(ink)
    wait_for('the program redrew for the page', lambda: f'prompt box {page_grid[0]}x{page_grid[1]}' in app_pane(pair, ink).get('viewport', ''))
    time.sleep(0.5)
    entry = record('ink pinned', ink, must=['footer line', f'prompt box {page_grid[0]}x{page_grid[1]}'])
    checks['pageGrid'], checks['appGrid'] = page_grid, app_grid
    assert page_grid[1] > entry['viewRows'], f'the page grid is not taller than the app view: {page_grid} {entry}'
    checks['shots'] = {'pinned': shot('ink-pinned')}
    app_takes(ink, app_grid)
    wait_for('the program redrew for the app', lambda: f'prompt box {app_grid[0]}x{app_grid[1]}' in app_pane(pair, ink).get('shownText', ''))
    time.sleep(0.5)
    record('ink back', ink, must=['footer line', f'prompt box {app_grid[0]}x{app_grid[1]}'])
    checks['shots']['back'] = shot('ink-back')
    # Again, and the app's user scrolls (toward the end) on its pane: that takes the grid back too.
    page_takes(ink)
    wait_for('the program redrew for the page', lambda: f'prompt box {page_grid[0]}x{page_grid[1]}' in app_pane(pair, ink).get('viewport', ''))
    # A trackpad scroll event delivered to the pane's view (the op's "sidebar" kind is a plain
    # scroll; this window has no sidebar, so it reaches the terminal).
    for phase in ('began', 'changed', 'ended'):
        d.op('gesture', pane=ink, action='sidebar', value=phase, x=0, y=-24)
    wait_for('a scroll took the grid back', lambda: (g := grid_of(pair, ink))['pty'] == app_grid and g['appOwner'] == 'desktop')
    wait_for('the program redrew for the app', lambda: f'prompt box {app_grid[0]}x{app_grid[1]}' in app_pane(pair, ink).get('shownText', ''))
    time.sleep(0.5)
    record('ink back by scroll', ink, must=['footer line', f'prompt box {app_grid[0]}x{app_grid[1]}'])

    # 2. The shell with 2,000 lines, at the end; then scrolled back 300 lines.
    app_grid = show(tabs[1]['id'], zsh)
    pair.cli('send', '-b', zsh.upper(), '--enter', "for i in {1..2000}; do echo \"shell history line $i\"; done; echo done-marker")
    wait_for('the lines were written', lambda: 'done-marker' in app_pane(pair, zsh).get('shownText', ''), timeout=20)
    time.sleep(0.5)
    record('shell before', zsh, must=['done-marker'])
    page_takes(zsh)
    time.sleep(1.0)
    record('shell pinned', zsh, must=['done-marker'])
    checks['shots']['shellPinned'] = shot('shell-pinned')
    app_takes(zsh, app_grid)
    time.sleep(1.0)
    record('shell back', zsh, must=['done-marker'])
    d.op('scrollHistory', value='-300')
    time.sleep(0.3)
    line = next(r.strip() for r in app_pane(pair, zsh)['shownText'].split('\n')[5:] if r.strip())
    record('shell scrolled back', zsh, want_end=False, line=line)
    page_takes(zsh)
    time.sleep(1.0)
    record('shell scrolled back pinned', zsh, want_end=False, line=line)
    checks['shots']['shellBackPinned'] = shot('shell-back-pinned')
    app_takes(zsh, app_grid)
    time.sleep(1.0)
    record('shell scrolled back, back', zsh, want_end=False, line=line)
    # Prompts back for the captures (they wait for one in each pane).
    d.op('scrollHistory', value='3000')
    pair.cli('send', '-b', ink.upper(), '\x03')
    for pane in (ink, zsh):
        pair.cli('send', '-b', pane.upper(), '--enter', "PS1='$ '; clear")
    checks['bad'] = bad
    assert not bad, bad
    return checks


@scenario('grid-bottom', web={'fugue.wt.tabStyle': 'above'}, page=page_grid_bottom)
def grid_bottom(d):
    """Two tabs in a 900x560 app window, the first shown (the page opens on it)."""
    d.op('resize', width=900, height=560)
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
    first = d.window()['tabs'][0]['id']
    d.op('selectTab', tab=first)
    d.expect(lambda w: w['selectedTab'] == first, 'first tab selected')


@scenario('theme-follow', web={'fugue.wt.tabStyle': 'above'}, page=page_theme_follow)
def theme_follow(d):
    """One pane; the app goes dark and light again while the page is open."""


# Phase 2b: the switcher, the find bar, context menus, drag and drop, the hover card and
# tooltips, Activity. What only the page can show (a native NSMenu, the tab hover card and an
# NSPopover are windows of their own, outside the app window's capture; a passive app cannot be
# dragged in) is captured on the page side and checked against the app's item lists; what both
# can show (the ⌘K card with a sidebar, the find bar, the sidebar's activity mode) is captured on
# both sides. Mid-drag frames go to motion/.

def server_call(pair, method, args):
    """A fugue-server RPC through the scratch server's control socket (newline JSON `call`)."""
    import socket as _socket
    with _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM) as s:
        s.settimeout(5)
        s.connect(str(pair.state_dir / 'control.sock'))
        s.sendall((json.dumps({'op': 'call', 'method': method, 'args': args}) + '\n').encode())
        data = b''
        while not data.endswith(b'\n'):
            chunk = s.recv(65536)
            if not chunk: break
            data += chunk
    reply = json.loads(data or b'{}')
    if reply.get('error'): raise RuntimeError(f"{method}: {reply['error']}")
    return reply.get('result')


def socket_rpc(path, method, params):
    """One RPC to a scratch fugue-server's framed socket (the remote host's in the hosts scenarios)."""
    import socket as _socket, struct
    with _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM) as s:
        s.settimeout(10)
        s.connect(str(path))
        body = json.dumps({'id': 'wp', 'method': method, 'params': params}).encode()
        s.sendall(struct.pack('<BBHII', 1, 1, 0, 0, len(body)) + body)
        def read(n):
            data = b''
            while len(data) < n:
                chunk = s.recv(n - len(data))
                if not chunk: raise RuntimeError(f'{method}: the server closed the socket')
                data += chunk
            return data
        while True:
            head = read(12)
            payload = read(struct.unpack('<I', head[8:12])[0])
            if head[1] == 0x81:
                reply = json.loads(payload)
                if reply.get('id') != 'wp': continue
                if not reply.get('ok'): raise RuntimeError(f"{method}: {reply.get('error')}")
                return reply.get('result')


def page_key(pair, key, meta=False, shift=False, alt=False, ctrl=False, code=None):
    """A key as the page's capture listeners see it (dispatched at the focused element)."""
    opts = json.dumps({'key': key, 'code': code or '', 'metaKey': meta, 'shiftKey': shift, 'altKey': alt, 'ctrlKey': ctrl,
                       'bubbles': True, 'cancelable': True})
    return pair.js(f"(function(){{var t=document.activeElement||document.body;t.dispatchEvent(new KeyboardEvent('keydown',{opts}));return 1}})()")


def timed_open(pair, action, ready):
    """Milliseconds from an action in the page to the first frame that shows what it opens."""
    return pair.js(f"""(function(){{var t=performance.now();{action};
      return new Promise(function(res){{var f=function(){{if({ready})requestAnimationFrame(function(){{res(+(performance.now()-t).toFixed(1));}});else requestAnimationFrame(f);}};f();}});}})()""")


def menu_labels(pair):
    return pair.js("""[].map.call(document.querySelectorAll('.mk-menu'),function(m){return [].map.call(m.children,function(c){
      return c.classList.contains('mk-sep')?'-':(c.querySelector('.mk-label').textContent+(c.classList.contains('disabled')?' [off]':'')+(c.classList.contains('checked')?' [x]':''));});})""")


def menu_icons(pair):
    """Each open menu's symbols, item by item (None: no symbol), from the page's lazy asset; the
    app's are WorkspaceContextMenu's SF Symbols (names in the scenarios' expectations)."""
    time.sleep(0.05)
    return pair.js("""[].map.call(document.querySelectorAll('.mk-menu'),function(m){return [].map.call(m.querySelectorAll('.mk-item'),function(c){
      var s=c.querySelector('svg.mk-ic');return s?s.getAttribute('data-icon'):null;});})""")


def context_at(pair, selector, dx=0.5, dy=0.5):
    """A right-click at a point of `selector`'s box (as fractions), timed to the menu's frame."""
    return timed_open(pair, f"""var n=document.querySelector({json.dumps(selector)}),r=n.getBoundingClientRect();
      n.dispatchEvent(new MouseEvent('contextmenu',{{bubbles:true,cancelable:true,clientX:r.left+r.width*{dx},clientY:r.top+r.height*{dy}}}))""",
                      "document.querySelector('.mk-menu')")


def open_submenu(pair, label):
    pair.js(f"""(function(){{var it=[].filter.call(document.querySelectorAll('.mk-menu .mk-item'),function(x){{return x.querySelector('.mk-label').textContent==={json.dumps(label)}}})[0];
      it.dispatchEvent(new MouseEvent('mouseenter'));return 1}})()""")


def server_block(pane):
    return 'block:' + pane.upper()


def tab_menu_page(pair):
    """Right-click the second tab of the strip: the app's tab menu (Move Tab to ▸ open)."""
    wait_page(pair, "!!(window._wbPalette||(window._wbLoadPalette(),false))", timeout=8)  # menu symbols are in the lazy asset
    ms = context_at(pair, '.tab-strip .tab-cap:nth-child(2)')
    open_submenu(pair, 'Move Tab to')
    labels = menu_labels(pair)
    want = ['Rename Tab…', 'Mute Tab', 'Copy Web Shell Link', '-', 'Move Tab Left', 'Move Tab Right', 'Move Tab to', '-', 'Close Tab']
    assert [l.replace(' [off]', '') for l in labels[0]] == want, labels
    # Close Tab is always enabled, as in the app (the server refuses the last tab).
    assert 'Close Tab' in labels[0], labels
    # speaker.slash, link, arrow.left.square, arrow.right.square; Move Tab to ▸ New Session: rectangle.stack.badge.plus.
    icons = menu_icons(pair)
    assert icons[0] == [None, 'mute', 'link', 'left', 'right', None, None], icons
    assert icons[1][-1] == 'stack', icons
    return {'openMs': ms, 'items': labels, 'icons': icons}


def tab_menu_again(pair):
    if not pair.js("document.querySelectorAll('.mk-menu').length"):
        context_at(pair, '.tab-strip .tab-cap:nth-child(2)'); open_submenu(pair, 'Move Tab to')


@scenario('menu-tab', web={'fugue.wt.tabStyle': 'above'}, page=tab_menu_page)
def menu_tab(d):
    """Three tabs; the page's tab menu on the second (the app's NSMenu is outside its window capture)."""
    tabs_three(d)


def sidebar_menu_page(pair):
    """Right-click the sidebar's empty space: New Tab … Customize View ▸ (Tab Style ▸ open)."""
    wait_page(pair, "!!(window._wbPalette||(window._wbLoadPalette(),false))", timeout=8)  # menu symbols are in the lazy asset
    ms = context_at(pair, '#nav-panel', 0.5, 0.8)
    open_submenu(pair, 'Customize View')
    open_submenu(pair, 'Tab Style')
    labels = menu_labels(pair)
    want = ['New Tab', '-', 'Rename Session…', 'Close Session', '-', 'New Session', 'Add Remote Host…', '-', 'Customize View']
    assert [l.replace(' [off]', '') for l in labels[0]] == want, labels
    assert labels[2] == ['Above', 'Left Side [x]', 'Right Side'], labels
    # plus, rectangle.stack.badge.plus, globe.badge.plus; Tab Style ▸ menubar.rectangle, sidebar.leading / .trailing.
    icons = menu_icons(pair)
    assert icons[0] == ['plus', None, None, 'stack', 'globePlus', None], icons
    assert icons[2] == ['menubar', 'sideL', 'sideR'], icons
    return {'openMs': ms, 'items': labels, 'icons': icons}


def sidebar_menu_again(pair):
    if not pair.js("document.querySelectorAll('.mk-menu').length"):
        context_at(pair, '#nav-panel', 0.5, 0.8); open_submenu(pair, 'Customize View'); open_submenu(pair, 'Tab Style')


@scenario('menu-sidebar', web={'fugue.wt.tabStyle': 'left'}, page=sidebar_menu_page)
def menu_sidebar(d):
    """Left sidebar; the page's sidebar background menu with Customize View ▸ Tab Style ▸."""
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left', 'left sidebar')


def pane_menus_page(pair):
    """Two panes: the pane header menu, then the terminal area menu."""
    wait_page(pair, "!!(window._wbPalette||(window._wbLoadPalette(),false))", timeout=8)  # menu symbols are in the lazy asset
    ms = context_at(pair, '.pane-card.focused .pane-hdr-main', 0.3)
    header = menu_labels(pair)
    want = ['Rename Pane…', 'Relay to Agent…', 'Reset Terminal', '-', 'Split Right', 'Split Down', '-', 'Float Pane', 'Zoom Pane', '-', 'Close Pane']
    assert [l.replace(' [off]', '') for l in header[0]] == want, header
    header_icons = menu_icons(pair)
    assert header_icons[0] == ['pencil', 'branch', 'reset', 'splitR', 'splitD', 'float', 'zoom', 'xmark'], header_icons
    assert pair.js("document.querySelector('.mk-menu').classList.contains('mk-accent')"), 'pane header symbols in the accent'
    page_key(pair, 'Escape')
    ms2 = context_at(pair, '.pane-card.focused .pane-term-host,.pane-card.focused #terminal', 0.5, 0.5)
    term = menu_labels(pair)
    want = ['Copy', 'Paste', '-', 'Split Right', 'Split Left', 'Split Down', 'Split Up', 'Float Pane', 'Zoom Pane', '-', 'Close Pane', 'Reset Terminal']
    assert [l.replace(' [off]', '') for l in term[0]] == want, term
    assert all(i is None for i in menu_icons(pair)[0]), 'the terminal menu has no symbols in the app'
    return {'headerOpenMs': ms, 'terminalOpenMs': ms2, 'header': header, 'terminal': term, 'headerIcons': header_icons}


def pane_menus_again(pair):
    if not pair.js("document.querySelectorAll('.mk-menu').length"):
        context_at(pair, '.pane-card.focused .pane-term-host,.pane-card.focused #terminal', 0.5, 0.5)


@scenario('menu-pane', web={'fugue.wt.tabStyle': 'above'}, page=pane_menus_page)
def menu_pane(d):
    """Two panes; the page's pane header menu, then its terminal area menu (captured open)."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


def switcher_page(pair):
    """⌘K with a sidebar: the 330 pt card over the scrim; the app shows its own."""
    ms = timed_open(pair, "document.dispatchEvent(new KeyboardEvent('keydown',{key:'k',metaKey:true,bubbles:true,cancelable:true}))",
                    "document.querySelector('.dk-card .dk-row')")
    rows = pair.js("[].map.call(document.querySelectorAll('.dk-card .dk-row'),function(r){return r.textContent+(r.classList.contains('sel')?' [sel]':'')})")
    assert rows[0].startswith('regression') and rows[0].endswith('[sel]'), rows
    return {'openMs': ms, 'rows': rows}


def switcher_again(pair):
    if not pair.js("document.querySelectorAll('.dk-card').length"):
        page_key(pair, 'k', meta=True)
    time.sleep(0.2)


@scenario('switcher', web={'fugue.wt.tabStyle': 'left'}, page=switcher_page)
def switcher(d):
    """Left sidebar; ⌘K on both sides: the session switcher card."""
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left', 'left sidebar')
    d.op('toggle', value='sessionSwitcher')


def switcher_create_page(pair):
    """Tabs above: ⌘K, "build", ↩ makes a session named build (the server and the app have it);
    ⌘K again goes back to regression; then the popover is left open with "bu" typed."""
    page_key(pair, 'k', meta=True)
    pair.js("(function(){var i=document.querySelector('.dk-card input');i.value='build';i.dispatchEvent(new Event('input'));return 1})()")
    rows = pair.js("[].map.call(document.querySelectorAll('.dk-card .dk-list .dk-row'),function(r){return r.textContent})")
    assert rows[-1].startswith('Create “build”'), rows
    pair.js("(function(){document.querySelector('.dk-card input').dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true}));return 1})()")
    deadline = time.monotonic() + 8
    while 'build' not in pair.cli('session', 'ls') and time.monotonic() < deadline: time.sleep(0.2)
    listed = pair.cli('session', 'ls')
    assert 'build' in listed, listed
    wait_page(pair, "document.getElementById('nav-session-name').textContent==='build'", what='the page did not show build')
    page_key(pair, 'k', meta=True)
    pair.js("(function(){var r=[].filter.call(document.querySelectorAll('.dk-card .dk-row'),function(x){return /^regression/.test(x.textContent)})[0];r.click();return 1})()")
    wait_page(pair, "document.getElementById('nav-session-name').textContent==='regression'", what='the page did not go back')
    switcher_create_again(pair)
    return {'serverSessions': listed.strip().splitlines()}


def switcher_create_again(pair):
    if not pair.js("document.querySelectorAll('.dk-card').length"):
        page_key(pair, 'k', meta=True)
    pair.js("(function(){var i=document.querySelector('.dk-card input');i.value='bu';i.dispatchEvent(new Event('input'));return 1})()")
    time.sleep(0.2)


@scenario('switcher-create', web={'fugue.wt.tabStyle': 'above'}, page=switcher_create_page)
def switcher_create(d):
    """Tabs above: the 194 pt popover creates a named session, switches back, and is captured
    filtering "bu" (the app's popover is a window of its own)."""


def find_page(pair):
    """⌘F on both sides: the find bar; the page also searches (its search addon loads on first use)."""
    pair.cli('send', '-b', server_block(pair.js("location.pathname.split('/').pop()")), '--enter', 'echo needle one; echo needle two')
    time.sleep(0.6)
    ms = timed_open(pair, "document.dispatchEvent(new KeyboardEvent('keydown',{key:'f',metaKey:true,bubbles:true,cancelable:true}))",
                    "document.querySelector('.dk-find:not([hidden])')")
    pair.js("(function(){var i=document.querySelector('.dk-find input');i.value='needle';i.dispatchEvent(new Event('input'));return 1})()")
    count = wait_page(pair, "(function(){var c=document.querySelector('.dk-find .dk-count').textContent;return /Match/.test(c)?c:0})()", what='no match count')
    page_key(pair, 'Enter')
    older = pair.js("document.querySelector('.dk-find .dk-count').textContent")
    pair.js("(function(){var i=document.querySelector('.dk-find input');i.value='';i.dispatchEvent(new Event('input'));return 1})()")
    return {'openMs': ms, 'count': count, 'afterReturn': older}


def find_again(pair):
    if not pair.js("document.querySelectorAll('.dk-find:not([hidden])').length"):
        page_key(pair, 'f', meta=True)
    time.sleep(0.2)


@scenario('find-bar', web={'fugue.wt.tabStyle': 'above'}, page=find_page)
def find_bar(d):
    """⌘F on both sides: the empty find bar over the pane (the page searched "needle" first)."""
    d.op('find')


def report_activity(pair, pane, phase, message=''):
    server_call(pair, 'block.report_activity', {'block_id': server_block(pane), 'source': 'app_server', 'provider': 'codex',
                                                'thread_id': 't-' + pane[:8], 'phase': phase, 'message': message,
                                                'lease_ms': 600000, **({'blocked_kind': 'approval'} if phase == 'blocked' else {})})


def activity_page(pair):
    """Side style: ⌘. turns the sidebar into the activity list (Blocked with its badge, Working)."""
    ms = timed_open(pair, "document.dispatchEvent(new KeyboardEvent('keydown',{key:'.',metaKey:true,bubbles:true,cancelable:true}))",
                    "document.querySelector('#nav-panel .dk-act-group')")
    groups = pair.js("[].map.call(document.querySelectorAll('#nav-panel .dk-act-group'),function(g){return g.textContent})")
    title = pair.js('document.title')
    return {'openMs': ms, 'groups': groups, 'title': title}


def activity_again(pair):
    if not pair.js("document.querySelectorAll('#nav-panel .dk-act-group').length"):
        page_key(pair, '.', meta=True)
    time.sleep(0.3)


def activity_setup(d, pair=None):
    pass


@scenario('activity', web={'fugue.wt.tabStyle': 'left'}, page=activity_page)
def activity(d):
    """Left sidebar, two tabs: one waits for approval, one works; Activity on both sides."""
    d.op('tabStyle', value='left'); d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2 and w['tabStyle'] == 'left', 'two tabs, left')


def activity_popover_page(pair):
    """Tabs above: the eye opens the Activity panel on both sides (the app's NSPopover is captured
    with its window): 300 pt wide, the current session's rows as the app lists them (title,
    session), the first selected; a second press closes it on both sides, a third opens it again."""
    load_palette(pair)
    d = pair.driver
    ms = timed_open(pair, "document.querySelector('#nav-bar [data-act=activity]').click()", "document.querySelector('.dk-act-pop .dk-act-row')")
    d.op('toggle', value='activity')
    rows = pair.js("[].map.call(document.querySelectorAll('.dk-act-pop .dk-act-group,.dk-act-pop .dk-act-row'),function(r){return r.textContent})")
    web = pair.js("[].map.call(document.querySelectorAll('.dk-act-pop .dk-act-row'),function(r){return [r.querySelector('.dk-act-title').textContent,r.querySelector('.dk-act-sess').textContent]})")
    app = d.window()['activityPanelRows']
    width = pair.js("document.querySelector('.dk-act-pop').getBoundingClientRect().width")
    selected = pair.js("[].map.call(document.querySelectorAll('.dk-act-pop .dk-act-row'),function(r){return r.classList.contains('sel')})")
    assert web == app, (web, app)
    assert width == 300, width
    assert selected[:1] == [True] and not any(selected[1:]), selected
    toggles = []
    for _ in range(2):
        d.op('toggle', value='activity'); pair.js("(function(){document.querySelector('#nav-bar [data-act=activity]').click();return 1})()"); time.sleep(0.5)
        toggles.append([d.window()['activityShown'], pair.js("window._wbPal.activityShown()")])
    assert toggles == [[False, False], [True, True]], toggles
    pair.capture_group = True
    return {'openMs': ms, 'rows': rows, 'appRows': app, 'width': width, 'toggles': toggles}


def activity_popover_again(pair):
    if not pair.js("document.querySelectorAll('.dk-act-pop').length"):
        pair.js("(function(){document.querySelector('#nav-bar [data-act=activity]').click();return 1})()")
    if not pair.driver.window()['activityShown']: pair.driver.op('toggle', value='activity')
    time.sleep(0.3)


@scenario('activity-popover', web={'fugue.wt.tabStyle': 'above'}, page=activity_popover_page)
def activity_popover(d):
    """Tabs above, two tabs reporting (blocked, working): the page's Activity popover."""
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')


# The sidebar footer with remote hosts (WorkspaceView: SidebarFooterView, SidebarNewSessionHostPopoverView,
# SidebarHostHeaderView). Glyphs are compared by name: the page's SVGs carry the app's symbol names.
def tip_state(pair):
    return pair.js("""(function(){var t=document.getElementById('dk-tip');if(!t||!t.classList.contains('show'))return null;
      var r=t.getBoundingClientRect(),c=t.querySelector('.dk-cap');return {title:t.firstChild.textContent,shortcut:c?c.textContent:'',width:r.width,top:r.top}})()""")


def host_popover_rows(pair):
    return pair.js("""[].map.call(document.querySelectorAll('.hp-pop .hp-row'),function(r){var s=r.querySelector('svg');
      return [s&&s.getAttribute('data-icon'),r.querySelector('.hp-t').textContent,(r.querySelector('.hp-sub')||{}).textContent||(r.querySelector('.hp-dot')?'●':'')]})""")


def open_host_popover(pair):
    pair.ab('mouse', 'move', '640', '400'); time.sleep(0.3)
    real_hover(pair, '#nav-new-session-btn', 0.2)
    pair.ab('mouse', 'down'); pair.ab('mouse', 'up')
    wait_page(pair, "!!document.querySelector('.hp-pop .hp-row')", timeout=8, what='New Session on Host popover')
    time.sleep(0.3)


def hosts_new_session_page(pair):
    """Footer, hosts saved. Tips: New Session ⇧⌘N and Add Remote Host above their buttons, the
    same title, keys and width (±2) as the app's. Footer glyphs at rest in the chrome ink at 70 %
    as the app's (it brightens them on hover only). New Session opens "New Session on Host": This
    Mac, each host (a dot when connected, "Offline" otherwise), Add Remote Host…, with the app's
    symbols. While it is open no tip shows over it: the app's tips need its window key, which the
    popover takes (ShortcutToolTipController.canHover), so a pointer on New Session or Add Remote
    Host draws none."""
    d = pair.driver
    # A passive window is never key, so the app never shows these tips: the debug state gives them as
    # SidebarFooterView builds them and ShortcutTipView measures them.
    app_tips = d.window()['footerTips']
    wait_page(pair, "!!(window._wbPalette||(window._wbLoadPalette(),false))", timeout=8)
    pair.ab('mouse', 'move', '640', '400'); time.sleep(0.8)
    tips = {}
    for app, sel in zip(app_tips, ('#nav-new-session-btn', '#nav-add-host-btn')):
        key = app['title']
        real_hover(pair, sel, 1.2)
        web = tip_state(pair)
        r = pair.js(f"(function(){{var r=document.querySelector({json.dumps(sel)}).getBoundingClientRect();return r.top}})()")
        pair.ab('mouse', 'move', '640', '400'); time.sleep(0.8)
        assert app and web, (key, app, web)
        assert [web['title'], web['shortcut']] == [app['title'], app['shortcut']], (key, app, web)
        assert abs(web['width'] - app['width']) <= 2, (key, app, web)
        assert web['top'] + 28 <= r, (key, 'tip not above its button', web, r)
        tips[key] = {'app': app, 'web': web}
    ink = pair.js("""[getComputedStyle(document.getElementById('nav-new-session-btn')).color,getComputedStyle(document.getElementById('nav-add-host-btn')).color,
      getComputedStyle(document.getElementById('nav-filter-btn')).color]""")
    assert all(c.startswith('rgba(') and c.rstrip(')').endswith('0.7') for c in ink), ink
    open_host_popover(pair)
    rows = host_popover_rows(pair)
    hosts = d.window().get('remoteHosts', [])
    want = [['laptopcomputer', 'This Mac', '']] + [['globe', h['name'], '●' if h['state'] == 'connected' else 'Offline'] for h in hosts] + \
           [['custom.globe.badge.plus', 'Add Remote Host…', '']]
    assert rows == want, (rows, want)
    covered = {}
    for sel in ('#nav-new-session-btn', '#nav-add-host-btn'):
        real_hover(pair, sel, 1.3)
        covered[sel] = tip_state(pair)
    assert not any(covered.values()), covered
    assert pair.js("!!document.querySelector('.hp-pop')"), 'the popover closed'
    d.op('toggle', value='newSessionHostPopover')
    d.expect(lambda w: w['newSessionHostPopover'], 'the app shows its popover')
    pair.capture_group = True
    return {'tips': tips, 'restInk': ink, 'rows': rows, 'tipsOverOpenPopover': covered}


def hosts_new_session_again(pair):
    if not pair.js("!!document.querySelector('.hp-pop')"): open_host_popover(pair)
    real_hover(pair, '#nav-add-host-btn', 1.3)


@scenario('hosts-new-session', web={'fugue.wt.tabStyle': 'left'}, page=hosts_new_session_page)
def hosts_new_session(d):
    """Left sidebar with two hosts: the footer's tips, then New Session's "New Session on Host" popover
    on both sides, the pointer resting on Add Remote Host (no tip over the popover)."""
    hosts_left(d)


def hosts_header_new_page(pair):
    """devbox-a's host header under the pointer: its New Session button is rectangle.stack.badge.plus
    with the system tooltip "New Session on devbox-a" (SidebarHostHeaderView's `.help`: the page
    keeps the browser's own title tooltip, no themed tip); its menu starts with the same symbol."""
    sel = '.nav-host-section:not([data-host=local]) .nav-host-head'
    wait_page(pair, f"!!document.querySelector({json.dumps(sel)})", timeout=8, what='devbox-a header')
    real_hover(pair, sel, 0.3)
    real_hover(pair, sel + ' .nav-host-new', 1.3)
    button = pair.js(f"""(function(){{var b=document.querySelector({json.dumps(sel + ' .nav-host-new')});
      return {{icon:b.querySelector('svg').getAttribute('data-icon'),title:b.getAttribute('title'),shown:getComputedStyle(b).opacity}}}})()""")
    themed = tip_state(pair)
    assert button == {'icon': 'rectangle.stack.badge.plus', 'title': 'New Session on devbox-a', 'shown': '1'}, button
    assert themed is None, themed
    pair.ab('mouse', 'move', '640', '400'); time.sleep(0.3)
    context_at(pair, sel, 0.2)
    labels, icons = menu_labels(pair)[0], menu_icons(pair)[0]
    assert labels[0] == 'New Session on devbox-a' and icons[0] == 'stack', (labels, icons)
    page_key(pair, 'Escape'); time.sleep(0.2)
    return {'button': button, 'menu': labels, 'menuIcons': icons}


def hosts_header_new_again(pair):
    sel = '.nav-host-section:not([data-host=local]) .nav-host-head'
    real_hover(pair, sel, 0.3)
    real_hover(pair, sel + ' .nav-host-new', 0.8)


@scenario('hosts-header-new', web={'fugue.wt.tabStyle': 'left'}, page=hosts_header_new_page)
def hosts_header_new(d):
    """Left sidebar with two hosts; in the page the pointer rests on devbox-a's header New Session
    (the app cannot be hovered there without the real pointer: its header shows no button)."""
    hosts_left(d)


# Show Activity (WorkspaceModel.toggleActivity): with a side tab style it flips the sidebar's list,
# bringing a hidden sidebar back first; tabs above open the Activity panel.
def activity_states(pair):
    w = pair.driver.window()
    app = [w['sidebarVisible'], w['activityShown']]
    web = pair.js("[document.body.classList.contains('sidebar-open'),window._wbPal.activityShown()]")
    return app, web


def activity_hidden_page(pair):
    """Left style, sidebar hidden: ⌘. shows the sidebar with the Activity list; hiding the sidebar
    leaves Activity on; ⌘. then shows the sidebar with the session list; ⌘. again, the Activity list.
    Each step's (sidebar shown, Activity shown) on both sides."""
    d = pair.driver
    load_palette(pair)
    steps = []
    def step(name, app_do, web_do):
        app_do(); web_do(); time.sleep(0.6)
        app, web = activity_states(pair)
        steps.append({'step': name, 'app': app, 'web': web})
        assert app == web, steps
    step('start', lambda: None, lambda: None)
    step('⌘.', lambda: d.op('toggle', value='activity'), lambda: page_key(pair, '.', meta=True))
    step('hide sidebar', lambda: d.op('sidebar', value='hidden'), lambda: pair.js('(function(){window._wbPal.toggleSidebar();return 1})()'))
    step('⌘.', lambda: d.op('toggle', value='activity'), lambda: page_key(pair, '.', meta=True))
    step('⌘.', lambda: d.op('toggle', value='activity'), lambda: page_key(pair, '.', meta=True))
    assert [s['app'] for s in steps] == [[False, False], [True, True], [False, True], [True, False], [True, True]], steps
    return {'steps': steps}


@scenario('activity-hidden', web={'fugue.wt.tabStyle': 'left', 'fugue.wt.sidebarOpen': '0'}, page=activity_hidden_page)
def activity_hidden(d):
    """Left style with the sidebar hidden, two tabs reporting: ⌘. on both sides, step by step."""
    d.op('tabStyle', value='left'); d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
    d.op('sidebar', value='hidden')
    d.expect(lambda w: not w['sidebarVisible'], 'sidebar hidden')


def side_activity_rows(pair):
    return pair.js("""[].map.call(document.querySelectorAll('#nav-panel .dk-act-row'),function(n){var g=n.previousElementSibling;
      while(g&&!g.classList.contains('dk-act-group'))g=g.previousElementSibling;
      return [g?g.textContent:'',n.querySelector('.dk-act-title').textContent,n.querySelector('.dk-act-sess').textContent]})""")


def set_filters(pair, query):
    pair.driver.op('toggle', value='sidebarFilter:' + query)
    pair.js(f"""(function(){{var i=document.getElementById('nav-filter-input');i.focus();i.value={json.dumps(query)};
      i.dispatchEvent(new Event('input',{{bubbles:true}}));return 1}})()""")
    time.sleep(0.6)


GROUP_TITLES = {'blocked': 'Blocked', 'error': 'Failed', 'working': 'Working', 'done': 'Done'}


def activity_filter_page(pair):
    """Left style, Activity on both sides: one row per tab (a split tab whose two panes work is one
    row), in the app's groups and order; the Filter narrows it as the app's sidebar filter does (every
    word in the session's or host's name, the tab's name or a pane's title, program or path);
    nothing left, both show the current session's header above "No matching tabs"."""
    d = pair.driver
    load_palette(pair)
    tabs = d.window()['tabs']
    for pane in tabs[1]['panes']: report_activity(pair, pane.lower(), 'working', 'Running tests')
    time.sleep(1.0)
    d.op('toggle', value='activity'); page_key(pair, '.', meta=True); time.sleep(0.8)
    def compare(name):
        app = [[GROUP_TITLES[r[0]], r[2], 'Waiting for you' if r[0] == 'blocked' else r[1]] for r in d.window()['sidebarActivityRows']]
        web = side_activity_rows(pair)
        assert app == web, (name, app, web)
        return app
    result = {'all': compare('all')}
    set_filters(pair, 'regression fugue-regression')
    result['wordsInSessionAndPath'] = compare('words')
    assert len(result['wordsInSessionAndPath']) == 2, result
    set_filters(pair, 'zzz-nothing')
    assert d.window()['sidebarActivityRows'] == [], d.window()['sidebarActivityRows']
    empty = pair.js("""(function(){var h=document.querySelector('#nav-panel .nav-session-group .nav-head-name'),e=document.querySelector('#nav-panel .nav-empty-filter');
      return [h?h.textContent:null,e?e.textContent:null,document.querySelectorAll('#nav-panel .nav-session-group').length,document.querySelectorAll('#nav-panel .nav-item').length]})()""")
    assert empty == [d.window()['workspaceName'], 'No matching tabs', 1, 0], empty
    result['empty'] = empty
    set_filters(pair, 'BASH Regression')
    result['wordsAnyCase'] = compare('words in any case')
    assert len(result['wordsAnyCase']) == 2, result
    return result


def activity_filter_again(pair):
    pass


@scenario('activity-filter', web={'fugue.wt.tabStyle': 'left'}, page=activity_filter_page)
def activity_filter(d):
    """Left style, two tabs, the second split; the first waits for approval, both panes of the second
    work: Activity and the Filter on both sides (ends filtered by "BASH Regression")."""
    d.op('tabStyle', value='left'); d.op('newTab'); d.op('split', axis='columns')
    d.expect(lambda w: len(w['tabs']) == 2 and w['tabStyle'] == 'left', 'two tabs, left')


def activity_right_page(pair):
    """Right style: the eye in the sidebar's band (a real click) shows the same rows as the app's
    ⌘.; a second click turns both off; a third, on again (left for the captures)."""
    d = pair.driver
    load_palette(pair)
    states = []
    for _ in range(3):
        d.op('toggle', value='activity')
        real_hover(pair, '#nav-band [data-act=activity]', 0.2); pair.ab('mouse', 'down'); pair.ab('mouse', 'up'); time.sleep(0.6)
        states.append(activity_states(pair))
    assert [a for a, _ in states] == [w for _, w in states] == [[True, True], [True, False], [True, True]], states
    app = [[GROUP_TITLES[r[0]], r[2], 'Waiting for you' if r[0] == 'blocked' else r[1]] for r in d.window()['sidebarActivityRows']]
    web = side_activity_rows(pair)
    assert app == web and len(app) == 2, (app, web)
    pair.ab('mouse', 'move', '640', '400')
    return {'states': states, 'rows': web}


@scenario('activity-right', web={'fugue.wt.tabStyle': 'right'}, page=activity_right_page)
def activity_right(d):
    """Right sidebar, two tabs reporting (blocked, working): the band's eye on both sides."""
    d.op('tabStyle', value='right'); d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2 and w['tabStyle'] == 'right', 'two tabs, right')


def real_hover(pair, selector, wait):
    box = pair.js(f"(function(){{var r=document.querySelector({json.dumps(selector)}).getBoundingClientRect();return [r.left+r.width/2,r.top+r.height/2]}})()")
    pair.ab('mouse', 'move', str(round(box[0]) - 30), str(round(box[1])))
    pair.ab('mouse', 'move', str(round(box[0])), str(round(box[1])))
    time.sleep(wait)
    return box


def hover_page(pair):
    """The pointer rests on the second tab (0.72 s): the tab hover card with its pane rows."""
    real_hover(pair, '.tab-strip .tab-cap:nth-child(2)', 1.0)
    rows = pair.js("[].map.call(document.querySelectorAll('#dk-hover .hc-pane'),function(r){return r.textContent})")
    assert pair.js("!!document.getElementById('dk-hover')"), 'no hover card'
    real_hover(pair, '#nav-quick-add', 1.0)
    tip = pair.js("(function(){var t=document.getElementById('dk-tip');return t&&t.classList.contains('show')?t.textContent:''})()")
    assert tip.startswith('New Tab') and tip.endswith('⌘T'), tip
    real_hover(pair, '.tab-strip .tab-cap:nth-child(2)', 1.0)
    return {'paneRows': rows, 'tooltip': tip}


def hover_again(pair):
    # The capture itself moves the browser's pointer (a mouseover lands on the first tab):
    # pointer events are held from here until the page's next load.
    pair.js("""(function(){window.__wpHoldPointer=0;if(!window.__wpHoldInstalled){window.__wpHoldInstalled=1;
      ['mouseover','mouseout','mousemove','pointermove'].forEach(function(t){window.addEventListener(t,function(e){if(window.__wpHoldPointer)e.stopImmediatePropagation();},true);});}return 1})()""")
    pair.hover_debug = pair.js("(function(){var h=document.getElementById('dk-hover');return h?h.textContent:''})()")
    pair.ab('mouse', 'move', '5', '400')
    time.sleep(0.6)
    real_hover(pair, '.tab-strip .tab-cap:nth-child(2)', 1.0)
    rows = pair.js("document.querySelectorAll('#dk-hover .hc-pane').length")
    assert rows == 2, f'hover card before capture: {rows} pane rows (was {pair.hover_debug!r})'
    pair.js('(function(){window.__wpHoldPointer=1;return 1})()')



@scenario('hover-card', web={'fugue.wt.tabStyle': 'above'}, page=hover_page)
def hover_card(d):
    """Two tabs, the second split: the pointer on the second tab shows the hover card."""
    d.op('newTab'); d.op('split', axis='columns')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
    first = d.window()['tabs'][0]['id']
    d.op('selectTab', tab=first)
    d.expect(lambda w: w['selectedTab'] == first, 'first tab selected')


def mouse_drag(pair, start, end, steps=12, hold=None):
    """A real pointer drag; `hold(pair)` runs before the release (mid-drag checks and frames)."""
    pair.ab('mouse', 'move', str(round(start[0])), str(round(start[1])))
    pair.ab('mouse', 'down')
    pair.ab('mouse', 'move', str(round(start[0] + 2)), str(round(start[1] + 3)))
    pair.ab('mouse', 'move', str(round(end[0])), str(round(end[1])), '--steps', str(steps))
    time.sleep(0.45)
    out = hold(pair) if hold else None
    pair.ab('mouse', 'up')
    return out


def centre(pair, selector, fx=0.5, fy=0.5):
    return pair.js(f"(function(){{var r=document.querySelector({json.dumps(selector)}).getBoundingClientRect();return [r.left+r.width*{fx},r.top+r.height*{fy}]}})()")


def centre_nth(pair, selector, i, fx=0.5, fy=0.5):
    return pair.js(f"(function(){{var r=document.querySelectorAll({json.dumps(selector)})[{i}].getBoundingClientRect();return [r.left+r.width*{fx},r.top+r.height*{fy}]}})()")


def drag_tab_page(pair):
    """Left sidebar, three tabs: the first is dragged below the third (mid-drag frame), the app
    takes the order."""
    tabs = [t['id'] for t in pair.driver.window()['tabs']]
    start, end = centre(pair, '#nav-panel .nav-item:nth-child(1) .nav-row'), centre(pair, '#nav-panel .nav-item:nth-child(3) .nav-row', 0.5, 0.85)
    def hold(p):
        shot = p.out / 'motion' / 'drag-tab-mid.png'; shot.parent.mkdir(parents=True, exist_ok=True)
        p.ab('screenshot', str(shot))
        return p.js("[].map.call(document.querySelectorAll('#nav-panel .nav-item'),function(n){return n.style.transform||''})")
    shifts = mouse_drag(pair, start, end, hold=hold)
    want = [tabs[1], tabs[2], tabs[0]]
    pair.driver.expect(lambda w: [t['id'] for t in w['tabs']] == want, 'the app takes the new tab order', timeout=6)
    return {'midShifts': shifts, 'order': want}


@scenario('drag-tab', web={'fugue.wt.tabStyle': 'left'}, page=drag_tab_page)
def drag_tab(d):
    """Left sidebar, three tabs; the page drags the first below the third."""
    tabs_three(d)
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left', 'left sidebar')


def drag_pane_page(pair):
    """Two panes: the right one's title dragged onto the left pane's upper edge (mid-drag frame
    with the drop zone); the app shows it on top."""
    start = centre(pair, '.pane-root .split-branch:nth-child(3) .pane-hdr-title')
    left = pair.js("(function(){var r=document.querySelector('.pane-root .split-branch:nth-child(1) .pane-card').getBoundingClientRect();return [r.left+r.width/2,r.top+r.height*0.1]})()")
    def hold(p):
        shot = p.out / 'motion' / 'drag-pane-mid.png'; shot.parent.mkdir(parents=True, exist_ok=True)
        p.ab('screenshot', str(shot))
        return p.js("(function(){var z=document.querySelector('.dk-pane-drop');if(!z)return null;var r=z.getBoundingClientRect();return [r.left,r.top,r.width,r.height]})()")
    zone = mouse_drag(pair, start, left, hold=hold)
    assert zone, 'no drop zone'
    moved = selected_tab(pair.driver.window())['focused']
    def stacked(w):
        frames = {p['id']: p.get('actual') for p in w['panes'] if p['id'] in selected_tab(w)['panes']}
        fs = [f for f in frames.values() if f]
        return len(fs) == 2 and abs(fs[0]['x'] - fs[1]['x']) < 2
    pair.driver.expect(stacked, 'the app stacks the panes', timeout=6)
    return {'dropZone': zone}


@scenario('drag-pane', web={'fugue.wt.tabStyle': 'above'}, page=drag_pane_page)
def drag_pane(d):
    """Two panes side by side; the page drags the right one onto the left one's upper edge."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


def drag_session_page(pair):
    """Two sessions: "second" (made through the page's switcher) is dragged above regression
    (a mid-drag frame of the tilted card); the server keeps the order."""
    nav = "(function(b){var x=new XMLHttpRequest();x.open('POST',location.pathname.replace(/\\/+$/,'')+'/nav',false);x.setRequestHeader('X-Fugue-Token',NAV);x.setRequestHeader('Content-Type','application/json');x.send(JSON.stringify(b));return JSON.parse(x.responseText)})"
    pair.js(nav + "({action:'newSession',name:'second'})")
    wait_page(pair, "document.querySelectorAll('#nav-panel .nav-session-group').length===2", what='no second session')
    start = centre_nth(pair, '#nav-panel .nav-session-group .nav-head-name', 1)
    end = centre_nth(pair, '#nav-panel .nav-session-group .nav-head-name', 0, 0.5, -0.5)
    def hold(p):
        shot = p.out / 'motion' / 'drag-session-mid.png'; shot.parent.mkdir(parents=True, exist_ok=True)
        p.ab('screenshot', str(shot)); return True
    mouse_drag(pair, start, [end[0] + 40, end[1]], hold=hold)
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        listed = pair.cli('session', 'ls').split('\n')
        if listed and 'second' in listed[0]: break
        time.sleep(0.2)
    assert 'second' in listed[0], listed
    names = pair.js("[].map.call(document.querySelectorAll('#nav-panel .nav-head-name'),function(n){return n.textContent})")
    return {'server': listed, 'page': names}


@scenario('drag-session', web={'fugue.wt.tabStyle': 'left'}, page=drag_session_page)
def drag_session(d):
    """Left sidebar; a second session is dragged above the first in the page."""
    d.op('tabStyle', value='left')
    d.expect(lambda w: w['tabStyle'] == 'left', 'left sidebar')


def rename_page(pair):
    """Rename Tab… from the tab menu opens the palette's Rename Tab page, as the app's does: the
    typed name gives "Rename to “Logs”", ↩ renames, and the app's tab shows the name."""
    context_at(pair, '.tab-strip .tab-cap:nth-child(1)')
    labels = menu_labels(pair)
    pair.js("""(function(){var it=[].filter.call(document.querySelectorAll('.mk-menu .mk-item'),function(x){return x.querySelector('.mk-label').textContent==='Rename Tab…'})[0];
      it.dispatchEvent(new MouseEvent('mouseup',{bubbles:true,button:0}));return 1})()""")
    wait_page(pair, "!!(window._wbPalette&&window._wbPalette.isOpen()&&window._wbPalette.state().page==='rename')", what=f'no Rename Tab page (menu {labels})')
    st = pal_state(pair)
    assert st['chip'] == 'Rename Tab', st
    pal_type(pair, 'Logs'); time.sleep(0.2)
    typed = pal_state(pair)
    assert typed['rows'] == ['Rename to “Logs”'], typed['rows']
    pal_key(pair, 'Enter')
    pair.driver.expect(lambda w: 'Logs' in json.dumps(w), 'the app shows the name', timeout=6)
    wait_page(pair, "document.querySelector('.tab-strip .tab-cap .cap-title').textContent==='Logs'", what='the page did not rename')
    return {'page': st['chip'], 'placeholder': st['placeholder'], 'rows': typed['rows'], 'renamed': True}


@scenario('rename', web={'fugue.wt.tabStyle': 'above'}, page=rename_page)
def rename(d):
    """Two tabs; the page renames the first "Logs"."""
    d.op('newTab')
    first = d.window()['tabs'][0]['id']
    d.op('selectTab', tab=first)
    d.expect(lambda w: w['selectedTab'] == first and len(w['tabs']) == 2, 'first of two selected')


def sidebar_motion_page(pair):
    """⌘/ hides the sidebar: the panes move to the stage on the spring (FLIP, transform only)."""
    pair.js(ANIM_HOOK)
    page_key(pair, '/', meta=True, code='Slash')
    checks = sample_motion(pair, 'sidebar-hide')
    assert checks['kinds'] == ['move'], checks['kinds']
    assert checks['maxProgressError'] < 0.05, checks['maxProgressError']
    pair.js("(function(){var b=document.getElementById('nav-side-toggle');b.click();return 1})()")
    time.sleep(0.6)
    return checks


@scenario('sidebar-motion', web={'fugue.wt.tabStyle': 'left'}, page=sidebar_motion_page)
def sidebar_motion(d):
    """Left sidebar, two panes; the page hides the sidebar (motion frames) and shows it again."""
    d.op('tabStyle', value='left'); d.op('split', axis='columns')
    d.expect(lambda w: w['tabStyle'] == 'left' and len(w['panes']) == 2, 'left, two panes')


# The command palette (⇧⌘P) on both sides: the app through its own keys (full-regression's
# Driver), the page through its search field.
def pal_open(pair):
    if not pair.js('!!(window._wbPalette&&window._wbPalette.isOpen())'):
        page_key(pair, 'P', meta=True, shift=True, code='KeyP')
        wait_page(pair, '!!(window._wbPalette&&window._wbPalette.isOpen()&&document.querySelector("#pal.open"))', what='palette open')
    time.sleep(0.25)


def pal_type(pair, text):
    pair.js(f"(function(){{var i=document.querySelector('#pal input');i.value={json.dumps(text)};i.dispatchEvent(new Event('input'));return 1}})()")


def pal_key(pair, key, **mods):
    opts = json.dumps({'key': key, 'bubbles': True, 'cancelable': True, **mods})
    pair.js(f"(function(){{document.querySelector('#pal input').dispatchEvent(new KeyboardEvent('keydown',{opts}));return 1}})()")


PAL_STATE = """(function(){var s=window._wbPalette.state(),c=document.querySelector('#pal .pal-chip'),e=document.querySelector('#pal .pal-empty');
    s.chip=c&&c.style.display!=='none'?c.textContent:null;s.placeholder=document.querySelector('#pal input').placeholder;s.empty=e?e.textContent:null;
    s.details=[].map.call(document.querySelectorAll('#pal .pal-row'),function(r){var d=r.querySelector('.pal-d');return (d?d.textContent:'')+(r.querySelector('.pal-ck')?' ✓':'')});
    s.listHeight=document.querySelector('#pal .pal-list').offsetHeight;return s})()"""


def pal_state(pair):
    return pair.js(PAL_STATE)


def pal_command(pair, title):
    # From the command list: a page left open (a capture's second pass) closes first.
    pair.js('(function(){if(window._wbPalette&&window._wbPalette.isOpen())window._wbPalette.close(false);return 1})()')
    time.sleep(0.3)
    pal_open(pair)
    pal_type(pair, '')
    pal_type(pair, title)
    rows = pal_state(pair)['rows']
    assert rows and rows[0].rstrip('…') == title.rstrip('…'), f'{title!r} not first: {rows[:3]}'
    pal_key(pair, 'Enter')
    time.sleep(0.4)


def palette_root_page(pair):
    """The page's ⇧⌘P: the first command selected, the app's order, wrapping arrows, Esc closes."""
    ms = timed_open(pair, "document.dispatchEvent(new KeyboardEvent('keydown',{key:'P',code:'KeyP',metaKey:true,shiftKey:true,bubbles:true,cancelable:true}))",
                    "document.querySelector('#pal.open .pal-row')")
    time.sleep(0.25)
    st = pal_state(pair)
    assert st['sel'] == 0 and st['rows'][:3] == ['Change Session…', 'Rename Session', 'Rename Tab'], st['rows'][:3]
    pal_key(pair, 'ArrowDown'); assert pal_state(pair)['sel'] == 1
    pal_key(pair, 'ArrowUp'); pal_key(pair, 'ArrowUp'); assert pal_state(pair)['sel'] == len(st['rows']) - 1, 'up from the first wraps'
    pal_key(pair, 'ArrowDown'); assert pal_state(pair)['sel'] == 0, 'down from the last wraps'
    pal_key(pair, 'Escape'); time.sleep(0.25)
    assert not pair.js('window._wbPalette.isOpen()'), 'escape closes'
    pal_open(pair)
    return {'openMs': ms, 'rows': len(st['rows']), 'listHeight': st['listHeight']}


def palette_root_again(pair):
    pal_open(pair)


@scenario('palette-root', page=palette_root_page)
def palette_root(d):
    """Shift-Cmd-P on both sides: the command list, first command selected."""
    desktop_palette(d)


# The app's palette without native input (a passive window takes none): its debug toggles open
# it, set its query and open a page as the command would.
def desktop_palette(d, query=None, page=None):
    if not d.window()['palette']['visible']: d.op('toggle', value='palette')
    d.expect(lambda w: w['palette']['visible'], 'palette open')
    if page: d.op('toggle', value='palettePage:' + page)
    if query is not None: d.op('toggle', value='paletteQuery:' + query)
    time.sleep(0.4)


def palette_search_page(pair):
    pal_open(pair); pal_type(pair, 'Change T')
    st = pal_state(pair)
    assert st['rows'][:3] == ['Change Theme', 'Change Dark Theme', 'Change Light Theme'], st['rows'][:3]
    highlighted = pair.js("[].map.call(document.querySelectorAll('#pal .pal-row .pal-t b'),function(b){return b.textContent}).slice(0,3)")
    pal_type(pair, 'split pane')
    split = pal_state(pair)['rows'][:2]
    pal_type(pair, 'zzqx')
    none = pal_state(pair)
    assert none['rows'] == [] and none['empty'] == 'No Results', none
    pal_type(pair, 'Change T')
    return {'changeT': st['rows'][:6], 'highlighted': highlighted, 'splitPane': split}


def palette_search_again(pair):
    pal_open(pair); pal_type(pair, 'Change T'); time.sleep(0.2)


@scenario('palette-search', page=palette_search_page)
def palette_search(d):
    """The ranking: "Change T" gives Change Theme, Change Dark Theme, Change Light Theme."""
    desktop_palette(d, query='Change T')
    d.expect(lambda w: w['palette']['rows'][:3] == ['Change Theme', 'Change Dark Theme', 'Change Light Theme'], 'Change T order')


def palette_theme_page(pair):
    pal_command(pair, 'Change Theme')
    st = pal_state(pair)
    first = 'Merino Dark' if pair.js('window._wbPrefs.isDark()') else 'Merino Light'
    assert st['chip'] == 'Theme' and st['rows'][0] == first and st['placeholder'] == 'Select Theme…', st
    checked = [r for r, d in zip(st['rows'], st['details']) if d.endswith('✓')]
    assert len(checked) == 1 and st['rows'][st['sel']] == checked[0], 'opens on the current theme'
    return {'rows': st['rows'][:4], 'checked': checked}


def palette_theme_again(pair):
    pal_command(pair, 'Change Theme')


@scenario('palette-theme', page=palette_theme_page)
def palette_theme(d):
    """Change Theme: the chip, Merino first, the current theme checked and selected."""
    desktop_palette(d, page='theme')
    d.expect(lambda w: w['palette']['subpage'] == 'Theme', 'theme page')


def palette_value_page(pair):
    pal_command(pair, 'Change Terminal Font Size')
    empty = pal_state(pair)
    assert empty['chip'] == 'Terminal Font Size' and empty['placeholder'] == '8 pt–64 pt' and empty['empty'] == 'Type a terminal font size', empty
    pal_type(pair, '14')
    assert pal_state(pair)['rows'] == ['Set Terminal Font Size to 14 pt']
    pal_type(pair, '1499')
    bad = pal_state(pair)
    assert bad['rows'] == [] and bad['empty'] == 'Enter a size from 8 pt to 64 pt', bad
    return {'hint': empty['empty'], 'invalid': bad['empty']}


def palette_value_again(pair):
    pal_command(pair, 'Change Terminal Font Size'); pal_type(pair, '1499')


@scenario('palette-value-invalid', page=palette_value_page)
def palette_value(d):
    """Terminal Font Size with an invalid value: the app's hint and invalid texts."""
    desktop_palette(d, page='choice.fontSize', query='1499')


def palette_blink_page(pair):
    pal_command(pair, 'Change Cursor Blink Interval')
    st = pal_state(pair)
    assert st['rows'] == ['Off', 'Fast', 'Normal', 'Slow'] and st['placeholder'] == 'Preset or 0–2000 ms…', st
    assert [d.replace(' ✓', '') for d in st['details']] == ['0 ms', '250 ms', '500 ms', '750 ms'], st['details']
    return {'rows': st['rows'], 'details': st['details']}


def palette_blink_again(pair):
    pal_command(pair, 'Change Cursor Blink Interval')


@scenario('palette-blink', page=palette_blink_page)
def palette_blink(d):
    """Cursor Blink Interval: Off, Fast, Normal, Slow with their milliseconds."""
    desktop_palette(d, page='choice.blinkInterval')
    d.expect(lambda w: w['palette']['rows'] == ['Off', 'Fast', 'Normal', 'Slow'], 'blink presets')


def palette_directory_page(pair):
    wait_page(pair, "(function(){var at=window._wbPal.locateId(window._wbPal.focusedPaneId());return at&&/\\/fixture$/.test(at.pane.path)})()",
              timeout=8, what='pane in the fixture folder')
    pal_command(pair, 'Go to Directory')
    wait_page(pair, "window._wbPalette.state().rows.length>=4", what='folders listed')
    st = pal_state(pair)
    assert st['chip'] == 'Go to Directory' and st['rows'] == ['fixture', 'alpha', 'beta', 'gamma'], st
    return {'query': st['query'], 'rows': st['rows'], 'listHeight': st['listHeight']}


def palette_directory_again(pair):
    pal_command(pair, 'Go to Directory')
    wait_page(pair, "window._wbPalette.state().rows.length>=4", what='folders listed')


@scenario('palette-directory', page=palette_directory_page)
def palette_directory(d):
    """Go to Directory in the fixture folder: the folder itself, then alpha, beta, gamma."""
    block = selected_tab(d.window())['focused']
    CURRENT['pair'].cli('send', '-b', block, '--enter', f'cd {fr.FIXTURE}/fixture && clear')
    time.sleep(0.8)
    desktop_palette(d, page='goToDirectory')
    d.expect(lambda w: w['palette']['rows'] == ['fixture', 'alpha', 'beta', 'gamma'], 'fixture folders')


def palette_rename_page(pair):
    pal_command(pair, 'Rename Pane')
    st = pal_state(pair)
    assert st['chip'] == 'Rename Pane' and st['rows'] == ['Restore Default Title'], st
    pal_type(pair, 'build logs')
    assert pal_state(pair)['rows'] == ['Rename to “build logs”']
    pal_key(pair, 'Enter')
    wait_page(pair, "(function(){var at=window._wbPal.locateId(window._wbPal.focusedPaneId());return at&&at.pane.title==='build logs'})()",
              timeout=6, what='the pane renamed in the tree')
    deadline, desktop = time.monotonic() + 5, None
    while time.monotonic() < deadline:
        desktop = [p.get('title') for p in pair.driver.window().get('panes', [])]
        if 'build logs' in desktop: break
        time.sleep(0.2)
    pal_command(pair, 'Rename Pane')
    return {'placeholder': st['placeholder'], 'desktopPaneTitles': desktop}


def palette_rename_again(pair):
    pal_command(pair, 'Rename Pane')


@scenario('palette-rename', page=palette_rename_page)
def palette_rename(d):
    """Rename Pane: the page offers Restore Default Title; a name typed on the web reaches the app."""
    desktop_palette(d, page='renamePane')
    d.expect(lambda w: w['palette']['subpage'] == 'Rename Pane', 'rename page')


# Server-kept preferences: the app's settings reach the page as its desktop layer (pushed by the
# Mac app with the appearance), with no page setting of its own.
def prefs_follow_page(pair):
    want = {'paneStyle': 'compact', 'paneHeaders': False}
    deadline, seen = time.monotonic() + 6, None
    while time.monotonic() < deadline:
        seen = pair.js("({paneStyle:window._wbPrefs.get('paneStyle'),paneHeaders:window._wbPrefs.get('paneHeaders'),"
                       "compact:document.body.classList.contains('dk-compact'),noHeaders:document.body.classList.contains('dk-noheaders')})")
        if seen['paneStyle'] == 'compact' and seen['paneHeaders'] is False and seen['compact'] and seen['noHeaders']: break
        time.sleep(0.1)
    assert seen['compact'] and seen['noHeaders'], seen
    layers = server_call(pair, 'webshell.get_prefs', {})
    assert all(layers['desktop'].get(k) == v for k, v in want.items()) and not any(k in layers['web'] for k in want), layers
    return {'page': seen, 'desktopLayer': {k: layers['desktop'].get(k) for k in want}}


@scenario('prefs-compact-headers', page=prefs_follow_page)
def prefs_compact_headers(d):
    """Compact Pane Style and Hide Pane Headers set in the app: the page follows (desktop layer)."""
    d.op('paneStyle', value='compact')
    d.op('paneHeaders', value='hidden')
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')



# Floating panes (phase 4a): the server keeps a window's floating layers for the app and every
# page, so a pane floated, moved, minimized or docked on one side shows so on the other.
FLOAT_STATE = """(function(){var at=window._wbPal.locate(),t=at&&at.tab,l=(t&&t.floating)||[];
  return {layers:l.map(function(x){return {id:x.id,min:!!x.minimized,x:+x.x.toFixed(3),y:+x.y.toFixed(3),w:+x.w.toFixed(3),h:+x.h.toFixed(3)}}),
    groups:document.querySelectorAll('.fl-group').length,caps:document.querySelectorAll('.fl-cap').length,
    cards:[].map.call(document.querySelectorAll('.fl-group .pane-card'),function(c){return c.getAttribute('data-pane')})}})()"""


def float_state(pair):
    return pair.js(FLOAT_STATE)


def desktop_floating(pair):
    return [p for p in pair.driver.window().get('panes', []) if p.get('floating')]


def float_from_desktop_page(pair):
    """The app floated its focused pane: the page draws it as a floating layer, the tiled pane beside."""
    wait_page(pair, "!!(document.querySelector('.fl-group'))", timeout=8, what='the floating layer drawn')
    st = float_state(pair)
    assert len(st['layers']) == 1 and st['groups'] == 1 and not st['layers'][0]['min'], st
    return st


@scenario('float-from-desktop', web={'fugue.wt.tabStyle': 'above'}, page=float_from_desktop_page)
def float_from_desktop(d):
    """Split right in the app, then Float Pane (the new pane floats over the other)."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')
    d.op('float')
    d.expect(lambda w: any(p.get('floating') for p in w['panes']), 'a pane floats')


def float_from_web_page(pair):
    """Float Pane from the focused pane's header in the page: the layer springs out of the tiled
    layout (FLIP on the layout spring) and the app floats the same pane."""
    pair.js(ANIM_HOOK)
    pair.js("(function(){var b=[].filter.call(document.querySelectorAll('.pane-card.focused .pane-act'),function(x){return /Float|浮动/.test(x.title)})[0];b.click();return 1})()")
    checks = sample_motion(pair, 'float')
    wait_page(pair, "!!(document.querySelector('.fl-group'))", timeout=8, what='the floating layer drawn')
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and not desktop_floating(pair): time.sleep(0.2)
    checks['desktopFloating'] = [p['id'] for p in desktop_floating(pair)]
    assert checks['desktopFloating'], 'the app did not float the pane'
    assert 'move' in checks['kinds'], checks['kinds']
    assert checks['maxProgressError'] < 0.05, checks['maxProgressError']
    checks['state'] = float_state(pair)
    return checks


@scenario('float-from-web', web={'fugue.wt.tabStyle': 'above'}, page=float_from_web_page)
def float_from_web(d):
    """Split right in the app; the page floats the focused pane."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


def float_drag_page(pair):
    """The page moves the floating layer by its header and resizes it by its corner: the server
    keeps the frame, and the app draws the layer where the page left it."""
    wait_page(pair, "!!(document.querySelector('.fl-group'))", timeout=8, what='the floating layer drawn')
    before = float_state(pair)['layers'][0]
    pair.js("""(function(){var g=document.querySelector('.fl-group'),h=g.querySelector('.pane-header'),r=h.getBoundingClientRect(),x=r.left+20,y=r.top+18;
      function ev(t,el,cx,cy){el.dispatchEvent(new PointerEvent(t,{bubbles:true,cancelable:true,pointerId:7,button:0,buttons:1,clientX:cx,clientY:cy,isPrimary:true}));}
      ev('pointerdown',h,x,y);ev('pointermove',g,x-160,y+40);ev('pointermove',g,x-240,y+60);ev('pointerup',g,x-240,y+60);
      var c=g.querySelector('.fl-h[data-e=br]'),cr=c.getBoundingClientRect(),cx=cr.left+8,cy=cr.top+8;
      ev('pointerdown',c,cx,cy);ev('pointermove',g,cx-120,cy-80);ev('pointerup',g,cx-120,cy-80);return 1})()""")
    deadline, after = time.monotonic() + 6, None
    while time.monotonic() < deadline:
        layer = (server_call(pair, 'session.list', {}) or {}).get('sessions', [{}])[0].get('windows', [{}])[0].get('floating', [])
        if layer and abs(layer[0]['x'] - before['x']) > 0.05 and abs(layer[0]['width'] - before['w']) > 0.03: after = layer[0]; break
        time.sleep(0.2)
    assert after, 'the server did not keep the moved frame'
    return {'before': before, 'after': {k: round(after[k], 3) for k in ('x', 'y', 'width', 'height')}}


@scenario('float-drag', web={'fugue.wt.tabStyle': 'above'}, page=float_drag_page)
def float_drag(d):
    """A floating pane moved and resized in the page (the app follows)."""
    float_from_desktop(d)


def float_minimized_page(pair):
    """Minimized in the app: the page shows the capsule at the bottom right; restored from the
    page's capsule, then minimized again from the page's header button for the capture."""
    wait_page(pair, "!!(document.querySelector('.fl-cap'))", timeout=8, what='the taskbar capsule')
    st = float_state(pair)
    assert st['caps'] == 1 and st['groups'] == 0, st
    pair.js("(function(){document.querySelector('.fl-cap').click();return 1})()")
    wait_page(pair, "!!(document.querySelector('.fl-group')&&!document.querySelector('.fl-cap'))", timeout=6, what='restored from the capsule')
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and not desktop_floating(pair): time.sleep(0.2)
    restored = bool(desktop_floating(pair))
    pair.js("(function(){var b=[].filter.call(document.querySelectorAll('.fl-group .pane-act'),function(x){return /Minimize|最小化/.test(x.title)})[0];b.click();return 1})()")
    wait_page(pair, "!!(document.querySelector('.fl-cap'))", timeout=6, what='minimized from the header')
    time.sleep(0.6)
    return {'state': st, 'restoredInApp': restored}


@scenario('float-minimized', web={'fugue.wt.tabStyle': 'above'}, page=float_minimized_page)
def float_minimized(d):
    """A floating pane minimized (Minimize Floating Window): the capsule in the taskbar."""
    float_from_desktop(d)
    d.op('toggle', value='minimizeFloating')
    time.sleep(0.4)


def float_dock_page(pair):
    """Dock Pane from the page's header: the pane goes back beside the one it left; the app docks it."""
    wait_page(pair, "!!(document.querySelector('.fl-group'))", timeout=8, what='the floating layer drawn')
    pair.js("(function(){var b=[].filter.call(document.querySelectorAll('.fl-group .pane-act'),function(x){return /Dock|停靠/.test(x.title)})[0];b.click();return 1})()")
    wait_page(pair, "!document.querySelector('.fl-group')&&document.querySelectorAll('.pane-card').length===2", timeout=6, what='docked in the page')
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and desktop_floating(pair): time.sleep(0.2)
    assert not desktop_floating(pair), 'the app still floats the pane'
    return {'panes': len(pair.driver.window()['panes'])}


@scenario('float-dock', web={'fugue.wt.tabStyle': 'above'}, page=float_dock_page)
def float_dock(d):
    """A pane floated in the app and docked from the page: two tiled panes on both sides."""
    float_from_desktop(d)


# Panes moved in the app (its pane drag, Move Pane to New Tab, a drop on another tab) reach the
# server with the app's layouts (WorkspaceServerPaneMoves), so the open page moves them too,
# without a reload. The page's own pane drag (the other way) is `drag-pane`.

PAGE_PANES = """(function(){var at=window._wbPal.locate(),t=at&&at.tab;if(!t)return null;var out={};
  t.panes.forEach(function(p){var r=window._wbPal.paneRect(p.id);if(r)out[p.id]=[Math.round(r.left),Math.round(r.top),Math.round(r.width),Math.round(r.height)];});
  return {tab:t.id,panes:out,tabs:window._wbPal.currentSession().tabs.map(function(x){return {id:x.id,panes:x.panes.map(function(p){return p.id})}}),
    kept:window.__wpNoReload||0}})()"""


def page_panes(pair):
    return pair.js(PAGE_PANES)


def mark_page(pair):
    """Marks the open page: the mark survives only if the page follows without reloading."""
    pair.js('(function(){window.__wpNoReload=1;return 1})()')


def server_layout(pair, tab):
    """The scratch server's layout of a desktop tab (`window:<id>`)."""
    view = server_call(pair, 'session.list', {})
    for session in view['sessions']:
        for window in session['windows']:
            if window['window_id'].lower() == f'window:{tab}'.lower(): return window['layout']
    return None


def move_drop_page(pair):
    """The app drags its right pane onto the left pane's upper edge: the open page stacks them the
    same way (the moved pane on top), and the server has the app's split."""
    mark_page(pair)
    w = pair.driver.window()
    tab = selected_tab(w)
    moved = tab['focused']
    other = next(p for p in tab['panes'] if p != moved)
    pair.driver.op('toggle', value=f'paneMove:drop:up:{other}')
    def stacked(win):
        frames = {p['id']: p.get('actual') for p in win['panes'] if p['id'] in selected_tab(win)['panes']}
        return frames.get(moved) and frames.get(other) and frames[moved]['y'] < frames[other]['y'] and abs(frames[moved]['x'] - frames[other]['x']) < 2
    pair.driver.expect(stacked, 'the app stacks the panes', timeout=6)
    m, o = moved.lower(), other.lower()
    st = wait_page(pair, f"""(function(){{var s={PAGE_PANES};var a=s&&s.panes[{json.dumps(m)}],b=s&&s.panes[{json.dumps(o)}];
        return a&&b&&a[1]<b[1]&&Math.abs(a[0]-b[0])<2?s:null}})()""", timeout=8, what='the page stacks the moved pane on top')
    assert st['kept'], 'the page reloaded instead of following'
    layout = server_layout(pair, tab['id'])
    assert layout['type'] == 'split' and layout['axis'] == 'rows' and layout['first']['block_id'].lower() == f'block:{m}', layout
    return {'page': st, 'serverLayout': layout}


@scenario('move-drop-from-desktop', web={'fugue.wt.tabStyle': 'above'}, page=move_drop_page)
def move_drop_from_desktop(d):
    """Two panes side by side; the app drags the right one onto the left one's upper edge."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


def move_to_tab_page(pair):
    """The app drags the first tab's new pane onto the second tab: the page's second tab has both
    panes (live), and the page then shows that tab as the app does."""
    mark_page(pair)
    w = pair.driver.window()
    tab1, tab2 = w['tabs'][0], w['tabs'][1]
    moved = selected_tab(w)['focused']
    pair.driver.op('toggle', value=f"paneMove:strip:{tab2['id']}")
    pair.driver.expect(lambda win: selected_tab(win)['id'] == tab2['id'] and len(selected_tab(win)['panes']) == 2, 'the app moved the pane to the second tab')
    t2, m = tab2['id'].lower(), moved.lower()
    st = wait_page(pair, f"""(function(){{var s={PAGE_PANES};if(!s)return null;var t=s.tabs.filter(function(x){{return x.id==={json.dumps(t2)}}})[0];
        return t&&t.panes.length===2&&t.panes.indexOf({json.dumps(m)})>=0?s:null}})()""", timeout=8, what='the page moved the pane to the second tab')
    assert st['kept'], 'the page reloaded instead of following'
    layout = server_layout(pair, tab2['id'])
    assert layout['type'] == 'split' and layout['second']['block_id'].lower() == f'block:{m}', layout
    pair.follow_desktop()
    return {'page': st, 'serverLayout': layout}


@scenario('move-to-tab-from-desktop', web={'fugue.wt.tabStyle': 'above'}, page=move_to_tab_page)
def move_to_tab_from_desktop(d):
    """Two tabs; the first split in two, its new pane dragged onto the second tab in the strip."""
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
    d.op('selectTab', tab=d.window()['tabs'][0]['id'])
    d.op('split', axis='columns')
    d.expect(lambda w: len(selected_tab(w)['panes']) == 2, 'the first tab split')


def move_new_tab_page(pair):
    """Move Pane to New Tab in the app: the open page gets the second tab under the app's tab id,
    and the first tab keeps one pane."""
    mark_page(pair)
    w = pair.driver.window()
    moved = selected_tab(w)['focused']
    pair.driver.op('toggle', value='paneMove:newTab')
    pair.driver.expect(lambda win: len(win['tabs']) == 2, 'the app made a tab for the pane')
    new_tab = pair.driver.window()['tabs'][1]['id'].lower()
    st = wait_page(pair, f"""(function(){{var s={PAGE_PANES};if(!s||s.tabs.length!==2)return null;
        return s.tabs[1].id==={json.dumps(new_tab)}&&s.tabs[1].panes[0]==={json.dumps(moved.lower())}&&Object.keys(s.panes).length===1?s:null}})()""",
                   timeout=8, what="the page shows the app's new tab")
    assert st['kept'], 'the page reloaded instead of following'
    return {'page': st, 'newTab': new_tab}


@scenario('move-new-tab-from-desktop', web={'fugue.wt.tabStyle': 'above'}, page=move_new_tab_page)
def move_new_tab_from_desktop(d):
    """Two panes; Move Pane to New Tab on the new one (the first tab stays selected)."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


# The Feishu items of the page's tab and pane header menus (owner pages), on a fake bot (the
# server's recording messenger: nothing reaches Feishu). The app's menus are NSMenus outside its
# window capture; their items are asserted against WorkspaceContextMenu / PaneCard.headerMenu.

FAKE_CHATS = [{'chat_id': 'oc_webparity_team', 'name': 'Team'}, {'chat_id': 'oc_webparity_ops', 'name': 'Ops'}]


def click_menu_item(pair, label):
    """Activates the item `label` of the deepest open menu as a mouse release does."""
    pair.js(f"""(function(){{var ms=document.querySelectorAll('.mk-menu'),m=ms[ms.length-1];
      var it=[].filter.call(m.querySelectorAll('.mk-item'),function(x){{return x.querySelector('.mk-label').textContent==={json.dumps(label)}}})[0];
      it.dispatchEvent(new MouseEvent('mouseenter'));it.dispatchEvent(new MouseEvent('mouseup',{{button:0,bubbles:true}}));return 1}})()""")


def fake_feishu(pair):
    server_call(pair, 'feishu.debug_fake', {'chats': FAKE_CHATS})
    pair.js('window._wbPal.refresh().then(function(){return 1})')
    wait_page(pair, "!!(window._wbPal.tree().feishu&&window._wbPalettePages.tabExtra)", timeout=8, what='the Feishu items ready')


def feishu_tab_page(pair):
    """Bind to Feishu Group ▸ New Group, then the bot's chats; Team bound from the page: it shows
    checked (and off), and Unbind from Feishu Group appears."""
    fake_feishu(pair)
    context_at(pair, '.tab-strip .tab-cap:nth-child(1)')
    open_submenu(pair, 'Bind to Feishu Group')
    before = menu_labels(pair)
    want = ['Rename Tab…', 'Mute Tab', 'Copy Web Shell Link', 'Bind to Feishu Group', '-']
    assert [l.replace(' [off]', '') for l in before[0]][:5] == want, before
    assert before[1] == ['New Group', '-', 'Team', 'Ops'], before
    click_menu_item(pair, 'Team')
    wait_page(pair, "!document.querySelector('.mk-menu')", what='the menu closed')
    tab = pair.driver.window()['tabs'][0]['focused'].lower()
    wait_page(pair, f"(function(){{var f=window._wbPal.tree().feishu,b=f&&f.groupBindings[{json.dumps(tab)}];return b&&b.chat==='oc_webparity_team'}})()",
              timeout=8, what='the tab bound to Team')
    context_at(pair, '.tab-strip .tab-cap:nth-child(1)')
    open_submenu(pair, 'Bind to Feishu Group')
    after = menu_labels(pair)
    assert after[0][3:5] == ['Bind to Feishu Group', 'Unbind from Feishu Group'], after
    assert after[1] == ['New Group', '-', 'Team [off] [x]', 'Ops'], after
    return {'before': before, 'after': after}


def feishu_tab_again(pair):
    if not pair.js("document.querySelectorAll('.mk-menu').length"):
        context_at(pair, '.tab-strip .tab-cap:nth-child(1)'); open_submenu(pair, 'Bind to Feishu Group')


@scenario('feishu-tab-menu', web={'fugue.wt.tabStyle': 'above'}, page=feishu_tab_page)
def feishu_tab_menu(d):
    """Two tabs; the page's tab menu on the first with Bind to Feishu Group ▸ open (a fake bot)."""
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
    d.op('selectTab', tab=d.window()['tabs'][0]['id'])


def make_agent_pane(pair, pane):
    """The pane runs `cat`, reading its input raw as an agent's terminal UI does, and reports as
    Claude Code does (its hook's status mark, sent back by `cat`): the server names its agent, so
    the pane menu offers Bind & Stream. No agent runs."""
    pair.cli('send', '-b', pane.upper(), '--enter', raw_input_command('cat'))
    time.sleep(0.4)
    server_call(pair, 'block.write', {'block_id': server_block(pane), 'data': '\u001b]7501;state=working:app=claude-code\u0007\n'})
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        if server_call(pair, 'block.inspect', {'block_id': server_block(pane)}).get('agent') == 'claude': return
        time.sleep(0.2)
    raise AssertionError('the server did not name the pane\'s agent')


def feishu_pane_page(pair):
    """An agent's pane: its header menu offers Bind & Stream to Feishu; chosen, the server opens
    the topic (a card to the fake bot) and the menu offers Sync Card to Feishu and Unbind."""
    fake_feishu(pair)
    pane = selected_tab(pair.driver.window())['focused'].lower()
    make_agent_pane(pair, pane)
    pair.js('window._wbPal.refresh().then(function(){return 1})')
    context_at(pair, '.pane-card.focused .pane-hdr-main', 0.3)
    before = menu_labels(pair)[0]
    assert before[:4] == ['Rename Pane…', 'Relay to Agent…', 'Bind & Stream to Feishu', 'Reset Terminal'], before
    click_menu_item(pair, 'Bind & Stream to Feishu')
    wait_page(pair, "!document.querySelector('.mk-menu')", what='the menu closed')
    wait_page(pair, f"(window._wbPal.tree().feishu.topics||[]).indexOf({json.dumps(pane)})>=0", timeout=10, what='the topic opened')
    context_at(pair, '.pane-card.focused .pane-hdr-main', 0.3)
    after = menu_labels(pair)[0]
    assert after[:5] == ['Rename Pane…', 'Relay to Agent…', 'Sync Card to Feishu', 'Unbind from Feishu', 'Reset Terminal'], after
    return {'before': before, 'after': after}


def feishu_pane_again(pair):
    if not pair.js("document.querySelectorAll('.mk-menu').length"):
        context_at(pair, '.pane-card.focused .pane-hdr-main', 0.3)


@scenario('feishu-pane-menu', web={'fugue.wt.tabStyle': 'above'}, page=feishu_pane_page)
def feishu_pane_menu(d):
    """Two panes; the focused one an agent's: its header menu after Bind & Stream to Feishu."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


def relay_partner_page(pair):
    """Both panes run `cat` (what is typed goes nowhere). The page relays the right pane to its
    sibling; the right pane's header menu then offers Return Findings and Focus Relay Partner, the
    relay page has Return Findings and Compare; Return Findings types the findings prompt into the
    partner and focuses it."""
    w = pair.driver.window()
    tab = selected_tab(w)
    right = tab['focused'].lower()
    left = next(p for p in tab['panes'] if p.lower() != right).lower()
    for pane in (left, right):
        pair.cli('send', '-b', pane.upper(), '--enter', 'cat')
    time.sleep(0.4)
    reply = pair.js(f"window._wbPal.api('POST',{{action:'relay',pane:{json.dumps(right)},target:'claude',disposition:'siblingPane',sibling:{json.dumps(left)}}})")
    assert reply.get('focusPane') == left, reply
    pair.js(f"window._wbPal.refresh().then(function(){{window._wbPal.focusPane({json.dumps(right)});return 1}})")
    wait_page(pair, f"(function(){{var r=window._wbPal.tree().relays||{{}};return r[{json.dumps(right)}]==={json.dumps(left)}&&!!window._wbPalettePages.paneExtra}})()",
              timeout=8, what='the relay partners in the tree')
    partner = pair.js(f"window._wbPal.paneMeta({json.dumps(left)}).title")
    pal_command(pair, 'Relay to Agent…')
    rows = pal_state(pair)['rows']
    assert f'Return Findings to {partner}' in rows and 'Compare Claude Code & Codex Side-by-Side' in rows, rows
    pair.js('(function(){window._wbPalette.close(false);return 1})()')
    time.sleep(0.3)
    context_at(pair, '.pane-card.focused .pane-hdr-main', 0.3)
    labels = menu_labels(pair)[0]
    assert labels[:4] == ['Rename Pane…', 'Relay to Agent…', f'Return Findings to {partner}', f'Focus Relay Partner ({partner})'], labels
    click_menu_item(pair, f'Return Findings to {partner}')
    wait_page(pair, "!document.querySelector('.mk-menu')", what='the menu closed')
    wait_page(pair, f"window._wbPal.focusedPaneId()==={json.dumps(left)}", timeout=8, what='the partner focused')
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and 'Apply the review findings' not in server_call(pair, 'block.capture', {'block_id': server_block(left)}).get('output', '').replace('\n', ''):
        time.sleep(0.2)
    typed = server_call(pair, 'block.capture', {'block_id': server_block(left)}).get('output', '').replace('\n', '')
    assert 'Apply the review findings' in typed, typed[-400:]
    pair.js(f"(function(){{window._wbPal.focusPane({json.dumps(right)});return 1}})()")
    # The header menu's Relay to Agent… opens the relay page for that pane.
    context_at(pair, '.pane-card.focused .pane-hdr-main', 0.3)
    click_menu_item(pair, 'Relay to Agent…')
    wait_page(pair, "!!(window._wbPalette&&window._wbPalette.isOpen())", what='the relay page opened')
    time.sleep(0.3)
    assert pal_state(pair)['chip'] == 'Relay to Agent', pal_state(pair)
    pair.js('(function(){window._wbPalette.close(false);return 1})()')
    time.sleep(0.3)
    return {'relayRows': [r for r in rows if 'Return' in r or 'Compare' in r], 'menu': labels}


def relay_partner_again(pair):
    if not pair.js("document.querySelectorAll('.mk-menu').length"):
        context_at(pair, '.pane-card.focused .pane-hdr-main', 0.3)


@scenario('relay-partner-menu', web={'fugue.wt.tabStyle': 'above'}, page=relay_partner_page)
def relay_partner_menu(d):
    """Two panes; after a relay from the right pane to the left one, the right pane's header menu."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


def run_cat(pair, *panes):
    """`cat` in each pane: what a relay types goes nowhere (no agent starts)."""
    for pane in panes:
        pair.cli('send', '-b', pane.upper(), '--enter', 'cat')
    time.sleep(0.4)


def wait_server_relay(pair, source, target, timeout=8):
    """The scratch server keeps a relay from `source` to `target` (pane ids as the page names them)."""
    deadline = time.monotonic() + timeout
    while True:
        relays = server_call(pair, 'relay.list', {}).get('relays', [])
        if any(r['sourceBlockId'].lower() == server_block(source).lower() and r['targetBlockId'].lower() == server_block(target).lower()
               for r in relays):
            return relays
        if time.monotonic() > deadline: raise AssertionError(f'no relay {source} -> {target} on the server: {relays}')
        time.sleep(0.2)


def relay_desktop_page(pair):
    """The app relays the right pane to its sibling (the desktop palette's Send Handoff to Sibling
    Pane row, run through the debug socket): the server keeps it (`relay.note`), the right pane's header menu on the page offers
    Return Findings and Focus Relay Partner, and Return Findings types the findings prompt into
    the left pane."""
    d = pair.driver
    tab = selected_tab(d.window())
    right = tab['focused'].lower()
    left = next(p for p in tab['panes'] if p.lower() != right).lower()
    run_cat(pair, left, right)
    desktop_palette(d, page='agentRelay')
    rows = d.window()['palette']['rows']
    assert rows and rows[0].startswith('Send Handoff to Sibling Pane'), rows[:3]
    # Passive runs have no native input: the row's action through the debug socket.
    d.op('toggle', value='relaySibling')
    d.expect(lambda w: not w['palette']['visible'], 'the desktop palette closed')
    relays = wait_server_relay(pair, right, left)
    pair.js(f"window._wbPal.refresh().then(function(){{window._wbPal.focusPane({json.dumps(right)});return 1}})")
    wait_page(pair, f"(function(){{var r=window._wbPal.tree().relays||{{}};return r[{json.dumps(right)}]==={json.dumps(left)}&&!!window._wbPalettePages.paneExtra}})()",
              timeout=8, what='the relay partners in the tree')
    partner = pair.js(f"window._wbPal.paneMeta({json.dumps(left)}).title")
    context_at(pair, '.pane-card.focused .pane-hdr-main', 0.3)
    labels = menu_labels(pair)[0]
    assert labels[:4] == ['Rename Pane…', 'Relay to Agent…', f'Return Findings to {partner}', f'Focus Relay Partner ({partner})'], labels
    click_menu_item(pair, f'Return Findings to {partner}')
    wait_page(pair, "!document.querySelector('.mk-menu')", what='the menu closed')
    wait_page(pair, f"window._wbPal.focusedPaneId()==={json.dumps(left)}", timeout=8, what='the partner focused')
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and 'Apply the review findings' not in server_call(pair, 'block.capture', {'block_id': server_block(left)}).get('output', '').replace('\n', ''):
        time.sleep(0.2)
    typed = server_call(pair, 'block.capture', {'block_id': server_block(left)}).get('output', '').replace('\n', '')
    assert 'Apply the review findings' in typed, typed[-400:]
    # The capture: the right pane's menu as the app's relay left it.
    pair.relay_source = right
    relay_desktop_again(pair)
    return {'serverRelays': len(relays), 'menu': labels[:4], 'returnTyped': True}


def relay_desktop_again(pair):
    """The relay source's header menu (the page may have followed the app's focus meanwhile)."""
    if pair.js("document.querySelectorAll('.mk-menu').length"):
        page_key(pair, 'Escape')
        wait_page(pair, "!document.querySelector('.mk-menu')", what='the menu closed')
    pair.js(f"(function(){{window._wbPal.focusPane({json.dumps(pair.relay_source)});return 1}})()")
    wait_page(pair, f"window._wbPal.focusedPaneId()==={json.dumps(pair.relay_source)}", what='the relay source focused')
    time.sleep(0.3)
    context_at(pair, '.pane-card.focused .pane-hdr-main', 0.3)


@scenario('relay-from-desktop', web={'fugue.wt.tabStyle': 'above'}, page=relay_desktop_page)
def relay_from_desktop(d):
    """Two panes; the app relays the right one to its sibling: the page's header menu for it offers
    Return Findings and Focus Relay Partner."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


def relay_web_page(pair):
    """The page relays the right pane to its sibling: the app hears of it (`relay.noted`) and its
    Relay to Agent page for the right pane offers Return Findings to the left one, as the page's
    does."""
    d = pair.driver
    tab = selected_tab(d.window())
    right = tab['focused'].lower()
    left = next(p for p in tab['panes'] if p.lower() != right).lower()
    run_cat(pair, left, right)
    reply = pair.js(f"window._wbPal.api('POST',{{action:'relay',pane:{json.dumps(right)},target:'claude',disposition:'siblingPane',sibling:{json.dumps(left)}}})")
    assert reply.get('focusPane') == left, reply
    wait_server_relay(pair, right, left)
    pair.js(f"window._wbPal.refresh().then(function(){{window._wbPal.focusPane({json.dumps(right)});return 1}})")
    wait_page(pair, f"(function(){{var r=window._wbPal.tree().relays||{{}};return r[{json.dumps(right)}]==={json.dumps(left)}}})()",
              timeout=8, what='the relay partners in the tree')
    # The desktop: its focus back on the right pane, then its Relay to Agent page.
    d.op('focus', pane=right.upper())
    d.expect(lambda w: selected_tab(w)['focused'].lower() == right, 'the right pane focused in the app')
    desktop_palette(d, page='agentRelay')
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline and not any(r.startswith('Return Findings to ') for r in d.window()['palette']['rows']):
        time.sleep(0.2)
    app_rows = d.window()['palette']['rows']
    assert any(r.startswith('Return Findings to ') for r in app_rows), app_rows
    pal_command(pair, 'Relay to Agent…')
    page_rows = pal_state(pair)['rows']
    assert any(r.startswith('Return Findings to ') for r in page_rows), page_rows
    return {'appRows': [r for r in app_rows if r.startswith('Return') or r.startswith('Compare')],
            'pageRows': [r for r in page_rows if r.startswith('Return') or r.startswith('Compare')]}


@scenario('relay-from-web', web={'fugue.wt.tabStyle': 'above'}, page=relay_web_page)
def relay_from_web(d):
    """Two panes; the page relays the right one to its sibling: Relay to Agent… in the app and on
    the page both offer Return Findings to the left pane."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


def palette_floating_page(pair):
    """The floating commands in the page's palette, with their shortcuts."""
    pal_open(pair); pal_type(pair, 'float')
    st = pal_state(pair)
    assert 'Dock Pane' in st['rows'] and 'New Floating Pane' in st['rows'], st['rows']
    return {'rows': st['rows'], 'details': st['details']}


def palette_floating_again(pair):
    pal_open(pair); pal_type(pair, 'float'); time.sleep(0.2)


@scenario('palette-floating', web={'fugue.wt.tabStyle': 'above'}, page=palette_floating_page)
def palette_floating(d):
    """A floating pane focused; "float" in the palette: Dock Pane, Minimize, New Floating Pane."""
    float_from_desktop(d)
    desktop_palette(d, query='float')


def palette_move_pane_page(pair):
    """Move Pane to Tab… lists the other tabs; a choice moves the pane there on the server."""
    pal_command(pair, 'Move Pane to Tab…')
    st = pal_state(pair)
    assert st['placeholder'] == 'Move pane to tab…' and len(st['rows']) == 1, st
    return {'rows': st['rows']}


def palette_move_pane_again(pair):
    pal_command(pair, 'Move Pane to Tab…')


@scenario('palette-move-pane', web={'fugue.wt.tabStyle': 'above'}, page=palette_move_pane_page)
def palette_move_pane(d):
    """Two tabs, the first split: Move Pane to Tab… lists the second tab."""
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
    first = d.window()['tabs'][0]['id']
    d.op('selectTab', tab=first)
    d.op('split', axis='columns')
    d.expect(lambda w: len(selected_tab(w)['panes']) == 2, 'two panes in the first tab')
    desktop_palette(d, page='movePaneToTab')


def palette_relay_page(pair):
    """Relay to Agent…: the sibling pane, Split Right and New Tab rows for the installed agents,
    the roles and the packet to copy (built by the server)."""
    pal_command(pair, 'Relay to Agent…')
    st = pal_state(pair)
    assert st['chip'] == 'Relay to Agent' and st['rows'][0].startswith('Send Handoff to Sibling Pane'), st['rows'][:3]
    # Every agent, installed or not, in the app's order from its preferred target (the app's
    # agentRelayPreferences, pushed to the page as relayTarget); the lists compared row by row.
    desktop = pair.driver.window()['palette']['rows']
    relay = lambda rows: [r for r in rows if r.startswith('Relay to ')]
    assert len(relay(st['rows'])) == 14 and relay(st['rows']) == relay(desktop), {'page': st['rows'], 'desktop': desktop}
    target = pair.js("window._wbPrefs.get('relayTarget')")
    assert target == 'codex', target
    return {'rows': st['rows'], 'placeholder': st['placeholder'], 'relayTarget': target, 'desktopRows': desktop}


def palette_relay_again(pair):
    pal_command(pair, 'Relay to Agent…')


@scenario('palette-relay', web={'fugue.wt.tabStyle': 'above'}, page=palette_relay_page)
def palette_relay(d):
    """Two panes; Relay to Agent… from the focused one."""
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')
    desktop_palette(d, page='agentRelay')


def palette_shortcuts_page(pair):
    """Change Shortcut…: the app's catalogue in its order with its keys, row by row (not only
    pixels); the actions only the Mac app has are dimmed and cannot be recorded. Recording shows
    the app's back button and hint line, and Escape steps back to the list."""
    pal_command(pair, 'Change Shortcut…')
    st = pal_state(pair)
    page = pair.js("""[].map.call(document.querySelectorAll('#pal .pal-row'),function(r){return [r.querySelector('.pal-t').textContent,
      (r.querySelector('.pal-d')||{}).textContent||'',r.classList.contains('off')]})""")
    desk = pair.driver.window()['palette']
    desktop = [[t, d[0]] for t, d in zip(desk['rows'], desk.get('rowDetails', []))]
    assert st['chip'] == 'Change Shortcut', st['chip']
    assert desktop and [[t, d] for t, d, _ in page] == desktop, {'desktop': desktop, 'page': page}
    off = [t for t, _, o in page if o]
    assert st['rows'][st['sel']] == 'Toggle Full Screen', 'the first row that can be recorded is selected'
    pal_key(pair, 'Enter'); time.sleep(0.2)
    rec = pair.js("""(function(){var h=document.querySelector('#pal .pal-hint'),b=document.querySelector('#pal .pal-back');
      return {hint:h&&h.style.display!=='none'?h.textContent:null,back:!!b&&b.style.display!=='none',ph:document.querySelector('#pal input').placeholder,rows:window._wbPalette.state().rows}})()""")
    assert rec['hint'] == 'Type a new keybinding for “Toggle Full Screen” — press Esc to cancel.' and rec['back'], rec
    pal_key(pair, 'Escape'); time.sleep(0.2)
    assert pair.js("window._wbPalette.state().page") == 'shortcuts' and len(pal_state(pair)['rows']) == len(desktop)
    return {'rows': len(page), 'sameAsDesktop': True, 'macOnly': off, 'recording': rec}


def palette_shortcuts_again(pair):
    pal_command(pair, 'Change Shortcut…')


@scenario('palette-shortcuts', web={'fugue.wt.tabStyle': 'above'}, page=palette_shortcuts_page)
def palette_shortcuts(d):
    """The Change Shortcut page."""
    desktop_palette(d, page='changeShortcut')


def palette_sound_page(pair):
    """Change Done Status ▸ Sound: the app's seven sounds, the state's own checked; the page
    fetches them (with their SRI) and decodes them."""
    pal_command(pair, 'Change Done Status')
    rows = pal_state(pair)['rows']
    assert rows[-2:] == ['Play sound', 'Sound'], rows
    pal_key(pair, 'ArrowUp'); pal_key(pair, 'Enter'); time.sleep(0.4)
    st = pal_state(pair)
    assert st['chip'] == 'Sound' and st['rows'] == ['Attention', 'Warning', 'Error', 'Success', 'Ready', 'Loading', 'Tap'], st
    decoded = pair.js("""(async function(){var r=await fetch((window._WB_ASSET_BASE||'/_assets')+'/fugue-sounds.bin',{integrity:window._WB_SOUNDS_SRI});var b=await r.arrayBuffer();
      var v=new DataView(b),n=v.getUint32(4,true),h=JSON.parse(new TextDecoder().decode(new Uint8Array(b,8,n))),ac=new OfflineAudioContext(2,32000,32000),out={};
      for(var k in h){var a=await ac.decodeAudioData(b.slice(8+n+h[k][0],8+n+h[k][0]+h[k][1]));out[k]=Math.round(a.duration*1000);}return out;})()""")
    assert len(decoded) == 7, decoded
    # Escape on the Sound page goes back to the Status page with Sound selected (PaletteSubpage.parent);
    # a second Escape leaves the page for the root list.
    pal_key(pair, 'Escape'); time.sleep(0.2)
    back = pal_state(pair)
    assert back['chip'] == 'Done Status' and back['rows'][back['sel']] == 'Sound', back
    pal_key(pair, 'Escape'); time.sleep(0.2)
    root = pal_state(pair)
    assert root['chip'] is None and root['open'], root
    pal_command(pair, 'Change Done Status'); pal_key(pair, 'ArrowUp'); pal_key(pair, 'Enter'); time.sleep(0.4)
    return {'escapeFromSound': [back['chip'], back['rows'][back['sel']]], 'statusRows': rows, 'soundRows': st['rows'], 'checked': [r for r, d in zip(st['rows'], st['details']) if d.endswith('✓')], 'durationsMs': decoded}


def palette_sound_again(pair):
    pal_command(pair, 'Change Done Status'); pal_key(pair, 'ArrowUp'); pal_key(pair, 'Enter'); time.sleep(0.4)


@scenario('palette-sound', web={'fugue.wt.tabStyle': 'above'}, page=palette_sound_page)
def palette_sound(d):
    """The Done status's Sound page."""
    desktop_palette(d, page='sound.done')


def keys_page(pair):
    """The app's keys a page can catch (two panes): ⌘R refreshes instead of reloading, ⌘P is Go to
    Anything (the session switcher), ⌥⇧⌘← moves the pane (the app sees the new order), ⌃⌘I opens
    Insert Path (folders and files from the server; ↩ types the escaped path), and an exited pane
    offers neither Go to Directory nor Insert Path."""
    out = {}
    wait_page(pair, "!!(window._wbPalette||(window._wbLoadPalette(),false))", timeout=8)
    pair.js("(function(){window.__keysMark=1;window._wbPal.focusActivePaneTerm();return 1})()")
    prevented = pair.js("""(function(){var e=new KeyboardEvent('keydown',{key:'r',code:'KeyR',metaKey:true,bubbles:true,cancelable:true});
      (document.activeElement||document.body).dispatchEvent(e);return e.defaultPrevented})()""")
    time.sleep(0.5)
    out['cmdR'] = {'prevented': prevented, 'samePage': pair.js('window.__keysMark===1')}
    assert out['cmdR'] == {'prevented': True, 'samePage': True}, out
    page_key(pair, 'p', meta=True, code='KeyP')
    wait_page(pair, "!!document.querySelector('.dk-card .dk-row')", what='⌘P did not open the switcher')
    out['cmdP'] = pair.js("[].map.call(document.querySelectorAll('.dk-card .dk-row'),function(r){return r.textContent})")
    page_key(pair, 'Escape'); time.sleep(0.3)
    before = [p['id'] for p in pair.driver.window()['panes']]
    focused = pair.js('window._wbPal.focusedPaneId()')
    pair.js("(function(){window._wbPal.focusActivePaneTerm();return 1})()")
    left = pair.js("(function(){var P=window._wbPal;return P.paneNeighbour('left')})()")
    page_key(pair, 'ArrowLeft' if left else 'ArrowRight', meta=True, alt=True, shift=True, code='ArrowLeft' if left else 'ArrowRight')
    pair.driver.expect(lambda w: [p['id'] for p in w['panes']] != before, 'the app shows the moved pane', timeout=6)
    out['movePane'] = {'before': before, 'after': [p['id'] for p in pair.driver.window()['panes']], 'focused': focused}
    folder = Path(os.path.realpath(pair.out / 'insert-path'))
    (folder / 'sub dir').mkdir(parents=True, exist_ok=True)
    (folder / 'My File.txt').write_text('x')
    pair.js("(function(){window._wbPal.focusActivePaneTerm();return 1})()")
    page_key(pair, 'i', meta=True, ctrl=True, code='KeyI')
    wait_page(pair, "window._wbPalette.isOpen()&&window._wbPalette.state().page==='insertPath'", what='⌃⌘I did not open Insert Path')
    st = pal_state(pair)
    note = pair.js("document.querySelector('#pal .pal-note').textContent")
    pal_type(pair, str(folder) + '/')
    wait_page(pair, "window._wbPalette.state().rows.indexOf('My File.txt')>=0", what='no files listed')
    listed = pal_state(pair)['rows']
    assert listed == ['insert-path', 'sub dir', 'My File.txt'], listed
    pal_type(pair, str(folder) + '/My')
    wait_page(pair, "window._wbPalette.state().rows[0]==='My File.txt'", what='no match for the prefix')
    pal_key(pair, 'Enter'); time.sleep(0.6)
    line = pair.js("""(function(){var t=window._wbPal.term(window._wbPal.focusedPaneId()),b=t.buffer.active;
      var y=b.cursorY+b.baseY,text=b.getLine(y).translateToString(true);while(y>0&&b.getLine(y).isWrapped){y--;text=b.getLine(y).translateToString(true)+text;}return text})()""")
    want = (str(folder) + '/My File.txt').replace(' ', '\\ ')
    # (A wrapped line loses the space at its edge: compare without spaces, the backslashes stay.)
    assert line.replace(' ', '').endswith(want.replace(' ', '')) and want.count('\\') == line.count('\\'), (line, want)
    pair.js("(function(){var t=window._wbPal.term(window._wbPal.focusedPaneId());t.input('\\u0015',true);return 1})()")
    out['insertPath'] = {'chip': st['chip'], 'placeholder': st['placeholder'], 'note': note, 'rows': listed, 'typed': want}
    # An exited pane: no Go to Directory, no Insert Path (canInsertPath).
    pane = pair.js('window._wbPal.focusedPaneId()')
    pair.cli('send', '-b', server_block(pane), '--enter', 'exit')
    wait_page(pair, f"(function(){{var m=window._wbPal.paneMeta({json.dumps(pane)});return !!m&&typeof m.exited==='number'}})()", timeout=8, what='the pane did not exit')
    pal_open(pair); pal_type(pair, 'Directory')
    rows = pal_state(pair)['rows']
    pal_type(pair, 'Insert Path')
    rows += pal_state(pair)['rows']
    assert 'Go to Directory…' not in rows and 'Insert Path…' not in rows, rows
    pal_type(pair, '')
    out['exitedPaneRows'] = rows
    pair.js('(function(){window._wbPalette.close(false);return 1})()')
    # ⌥⌘W is Close Tab: the selected tab closes on both sides (the other tab stays).
    out['closeTabKey'] = pair.js("""(function(){window._wbPal.focusActivePaneTerm();var e=new KeyboardEvent('keydown',{key:'w',code:'KeyW',metaKey:true,altKey:true,bubbles:true,cancelable:true});
      (document.activeElement||document.body).dispatchEvent(e);return e.defaultPrevented})()""")
    assert out['closeTabKey'], 'the page did not catch ⌥⌘W'
    pair.driver.expect(lambda w: len(w['tabs']) == 1, 'the app closed the tab', timeout=8)
    out['tabsAfterCloseTab'] = len(pair.driver.window()['tabs'])
    pair.follow_desktop()
    return out


@scenario('keys', web={'fugue.wt.tabStyle': 'above'}, page=keys_page)
def keys(d):
    """Two tabs, the first of two panes; the page's ⌘R, ⌘P, ⌥⇧⌘arrow, ⌃⌘I, the exited pane's rows
    (the app needs no action) and ⌥⌘W, which closes the first tab on both sides."""
    first = d.window()['tabs'][0]['id']
    d.op('newTab'); d.op('selectTab', tab=first)
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['tabs']) == 2 and len(selected_tab(w)['panes']) == 2, 'two tabs, the first of two panes')


def prompts_page(pair):
    """Jump to Previous / Next Prompt (⌘↑ / ⌘↓): marks from the shell's prompts, also from a
    reloaded page's snapshot; the view's top lands on each prompt in turn."""
    block = server_block(pair.js('window._wbPal.focusedPaneId()'))
    for i in range(3):
        pair.cli('send', '-b', block, '--enter', "printf '\\033]133;A\\007$ prompt-%d\\n'; seq 1 40" % i)
        time.sleep(0.4)
    time.sleep(0.6)
    pair.ab('reload')
    wait_page(pair, 'window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1', timeout=10)
    time.sleep(1.2)
    wait_page(pair, "!!(window._wbPalette||(window._wbLoadPalette(),false))", timeout=8)
    tops = []
    pair.js("(function(){var t=window._wbPrimarySession.term;t.focus();t.scrollToBottom();return 1})()")
    for d in (-1, -1, 1):
        page_key(pair, 'ArrowUp' if d < 0 else 'ArrowDown', meta=True, code='ArrowUp' if d < 0 else 'ArrowDown')
        time.sleep(0.15)
        tops.append(pair.js("(function(){var b=window._wbPrimarySession.term.buffer.active;return b.getLine(b.viewportY).translateToString(true)})()"))
    # Relative to the top of the view, as the app's scroll-to-prompt: from the bottom, the last
    # prompt above the view's top, then the one before it, then forward again.
    n = [int(t.split('prompt-')[1][:1]) if 'prompt-' in t else -1 for t in tops]
    assert n[0] >= 0 and n[1] == n[0] - 1 and n[2] == n[0], tops
    return {'topLines': tops}


@scenario('jump-prompt', web={'fugue.wt.tabStyle': 'above'}, page=prompts_page)
def jump_prompt(d):
    """Three prompts in the shell, the page reloaded, then ⌘↑ ⌘↑ ⌘↓ in the page."""


def move_and_close_tabs_page(pair):
    """Move Pane to New Tab and Close Other Tabs from the page's palette: the app follows both."""
    pal_command(pair, 'Move Pane to New Tab')
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and len(pair.driver.window()['tabs']) < 3: time.sleep(0.2)
    tabs_after_move = len(pair.driver.window()['tabs'])
    pair.js("window.confirm=function(){return true},1")
    pal_command(pair, 'Close Other Tabs')
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline and len(pair.driver.window()['tabs']) > 1: time.sleep(0.2)
    tabs_after_close = len(pair.driver.window()['tabs'])
    assert tabs_after_move == 3 and tabs_after_close == 1, (tabs_after_move, tabs_after_close)
    return {'tabsAfterMove': tabs_after_move, 'tabsAfterClose': tabs_after_close}


@scenario('move-pane-close-tabs', web={'fugue.wt.tabStyle': 'above'}, page=move_and_close_tabs_page)
def move_pane_close_tabs(d):
    """Two tabs, the first split; the page moves a pane to a new tab, then closes the other tabs."""
    d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
    first = d.window()['tabs'][0]['id']
    d.op('selectTab', tab=first)
    d.op('split', axis='columns')
    d.expect(lambda w: len(selected_tab(w)['panes']) == 2, 'two panes in the first tab')

def hosts_float_page(pair):
    """The page floats devbox-a's focused pane (its server keeps the layer, as the app does): the
    page draws the layer and the app, connected to devbox-a itself, floats the same pane."""
    pane = pair.js('location.pathname').rstrip('/').split('/')[-1]
    assert pane.endswith('@' + pair.host_ids['devbox-a'].lower()), f'the page shows {pane}, not a devbox-a pane'
    pair.js("(function(){var b=[].filter.call(document.querySelectorAll('.pane-card.focused .pane-act'),function(x){return /Float|浮动/.test(x.title)})[0];b.click();return 1})()")
    wait_page(pair, "!!(document.querySelector('.fl-group'))", timeout=8, what='the floating layer drawn')
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline and not desktop_floating(pair): time.sleep(0.2)
    floating = [p['id'] for p in desktop_floating(pair)]
    assert floating, 'the app did not float the pane'
    layers = [w.get('floating', []) for s in socket_rpc(pair.remote_sock, 'session.list', {})['sessions'] for w in s['windows']]
    assert any(layers), 'devbox-a keeps no layer'
    return {'pane': pane, 'desktopFloating': floating, 'state': float_state(pair)}


@scenario('hosts-float', web={'fugue.wt.tabStyle': 'left'}, page=hosts_float_page)
def hosts_float(d):
    """devbox-a's "Far" on both sides, split right in the app; the page floats a pane there."""
    hosts_remote_tab(d)
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes in Far')
    # The host's new pane runs its default shell (zsh): bash, like Far's first pane, so both
    # panes show a "$" prompt (the app's settle check waits for one in every pane).
    pair = CURRENT['pair']
    far = next(s for s in socket_rpc(pair.remote_sock, 'session.list', {})['sessions'] if s['label'] == 'Far')
    for block in far['windows'][0]['blocks'][1:]:
        socket_rpc(pair.remote_sock, 'block.write', {'block_id': block['block_id'], 'data': 'exec /bin/bash --norc --noprofile\r'})
    time.sleep(1.0)


def hosts_directory_page(pair):
    """Go to Directory on devbox-a's pane: the host's folders (asked of devbox-a through this Mac's
    server), the folder itself first."""
    wait_page(pair, "(function(){var at=window._wbPal.locateId(window._wbPal.focusedPaneId());return at&&/@/.test(at.pane.id)&&/\\/fixture$/.test(at.pane.path)})()",
              timeout=10, what='devbox-a pane in the fixture folder')
    pal_command(pair, 'Go to Directory')
    wait_page(pair, "window._wbPalette.state().rows.length>=4", what='folders listed')
    st = pal_state(pair)
    assert st['chip'] == 'Go to Directory' and st['rows'] == ['fixture', 'alpha', 'beta', 'gamma'], st
    return {'query': st['query'], 'rows': st['rows']}


def hosts_directory_again(pair):
    pal_command(pair, 'Go to Directory')
    wait_page(pair, "window._wbPalette.state().rows.length>=4", what='folders listed')


@scenario('hosts-directory', web={'fugue.wt.tabStyle': 'left'}, page=hosts_directory_page)
def hosts_directory(d):
    """devbox-a's "Far" on both sides, in the fixture folder: Go to Directory lists alpha, beta, gamma."""
    hosts_remote_tab(d)
    pair = CURRENT['pair']
    far = next(s for s in socket_rpc(pair.remote_sock, 'session.list', {})['sessions'] if s['label'] == 'Far')
    socket_rpc(pair.remote_sock, 'block.write', {'block_id': far['windows'][0]['blocks'][0]['block_id'], 'data': f'cd {fr.FIXTURE}/fixture && clear\r'})
    time.sleep(0.8)
    desktop_palette(d, page='goToDirectory')
    d.expect(lambda w: w['palette']['rows'] == ['fixture', 'alpha', 'beta', 'gamma'], 'fixture folders')


def hosts_insert_path_page(pair):
    """Insert Path on devbox-a's pane: the host's folders and files (asked of devbox-a through this
    Mac's server, `fs.list_dirs` with `files`), as a pane of this Mac lists them."""
    wait_page(pair, "(function(){var at=window._wbPal.locateId(window._wbPal.focusedPaneId());return at&&/@/.test(at.pane.id)})()",
              timeout=10, what='devbox-a pane')
    folder = Path(os.path.realpath(pair.out / 'remote-insert'))
    (folder / 'sub dir').mkdir(parents=True, exist_ok=True)
    (folder / 'Far File.txt').write_text('x')
    pal_command(pair, 'Insert Path')
    wait_page(pair, "window._wbPalette.isOpen()&&window._wbPalette.state().page==='insertPath'", what='Insert Path did not open')
    pal_type(pair, str(folder) + '/')
    wait_page(pair, "window._wbPalette.state().rows.indexOf('Far File.txt')>=0", what='no files listed on the host')
    st = pal_state(pair)
    assert st['rows'] == ['remote-insert', 'sub dir', 'Far File.txt'], st
    # Closed for the captures (the list above is the check; the app's palette is not open).
    pair.js('(function(){window._wbPalette.close(false);return 1})()')
    time.sleep(0.4)
    return {'chip': st['chip'], 'rows': st['rows']}


@scenario('hosts-insert-path', web={'fugue.wt.tabStyle': 'left'}, page=hosts_insert_path_page)
def hosts_insert_path(d):
    """devbox-a's "Far" on both sides; the page's Insert Path lists the host's files with its folders."""
    hosts_remote_tab(d)


def activity_session_page(pair):
    """Show Activity by Session: the session list with only the tabs reporting activity."""
    pair.js("(function(){window._wbLoadPalette(function(){window._wbPalette.run('showActivityBySession')});return 1})()")
    wait_page(pair, "document.querySelectorAll('#nav-panel .nav-session-group .nav-item').length===1&&!document.querySelector('#nav-panel .dk-act-group')",
              what='one tab in the session list')
    rows = pair.js("[].map.call(document.querySelectorAll('#nav-panel .nav-item .nav-title'),function(r){return r.textContent})")
    return {'rows': rows}


def activity_session_again(pair):
    if pair.js("document.querySelectorAll('#nav-panel .nav-item').length")!=1:
        pair.js("(function(){window._wbLoadPalette(function(){window._wbPalette.run('showActivityBySession')});return 1})()")
    time.sleep(0.4)


@scenario('activity-session', web={'fugue.wt.tabStyle': 'left'}, page=activity_session_page)
def activity_session(d):
    """Left sidebar, three tabs, one waiting for approval: Show Activity by Session on both sides
    (the session keeps only that tab)."""
    d.op('tabStyle', value='left'); d.op('newTab'); d.op('newTab')
    d.expect(lambda w: len(w['tabs']) == 3 and w['tabStyle'] == 'left', 'three tabs, left')


def find_history_page(pair):
    """⌘F for a line the page's 10,000 lines no longer hold: the History Matches panel (the server
    searched its scrollback). The app finds the same line in its own scrollback (its count, no
    panel): the panel is web-only here, a proof of the panel rather than a comparison."""
    block = server_block(pair.js("location.pathname.split('/').pop()"))
    pair.cli('send', '-b', block, '--enter', 'echo needle-far-back; echo after-the-needle; seq 1 10500')
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline and pair.js("window._wbPrimarySession.term.buffer.normal.length")<10010: time.sleep(0.2)
    time.sleep(1.0)
    page_key(pair, 'f', meta=True)
    pair.js("(function(){var i=document.querySelector('.dk-find input');i.value='needle-far';i.dispatchEvent(new Event('input'));return 1})()")
    wait_page(pair, "!!document.querySelector('.hi-panel .hi-row')", timeout=8, what='history matches')
    return {'count': pair.js("document.querySelector('.dk-find .dk-count').textContent"),
            'rows': pair.js("[].map.call(document.querySelectorAll('.hi-panel .hi-m'),function(r){return r.textContent})"),
            'title': pair.js("document.querySelector('.hi-panel .hi-title').textContent")}


def find_history_again(pair):
    if not pair.js("!!document.querySelector('.hi-panel .hi-row')"):
        page_key(pair, 'f', meta=True)
        pair.js("(function(){var i=document.querySelector('.dk-find input');i.value='needle-far';i.dispatchEvent(new Event('input'));return 1})()")
        wait_page(pair, "!!document.querySelector('.hi-panel .hi-row')", timeout=8, what='history matches')
    time.sleep(0.3)


@scenario('find-history', web={'fugue.wt.tabStyle': 'above'}, page=find_history_page)
def find_history(d):
    """The find bar with History Matches (web) beside the app's find bar on the same query."""
    d.op('find')


# Scenarios whose page state does not survive the page following the app's appearance (a
# reload): set it again before each capture.

# Phase 7 look and behaviour rows: each setting changed from the web palette (state and effect
# checked in the page), and a set of them changed in the app that the page follows (desktop layer).
LOOK_STATE = """(function(){var s=window._wbPrimarySession,t=s&&s.term,o=t&&t.options,b=document.body,cs=getComputedStyle(document.documentElement);
  var card=document.querySelector('#pane-stage .pane-card.focused'),other=document.querySelector('#pane-stage .pane-card:not(.focused)');
  var row=document.querySelector('#nav-panel .nav-item>.nav-row'),tile=document.querySelector('#nav-panel .nav-row .nav-icon-tile,.tab-cap .nav-icon-tile');
  var stack=document.querySelector('#nav-panel .nav-row .nav-icon-stack,.tab-cap .nav-icon-stack'),z=document.querySelector('#pane-stage .pane-card.focused .pane-act.p3');
  var pal=[].filter.call(document.querySelectorAll('[data-act="palette"]'),function(x){return x.offsetParent})[0],after=other&&getComputedStyle(other,'::after');
  return {prefs:window._wbPrefs.get(),win:cs.getPropertyValue('--wt-win').trim(),bg:cs.getPropertyValue('--wt-bg').trim(),inact:cs.getPropertyValue('--wt-inact').trim(),
    dim:cs.getPropertyValue('--wb-dim').trim(),dimA:cs.getPropertyValue('--wb-dim-a').trim(),nodim:b.classList.contains('wb-nodim'),blurred:b.classList.contains('wb-blurred'),
    overlay:after?{display:after.display,opacity:after.opacity,bg:after.backgroundColor}:null,
    border:card?getComputedStyle(card,'::before').borderTopColor:null,borderOn:b.classList.contains('wb-border'),
    sideFont:row?getComputedStyle(row).fontSize:null,tileFilter:tile?getComputedStyle(tile).filter:null,stackShown:stack?getComputedStyle(stack).display!=='none':null,
    paletteBtn:!!pal,zoomBtn:z?getComputedStyle(z).display!=='none':null,
    contrast:o&&o.minimumContrastRatio,bold:o&&o.fontWeightBold,smooth:o&&o.smoothScrollDuration,meta:o&&o.macOptionIsMeta,
    lineHeight:t&&t._core.optionsService.rawOptions.lineHeight,noItalic:!!(s&&s._wbNoItalic),joiner:s?s._wbJoiner:null,
    theme:o?{bg:o.theme.background,fg:o.theme.foreground,selFg:o.theme.selectionForeground||null,selBg:o.theme.selectionBackground||null}:null,
    blinkMs:window._wbLook?window._wbLook.blinkMs():null,focused:window._wbPal&&window._wbPal.focusedPaneId(),
    customize:window._wbPalettePages.customize?{palette:window._wbPalettePages.customize('tabButton','palette',1),zoom:window._wbPalettePages.customize('paneButton','zoom',1),
      glass:window._wbPalettePages.customize('interface','glass',1),classic:window._wbPalettePages.customize('interface','classic',1),tint:window._wbPalettePages.customize('tint','toggle',1)}:null}})()"""


def look_state(pair):
    return pair.js(LOOK_STATE)


def look_wait(pair, test, what, timeout=6):
    deadline, st = time.monotonic() + timeout, None
    while time.monotonic() < deadline:
        st = look_state(pair)
        try:
            if test(st): return st
        except (KeyError, TypeError): pass
        time.sleep(0.15)
    raise AssertionError(f'{what}: {json.dumps(st)[:1500]}')


def look_reset(pair, keys):
    pair.js(f"(function(){{var o={{}};{json.dumps(keys)}.forEach(function(k){{o[k]=null}});window._wbPrefs.set(o);return 1}})()")
    time.sleep(0.4)


def look_choose(pair, command, option):
    """A choice row from the command list, then its option (typed, the first row, Enter)."""
    pal_command(pair, command)
    pal_type(pair, option)
    rows = pal_state(pair)['rows']
    assert rows and rows[0] == option, f'{command} › {option}: {rows}'
    pal_key(pair, 'Enter')
    time.sleep(0.4)


def look_web_shot(pair, name):
    shot = pair.out / 'look' / f'{name}.png'
    shot.parent.mkdir(parents=True, exist_ok=True)
    pair.ab('screenshot', str(shot))
    return str(shot)


def look_from_web_page(pair):
    """Every look and behaviour row from the web palette: its state, its effect, the server's web
    layer, and back to the desktop's value."""
    checks, light = {}, look_state(pair)
    assert light['prefs'].get('tint') is not False and light['nodim'] is False, light
    pal_open(pair)
    rows = pal_state(pair)['rows']
    want_rows = ['Change Interface Style', 'Disable Autobalance Splits', 'Enable Focus Follows Mouse', 'Show Border on Active Pane',
                 'Disable Text Contrast Correction', 'Change Tab Icon Count', 'Change Tab Icon Color', 'Change Sidebar Text Size',
                 'Change Inactive Pane Fade', 'Enable Smooth Scrolling', 'Selection Foreground',
                 'Selection Background', 'Set copy on selection', 'Disable Terminal Font Ligatures', 'Change Bold and Italic Style',
                 'Change Option Key Behavior', 'Enable Force Cursor Style', 'Tint with theme', 'Copy Web Shell URL', 'Open Web Shell in Browser']
    missing = [r for r in want_rows if r not in rows] + ([] if any(r.endswith('Fade Panes for Inactive Windows') for r in rows) else ['Fade Panes for Inactive Windows'])
    assert not missing, f'not in the command list: {missing}'
    checks['rows'] = len(rows)
    steps = [
        ('Tint with theme', None, lambda s: s['prefs']['tint'] is False and s['win'] in ('#ececee', '#242426') and s['customize']['tint'] is False, ['tint']),
        ('Change Interface Style', 'Glass', lambda s: s['prefs']['interfaceStyle'] == 'glass' and s['bg'] in ('#f8f8fa', '#303033') and s['theme']['bg'] == s['bg']
            and s['customize']['glass'] is True and s['customize']['classic'] is False, ['interfaceStyle']),
        ('Selection Background', 'Cell Foreground', lambda s: s['theme']['selBg'] == s['theme']['fg'], ['selectionBg']),
        ('Selection Foreground', 'Cell Background', lambda s: s['theme']['selFg'] == s['theme']['bg'], ['selectionFg']),
        ('Change Bold and Italic Style', 'Neither', lambda s: s['bold'] == 'normal' and s['noItalic'], ['boldItalic']),
        ('Change Option Key Behavior', 'Sends Alt', lambda s: s['meta'] is True, ['optionKey']),
        ('Disable Text Contrast Correction', None, lambda s: s['contrast'] == 1, ['textContrast']),
        ('Enable Smooth Scrolling', None, lambda s: s['smooth'] == 125, ['smoothScrolling']),
        ('Change Cursor Blink Interval', 'Fast', lambda s: s['blinkMs'] == 250, ['cursorBlink', 'blinkMs']),
        ('Show Border on Active Pane', None, lambda s: s['borderOn'] and s['border'] not in (None, 'rgba(0, 0, 0, 0)'), ['activeBorder']),
        ('Change Tab Icon Count', '0', lambda s: s['stackShown'] is False, ['tabIconCount']),
        ('Change Tab Icon Color', 'Never', lambda s: s['tileFilter'] == 'grayscale(1)', ['tabIconColor']),
        ('Change Sidebar Text Size', '15 pt', lambda s: s['sideFont'] == '15px', ['sidebarTextSize']),
        ('Change Inactive Pane Fade', 'Off', lambda s: s['nodim'] and s['overlay']['display'] == 'none', ['inactiveFade']),
        ('Change Inactive Pane Fade', 'Content', lambda s: not s['nodim'] and s['dim'].lower() == s['inact'].lower() and abs(float(s['dimA']) - (0.4 if s['bg'] > '#7' else 0.3)) < 0.05, ['inactiveFade']),
        ('Disable Autobalance Splits', None, lambda s: s['prefs']['autobalance'] is False, ['autobalance']),
        ('Enable Force Cursor Style', None, lambda s: s['prefs']['forceCursor'] is True, ['forceCursor']),
        ('Set copy on selection', 'On', lambda s: s['prefs']['copyOnSelect'] is True, ['copyOnSelect']),
    ]
    for command, option, test, keys in steps:
        if option is None: pal_command(pair, command)
        else: look_choose(pair, command, option)
        st = look_wait(pair, test, f'{command} › {option}')
        layers = server_call(pair, 'webshell.get_prefs', {})
        assert any(k in layers['web'] for k in keys), f'{command}: not in the server web layer: {layers["web"]}'
        checks[f'{command} › {option}' if option else command] = 'ok'
        look_reset(pair, keys)
    # Line height below 0 % (the palette takes down to -25 %).
    pal_command(pair, 'Change Line Height'); pal_type(pair, '-20')
    assert pal_state(pair)['rows'] == ['Set Line Height to -20%']
    pal_key(pair, 'Enter')
    look_wait(pair, lambda s: abs(s['lineHeight'] - 0.8) < 1e-6, 'line height -20 %')
    checks['lineHeight -20%'] = 'ok'
    look_reset(pair, ['lineHeight'])
    look_wait(pair, lambda s: s['lineHeight'] == 1, 'line height back to 0 %')
    # Behaviours: italic dropped by the parser, DECSCUSR ignored, copy on mouse-up, focus follows the pointer.
    pair.js("(function(){window._wbPrefs.set({boldItalic:'neither',forceCursor:true,copyOnSelect:true,focusFollowsMouse:true});return 1})()")
    time.sleep(0.5)
    behaviour = pair.js("""(function(){var s=window._wbPrimarySession,t=s.term,b=t.buffer.active;
      return new Promise(function(res){t.write('\\x1b[3mI\\x1b[23m\\x1b[5 q',function(){
        var y=b.cursorY+b.baseY,cell=b.getLine(y).getCell(Math.max(0,b.cursorX-1));
        var copied=null,orig=navigator.clipboard&&navigator.clipboard.writeText;
        try{navigator.clipboard.writeText=function(x){copied=x;return Promise.resolve();};}catch(_e){}
        t.selectAll();t.element.dispatchEvent(new MouseEvent('mouseup',{bubbles:true}));
        setTimeout(function(){try{navigator.clipboard.writeText=orig;}catch(_e){}t.clearSelection();
          var other=document.querySelector('#pane-stage .pane-card:not(.focused) .pane-term-host'),before=window._wbPal.focusedPaneId();
          if(other)other.dispatchEvent(new MouseEvent('mousemove',{bubbles:true,clientX:10,clientY:10}));
          setTimeout(function(){res({italic:cell?cell.isItalic():-1,cursorStyle:t._core.coreService.decPrivateModes.cursorStyle||null,
            copied:copied?copied.length:0,focusMoved:window._wbPal.focusedPaneId()!==before});},300);},200);});});})()""")
    assert behaviour['italic'] == 0 and behaviour['cursorStyle'] is None and behaviour['copied'] > 0 and behaviour['focusMoved'], behaviour
    checks['behaviour'] = behaviour
    look_reset(pair, ['boldItalic', 'forceCursor', 'copyOnSelect', 'focusFollowsMouse'])
    # Fade Panes for Inactive Windows (the passive app turns it off; on here from the page): the
    # page losing focus fades every pane; turned off, nothing.
    pal_command(pair, 'Enable Fade Panes for Inactive Windows')
    look_wait(pair, lambda s: s['prefs']['fadeInactiveWindows'] is True, 'fade for inactive windows on')
    pair.js("window.dispatchEvent(new Event('blur'))")
    st = look_wait(pair, lambda s: s['blurred'], 'page blur fades the panes')
    pair.js("window.dispatchEvent(new Event('focus'))")
    look_wait(pair, lambda s: not s['blurred'], 'page focus restores them')
    pal_command(pair, 'Disable Fade Panes for Inactive Windows')
    pair.js("window.dispatchEvent(new Event('blur'))")
    st = look_wait(pair, lambda s: not s['blurred'] and s['prefs']['fadeInactiveWindows'] is False, 'no fade when turned off')
    pair.js("window.dispatchEvent(new Event('focus'))")
    look_reset(pair, ['fadeInactiveWindows'])
    checks['windowFade'] = 'ok'
    # Customize View: the toolbar's menu with real check marks; Command Palette and Zoom Pane hidden.
    pair.js("(function(){window._wbPalettePages.customize('tabButton','palette');window._wbPalettePages.customize('paneButton','zoom');return 1})()")
    st = look_wait(pair, lambda s: s['paletteBtn'] is False and s['zoomBtn'] is False and s['customize']['palette'] is False, 'customize buttons')
    look_reset(pair, ['tabButton.commandPalette', 'paneButton.zoomPane'])
    checks['customize'] = 'ok'
    # Border on Active Pane, Move (a Settings choice the app sends): one border on the focused pane.
    pair.js("(function(){window._wbPrefs.set({activeBorder:true,activeBorderAnimation:'move'});return 1})()")
    time.sleep(0.8)
    moved = pair.js("""(function(){var b=document.getElementById('wb-border'),c=document.querySelector('#pane-stage .pane-card.focused');
      if(!b||!c)return null;var x=b.getBoundingClientRect(),y=c.getBoundingClientRect();
      return {shown:getComputedStyle(b).display!=='none',dx:Math.abs(x.left-y.left)+Math.abs(x.top-y.top)+Math.abs(x.width-y.width)+Math.abs(x.height-y.height)}})()""")
    assert moved and moved['shown'] and moved['dx'] < 2, moved
    look_reset(pair, ['activeBorder', 'activeBorderAnimation'])
    checks['borderMove'] = moved
    # The Web Shell rows: the permanent link (only its shape is checked; it is never printed).
    link = pair.js("""(function(){return new Promise(function(res){var orig=navigator.clipboard.writeText;
      navigator.clipboard.writeText=function(x){navigator.clipboard.writeText=orig;res(/\\/w\\?token=[0-9a-f]{20,}$/.test(x)&&x.indexOf(location.origin)===0);return Promise.resolve();};
      window._wbPalette.open();setTimeout(function(){var i=document.querySelector('#pal input');i.value='Copy Web Shell URL';i.dispatchEvent(new Event('input'));
        i.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}));},300);setTimeout(function(){res('timeout')},3000);});})()""")
    assert link is True, link
    checks['copyWebShellURL'] = 'ok'
    # A set for the eye, light and dark: untinted, Content fade, the border, grey icons, 15 pt sidebar.
    shots = {}
    pair.js("(function(){window._wbPrefs.set({tint:false,inactiveFade:'content',activeBorder:true,tabIconColor:'never',sidebarTextSize:15,lineHeight:-20});return 1})()")
    time.sleep(0.8)
    shots['light'] = look_web_shot(pair, 'web-set-light')
    pair.set_appearance('dark')
    time.sleep(0.6)
    st = look_state(pair)
    assert st['win'] == '#242426' and st['prefs']['inactiveFade'] == 'content', st
    shots['dark'] = look_web_shot(pair, 'web-set-dark')
    pair.set_appearance('light')
    look_reset(pair, ['tint', 'inactiveFade', 'activeBorder', 'tabIconColor', 'sidebarTextSize', 'lineHeight'])
    checks['shots'] = shots
    return checks


def look_from_web_again(pair):
    pass


@scenario('look-from-web', web={'fugue.wt.tabStyle': 'left'}, page=look_from_web_page)
def look_from_web(d):
    """Two panes, sidebar on the left; the page changes each look and behaviour row from its palette."""
    d.op('tabStyle', value='left')
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')


LOOK_DESKTOP = {'tint': 'false', 'inactiveFade': 'content', 'activeBorder': 'true', 'tabIconColor': 'never', 'sidebarTextSize': '15',
                'lineHeight': '-40', 'textContrast': 'false', 'tabButton.commandPalette': 'false', 'paneButton.zoomPane': 'false'}


def look_from_desktop_page(pair):
    """The app's settings reach the page through the server's desktop layer, with their effects."""
    st = look_wait(pair, lambda s: s['prefs'].get('tint') is False and s['prefs'].get('inactiveFade') == 'content' and s['prefs'].get('lineHeight') == -40,
                   'desktop layer arrived', timeout=10)
    layers = server_call(pair, 'webshell.get_prefs', {})
    for key, value in LOOK_DESKTOP.items():
        want = {'true': True, 'false': False}.get(value, value)
        if key in ('sidebarTextSize', 'lineHeight'): want = int(value)
        assert layers['desktop'].get(key) == want and key not in layers['web'], (key, layers['desktop'].get(key), layers['web'])
    st = look_wait(pair, lambda s: s['win'] in ('#ececee', '#242426') and not s['nodim'] and s['dim'].lower() == s['inact'].lower() and s['borderOn']
                   and s['tileFilter'] == 'grayscale(1)' and s['sideFont'] == '15px' and abs(s['lineHeight'] - 0.6) < 1e-6 and s['contrast'] == 1
                   and s['paletteBtn'] is False and s['zoomBtn'] is False and s['customize']['palette'] is False
                   and s['customize']['tint'] is False, 'the page draws the desktop\'s settings')
    return {'desktopLayer': {k: layers['desktop'].get(k) for k in ('tint', 'inactiveFade', 'activeBorder', 'tabIconColor', 'sidebarTextSize', 'lineHeight',
                                                                   'textContrast', 'tabButton.commandPalette', 'paneButton.zoomPane', 'activeBorderHex')},
            'page': {k: st[k] for k in ('win', 'dim', 'dimA', 'border', 'tileFilter', 'sideFont', 'lineHeight', 'contrast', 'paletteBtn', 'zoomBtn', 'blinkMs')}}


@scenario('look-from-desktop', web={'fugue.wt.tabStyle': 'left'}, page=look_from_desktop_page)
def look_from_desktop(d):
    """Untinted chrome, Content fade, Border on Active Pane, grey tab icons, 15 pt sidebar text,
    -40 % line height, no text contrast, Command Palette and Zoom Pane buttons hidden: set in the
    app, followed by the page."""
    d.op('tabStyle', value='left')
    d.op('split', axis='columns')
    d.expect(lambda w: len(w['panes']) == 2, 'two panes')
    for key, value in LOOK_DESKTOP.items():
        d.op('toggle', value=f'lookSetting:{key}={value}')


# `font-glyphs`: the terminal's text as the app draws it and as the page does, line for line.
def _octal(text):
    """printf's format for `text`: ASCII as is (% doubled), everything else as octal UTF-8 bytes, so
    the command line itself stays ASCII."""
    return ''.join(c.replace('%', '%%') if c.isascii() and c.isprintable() and c not in "'\\" else ''.join(f'\\{b:03o}' for b in c.encode()) for c in text)


FONT_LINES = [
    'The quick brown fox jumps over the lazy dog 0123456789 {}[]()<>/|~=+-_*&^$#@!?;:,.',
    '\x1b[1mBold: The quick brown fox jumps over the lazy dog 0123456789 {}[]()<>\x1b[0m',
    # A powerline prompt: folder, separators, branch, then an arrow and a check mark.
    '\x1b[30;47m  ~/repos/Fugue \x1b[37;44m  main \x1b[0m\x1b[34m\x1b[0m ↓1 ✔ \x1b[7m ok \x1b[0m',
    # Nerd Font icons alone (Font Awesome, Devicons, Octicons, Material Design, Powerline extra) and its non-PUA symbols.
    '      \U000f0219 \U000f024b   ⏻ ☰ ⭘ | ❯ ♥ ⚡',
    'CJK: 中文字符 终端混排 ASCII 日本語かな 한국어 。，',
    '\x1b[3mItalic text\x1b[0m \x1b[4munderlined\x1b[0m \x1b[2mdim\x1b[0m \x1b[31mred\x1b[32m green\x1b[34m blue\x1b[0m',
]


def font_geometry(pair):
    """The printed rows' rect on each side, in screenshot pixels: the app's first cell (pane view
    plus cellRect) and cell size; the page's `.xterm-screen` and xterm's cell size."""
    window = pair.driver.window()
    pane = next(p for p in window['panes'] if p['focused'])
    first, actual, cell = pane['firstCell'], pane['actual'], pane['cellSize']
    rows = len(FONT_LINES)
    width = 86 * cell['width']
    desktop = [actual['x'] + first['x'], actual['y'] + first['y'], width, rows * cell['height']]
    page = pair.js("""(function(){var s=window._wbPrimarySession,t=s.term,d=t._core._renderService.dimensions.css.cell,
        r=t.element.querySelector('.xterm-screen');
        var b=r.getBoundingClientRect(),f=null;document.fonts.forEach(function(x){if(x.family.replace(/"/g,'')==='SymbolsNF')f=x.status;});
        return {x:b.left,y:b.top,cw:d.width,ch:d.height,font:t.options.fontFamily,size:t.options.fontSize,lineHeight:t.options.lineHeight,
          letterSpacing:t.options.letterSpacing,symbols:f,
          rows:[0,1,2,3,4,5].map(function(i){var l=t.buffer.active.getLine(i);return l?l.translateToString(true):'';})};})()""")
    web = [page['x'], page['y'], 86 * page['cw'], rows * page['ch']]
    return {'desktop': {'rect': desktop, 'cell': cell, 'font': pane.get('fontName'), 'fallbacks': pane.get('fallbackFonts')},
            'web': {'rect': web, **page}}


def font_glyphs_page(pair):
    """The page shows the lines the app shows (its terminal text against `fugue capture`), and
    fetched the symbols font for them (its face `loaded`)."""
    pane = selected_tab(pair.driver.window())['focused']
    app = [l.rstrip() for l in pair.cli('capture', '-b', server_block(pane)).split('\n')[:len(FONT_LINES)]]
    page = pair.js("[0,1,2,3,4,5].map(function(i){var l=window._wbPrimarySession.term.buffer.active.getLine(i);return l?l.translateToString(true).replace(/\\s+$/,''):''})")
    assert page == app, f'page rows {page} != app rows {app}'
    wait_page(pair, "(function(){var f=null;document.fonts.forEach(function(x){if(x.family.replace(/\"/g,'')==='SymbolsNF')f=x.status;});return f==='loaded'})()",
              timeout=10, what='the page did not load the symbols font')
    time.sleep(0.5)
    pair.font_checks = [{'appearance': 'light', 'appRows': app, 'pageRows': page}]
    return pair.font_checks


def font_glyphs_again(pair):
    pair.font_geometry = font_geometry(pair)


def font_glyphs_after(pair, shot):
    """Crops the printed rows from both captures: desktop above, web below, their difference, at 2x."""
    from PIL import Image, ImageChops
    g = pair.font_geometry
    def crop(path, rect):
        image = fr.srgb(Image.open(path))
        x, y, w, h = [round(v * SCALE) for v in rect]
        return image.crop((x, y, x + w, y + h))
    a, b = crop(shot['desktop'], g['desktop']['rect']), crop(shot['web'], g['web']['rect'])
    size = (max(a.width, b.width), max(a.height, b.height))
    a2, b2 = Image.new('RGB', size, 'white'), Image.new('RGB', size, 'white')
    a2.paste(a, (0, 0)); b2.paste(b, (0, 0))
    mask = ImageChops.difference(a2, b2).convert('L').point(lambda v: 255 if v > fr.CHANNEL_DELTA else 0)
    diff = Image.composite(Image.new('RGB', size, (255, 0, 64)), Image.blend(b2, Image.new('RGB', size, 'white'), 0.6), mask)
    sheet = Image.new('RGB', (size[0], size[1] * 3 + 8), (128, 128, 128))
    for i, image in enumerate((a2, b2, diff)): sheet.paste(image, (0, i * (size[1] + 4)))
    out = Path(shot['side']).with_name(f"{shot['name']}-{shot['appearance']}-rows.png")
    sheet.save(out)
    for side, image in (('desktop', a), ('web', b)): image.save(out.with_name(f"{shot['name']}-{shot['appearance']}-{side}-rows.png"))
    changed = mask.histogram()[255]
    return {'appearance': shot['appearance'], 'renderer': pair.renderer, 'crop': str(out), 'rowsChangedShare': round(changed / (size[0] * size[1]), 4), **g}


@scenario('font-glyphs', web={'fugue.wt.tabStyle': 'above'}, page=font_glyphs_page)
def font_glyphs(d):
    """The terminal's text both ways, at the app's font and size: plain ASCII, bold, a powerline
    prompt with Nerd Font icons (folder, branch) and separators, ↓ and ✔, more Nerd Font icons and
    the font's non-private-use symbols, CJK, then italic, underline, dim and colours. The page
    fetches the app's Symbols Nerd Font for the icons; the report crops the printed rows from both."""
    pair = CURRENT['pair']
    pane = selected_tab(d.window())['focused']
    fmt = '\\n'.join(_octal(line) for line in FONT_LINES)
    server_call(pair, 'block.write', {'block_id': server_block(pane), 'data': f"clear; printf '{fmt}\\n'\r"})
    time.sleep(1.0)
# The 16 ANSI colours: the page paints them with the theme the app gave it, as the app does
# (libghostty's built-in palette in the server's VT snapshot used to repaint them), and a colour a
# program sets with OSC 4 shows the same on both sides, live and after the page attaches again.

ANSI_LINE = "clear; for i in $(seq 0 15); do printf '\\033[38;5;%sm██' $i; done; printf '\\033[0m\\n'\r"
ANSI_SET, ANSI_SET_RGB = 4, (0xff, 0x88, 0x00)
ANSI_TOLERANCE = 6


def ansi_row(text):
    rows = [i for i, line in enumerate((text or '').split('\n')) if '████' in line]
    assert rows, f'no colour row in {text[-400:]!r}'
    return rows[0]


def ansi_desktop(pair, path):
    """Each colour's cell centre in the app window as composited on screen (sRGB)."""
    from PIL import Image
    w = pair.driver.window()
    pane = next(p for p in w['panes'] if p['id'] == selected_tab(w)['focused'])
    row = ansi_row(pane['viewport'])
    result = pair.driver.call({'op': 'screenshot', 'window': pair.driver.window_id})
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.exists(): path.unlink()
    time.sleep(0.25)
    subprocess.run(['screencapture', '-x', '-o', '-l', str(result['windowNumber']), str(path)], capture_output=True)
    if not path.exists(): shutil.copy(result['path'], path)
    image = fr.srgb(Image.open(path))
    scale = image.width / WIDTH
    a, c, cell = pane['actual'], pane['firstCell'], pane['cellSize']
    y = a['y'] + c['y'] + (row + 0.5) * cell['height']
    return [image.getpixel((int((a['x'] + c['x'] + (2 * i + 0.5) * cell['width']) * scale), int(y * scale)))[:3] for i in range(16)]


def ansi_web(pair, path):
    """Each colour's cell centre on the page (screenshot), and the colours xterm resolves them to."""
    from PIL import Image
    info = pair.js("""(function(){var s=window._wbPrimarySession,t=s.term,b=t.buffer.active,row=-1;
        for(var y=0;y<t.rows;y++){var l=b.getLine(b.viewportY+y);if(l&&l.translateToString(true).indexOf('████')>=0){row=y;break}}
        var r=t.element.querySelector('.xterm-screen').getBoundingClientRect(),d=t._core._renderService.dimensions.css.cell,
            c=t._core._themeService.colors.ansi,th=t.options.theme||{};
        var names=['black','red','green','yellow','blue','magenta','cyan','white','brightBlack','brightRed','brightGreen','brightYellow','brightBlue','brightMagenta','brightCyan','brightWhite'];
        return {row:row,x:r.left,y:r.top,w:d.width,h:d.height,xterm:c.slice(0,16).map(function(x){return x.css}),theme:names.map(function(n){return th[n]||null})}})()""")
    assert info['row'] >= 0, info
    path.parent.mkdir(parents=True, exist_ok=True)
    pair.ab('screenshot', str(path))
    image = fr.srgb(Image.open(path))
    scale = image.width / WIDTH
    y = info['y'] + (info['row'] + 0.5) * info['h']
    info['pixels'] = [image.getpixel((int((info['x'] + (2 * i + 0.5) * info['w']) * scale), int(y * scale)))[:3] for i in range(16)]
    return info


def hex_rgb(value):
    value = (value or '').lstrip('#')
    return tuple(int(value[i:i + 2], 16) for i in (0, 2, 4)) if len(value) >= 6 else None


def ansi_compare(pair, label, want_set=False, timeout=8):
    """Polls until the app and the page show the same 16 colours (and, with want_set, colour 4 is
    the program's); returns both lists. The page's own pixels must also be the colours xterm says."""
    out = pair.out / 'ansi'
    deadline, last = time.monotonic() + timeout, None
    while True:
        app = ansi_desktop(pair, out / f'{label}-desktop.png')
        web = ansi_web(pair, out / f'{label}-web.png')
        diffs = [i for i in range(16) if max(abs(a - b) for a, b in zip(app[i], web['pixels'][i])) > ANSI_TOLERANCE]
        setok = (not want_set) or all(max(abs(a - b) for a, b in zip(side[ANSI_SET], ANSI_SET_RGB)) <= ANSI_TOLERANCE for side in (app, web['pixels']))
        last = {'label': label, 'app': ['#%02x%02x%02x' % c for c in app], 'page': ['#%02x%02x%02x' % c for c in web['pixels']],
                'xterm': web['xterm'], 'theme': web['theme'], 'differ': diffs, 'programColourShown': setok if want_set else None}
        if not diffs and setok: break
        if time.monotonic() > deadline:
            raise AssertionError(f'ANSI colours differ ({label}): {json.dumps(last)}')
        time.sleep(0.5)
    # The page paints what xterm resolved; the unchanged entries are the theme's.
    for i in range(16):
        px, xc = web['pixels'][i], hex_rgb(web['xterm'][i])
        assert xc and max(abs(a - b) for a, b in zip(px, xc)) <= ANSI_TOLERANCE, (label, i, px, web['xterm'][i])
        if not (want_set and i == ANSI_SET) and web['theme'][i]:
            assert hex_rgb(web['xterm'][i]) == hex_rgb(web['theme'][i]), (label, i, web['xterm'][i], web['theme'][i])
    return last


def ansi_check(pair, appearance):
    """Defaults, then colour 4 set by a program (live, then after the page attaches again), then
    reset with OSC 104 (live, then after attaching again)."""
    block = server_block(selected_tab(pair.driver.window())['focused'])
    write = lambda data: server_call(pair, 'block.write', {'block_id': block, 'data': data})
    checks = [ansi_compare(pair, f'{appearance}-defaults')]
    write("printf '\\033]4;%d;#%02x%02x%02x\\007'\r" % (ANSI_SET, *ANSI_SET_RGB))
    checks.append(ansi_compare(pair, f'{appearance}-set-live', want_set=True))
    pair.follow_desktop()
    checks.append(ansi_compare(pair, f'{appearance}-set-attach', want_set=True))
    write("printf '\\033]104;%d\\007'\r" % ANSI_SET)
    checks.append(ansi_compare(pair, f'{appearance}-reset-live'))
    pair.follow_desktop()
    checks.append(ansi_compare(pair, f'{appearance}-reset-attach'))
    pair.ansi_checks[appearance] = checks
    return checks


def ansi_page(pair):
    pair.ansi_checks = {}
    ansi_check(pair, 'light')
    return pair.ansi_checks


def ansi_again(pair):
    if pair.js('window._wbThemeState?window._wbThemeState().appearance:""') == 'd' and 'dark' not in pair.ansi_checks:
        ansi_check(pair, 'dark')


@scenario('ansi-colors', web={'fugue.wt.tabStyle': 'above'}, page=ansi_page)
def ansi_colors(d):
    """One pane printing the 16 ANSI colours as blocks: each is the same colour in the app and on
    the page (the theme's), in light and dark; colour 4 set by a program with OSC 4 shows the same
    on both sides live and after the page attaches again, and so does its OSC 104 reset."""
    pair = CURRENT['pair']
    pane = d.window()['panes'][0]['id']
    server_call(pair, 'block.write', {'block_id': server_block(pane), 'data': ANSI_LINE})
    d.expect(lambda w: '████' in (w['panes'][0].get('viewport') or ''), 'the colour row', timeout=10)


AGAIN = {'feishu-tab-menu': feishu_tab_again, 'feishu-pane-menu': feishu_pane_again, 'relay-partner-menu': relay_partner_again,
         'relay-from-desktop': relay_desktop_again, 'relay-from-web': palette_relay_again,
         'menu-tab': tab_menu_again, 'menu-sidebar': sidebar_menu_again, 'menu-pane': pane_menus_again, 'switcher': switcher_again,
         'switcher-create': switcher_create_again, 'find-bar': find_again, 'activity': activity_again,
         'activity-popover': activity_popover_again, 'hover-card': hover_again, 'palette-root': palette_root_again,
         'palette-search': palette_search_again, 'palette-theme': palette_theme_again, 'palette-value-invalid': palette_value_again,
         'palette-blink': palette_blink_again, 'palette-directory': palette_directory_again, 'palette-rename': palette_rename_again,
         'hosts-palette': hosts_palette_again, 'hosts-palette-add': hosts_add_again,
         'hosts-new-session': hosts_new_session_again, 'hosts-header-new': hosts_header_new_again, 'activity-filter': activity_filter_again,
         'palette-floating': palette_floating_again, 'palette-move-pane': palette_move_pane_again, 'palette-relay': palette_relay_again,
         'palette-shortcuts': palette_shortcuts_again, 'palette-sound': palette_sound_again,
         'hosts-session-menu': hosts_session_menu_again, 'menu-capsule': capsule_menu_again,
         'hosts-directory': hosts_directory_again, 'activity-session': activity_session_again, 'find-history': find_history_again,
         'names': names_again, 'pane-icons': pane_icons_again, 'ansi-colors': ansi_again, 'hold-command': hold_again, 'hold-command-left': hold_again,
         'font-glyphs': font_glyphs_again}
# After each capture: more checks on the two images (their results go to the scenario's checks).
AFTER = {'font-glyphs': font_glyphs_after}

PAL_KEYSTROKE = ("""(function(){var i=document.querySelector('#pal input'),t0=performance.now();i.value=%s;i.dispatchEvent(new Event('input'));"""
                 """void document.querySelector('#pal .pal-list').offsetHeight;return new Promise(function(r){requestAnimationFrame(function(){r(performance.now()-t0);});});})()""")
PAL_PAGE_SWITCH = ("""(function(){var t0=performance.now();document.querySelector('#pal input').dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true}));"""
                   """void document.querySelector('#pal .pal-list').offsetHeight;return new Promise(function(r){requestAnimationFrame(function(){r(performance.now()-t0);});});})()""")


def prepare_activity(pair, name):
    """Two tabs report through the server (as an agent on its app-server would): the first
    blocked, the second working."""
    if name not in ('activity', 'activity-popover', 'activity-session', 'activity-swap', 'activity-hidden', 'activity-filter', 'activity-right'): return
    tabs = pair.driver.window()['tabs']
    report_activity(pair, tabs[0]['focused'].lower(), 'blocked', 'Approve running tests?')
    if name == 'activity-session':
        time.sleep(0.8)
        pair.driver.op('toggle', value='activitySession')
        return
    report_activity(pair, tabs[1]['focused'].lower(), 'working', 'Running tests')
    time.sleep(0.8)
    if name == 'activity': pair.driver.op('toggle', value='activity')


CURRENT = {}


def run(selected, out, appearances, page, passive, renderer, hosts):
    results = []
    previous_front = fr.frontmost_app() if not passive else None
    for item in selected:
        entry, started = {'name': item['name'], 'doc': item['doc'], 'shots': []}, time.monotonic()
        pair = Pair(out, page=page, passive=passive, renderer=renderer,
                    hosts=hosts or item['name'].startswith('hosts'), local_storage={'fugue.wt.cursorBlink': '0', **item['web']},
                    ssh=item['name'].startswith('hosts-ssh'))
        pair.fake_feishu = item['name'].startswith('feishu')
        if item['name'] == 'notify-early': pair.init_js = NOTIFY_FAKE
        try:
            pair.up()
            CURRENT['pair'] = pair
            item['run'](pair.driver)
            prepare_activity(pair, item['name'])
            time.sleep(0.5)
            pair.follow_desktop()
            if item['page']:
                entry['checks'] = item['page'](pair)
                time.sleep(0.5)
            for appearance in appearances:
                if appearance != 'light': pair.set_appearance(appearance)
                if item['name'] in AGAIN: AGAIN[item['name']](pair)
                entry['shots'].append(pair.capture(item['name'], appearance))
                if item['name'] in AFTER: entry.setdefault('checks', []).append(AFTER[item['name']](pair, entry['shots'][-1]))
            entry['status'] = 'captured'
            if pair.theme_follows: entry['themeFollows'] = pair.theme_follows
        except Exception as exc:
            entry['status'] = 'failed'
            entry['error'] = f'{type(exc).__name__}: {exc}'
            entry['trace'] = traceback.format_exc(limit=4)
        finally:
            pair.down()
        entry['seconds'] = round(time.monotonic() - started, 1)
        results.append(entry)
        mark = 'OK  ' if entry['status'] == 'captured' else 'FAIL'
        shares = ', '.join(f"{s['appearance']} {100 * s['changedShare']:.1f}%" for s in entry['shots'])
        print(f"[{mark}] {item['name']} ({entry['seconds']} s) {shares}" + (f" — {entry.get('error', '')}" if mark == 'FAIL' else ''), flush=True)
    if previous_front: fr.give_focus_back(previous_front)
    # A later run into the same folder (--only) replaces its scenarios and keeps the others.
    report = out / 'report.json'
    kept = []
    if report.exists():
        try: kept = [r for r in json.loads(report.read_text())['results'] if r['name'] not in {x['name'] for x in results}]
        except Exception: kept = []
    report.write_text(json.dumps({'results': kept + results}, indent=2) + '\n')
    return results


def capture_mobile(out, page, passive, appearances):
    """The phone layout, which this work must leave as it was: the page alone at 390x844 and 3x
    (narrower than 900 px, so the desktop layout stays off), two tabs, light and dark."""
    pair = Pair(out, page=page, passive=passive, renderer='dom', viewport=(390, 844, 3),
                local_storage={'fugue.wt.cursorBlink': '0'})
    shots = []
    try:
        pair.up()
        pair.driver.op('newTab')
        pair.driver.expect(lambda w: len(w['tabs']) == 2, 'two tabs')
        time.sleep(0.5)
        pair.follow_desktop()
        for appearance in appearances:
            if appearance != 'light': pair.set_appearance(appearance)
            path = out / 'mobile' / f'mobile-{appearance}.png'
            path.parent.mkdir(parents=True, exist_ok=True)
            pair.wait_settled()
            pair.ab('screenshot', str(path))
            shots.append(str(path))
    finally:
        pair.down()
    return shots


def measure_perf(out, page, passive, renderer='canvas', runs=3, hosts=False):
    """Load to first terminal frame, keystroke echo, a burst of output, sidebar hide/show and a tab
    switch; tabs on the left, four tabs, 1280x800 at 1x, on xterm's canvas renderer by default
    (--renderer webgl for the GPU path). The numbers are for comparing two pages on one machine."""
    import statistics
    pair = Pair(out, page=page, passive=passive, renderer=renderer, perf=True, hosts=hosts,
                local_storage={'fugue.wt.cursorBlink': '0', 'fugue.wt.tabStyle': 'left', 'fugue.wt.sidebarOpen': '1'})
    result = {'page': str(page or 'built-in'), 'renderer': renderer, 'runs': runs}
    try:
        pair.up()
        d = pair.driver
        d.op('tabStyle', value='left')
        for _ in range(3): d.op('newTab')
        d.expect(lambda w: len(w['tabs']) == 4, 'four tabs')
        first = d.window()['tabs'][0]['id']
        d.op('selectTab', tab=first)
        d.expect(lambda w: w['selectedTab'] == first, 'first tab selected')
        time.sleep(0.5)
        def wait_js(expr, timeout=20):
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                try: value = pair.js(expr)
                except RuntimeError: value = None  # the page is being replaced
                if value: return value
                time.sleep(0.05)
            raise AssertionError(f'timed out waiting for {expr}')
        # 1. Load to the first frame with terminal text.
        loads = []
        for _ in range(runs):
            pair.follow_desktop()
            loads.append(wait_js('window.__wpFirstFrame||0'))
        result['loadToFirstFrameMs'] = {'median': round(statistics.median(loads), 1), 'all': [round(v, 1) for v in loads]}
        # 2. Typing: one keystroke through the page to its echo, 20 times.
        echoes = []
        for i in range(20):
            ch = 'abcdefghijklmnopqrstuvwxyz'[i % 26]
            echoes.append(pair.js(f"""(function(){{var t=window._wbPrimarySession.term,t0=performance.now();
              return new Promise(function(res){{var d=t.onWriteParsed(function(){{var b=t.buffer.active,l=b.getLine(b.cursorY+b.baseY);
                if(l&&l.translateToString(true).indexOf({json.dumps(ch)})>=0){{d.dispose();res(performance.now()-t0);}}}});
                t.input({json.dumps(ch)},true);setTimeout(function(){{d.dispose();res(-1);}},3000);}});}})()"""))
        pair.js('(function(){window._wbPrimarySession.term.input("\\u0015",true);return 1})()')
        good = [e for e in echoes if e and e > 0]
        result['keystrokeEchoMs'] = {'median': round(statistics.median(good), 1) if good else None, 'max': round(max(good), 1) if good else None, 'samples': len(good)}
        # 3. A burst of output: `seq 1 30000 | cat` (about 170 KB) into the focused pane. Through
        # `cat` it arrives in large writes: line by line (seq on a tty) it becomes one frame per
        # line, fugue-server's 1024-frame queue for the page fills and the server drops the page
        # as a slow subscriber even while the page keeps up, which would measure the server.
        bursts = []
        block = selected_tab(d.window())['focused']
        for _ in range(runs):
            pair.cli('send', '-b', block, '--enter', 'clear')
            time.sleep(0.6)
            pair.js('(function(){window.__wpRecord();return 1})()')
            t0 = time.monotonic()
            pair.cli('send', '-b', block, '--enter', 'seq 1 30000 | cat')
            done = wait_js("""(function(){if(document.getElementById('status').textContent==='disconnected')return 'dropped';
                var t=window._wbPrimarySession.term,b=t.buffer.active;for(var y=b.length-1;y>=Math.max(0,b.length-4);y--){var l=b.getLine(y).translateToString(true);if(l.indexOf('30000')>=0)return 'shown';}return 0})()""", timeout=60)
            if done == 'dropped': raise AssertionError('the server dropped the page as a slow subscriber during the burst')
            settled = time.monotonic() - t0
            time.sleep(0.3)
            stats = pair.js('window.__wpStop()')
            stats['wallMs'] = round(settled * 1000, 1)
            bursts.append(stats)
        result['outputBurst'] = {'wallMsMedian': round(statistics.median(b['wallMs'] for b in bursts), 1),
                                 'longTaskMsMedian': round(statistics.median(b['longTaskMs'] for b in bursts), 1),
                                 'maxFrameGapMsMedian': round(statistics.median(b['maxGap'] for b in bursts), 1),
                                 'slowFramesMedian': statistics.median(b['slowFrames'] for b in bursts), 'all': bursts}
        pair.cli('send', '-b', block, '--enter', 'clear')
        time.sleep(0.6)
        # 4. Sidebar hide then show: frames and long tasks while it moves and the panes refit.
        toggles = []
        for _ in range(runs):
            pair.js('(function(){window.__wpRecord();return 1})()')
            for _ in range(2):
                pair.js("(function(){var b=document.getElementById('nav-side-toggle');if(!b||!b.offsetParent)b=document.getElementById('nav-sidebar-toggle');b.click();return 1})()")
                time.sleep(0.7)
            toggles.append(pair.js('window.__wpStop()'))
        result['sidebarToggle'] = {'maxFrameGapMsMedian': round(statistics.median(t['maxGap'] for t in toggles), 1),
                                   'longTaskMsMedian': round(statistics.median(t['longTaskMs'] for t in toggles), 1),
                                   'slowFramesMedian': statistics.median(t['slowFrames'] for t in toggles), 'all': toggles}
        # 5. Tab switch: a click on another tab's row to the first frame that shows the new tab's
        # terminal. A page that switches in place reports it from a frame watcher started with
        # the click (`__wpSwitchShown`); a page that loads another page from its probe's first
        # frame (`__wpFirstFrameEpoch`). `reloaded` says which.
        switches, reloads = [], 0
        tabs = d.window()['tabs']
        for i in range(runs * 2):
            target = 1 + i % 3
            pane = tabs[target]['focused'].lower()
            clicked = pair.js(f"""(function(){{var r=document.querySelectorAll('#nav-panel .nav-item>.nav-row');if(r.length<4)return 0;
                window.__wpSwitchShown=0;window.__wpFirstFrameEpoch=0;var want={json.dumps(pane)};
                var f=function(){{var s=window._wbPrimarySession,t=s&&s.term,l=t&&t.buffer.active.getLine(0);
                  if(location.pathname.toLowerCase().indexOf(want)>=0&&l&&l.translateToString(true).length>0){{window.__wpSwitchShown=Date.now();return;}}
                  requestAnimationFrame(f);}};
                var at=Date.now();r[{target}].click();requestAnimationFrame(f);return at}})()""")
            epoch = wait_js('window.__wpSwitchShown||window.__wpFirstFrameEpoch||0')
            try: in_place = pair.js('window.__wpSwitchShown||0')
            except RuntimeError: in_place = 0
            if not in_place: reloads += 1
            switches.append(epoch - clicked)
            pair.wait_settled()
            # Back to the first tab, so every switch starts from the same place.
            pair.js("(function(){var r=document.querySelectorAll('#nav-panel .nav-item>.nav-row');r[0].click();return 1})()")
            time.sleep(0.4)
            pair.wait_settled()
        result['tabSwitchMs'] = {'median': round(statistics.median(switches), 1), 'all': switches, 'reloaded': reloads}
        # 5b. With --hosts: devbox-a's tab opened as a row click opens it (its terminal comes through this Mac's server)
        # to the first frame that shows it, then back to the first tab.
        if hosts:
            remote = wait_js("""(function(){var t=window._wbPal&&window._wbPal.tree();if(!t)return 0;
                var s=t.sessions.filter(function(x){return x.host;})[0];return s?s.tabs[0].focused:0})()""")
            remote_opens = []
            for i in range(runs * 2):
                clicked = pair.js(f"""(function(){{window.__wpSwitchShown=0;window.__wpFirstFrameEpoch=0;
                    var shown=function(t){{var b=t&&t.buffer.active;if(!b)return false;for(var y=0;y<Math.min(b.length,60);y++)if(b.getLine(y).translateToString(true).length)return true;return false}};
                    var f=function(){{var s=window._wbPrimarySession,t=s&&s.term;
                      if(location.pathname.indexOf('@')>=0&&shown(t)){{window.__wpSwitchShown=Date.now();return;}}
                      requestAnimationFrame(f);}};
                    var at=Date.now();window._wbPal.open({json.dumps(remote)});requestAnimationFrame(f);return at}})()""")
                epoch = wait_js('window.__wpSwitchShown||window.__wpFirstFrameEpoch||0')
                remote_opens.append(epoch - clicked)
                time.sleep(0.6)
                pair.js("(function(){var r=document.querySelectorAll('#nav-panel .nav-item>.nav-row');r[0].click();return 1})()")
                time.sleep(0.6)
            result['remoteTabOpenMs'] = {'median': round(statistics.median(remote_opens), 1), 'all': remote_opens}
        # 6. Opening what floats (phase 2b): ⌘K, ⌘F (the first loads xterm's search addon), a
        # tab's context menu; each from the key or click to the first frame that shows it.
        pair.js('(function(){window.__wpRecord();return 1})()')
        opens = {'switcher': [], 'find': [], 'menu': [], 'activity': []}
        for i in range(runs + 1 if pair.js('!!window._wbDesktop') else 0):
            opens['switcher'].append(timed_open(pair, "document.dispatchEvent(new KeyboardEvent('keydown',{key:'k',metaKey:true,bubbles:true,cancelable:true}))", "document.querySelector('.dk-card .dk-row')"))
            page_key(pair, 'Escape')
            opens['find'].append(timed_open(pair, "document.dispatchEvent(new KeyboardEvent('keydown',{key:'f',metaKey:true,bubbles:true,cancelable:true}))", "document.querySelector('.dk-find:not([hidden])')"))
            page_key(pair, 'Escape')
            opens['menu'].append(context_at(pair, '#nav-panel .nav-item:nth-child(2) .nav-row'))
            page_key(pair, 'Escape')
            opens['activity'].append(timed_open(pair, "document.dispatchEvent(new KeyboardEvent('keydown',{key:'.',metaKey:true,bubbles:true,cancelable:true}))", "document.querySelector('#nav-panel .dk-act-group,#nav-panel .nav-empty-filter')"))
            page_key(pair, '.', meta=True)
            time.sleep(0.2)
        # 7. The palette (phase 3): opening it, one search keystroke over every command (the
        # query grows by a letter, then the list is drawn), and switching to a page.
        pal = {'open': [], 'keystroke': [], 'pageSwitch': []}
        if pair.js('typeof window._wbLoadPalette==="function"&&!!window._wbDesktop'):
            wait_js('window._wbPalette?1:0', timeout=10)
            for i in range(runs + 1):
                pal['open'].append(timed_open(pair, "document.dispatchEvent(new KeyboardEvent('keydown',{key:'P',code:'KeyP',metaKey:true,shiftKey:true,bubbles:true,cancelable:true}))",
                                              "document.querySelector('#pal.open .pal-row')"))
                for q in ['c', 'ch', 'cha', 'chan', 'chang', 'change', 'change ', 'change t']:
                    pal['keystroke'].append(pair.js(PAL_KEYSTROKE % json.dumps(q)))
                pal_type(pair, 'Change Theme')
                pal['pageSwitch'].append(pair.js(PAL_PAGE_SWITCH))
                pal_key(pair, 'Escape'); pal_key(pair, 'Escape'); pal_key(pair, 'Escape')
                time.sleep(0.3)
        stats = pair.js('window.__wpStop()')
        result['openMs'] = {k: {'median': round(statistics.median(v[1:]), 1), 'first': v[0], 'all': v} for k, v in opens.items() if v}
        if pal['open']:
            result['palette'] = {'openMs': {'median': round(statistics.median(pal['open'][1:]), 1), 'first': pal['open'][0]},
                                 'keystrokeMs': {'median': round(statistics.median(pal['keystroke']), 2), 'max': round(max(pal['keystroke']), 2)},
                                 'pageSwitchMs': {'median': round(statistics.median(pal['pageSwitch']), 2), 'max': round(max(pal['pageSwitch']), 2)}}
        result['openMs']['longTaskMs'] = stats['longTaskMs']
        result['openMs']['maxFrameGapMs'] = round(stats['maxGap'], 1)
    finally:
        pair.down()
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', nargs='?', default='run', choices=['run', 'up', 'down', 'perf', 'mobile'])
    parser.add_argument('--only', action='append', default=[], help='scenario name (repeatable)')
    parser.add_argument('--appearance', choices=['light', 'dark', 'both'], default='both')
    parser.add_argument('--page', help='serve this file as the page (Debug fugue-server only)')
    parser.add_argument('--hosts', action='store_true', help='save two scratch remote hosts on the scratch server')
    parser.add_argument('--interactive', action='store_true', help='bring the debug window to the front (takes the focus while it runs)')
    parser.add_argument('--renderer', choices=['dom', 'canvas', 'webgl'], help="xterm renderer in the page (default: dom for captures, canvas for perf)")
    parser.add_argument('--tab-style', default='above', help='for `up`: the page\'s tab style')
    parser.add_argument('--out', help='output folder (default reports/web-parity/<timestamp>)')
    parser.add_argument('--list', action='store_true')
    args = parser.parse_args()
    if args.list:
        for item in SCENARIOS: print(f"{item['name']:16} {item['doc']}")
        return 0
    out = Path(args.out) if args.out else ROOT / 'reports/web-parity' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    out.mkdir(parents=True, exist_ok=True)
    if args.command == 'up':
        pair = Pair(out, page=args.page, passive=not args.interactive, renderer=(args.renderer or 'dom'), hosts=args.hosts,
                    local_storage={'fugue.wt.cursorBlink': '0', 'fugue.wt.tabStyle': args.tab_style})
        try: pair.up()
        except Exception:
            pair.down(); raise
        # The pair keeps running (its scratch hosts too) until `down`, which restores the list.
        atexit.unregister(check_debug_remote_hosts_at_exit)
        info = {'session': str(pair.session), 'pid': pair.process.pid, 'window': pair.driver.window_id, 'stateDir': str(pair.state_dir),
                'extraDirs': [str(d) for d in pair.extra_dirs], 'url': pair.url, 'browser': pair.browser, 'out': str(out),
                'savedRemoteHosts': None if pair.saved_remote_hosts is None else bytes(pair.saved_remote_hosts).hex()}
        RUN_FILE.parent.mkdir(parents=True, exist_ok=True)
        RUN_FILE.write_text(json.dumps(info, indent=2) + '\n')
        print(json.dumps(info, indent=2))
        return 0
    if args.command == 'perf':
        result = measure_perf(out, args.page, not args.interactive, renderer=args.renderer or 'canvas', hosts=args.hosts)
        (out / 'perf.json').write_text(json.dumps(result, indent=2) + '\n')
        print(json.dumps({k: v for k, v in result.items() if k not in ('outputBurst', 'sidebarToggle')} |
                         {'outputBurst': {k: v for k, v in result['outputBurst'].items() if k != 'all'},
                          'sidebarToggle': {k: v for k, v in result['sidebarToggle'].items() if k != 'all'}}, indent=2))
        return 0
    if args.command == 'mobile':
        appearances = ['light', 'dark'] if args.appearance == 'both' else [args.appearance]
        for shot in capture_mobile(out, args.page, not args.interactive, appearances): print(shot)
        return 0
    if args.command == 'down':
        if not RUN_FILE.exists(): print('nothing running'); return 0
        info = json.loads(RUN_FILE.read_text())
        subprocess.run(['agent-browser', '--session', info['browser'], 'close'], capture_output=True, timeout=30)
        try: dbg.exchange(Path(info['session']), {'op': 'quit'}, timeout=3)
        except Exception: pass
        wait_for_exit(int(info['pid']))
        for directory in [info['stateDir'], *info.get('extraDirs', [])]: fr.stop_scratch_servers(Path(directory))
        saved = info.get('savedRemoteHosts')
        _ORIGINAL_REMOTE_HOSTS['value'] = None if saved is None else bytes.fromhex(saved)
        atexit.register(check_debug_remote_hosts_at_exit)
        if not restore_debug_remote_hosts(_ORIGINAL_REMOTE_HOSTS['value']):
            print(f'web-parity: could not restore {DEBUG_DOMAIN} remoteHosts', file=sys.stderr, flush=True)
        RUN_FILE.unlink()
        print('stopped')
        return 0
    selected = [s for s in SCENARIOS if not args.only or s['name'] in args.only]
    if not selected: parser.error('no such scenario; see --list')
    appearances = ['light', 'dark'] if args.appearance == 'both' else [args.appearance]
    results = run(selected, out, appearances, args.page, not args.interactive, (args.renderer or 'dom'), args.hosts)
    print(f'Report: {out}')
    return 0 if all(r['status'] == 'captured' for r in results) else 1


if __name__ == '__main__':
    sys.exit(main())
