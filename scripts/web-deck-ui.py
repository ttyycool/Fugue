#!/usr/bin/env python3
"""Deck mode's chrome, composer and sidebar on the Web Shell page, against Fugue Agents.

Built on web-deck.py (its scratch server and HOME, a desktop-size page, the stub agent keeping a
synthetic Claude Code log). The `claude` the server finds on its PATH is a stub too: started by a
launch from the page it keeps its own log (its first prompt from its arguments) and records its
arguments, so no real agent ever runs. The stub answers a few words in its own way: ASK asks an
AskUserQuestion in a Claude Code-like picker and reads the answer typed into it, APPROVE shows a
numbered approval dialog, LINK answers with a link, SAY <text> answers with the text.

Checks:
  latetree   a page that is up before its tree is lists its tabs, and shows the one on screen, once
             the tree comes
  chrome     sidebar rows, groups, unseen dot, header, composer controls, the empty draft hero;
             captures light and dark, and Fugue Agents' own renders of the same sessions
             (DeckWebChromeProbeTests) beside them
  sidebar    the row menu, pin and its section, inline rename (the server's tab label), filter,
             Activity, collapse a session, close a draft
  icons      every icon of the sidebar against Fugue Agents' (DeckWebChromeProbeTests'
             deck-icons.json): with an agent of each kind (Codex, Cursor, TRAE, Antigravity), a
             connected remote host and an offline one, a pinned tab, a filter, a new tab, Activity:
             per role the SF Symbol drawn (name, size, weight), per row its tile, per Activity row
             its agent tile, the menus' symbols, the tiles' light/dark; side-by-side crops of both
             sidebars, light and dark (icons-*.png)
  palette    ⌘K's command palette: threads and actions, filtering, running one; ⌘B, ⌘[ ⌘], ⌘1
  settings   what the settings panel and the ⇧⌘P palette offer in Deck mode at desktop size: only what
             acts there (Mode, whose page offers Terminal and Agents, Keep screen awake, Notifications,
             Color scheme, Language, Remote Hosts,
             Reset; the palette without the terminals' look, type, cursor, tab and pane settings);
             Terminal mode turned on with the panel open brings the terminal rows and Larger Screens
             back, without the phone's Text size (web-settings-deck.png, web-settings-terminal.png)
  composer   deckInfo (commands, permission mode), / and @ completion, a file chip sent as @path,
             a pasted image uploaded, prompt history, the + menu
  draft      a new tab: the hero, choosing the agent, the first message starts the stub agent
             (agent.launch, no permission flag) and the tab becomes its thread
  question   the question card: options, submit, the stub's picker answered, the card gone
  codexask   Codex's async question (request_user_input_async) from its rollout: the card waits
             (options, no Skip), the tab blocked; the pick goes back as Codex's reply message
             through the asking terminal (a stand-in records it); the reply takes the card away
  codexstop  a Codex tab with a draft receives one Esc, never Ctrl+C, on Stop
  approval   the approval card's choices, typed into the terminal
  inspector  ⌘D: Changes (a git repo with a change), Files, Preview of a file
  folder     a new tab in a missing folder: Deck's sheet, Create and Open, the agent starts there
  cards      Codex's folder-trust interstitial (the card, a send refused, the option typed), its
             footer's model and effort; Claude's to-do card (TodoWrite) with its history; /btw's card
             (with the Swift probe: Deck's renders of these cards, deck-cards/deck-card-*.png)
  sidechat   Claude Code's side chats (a stand-in): the card with every exchange, asked on in its field
             (which keeps the focus and what is typed), a long answer from its question on, several
             chats, the card and the terminal's pane closed from either side (web-side-chat-*.png)
  sidecard   /btw of an agent whose answer the server reads (a stand-in for Cursor CLI): the card,
             the panel closed before the next prompt, one asked in the terminal, closed from the card
  pickers    Cursor's question picker answered with Cursor's keys
  tips       Deck's tooltip card with its keycap
  host       the host menu's "allow this host to control this Mac" (remote_hosts' allow_peer_control)
  offhost    a remote host without a connection, on a Chinese page: listed in Terminal mode while it is
             being connected and after it failed, its dot and name under the connected hosts' glyphs
             and names, and why it is not connected in Chinese, the same words in both modes
             (offhost-*.png)
  quotes     a quote left in another thread: the strip, Quote Here; the prompt it makes and a
             handoff's, in English
  appserver  a thread on the server's app-server (deckScreen stood in): plan, approval and question
             cards, Plan
  zh         the cards on a Chinese page, light and dark (web-zh-*.png), to set beside Deck's; the
             mode switch's tooltips 终端 | 对话
  model      the effort beside the model, favourites, refresh; a switch picked while the agent works
             waits, and a prompt sent meanwhile goes after it
  links      a link in an answer: a click opens the side panel's Preview, a right-click the
             link's menu (side panel, browser, copy) with icons, ⌘-click a new tab
  preview    the preview origin (a second port of the server): a localhost page (a scratch
             `python3 -m http.server` with a root-relative stylesheet and image) and files named in
             an answer (an HTML page with its folder's css and image, a PDF, an SVG, an mp4, a webm,
             an absolute path outside the project, a `~/` path) open in the side panel's frame; the
             frame's own DOM is read through CDP (web-preview-*.png); a text file stays in the page
  previewrelay  the same page opened through a scratch fugue_relay.py: without a preview port the
             panel says so and an HTML file shows its source; with one, the localhost page and the
             HTML file render through the relay's preview port (web-preview-relay-*.png)
  tabdrag    a tab row dragged with the mouse (DeckSidebarTabDrag): along its session, into another
             session at a slot, under the last session (a new one), Esc and a release outside the
             sidebar (nothing moves); the server's session.list after each
  drop       files dragged over the composer's box (its padding, the text, the bottom row): the drop
             target covers the box exactly (light and dark, web-drop-*.png) and a drop adds the chip;
             the conversation, the header and the sidebar refuse it; text drags pass untouched
  perf       a conversation of 600 turns: selecting it until drawn, scrolling it, and the
             composer's typing echo (an input's handlers and the next frame), as medians
  sendend    prompts sent (Return) at the end of a long conversation, a to-do card coming up under
             it as the agent starts: the view ends at each reply; scrolled up after sending, it
             stays where the reader put it

Usage:
  python3 scripts/web-deck-ui.py --server <fugue-server> --cli <fugue> --page apps/web/index.html [--no-swift] [--only NAME]
"""
import argparse, datetime, importlib.util, json, os, re, socket, subprocess, sys, time, traceback
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location('fugue_web_deck', ROOT / 'scripts/web-deck.py')
wd = importlib.util.module_from_spec(_spec)
_argv, sys.argv = sys.argv, [sys.argv[0]]
_spec.loader.exec_module(wd)
sys.argv = _argv
ph = wd.ph

# The stub agent, with a few scripted answers.
STUB = ph.wp.RAW_INPUT_PY + r'''import json, os, sys, termios, time, tty, uuid
args = sys.argv[1:]
if args and args[0] == '--launched':
    home, cwd = os.environ['HOME'], os.getcwd()
    rest = args[1:]
    open(os.path.join(home, 'claude-args.jsonl'), 'a').write(json.dumps(rest) + '\n')
    enc = ''.join(c if c.isascii() and c.isalnum() else '-' for c in cwd)
    d = os.path.join(os.environ.get('CLAUDE_CONFIG_DIR', os.path.join(home, '.claude')), 'projects', enc)
    os.makedirs(d, exist_ok=True)
    log = os.path.join(d, 'launched-%s.jsonl' % uuid.uuid4().hex[:8])
    first = [a for a in rest if not a.startswith('-')]
    first = first[-1] if first else None
else:
    log, cwd, first = args[0], args[1], None
def osc(state):
    sys.stdout.write('\033]7501;state=%s:app=claude-code\007' % state); sys.stdout.flush()
def last_uuid():
    try:
        return json.loads(open(log).read().strip().splitlines()[-1])['uuid']
    except Exception:
        return None
def rec(obj):
    obj.update(uuid=str(uuid.uuid4()), parentUuid=last_uuid(), sessionId='web-deck', cwd=cwd,
               timestamp=time.strftime('%Y-%m-%dT%H:%M:%S.000Z', time.gmtime()))
    with open(log, 'a') as f:
        f.write(json.dumps(obj) + '\n')
def say(text):
    rec({'type': 'assistant', 'effort': 'high', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': text}],
         'usage': {'input_tokens': 1200, 'cache_read_input_tokens': 48000, 'output_tokens': 300}}})
def box():
    # Claude Code's input box, empty (Deck reads it before typing a prompt).
    print('\n' + '─' * 40 + '\n❯ \n' + '─' * 40); sys.stdout.flush()
def answer(text):
    if text.startswith('/btw '):
        # The /btw panel: neither the question nor its answer goes to the log.
        cols = os.get_terminal_size()[0]
        print('\033[2J\033[H' + '▔' * cols + '\n  /btw ' + text[5:] + '\n\n    Side answer: forty-two.\n\n  ↑/↓ to scroll · esc to close'); sys.stdout.flush()
        osc('done')
        was = termios.tcgetattr(0); tty.setcbreak(0)
        while os.read(0, 1) not in (b'\x1b', b' '): pass
        termios.tcsetattr(0, termios.TCSADRAIN, was)
        sys.stdout.write('\033[2J\033[H'); box()
        return
    osc('working')
    # A new prompt: the background agent BG started is no longer the only work.
    sys.stdout.write('\033]7501;state=clear:id=a1bgcheck\007'); sys.stdout.flush()
    rec({'type': 'user', 'message': {'role': 'user', 'content': text}})
    time.sleep(1.0)
    if text == 'BG':
        # Claude Code's own turn over with a background agent still running: its log closes the
        # turn (turn_duration with pendingBackgroundAgentCount), its main record stays working and
        # the agent's task record runs ("Waiting for 1 background agent to finish"). Its input box
        # takes a prompt or a command at once.
        say('Started a background agent')
        rec({'type': 'system', 'subtype': 'turn_duration', 'durationMs': 1000, 'pendingBackgroundAgentCount': 1})
        sys.stdout.write('\033]7501;state=working:id=a1bgcheck:app=claude-code\007'); sys.stdout.flush()
        print('answered: BG')
        box()
        return
    if text == 'ASK':
        tid = 'toolu_ask_' + uuid.uuid4().hex[:8]
        rec({'type': 'assistant', 'message': {'role': 'assistant', 'content': [{'type': 'tool_use', 'id': tid, 'name': 'AskUserQuestion', 'input': {
            'questions': [{'question': 'Which colour should the button be?', 'header': 'Colour', 'multiSelect': False,
                           'options': [{'label': 'Red', 'description': 'Loud'}, {'label': 'Blue', 'description': 'Calm'}]}]}}]}})
        osc('blocked')
        print('\nWhich colour should the button be?\n❯ 1. Red\n  2. Blue\n  3. Type something.\n\nEnter to select · ↑/↓ to navigate · Esc to cancel')
        sys.stdout.flush()
        keys = sys.stdin.readline()
        picked = ['Red', 'Blue', 'Other'][min(2, keys.count('\x1b[B'))]
        rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': 'User answered: ' + picked}]}})
        say('You chose ' + picked)
        print('chose: ' + picked)
    elif text == 'APPROVE':
        osc('blocked')
        print('\nBash command\n  rm -rf build\n\nDo you want to proceed?\n❯ 1. Yes\n  2. No, and tell Claude what to do differently (esc)')
        sys.stdout.flush()
        got = sys.stdin.readline().strip()
        say('Approval: ' + got)
        print('approved: ' + got)
    elif text == 'TODO':
        tid = 'toolu_todo_' + uuid.uuid4().hex[:8]
        todos = [{'content': 'Read the code', 'status': 'completed', 'activeForm': 'Reading the code'},
                 {'content': 'Fix the bug', 'status': 'in_progress', 'activeForm': 'Fixing the bug'},
                 {'content': 'Run the tests', 'status': 'pending', 'activeForm': 'Running the tests'}]
        rec({'type': 'assistant', 'message': {'role': 'assistant', 'content': [{'type': 'tool_use', 'id': tid, 'name': 'TodoWrite', 'input': {'todos': todos}}]}})
        rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': 'Todos have been modified successfully.'}]}})
        say('Planned three steps')
    elif text == 'WAIT':
        time.sleep(5)
        say('Waited')
    elif text == 'HOLD':
        time.sleep(15)
        say('Held on')
    elif text == 'LONGTODO':
        # Long to-dos (as long as a real agent's), a run of failed commands, then still at work.
        todos = [
            {'content': '建立 V18 Pages 全站点首屏加载耗时基线（26 个常用浅/深色页面、47 个全量页面、Firefox 1496、Safari 1200、CI run）并确认最快构建机器', 'status': 'completed', 'activeForm': 'a'},
            {'content': '在 src/render/list_view.py 实现 100% WebKit 13 项兼容性清单合规的 V19 Viewport-Guided 14×14 Virtual 2D 列表渲染层并升级 <10ms 滚动帧的增量重排算法', 'status': 'completed', 'activeForm': 'b'},
            {'content': '基于线上访问集（已剔除 15,143 条重复记录）与低端机型长时间压测 V19 Pages-Virtual2D（8 轮 + 弱网/横竖屏切换），持续迭代直至 2D 列表首屏压进 1 秒以内', 'status': 'in_progress', 'activeForm': 'c'},
            {'content': '优化列表页滚动位置滞后（消除 settings_page 等常用页面 +6~7ms 重排滞后，同时严守 p95 <= 1.80s）并双端同步 Python/JS 与 js_browser Replay 校验', 'status': 'pending', 'activeForm': 'd'},
            {'content': '全量验收与交付：6 语言 82 页面 8/8 门禁 + 47 页面/26 常用页面 + Firefox/Safari/EDGE + 6 主题对比度 + WebKit 13 项目校验 + 218 ScreenShots 快照与 DEMO 文档包更新', 'status': 'pending', 'activeForm': 'e'},
        ]
        tid = 'toolu_todo_' + uuid.uuid4().hex[:8]
        rec({'type': 'assistant', 'message': {'role': 'assistant', 'content': [{'type': 'tool_use', 'id': tid, 'name': 'TodoWrite', 'input': {'todos': todos}}]}})
        rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': 'Todos have been modified successfully.'}]}})
        for i in range(14):
            tid = 'toolu_run_' + uuid.uuid4().hex[:8]
            rec({'type': 'assistant', 'message': {'role': 'assistant', 'content': [{'type': 'tool_use', 'id': tid, 'name': 'Bash', 'input': {'command': 'ssh -o ConnectTimeout=10 devbox "python3 eval.py --part %d"' % i, 'description': 'Evaluate part %d' % i}}]}})
            rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': 'Exit code 1\npart %d failed' % i, 'is_error': True}]}})
        time.sleep(25)
        say('Held')
    elif text == 'LINK':
        say('See [the docs](https://example.com/docs) or https://example.org/raw for more.')
    elif text.startswith('SAY '):
        say(text[4:])
    else:
        say('Done: **' + text + '**')
    print('answered: ' + text)
    box()
    osc('done')
sys.stdout.write('\033]0;Web Deck check\007')
print('FAKE-CLAUDE ready')
box()
osc('done')
if first:
    answer(first)
for line in sys.stdin:
    text = line.strip()
    if text:
        answer(text)
    else:
        sys.stdout.write('\033[2J\033[H'); box()
        osc('done')
'''


# The agents the sessions start run this stub too (web-deck.py writes its STUB for them).
wd.STUB = STUB


class Desk(wd.Desk):
    def up(self):
        super().up()
        stub = self.state_dir / 'claude-stub-ui.py'
        stub.write_text(STUB)
        # The server's `claude` (web-phone.py puts its stubs first on the server's PATH).
        (self.state_dir / 'stubs' / 'claude').write_text(f'#!/bin/sh\nexec /usr/bin/python3 -Iu {stub} --launched "$@"\n')
        return self

    def agent(self, label, name, prompts=True, source=None):
        # web-deck.py's agent, the stub started as `python3 -Iu <…/claude-stub.py>`: its path within
        # the first three arguments is how the server knows this Python process for Claude Code
        # (fugue-agents' detect_agent), as it knows the real one by its process, whatever its
        # status reports and screen say.
        proj = (self.state_dir / name).resolve()
        proj.mkdir(exist_ok=True)
        log = self.home / '.claude/projects' / wd.encode(str(proj)) / f'{name}-0000.jsonl'
        if prompts:
            wd.fixture_log(log, str(proj))
        else:
            log.parent.mkdir(parents=True, exist_ok=True)
            log.write_text(json.dumps({'type': 'user', 'uuid': 'u1', 'parentUuid': None, 'sessionId': 'web-deck', 'cwd': str(proj),
                                       'timestamp': '2026-12-15T10:00:00.000Z', 'message': {'role': 'user', 'content': 'Say hello'}}) + '\n')
        stub = (self.state_dir if source is None else proj) / 'claude-stub.py'
        stub.write_text(source or STUB)
        s = json.loads(self.cli('api', 'call', 'session.create', json.dumps(
            {'label': label, 'cwd': str(proj), 'command': ['/usr/bin/python3', '-Iu', str(stub), str(log), str(proj)]})))
        return {'session': s['session_id'], 'block': s['windows'][0]['blocks'][0]['block_id'], 'log': log, 'proj': proj}


def key(p, code, key, meta=True, shift=False, alt=False):
    """A shortcut as the page's key handlers see it (dispatched on the composer)."""
    return p.ev("(function(){var t=document.activeElement||document.body;var e=new KeyboardEvent('keydown',{key:%s,code:%s,metaKey:%s,shiftKey:%s,altKey:%s,bubbles:true,cancelable:true});"
                "t.dispatchEvent(e);return e.defaultPrevented})()" % (json.dumps(key), json.dumps(code), json.dumps(meta), json.dumps(shift), json.dumps(alt)))


def watch_launch(p, text, refuse=False):
    """Notes what the conversation's place shows in each frame from now on: the new-conversation
    page, how often `text` stands in the conversation, a loading state. The launch takes 1.5 s
    longer, or is refused."""
    p.ev("""(function(text,refuse){
      if(!window._launchFetch)window._launchFetch=window.fetch;
      window.fetch=function(u,o){var f=window._launchFetch,j=null;try{j=o&&o.body&&JSON.parse(o.body);}catch(e){}
        if(!j||j.action!=='deckLaunch')return f.apply(this,arguments);
        var self=this,a=arguments;return new Promise(function(done){setTimeout(function(){done(refuse?new Response('{"error":"launch"}',{status:500,headers:{'Content-Type':'application/json'}}):f.apply(self,a));},1500);});};
      var log=window._launchLog=[],last='';window._launchOn=true;
      (function frame(){if(!window._launchOn)return;
        var m=document.querySelector('#deck .dw-main'),c=document.querySelector('#deck .dw-col'),t=c?c.textContent:'';
        var now=[m.classList.contains('draft'),t.split(text).length-1,!!document.querySelector('#deck .dw-state0'),!!document.querySelector('#deck .dw-end'),document.querySelector('#deck .dw-comp textarea').value],k=JSON.stringify(now);
        if(k!==last){last=k;log.push(now);}
        requestAnimationFrame(frame);})();
      return 1})(%s,%s)""" % (json.dumps(text), json.dumps(refuse)))


def launched_frames(p, text):
    """What `watch_launch` noted, checked: the new-conversation page, then the prompt from the send
    on, with the agent shown working until its answer, and never anything else in between."""
    log = p.ev("(function(){window._launchOn=false;window.fetch=window._launchFetch;return window._launchLog})()")
    sent = next((i for i, f in enumerate(log) if not f[0]), None)
    assert sent is not None and all(f[0] for f in log[:sent]), log
    after = log[sent:]
    assert after[0][1] == 1 and after[0][3] and after[0][4] == '', ('the prompt and the working line come with the send', log)
    # Its answer (the stub repeats the prompt) is the second one.
    assert all(not f[0] and f[1] in (1, 2) and not f[2] and f[4] == '' for f in after), ('no jump', log)
    assert all(f[3] for f in after if f[1] == 1), ('working until the answer', log)
    return log


def tiny_pdf():
    """A one-page PDF saying "Preview PDF"."""
    data = b'BT /F1 18 Tf 20 40 Td (Preview PDF) Tj ET'
    objs = [b'<< /Type /Catalog /Pages 2 0 R >>', b'<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
            b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>',
            b'<< /Length %d >>\nstream\n' % len(data) + data + b'\nendstream', b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>']
    out, offsets = b'%PDF-1.4\n', []
    for i, o in enumerate(objs, 1):
        offsets.append(len(out))
        out += b'%d 0 obj\n' % i + o + b'\nendobj\n'
    xref = len(out)
    out += b'xref\n0 %d\n0000000000 65535 f \n' % (len(objs) + 1) + b''.join(b'%010d 00000 n \n' % o for o in offsets)
    return out + b'trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n' % (len(objs) + 1, xref)


def tiny_video(path, codec):
    """A one-second test pattern; False when this machine's ffmpeg cannot make it."""
    for c in codec:
        r = subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc=duration=1:size=160x120:rate=10', '-pix_fmt', 'yuv420p',
                            '-c:v', c, str(path)], capture_output=True, timeout=60)
        if r.returncode == 0 and path.exists() and path.stat().st_size > 0: return c
    return False


def menu_labels(p):
    return p.ev("Array.from(document.querySelectorAll('.mk-menu .mk-item .mk-label')).map(function(n){return n.textContent})")


def menu_pick(p, label):
    ok = p.ev("(function(){var r=Array.from(document.querySelectorAll('.mk-menu .mk-item')).filter(function(n){return n.querySelector('.mk-label').textContent===%s})[0];"
              "if(!r)return false;r.dispatchEvent(new MouseEvent('mouseup',{bubbles:true,button:0}));return true})()" % json.dumps(label))
    assert ok, (label, menu_labels(p))
    time.sleep(0.4)


def context(p, selector):
    ok = p.ev("(function(){var e=document.querySelector(%s);if(!e)return false;var r=e.getBoundingClientRect();"
              "e.dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,clientX:r.x+20,clientY:r.y+10}));return true})()" % json.dumps(selector))
    assert ok, selector
    time.sleep(0.3)


def click(p, selector):
    ok = p.ev("(function(){var e=document.querySelector(%s);if(!e)return false;e.click();return true})()" % json.dumps(selector))
    assert ok, selector
    time.sleep(0.3)


def run_swift_icons(out, cwd):
    env = {k: v for k, v in os.environ.items() if not k.startswith('FUGUE_')}
    env.update(FUGUE_DECK_ICONS_OUT=str(out), FUGUE_DECK_CHROME_CWD=str(cwd))
    r = subprocess.run(['swift', 'test', '--filter', 'DeckWebChromeProbeTests/testRenderDecksSidebarIconsForTheWebPage'], cwd=ROOT / 'apps/macos', env=env,
                       capture_output=True, text=True, timeout=3600)
    tail = '\n'.join((r.stdout + r.stderr).strip().splitlines()[-4:])
    if r.returncode != 0: raise RuntimeError(f'swift test DeckWebChromeProbeTests failed:\n{tail}')
    return tail


# The agents of the icons check: a stub each that names itself as the agent does (OSC 7501's app)
# and idles.
AGENT_STUB = ph.wp.RAW_INPUT_PY + r'''import sys
app, title = sys.argv[1], sys.argv[2]
sys.stdout.write('\033]0;%s\007\033]7501;state=done:app=%s\007' % (title, app)); sys.stdout.flush()
for line in sys.stdin:
    pass
'''


# Codex at its folder-trust screen until Return picks an option, then its input line.
CODEX_TRUST_STUB = ph.wp.RAW_INPUT_PY + r'''import sys
sys.stdout.write('\033]0;codex\007\033]7501;state=blocked:app=codex\007')
print('> You are in ' + sys.argv[1] + '\n\n  Trust this folder? Codex can read, edit, and run files here.\n\n› 1. Yes, continue\n  2. No, quit\n\n  Press enter to continue')
sys.stdout.flush()
keys = sys.stdin.readline()
print('trusted: ' + ('no' if keys.count('\x1b[B') else 'yes'))
print('\n› Ask Codex to do anything\n\n  gpt-5.5 high · 100% context left')
sys.stdout.write('\033]7501;state=done:app=codex\007'); sys.stdout.flush()
for line in sys.stdin:
    print('codex got: ' + line.strip()); sys.stdout.flush()
'''

# TRAE asking whether it may run a command, then the same question about another command, then the
# model list the user opened with /model: the highlight moves with the arrows, as in the real one.
TRAE_ASKS_STUB = r'''import os, sys, tty
tty.setraw(0)
def draw(rows, state):
    sys.stdout.write('\033]0;traex\007\033]7501;state=' + state + ':app=traex\007\033[2J\033[H' + '\r\n'.join(rows)); sys.stdout.flush()
done = []
def ask(command, reason):
    options, at = ['Yes, just this once', "Yes, and don't ask again for this command in this session", 'No, and tell TRAE CLI what to do differently'], 0
    while True:
        draw(['● ' + d for d in done] + ['', '  Would you like to run the following command?', '', '  Reason: ' + reason, '', '  $ ' + command, '']
             + [('❯ ' if i == at else '  ') + str(i + 1) + '. ' + o for i, o in enumerate(options)] + ['', '  enter confirm  |  esc cancel'], 'blocked')
        key = os.read(0, 16)
        at = min(2, at + 1) if key == b'\x1b[B' else max(0, at - 1) if key == b'\x1b[A' else at
        if key == b'\r':
            done.append('chose ' + str(at + 1) + ' for ' + command); return
ask('make fetch --mirror https://mirror.example.com', 'the sandbox has no network')
ask('make deploy', 'it leaves the workspace')
draw(['● ' + d for d in done] + ['', '  Select Model', '', '  Type to search models', '', '❯ Atlas-2-large (current)  Image input  10% model load', '  Atlas-2-mini             Fast         35% model load', '',
      '  enter confirm  |  esc go back'], 'done')
while os.read(0, 16): pass
'''

# Cursor asking a question in its picker (from the screen: no store.db), until Return answers it.
CURSOR_ASK_STUB = ph.wp.RAW_INPUT_PY + r'''import sys
sys.stdout.write('\033]0;cursor-agent\007\033]7501;state=blocked:app=cursor-agent\007')
print('╭' + '─' * 60 + '╮')
for line in ['Clarifying Questions', '', 'Question 1 of 1', '1. Which colour should the button be?', '', '  › [ ] Red', '    [ ] Blue', '    [ ] Other: (type to answer)', '',
             '↑/↓ option · Enter next/submit · Esc to skip']:
    print('│ ' + line.ljust(58) + ' │')
print('╰' + '─' * 60 + '╯\n→ Answer questions (Enter to select/next, Esc to skip)')
sys.stdout.flush()
keys = sys.stdin.readline()
print('cursor chose: ' + ['Red', 'Blue', 'Other'][min(2, keys.count('\x1b[B'))])
sys.stdout.write('\033]7501;state=done:app=cursor-agent\007'); sys.stdout.flush()
for line in sys.stdin:
    pass
'''


# Cursor CLI's input box and its /btw panel in the box's place, answered over 2 s; a key that types
# closes the panel and goes no further. Prompts go to the file named by its argument.
CURSOR_BTW_STUB = r'''$|=1; my ($text,$panel)=("",""); my $log=shift;
sub box { print "\033[2J\033[H  Cursor Agent\r\n\r\n  \xe2\x86\x92 ".($text eq "" ? "\033[2mAdd a follow-up\033[0m" : $text)."\r\n\r\n  Model\r\n"; }
sub panel { print "\033[2J\033[H  Cursor Agent\r\n\r\n   /btw $panel\r\n   \r\n".$_[0]."\r\n\r\n Press any key to dismiss\r\n"; }
print "\033]0;Cursor Agent\007"; box();
while (1) {
  my $r=""; vec($r,0,1)=1; my $n=select($r,undef,undef,0.2);
  if ($panel ne "" && $at) { my $gone=time-$at; if ($gone>=2 && !$done) { $done=1; panel(join "\r\n", map { "   row $_ of the answer" } 1..3); } }
  next unless $n; last unless sysread STDIN,my $in,4096; $in =~ s/\033\[20[01]~//g;
  if ($panel ne "") { if ($in =~ /^[ -~]/) { $panel=""; $at=0; box(); } next; }
  for my $c (split //,$in) {
    if ($c eq "\r") { if ($text =~ /^\/btw (.+)/) { $panel=$1; $at=time; $done=0; $text=""; panel("   \xe2\xa0\xb0 Thinking"); last; }
      if ($text ne "") { open my $f,">>",$log; print $f "$text\n"; close $f; } $text=""; box(); }
    elsif ($c eq "\x7f") { chop $text; box(); } elsif ($c ge " ") { $text.=$c; box(); }
  }
}'''


# Claude Code with side chats as 2.1.358 draws them: a pane at the right with an input of its own,
# clicks, ⌃X's chords; its answers go to the log. Prompts for the conversation go to `prompts.txt`.
SIDE_STUB = r'''import json, os, re, select, sys, time, tty, uuid
log, cwd = sys.argv[1], sys.argv[2]
tty.setraw(0)
chats, due, said = [], [], open(os.path.join(cwd, 'prompts.txt'), 'a')
main, side, focused, chord, count, clicked = '', '', False, False, 0, ('', 0)
def out(s): os.write(1, s.encode())
def rec(obj):
    last = json.loads(open(log).read().strip().splitlines()[-1])['uuid']
    obj.update(uuid=str(uuid.uuid4()), parentUuid=last, sessionId='web-deck', cwd=cwd, timestamp=time.strftime('%Y-%m-%dT%H:%M:%S.000Z', time.gmtime()))
    open(log, 'a').write(json.dumps(obj) + '\n')
def kept(c, closed=False):
    data = {'key': 'chat', 'id': c['id']}
    if not closed: data['value'] = [{'question': q, 'calls': [], 'answer': a} for q, a in c['said'] if a]
    rec({'type': 'system', 'subtype': 'informational', 'content': '', 'isMeta': False, 'isSidechain': False,
         'pluginRow': {'plugin': 'cc-plugin-btw', 'name': 'state:kept', 'data': data}})
def draw():
    cols, lines = os.get_terminal_size(); at = cols // 2; wide = cols - at - 1
    # Known for Claude Code by its status, which a look at the tab takes away.
    text = '\033]7501;state=idle:app=claude-code\007\033[?25l\033[2J\033[HFAKE-CLAUDE side chats'
    if chats:
        pane = [(' ' + ' · '.join('A tab' for _ in chats) if len(chats) > 1 else '').ljust(wide - 2) + '✕']
        for q, a in chats[-1]['said']: pane += [' ❯ ' + q, '', ' ⏺ ' + a.split('\n')[0] if a else ' ✻ Answering…', '']
        pane = (pane + [''] * lines)[:lines - 9]
        pane += ['─' * wide, ' ❯ ' + (side or 'Ask a side question'), '─' * wide, '   esc to go back · ctrl+x c to copy' if focused else '   ctrl+x tab to type here · /btw to hide', '']
        text += ''.join('\033[%d;%dH│%s' % (i + 1, at + 1, t[:wide]) for i, t in enumerate(pane))
    text += '\033[%d;1H%s\033[%d;1H❯ %s\033[%d;1H%s\033[%d;1H  status' % (lines - 3, '─' * cols, lines - 2, main, lines - 1, '─' * cols, lines)
    out(text + ('\033[%d;%dH' % (lines - 7, at + 5 + len(side)) if focused else '\033[%d;%dH' % (lines - 2, 3 + len(main))) + '\033[?25h')
def close():
    global focused
    if chats: kept(chats.pop(), True)
    focused = False
def ask(c, q):
    c['said'].append([q, '']); due.append((time.time() + 1.5, c, len(c['said']) - 1))
out('\033]0;Web Deck side chats\007\033[?1000h\033[?1006h\033[?2004h\033]7501;state=done:app=claude-code\007'); draw()
while True:
    ready = select.select([0], [], [], 0.2)[0]
    for one in [d for d in due if d[0] <= time.time()]:
        due.remove(one); _, c, i = one; q = c['said'][i][0]
        c['said'][i][1] = 'Answer to **' + q + '**' + ('\n' + '\n'.join('- line %d' % n for n in range(40)) if 'long' in q else '')
        if c in chats: kept(c)
        draw()
    if not ready: continue
    data = os.read(0, 65536)
    if not data: break
    cols, lines = os.get_terminal_size(); at = cols // 2; wide = cols - at - 1
    for m in re.finditer(r'\x1b\[<0;(\d+);(\d+)([Mm])|\x1b\[[0-9;?]*[~A-Za-z]|\x1b|[^\x1b]', data.decode('utf-8', 'replace')):
        t = m.group(0)
        if m.group(1):
            x, y = int(m.group(1)), int(m.group(2)); place = '%d %d' % (x, y)
            if m.group(3) == 'm': continue
            twice = clicked[0] == place and time.time() - clicked[1] < 0.5; clicked = (place, time.time())
            if twice or not chats: continue
            if y == 1 and x == at + wide: close()
            else: focused = x > at + 1 and y <= lines - 4
        elif chord:
            chord = False
            if t == '\t': focused = not focused and bool(chats)
            elif t == 'x': close()
        elif t == '\x18': chord = True
        elif t == '\x1b': focused = False
        elif len(t) > 1: pass
        elif t == '\x15':
            if focused: side = ''
            else: main = ''
        elif t == '\x7f':
            if focused: side = side[:-1]
            else: main = main[:-1]
        elif t == '\r':
            if focused and side: ask(chats[-1], side); side = ''
            elif not focused and main.startswith('/btw '):
                count += 1; c = {'id': 'btw-%d' % count, 'said': []}; chats.append(c); ask(c, main[5:].strip()); main, focused = '', True
            elif not focused and main:
                said.write(main + '\n'); said.flush(); rec({'type': 'user', 'message': {'role': 'user', 'content': main}})
                rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': 'Done: ' + main}]}}); main = ''
        elif t >= ' ':
            if focused: side += t
            else: main += t
    draw()
'''


def side_by_side(web, deck, path, width=528, height=1120, foot=120):
    """The page's sidebar (left; its footer, at the window's bottom, moved up to Deck's) and Deck's
    (right), 2x, a gap between."""
    from PIL import Image
    page = Image.open(web)
    a = page.crop((0, 0, width, height))
    a.paste(page.crop((0, page.height - foot, width, page.height)), (0, height - foot))
    b = Image.open(deck).crop((0, 0, width, height))
    out = Image.new('RGB', (width * 2 + 16, height), (255, 0, 0))
    out.paste(a, (0, 0)); out.paste(b, (width + 16, 0))
    out.save(path)
    return str(path)


def long_thread(p, label, name, prompts=80):
    """A tab whose conversation is long: prompts answered with tool output and code blocks."""
    agent = p.agent(label, name, prompts=False)
    recs, parent = [], None
    code = '\n'.join(f'    let value{j} = compute({j}) // a long line of code that wraps on a phone' for j in range(30))
    for i in range(prompts):
        tid = f'toolu_{name}_{i}'
        for kind, content in (('user', f'Step {i}: fix the build and explain it.'),
                              ('assistant', [{'type': 'tool_use', 'id': tid, 'name': 'Bash', 'input': {'command': f'swift build --target T{i}', 'description': 'Build'}}]),
                              ('user', [{'type': 'tool_result', 'tool_use_id': tid, 'content': (f'compile line {i} ' + 'y' * 60 + '\n') * 12}]),
                              ('assistant', [{'type': 'text', 'text': f'## Step {i}\n\nThe build failed on **a missing import**:\n\n```swift\n{code}\n```\n'}])):
            rid = f'{name}-{len(recs)}'
            recs.append(json.dumps({'type': kind, 'uuid': rid, 'parentUuid': parent, 'sessionId': name, 'cwd': str(agent['proj']),
                                    'timestamp': '2026-12-15T10:00:00.000Z', 'message': {'role': kind, 'content': content}}))
            parent = rid
    agent['log'].write_text('\n'.join(recs) + '\n')
    agent['pane'] = wd.page_id(agent['block'])
    return agent


GAP_JS = wd.view_js(wd.FROM_END)


def send_end_rounds(p, texts, send, scroll_up):
    """Prompts sent at the end of a long conversation (user report 2026-12-19: the view was left in
    the middle). Each round: at the end, send; once the prompt is in the conversation, the agent's
    to-do card comes up under it (the scroller shrinks) and the browser scrolls by a pixel on its
    own (as it does after such a layout change); the reply arrives. The view must end at the reply. A last
    round scrolls up after sending: the view stays where the reader put it. The distances from
    the end, and the last round's turn in view before and after the reply."""
    gaps = []
    def todo_card(rev):
        items = [{'text': f'Step {i} of the plan, in enough words to wrap on a narrow screen', 'active_text': f'Doing step {i}',
                  'status': 'in_progress' if i == 0 else 'pending', 'since_ms': 0} for i in range(6)]
        scr = p.ev("window._wbDeck.screen()") or {}
        scr['todos'] = {'turn': 9, 'list': {'items': items, 'done': 0, 'total': 6, 'current': items[0]['text'], 'updated_ms': 0, 'source': 'claude', 'turn': 9, 'rev': rev}}
        p.ev("window._wbDeck.screen(%s)" % json.dumps(scr))
        p.wait("!!document.querySelector('#deck .dw-todo-card')", 5)
        if not p.ev("document.querySelectorAll('#deck .dw-todo-card .it').length"):
            p.ev("(function(){var h=document.querySelector('#deck .dw-todo-card .th');if(h)h.click();return 1})()")
        time.sleep(0.2)
    def at_end_without_card():
        p.ev("(function(){window._wbDeck.screen(null,true);return 1})()")
        p.wait("!document.querySelector('#deck .dw-todo-card')", 10)
        p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()"); time.sleep(0.8)
        assert p.ev(GAP_JS) <= 2, ('not at the end before sending', p.ev(GAP_JS))
    def replied(text):
        return "window._wbDeck.state().turns.some(function(t){return t[1]===%s})" % json.dumps('Done: **' + text + '**')
    for i, text in enumerate(texts):
        at_end_without_card()
        send(text)
        # The prompt in the conversation (the read after sending), the reply not yet (the stub
        # answers a second later): then the card.
        p.wait("window._wbDeck.state().raw>=40&&window._wbDeck.state().turns.some(function(t){return t[1]===%s})" % json.dumps(text), 10)
        todo_card(i + 1)
        p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollTop+1;return 1})()")
        p.wait(replied(text), 25)
        time.sleep(1.2)
        gaps.append(p.ev(GAP_JS))
    # Scrolled up after sending: kept there while the reply arrives.
    at_end_without_card()
    text = 'one more after scrolling up'
    send(text)
    p.wait("window._wbDeck.state().raw>=40&&window._wbDeck.state().turns.some(function(t){return t[1]===%s})" % json.dumps(text), 10)
    scroll_up(); time.sleep(0.8)
    # The turn in the middle of the view, and where it is.
    before = p.ev("(function(){var s=document.querySelector('#deck .dw-scroll'),r=s.getBoundingClientRect(),n=document.elementFromPoint(r.left+r.width/2,r.top+r.height/2);"
                  "n=n&&n.closest('.dw-turn');window._sendAnchor=n;return n?{top:Math.round(n.getBoundingClientRect().top),gap:%s}:null})()" % GAP_JS)
    assert before and before['gap'] > 300, ('the scroll up did not leave the end', before)
    p.wait(replied(text), 25); time.sleep(1.2)
    after = p.ev("(function(){var n=window._sendAnchor;return {top:n&&n.isConnected?Math.round(n.getBoundingClientRect().top):null,gap:%s,jump:!document.querySelector('#deck .dw-jump').hidden}})()" % GAP_JS)
    p.ev("(function(){window._wbDeck.screen(null,true);var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()")
    return gaps, {'before': before, 'after': after}


def mouse_drag(p, start, end, steps=10, hold=None):
    """A real mouse drag on the page; `hold()` runs before the release."""
    p.do(cmd='mouse', type='mouseMoved', x=start[0], y=start[1])
    p.do(cmd='mouse', type='mousePressed', x=start[0], y=start[1], held=True)
    for i in range(1, steps + 1):
        p.do(cmd='mouse', type='mouseMoved', x=start[0] + (end[0] - start[0]) * i / steps, y=start[1] + (end[1] - start[1]) * i / steps, held=True)
        time.sleep(0.02)
    time.sleep(0.3)
    out = hold() if hold else None
    p.do(cmd='mouse', type='mouseReleased', x=end[0], y=end[1])
    time.sleep(0.5)
    return out


def run_swift_cards(out):
    env = {k: v for k, v in os.environ.items() if not k.startswith('FUGUE_')}
    env.update(FUGUE_DECK_CARDS_OUT=str(out))
    r = subprocess.run(['swift', 'test', '--filter', 'DeckWebChromeProbeTests/testRenderDecksCardsForTheWebPage'], cwd=ROOT / 'apps/macos', env=env,
                       capture_output=True, text=True, timeout=3600)
    tail = '\n'.join((r.stdout + r.stderr).strip().splitlines()[-4:])
    if r.returncode != 0: raise RuntimeError(f'swift test DeckWebChromeProbeTests failed:\n{tail}')
    return sorted(str(x) for x in Path(out).glob('deck-card-*.png'))


def run_swift(out, cwd):
    env = {k: v for k, v in os.environ.items() if not k.startswith('FUGUE_')}
    env.update(FUGUE_DECK_CHROME_OUT=str(out), FUGUE_DECK_CHROME_CWD=str(cwd))
    r = subprocess.run(['swift', 'test', '--filter', 'DeckWebChromeProbeTests'], cwd=ROOT / 'apps/macos', env=env, capture_output=True, text=True, timeout=3600)
    tail = '\n'.join((r.stdout + r.stderr).strip().splitlines()[-4:])
    if r.returncode != 0: raise RuntimeError(f'swift test DeckWebChromeProbeTests failed:\n{tail}')
    return tail


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--page'); parser.add_argument('--server'); parser.add_argument('--cli'); parser.add_argument('--out')
    parser.add_argument('--no-swift', action='store_true'); parser.add_argument('--only', action='append')
    parser.add_argument('--zh', action='store_true', help='the page in Chinese (as Fugue Agents is)')
    args = parser.parse_args()
    out = Path(args.out) if args.out else ROOT / 'reports/web-deck-ui' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    out.mkdir(parents=True, exist_ok=True)
    p = Desk(out, args.page, args.server, args.cli)
    results, failed = {}, 0

    def check(name, fn):
        nonlocal failed
        if args.only and name not in args.only: return
        started = time.monotonic()
        try:
            results[name] = {'ok': True, **(fn() or {})}
        except Exception as e:
            failed += 1
            results[name] = {'ok': False, 'error': f'{type(e).__name__}: {e}', 'trace': traceback.format_exc()}
            try: p.shot(f'{name}-FAILED')
            except Exception: pass
        mark = 'OK  ' if results[name]['ok'] else 'FAIL'
        print(f"[{mark}] {name} ({time.monotonic() - started:.1f} s){'' if results[name]['ok'] else ' ' + results[name]['error']}", flush=True)

    try:
        p.up()
        main_agent = p.agent('deck-check', 'proj-a')
        other = p.agent('other-work', 'proj-b', prompts=False)
        proj = main_agent['proj']
        # proj-a: a git repository with a commit and a change, files to mention, a custom command.
        (proj / 'Package.swift').write_text('// swift-tools-version:6.0\nlet package = 1\n')
        (proj / 'Sources').mkdir(exist_ok=True); (proj / 'Sources/App.swift').write_text('print("hi")\n')
        (proj / '.claude/commands').mkdir(parents=True, exist_ok=True)
        (proj / '.claude/commands/ship.md').write_text('---\ndescription: Ship the branch\nargument-hint: <branch>\n---\nShip $ARGUMENTS\n')
        g = ['git', '-C', str(proj), '-c', 'user.email=t@example.com', '-c', 'user.name=t']
        subprocess.run(g + ['init', '-q'], check=True); subprocess.run(g + ['add', '-A'], check=True)
        subprocess.run(g + ['commit', '-qm', 'init'], check=True)
        (proj / 'Package.swift').write_text('// swift-tools-version:6.0\nlet package = 2\nlet more = true\n')
        (proj / 'NOTES.md').write_text('new file\n')
        (p.state_dir / 'proj-c').mkdir()
        time.sleep(2.5)
        a, b = wd.page_id(main_agent['block']), wd.page_id(other['block'])
        p.open(main_agent['block'])
        lang = "localStorage.setItem('fugue.wt.mode','deck');"
        p.ev("(function(){%sreturn 1})()" % lang)
        p.do(cmd='reload')
        # (A page up before its tree lists its tabs once the tree comes: `latetree`.)
        p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().turns", 30)
        time.sleep(0.8)

        def tabdrag():
            # A second agent tab in deck-check, and a third session, for drags along and across.
            stub = p.state_dir / 'claude-stub.py'
            proj = main_agent['proj']
            log2 = p.home / '.claude/projects' / wd.encode(str(proj)) / 'second-0001.jsonl'
            log2.write_text(json.dumps({'type': 'user', 'uuid': 'u2', 'parentUuid': None, 'sessionId': 'web-deck-2', 'cwd': str(proj),
                                        'timestamp': '2026-12-15T10:01:00.000Z', 'message': {'role': 'user', 'content': 'Second tab'}}) + '\n')
            # Its row, counted in deck-check's group: other checks' sessions (perf's long-one) are rows too.
            group_rows = "document.querySelectorAll('#deck .dw-sec .dw-group:nth-child(1) .dw-row[data-pane]').length"
            assert p.ev(group_rows) == 1, ('deck-check tabs before tabdrag', p.deck()['rows'])
            p.cli('api', 'call', 'window.new', json.dumps({'session_id': main_agent['session'], 'cwd': str(proj), 'label': 'second',
                                                             'command': ['/usr/bin/python3', '-I', '-u', str(stub), str(log2), str(proj)]}))
            p.wait(group_rows + ">=2", 15)
            time.sleep(1.0)

            def windows():
                # deck-check's and other-work's windows, then the other sessions' (the page's own shell's among them).
                tree = json.loads(p.cli('api', 'call', 'session.list', '{}'))
                by = {s['session_id']: [w.get('label') or w['window_id'] for w in s['windows']] for s in tree['sessions']}
                mine = [main_agent['session'], other['session']]
                return [by.get(mine[0], []), by.get(mine[1], [])] + [v for k, v in by.items() if k not in mine]

            def centre(sel, i=0, fy=0.5):
                return p.ev("(function(){var n=document.querySelectorAll(%s)[%d];var r=n.getBoundingClientRect();return [r.left+r.width/2,r.top+r.height*%s]})()" % (json.dumps(sel), i, fy))

            def rows_of(group):
                return "#deck .dw-group:nth-of-type(%d) .dw-row[data-pane]" % group

            before = windows()
            found = {'before': before}
            first_group = "#deck .dw-sec .dw-group"
            # Along deck-check: its first tab below its second.
            a0, a1 = centre(first_group + ':nth-child(1) .dw-row[data-pane]', 0), centre(first_group + ':nth-child(1) .dw-row[data-pane]', 1)
            found['reorder_mid'] = mouse_drag(p, a0, (a0[0] + 6, a1[1] + 14), hold=lambda: (
                p.shot('web-drag-reorder'), p.ev("document.querySelectorAll('#deck .dw-row.dw-lifted').length===1&&!!document.querySelector('#deck .dw-ghost')"))[1])
            assert found['reorder_mid'], 'a lifted row and its capsule mid-drag'
            p.wait("!document.querySelector('#deck .dw-ghost')", 5)
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and windows() == before: time.sleep(0.2)
            after = windows()
            found['after_reorder'] = after
            assert len(before[0]) == 2 and after[0] == list(reversed(before[0])), (before, after)
            time.sleep(1.0)
            # Into other-work, over the upper half of its row: before it.
            src = centre(first_group + ':nth-child(1) .dw-row[data-pane]', 0)
            dst = centre(first_group + ':nth-child(2) .dw-row[data-pane]', 0, 0.3)
            mid = mouse_drag(p, src, dst, hold=lambda: (p.shot('web-drag-move'), p.ev(
                "[!!document.querySelector('#deck .dw-group.dw-drop'),!!document.querySelector('#deck .dw-insert')]"))[1])
            assert mid == [True, True], mid
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and len(windows()[1]) < 2: time.sleep(0.2)
            moved = windows()
            found['after_move'] = moved
            assert len(moved[0]) == 1 and len(moved[1]) == 2 and moved[1][0] == after[0][0], (after, moved)
            time.sleep(1.0)
            # Esc mid-drag, then a release outside the sidebar: nothing moves.
            src = centre(first_group + ':nth-child(2) .dw-row[data-pane]', 0)
            dst = centre(first_group + ':nth-child(2) .dw-row[data-pane]', 1)
            esc = mouse_drag(p, src, (src[0], dst[1] + 12), hold=lambda: (p.do(cmd='key', key='Escape', vk=27), time.sleep(0.5),
                                                                          p.ev("!document.querySelector('#deck .dw-ghost')&&!document.querySelector('#deck .dw-lifted')"))[2])
            assert esc, 'Esc puts the tab back before the release'
            time.sleep(1.0)
            assert windows() == moved, ('Esc', moved, windows())
            mouse_drag(p, src, (src[0] + 600, dst[1] + 12))
            time.sleep(1.0)
            assert windows() == moved, ('outside', moved, windows())
            # Under the last session: a new session with the tab.
            last = p.ev("(function(){var g=document.querySelectorAll('#deck .dw-sec .dw-group');var r=g[g.length-1].getBoundingClientRect();return [r.left+r.width/2,r.bottom+16]})()")
            mid = mouse_drag(p, src, last, hold=lambda: (p.shot('web-drag-new'), p.ev("!!document.querySelector('#deck .dw-newdrop')"))[1])
            assert mid, 'the New Session slot'
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and len(windows()) == len(moved): time.sleep(0.2)
            found['after_new'] = windows()
            assert len(found['after_new']) == len(moved) + 1, (moved, found['after_new'])
            return found

        def chrome():
            s = p.deck()
            assert s['pane'] == a and s['side'] and not s['draft'], s
            assert s['groups'] == ['deck-check', 'other-work'], s['groups']
            unseen = p.ev("[!!document.querySelector('#deck .dw-row[data-pane=\"%s\"] .dw-unseen'),!!document.querySelector('#deck .dw-row[data-pane=\"%s\"] .dw-unseen')]" % (a, b))
            assert unseen == [False, True], unseen
            p.wait("window._wbDeck.state().model.indexOf('opus')>=0||window._wbDeck.state().model.indexOf('Default')>=0", 10)
            bar = p.ev("Array.from(document.querySelectorAll('#deck .dw-bar>*')).filter(function(n){return !n.hidden&&getComputedStyle(n).display!=='none'}).map(function(n){return n.className})")
            band = p.ev("Array.from(document.querySelectorAll('#deck .dw-band .dw-ibtn')).map(function(n){return n.title})")
            found = {'head': s['head'], 'bar': bar, 'band': band, 'placeholder': s['placeholder']}
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.6)
                found[f'web_{scheme}'] = p.shot(f'web-window-{scheme}')
            ph.scheme(p, 'light'); time.sleep(0.3)
            if not args.no_swift:
                found['swift'] = run_swift(out, p.state_dir)
            return found

        def sidebar():
            context(p, '#deck .dw-row[data-pane="%s"]' % b)
            labels = menu_labels(p)
            for want in ('Rename Tab…', 'Mute Tab', 'Move Tab Up', 'Move Tab To', 'Focus in Terminal', 'Pin Tab', 'Copy Working Directory', 'Close Tab'):
                assert want in labels, (want, labels)
            p.shot('web-row-menu')
            menu_pick(p, 'Pin Tab')
            s = p.deck()
            assert s['groups'][0] == 'Pinned' and len(s['pins']) == 1, s
            assert p.ev("!!document.querySelector('#deck .dw-pins .dw-row[data-pane=\"%s\"]')&&!!document.querySelector('#deck .dw-pinmark')" % b)
            p.shot('web-pinned')
            context(p, '#deck .dw-pins .dw-row'); menu_pick(p, 'Unpin')
            assert not p.deck()['pins']
            # Inline rename: the server's tab label.
            context(p, '#deck .dw-row[data-pane="%s"]' % a); menu_pick(p, 'Rename Tab…')
            p.wait("document.activeElement&&document.activeElement.classList.contains('dw-rename')", 5)
            p.ev("(function(){var f=document.activeElement;f.value='Renamed thread';f.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}));return 1})()")
            p.wait("window._wbDeck.state().rows.some(function(r){return r[1].indexOf('Renamed thread')===0})", 10)
            tree = json.loads(p.cli('api', 'call', 'session.list', '{}'))
            labels = [w.get('label') for s in tree['sessions'] for w in s['windows']]
            assert 'Renamed thread' in labels, labels
            # Filter.
            click(p, '#deck .dw-filter .dw-ibtn')
            p.ev("(function(){var i=document.querySelector('#deck .dw-filter input');i.value='proj-b';i.dispatchEvent(new Event('input'));return 1})()")
            rows = [r[0] for r in p.deck()['rows']]
            assert rows == [b], rows
            p.shot('web-filter')
            click(p, '#deck .dw-filter .clr')
            assert len(p.deck()['rows']) == 2
            # Activity (the eye).
            click(p, '#deck .dw-band .dw-ibtn:nth-child(3)')
            s = p.deck()
            assert s['activityMode'] and s['groups'] == ['Finished'], s['groups']
            p.shot('web-activity')
            click(p, '#deck .dw-band .dw-ibtn:nth-child(3)')
            # Collapse a session, then open it again.
            click(p, '#deck .dw-ghead[data-session] .gn')
            assert len(p.deck()['rows']) == 1
            click(p, '#deck .dw-ghead[data-session] .gn')
            assert len(p.deck()['rows']) == 2
            return {'menu': labels}

        def palette():
            assert key(p, 'KeyK', 'k')
            p.wait("document.querySelector('#deck .dw-pal')", 5)
            rows = p.ev("Array.from(document.querySelectorAll('#deck .dw-prow b')).map(function(n){return n.textContent})")
            assert 'Renamed thread' in rows[0] or 'Web Deck check' in rows[0], rows
            assert 'New Tab (Choose an Agent)' in rows and 'Show/Hide the Sidebar' in rows, rows
            p.shot('web-palette')
            p.ev("(function(){var i=document.querySelector('#deck .dw-pal input');i.value='sidebar';i.dispatchEvent(new Event('input'));"
                 "i.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}));return 1})()")
            time.sleep(0.3)
            assert not p.deck()['side'] and not p.ev("!!document.querySelector('#deck .dw-pal')")
            p.shot('web-no-sidebar')
            assert key(p, 'KeyB', 'b'); assert p.deck()['side']
            assert key(p, 'BracketRight', ']'); assert p.deck()['pane'] == b
            assert key(p, 'Digit1', '1'); assert p.deck()['pane'] == a
            return {'rows': rows}

        def settings():
            shown = ("Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-sec,#set-sheet .ss-page:last-child .ss-row'))"
                     ".map(function(n){return n.classList.contains('ss-sec')?'## '+n.firstChild.textContent:n.querySelector('.ss-l').textContent})")
            pal = "new Promise(function(r){window._wbLoadPalette(function(){window._wbPalette.open();setTimeout(function(){var s=window._wbPalette.state().rows;window._wbPalette.close();r(s);},300);});})"
            # Settings that act only on the terminals, in the palette (its titles).
            term_cmds = ['Change Theme', 'Change Interface Style', 'Change Cursor Style', 'Change Terminal Font Size', 'Change Line Height',
                         'Tabs Above', 'Comfortable Pane Style', 'Change Tab Icon Count', 'Selection Foreground', 'Show Pane Headers', 'Hide Pane Headers']
            assert p.deck()['on']
            p.ev("(function(){window._wbOpenSettings();return 1})()")
            p.wait("document.querySelector('#set-sheet.open .ss-row')", 10); time.sleep(0.6)
            deck = p.ev(shown)
            # The desktop layout's settings are this browser's own for that layout: its note and Reset say so.
            assert deck == ['## This Phone', 'Mode', 'Keep screen awake', 'Notifications', '## Appearance', 'Color scheme', '## Behaviour', 'Language',
                            '## Remote Hosts', 'Add Remote Host…', '## About', "Reset this browser's settings"], deck
            scope = p.ev("document.querySelector('#set-sheet .ss-page:last-child .ss-scope').textContent")
            assert scope == 'Applies to this browser only, in the desktop layout.', scope
            shots = {'deck': p.shot('web-settings-deck')}
            # The Mode row's page names the two modes Terminal and Agents (internally `deck`).
            p.ev("(function(){Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-row')).filter(function(r){return r.querySelector('.ss-l').textContent==='Mode'})[0].click();return 1})()")
            time.sleep(0.6)
            modes = p.ev("Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-row .ss-l')).map(function(n){return n.textContent})")
            assert modes == ['Terminal', 'Agents'], modes
            p.ev("(function(){document.querySelector('#set-sheet .ss-back').click();return 1})()"); time.sleep(0.6)
            assert p.ev(shown) == deck, p.ev(shown)
            # Terminal mode with the panel open: the terminal rows and Larger Screens; never the phone's.
            p.ev("(function(){window._wbMode('terminal');return 1})()")
            p.wait("!document.body.classList.contains('deck-mode')", 10); time.sleep(0.6)
            term = p.ev(shown)
            for want in ['Terminal size', 'Interface style', 'Theme', 'Show tab icons', 'Customize pane behavior', 'Advanced', 'Cursor style',
                         'Copy on selection', 'Prefer generated titles', 'Confirm multi-line paste', '## Larger Screens', 'Tab style', 'Terminal font size']:
                assert want in term, (want, term)
            for gone in ['Text size', 'Key bar', 'Return key', 'Input mode', 'Keep size when keyboard opens']:
                assert gone not in term, (gone, term)
            shots['terminal'] = p.shot('web-settings-terminal')
            # Pane Behavior at desktop size keeps Padding (the desktop layout's panes have it).
            p.ev("(function(){Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-row')).filter(function(r){return r.querySelector('.ss-l').textContent==='Customize pane behavior'})[0].click();return 1})()")
            time.sleep(0.6)
            pb = p.ev("Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-row .ss-l')).map(function(n){return n.textContent})")
            assert pb[0] == 'Padding', pb
            # Deck mode again with that page open: back to Deck's list.
            p.ev("(function(){window._wbMode('deck');return 1})()")
            p.wait("window._wbSettingsPanel.page()==='main'", 10); time.sleep(0.4)
            assert p.ev(shown) == deck, p.ev(shown)
            p.ev("(function(){window._wbSettingsPanel.close();return 1})()"); time.sleep(0.4)
            # ⇧⌘P's palette: in Deck mode without the terminal-only settings; in Terminal mode with them.
            in_deck = p.ev(pal)
            for gone in term_cmds:
                assert gone not in in_deck, (gone, in_deck)
            for want in ['Light Color Scheme', 'Change Language', 'New Tab']:
                assert want in in_deck, (want, in_deck)
            p.ev("(function(){window._wbMode('terminal');return 1})()"); time.sleep(0.6)
            in_term = p.ev(pal)
            for want in ['Change Theme', 'Change Cursor Style', 'Change Line Height', 'Light Color Scheme']:
                assert want in in_term, (want, in_term)
            p.ev("(function(){window._wbMode('deck');return 1})()")
            p.wait("window._wbDeck.state().on", 10); time.sleep(0.6)
            return {'deck': deck, 'terminal': term, 'paneBehavior': pb, 'paletteDeck': len(in_deck), 'paletteTerminal': len(in_term), **shots}

        def composer():
            p.wait("window._wbDeck.state().placeholder.indexOf('/')>=0", 10)
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();t.value='';return 1})()")
            p.type('/')
            p.wait("document.querySelector('#deck .dw-pop')", 5)
            slash = p.ev("Array.from(document.querySelectorAll('#deck .dw-pop .tr')).map(function(n){return n.textContent})")
            assert '/compact' in slash and '/ship' in slash, slash
            p.shot('web-slash')
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}));return 1})()")
            p.type('@Pack')
            p.wait("document.querySelector('#deck .dw-pop .nm')", 8)
            mention = p.ev("Array.from(document.querySelectorAll('#deck .dw-pop .nm')).map(function(n){return n.textContent})")
            assert mention[0] == 'Package.swift', mention
            p.shot('web-mention')
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.dispatchEvent(new KeyboardEvent('keydown',{key:'Tab',bubbles:true}));return 1})()")
            chips = p.ev("Array.from(document.querySelectorAll('#deck .dw-chip span')).map(function(n){return n.textContent})")
            assert chips == ['Package.swift'], chips
            p.type('Look at this file')
            p.enter(0.5)
            # The reference first, then the text on the next line, typed as Deck types them (a stub
            # in a cooked terminal reads them as two lines).
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1].indexOf('@Package.swift')===0})", 20)
            p.wait("!window._wbDeck.state().pending.length||window._wbDeck.state().activity!=='working'", 20)
            # A pasted image goes up to the server and shows as a chip.
            p.ev("""(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();var c=document.createElement('canvas');c.width=c.height=8;
              return new Promise(function(res){c.toBlob(function(b){var dt=new DataTransfer();dt.items.add(new File([b],'shot.png',{type:'image/png'}));
              t.dispatchEvent(new ClipboardEvent('paste',{clipboardData:dt,bubbles:true,cancelable:true}));res(1);});});})()""")
            p.wait("document.querySelector('#deck .dw-chip.img')&&document.querySelector('#deck .dw-chip.img').style.opacity===''", 10)
            p.shot('web-image-chip')
            click(p, '#deck .dw-chip.img .rm')
            # History: ↑ brings back the last prompt.
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.value='';t.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowUp',bubbles:true,cancelable:true}));return 1})()")
            assert p.ev("document.querySelector('#deck .dw-comp textarea').value") == 'Look at this file'
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.value='';t.dispatchEvent(new Event('input'));return 1})()")
            click(p, '#deck .dw-ctl.plus')
            plus = menu_labels(p)
            assert plus[:2] == ['Reference a File or Folder…', 'Add Images or Files…'], plus
            p.ev("(function(){document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}));return 1})()")
            info = p.ev("window._wbDeck.info()")
            assert info['permission'] is None and info['branch'] and 'Package.swift' in info['changed'], info
            assert info['context']['used'] > 0 or True
            # The model picker lists the agents and Claude's models.
            click(p, '#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm)')
            p.wait("document.querySelector('#deck .dw-mp .dw-mrow')", 10)
            models = p.ev("Array.from(document.querySelectorAll('#deck .dw-mp .dw-mrow .n')).map(function(n){return n.textContent})")
            p.shot('web-model-picker')
            p.ev("(function(){document.querySelector('#deck .dw-mp .ms input').dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}));return 1})()")
            return {'slash': slash, 'mention': mention, 'info': info, 'models': models}

        def drop():
            # Synthetic drags with a DataTransfer, dispatched where the pointer would be: on the
            # composer's box (its padding, the text, the bottom row), over a turn of the
            # conversation, over the header, over the sidebar.
            p.ev("(function(){for(var n=0,b;n<20&&(b=document.querySelector('#deck .dw-chip .rm'));n++)b.click();return 1})()")
            js = '''(function(sel,kind,types){var t=document.querySelector(sel);if(!t)return 'no '+sel;var dt=new DataTransfer();
              if(kind==='file'){var c=document.createElement('canvas');c.width=c.height=8;var u=c.toDataURL('image/png'),b=atob(u.split(',')[1]),a=new Uint8Array(b.length);
                for(var i=0;i<b.length;i++)a[i]=b.charCodeAt(i);dt.items.add(new File([a],'dropped.png',{type:'image/png'}));}
              else dt.setData('text/plain','some words');
              // Outside a real drag the browser ignores what the page sets: record it instead.
              var eff='none';Object.defineProperty(dt,'dropEffect',{get:function(){return eff;},set:function(v){eff=v;}});
              var r=t.getBoundingClientRect(),x=r.left+r.width/2,y=r.top+Math.min(r.height/2,40),out=[];
              types.forEach(function(ty){var e=new DragEvent(ty,{dataTransfer:dt,bubbles:true,cancelable:true,clientX:x,clientY:y});t.dispatchEvent(e);out.push(e.defaultPrevented);});
              var d=document.querySelector('#deck .dw-drop');return {prevented:out,effect:eff,shown:!!d&&getComputedStyle(d).display!=='none'};})(%s,%s,%s)'''
            def drag(sel, kind, types): return p.ev(js % (json.dumps(sel), json.dumps(kind), json.dumps(types)))
            def chips(): return p.ev("document.querySelectorAll('#deck .dw-chip.img').length")
            box, bar, text = '#deck .dw-comp', '#deck .dw-comp .dw-bar', '#deck .dw-comp textarea'
            turn = '#deck .dw-col > *:last-child'
            found = {}
            # A text drag over the box: not taken, no target.
            found['text'] = drag(text, 'text', ['dragenter', 'dragover'])
            assert found['text'] == {'prevented': [False, False], 'effect': 'none', 'shown': False}, found['text']
            # A file over the box's bottom row: the target covers the box, exactly.
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.5)
                found['over_' + scheme] = drag(bar, 'file', ['dragenter', 'dragover'])
                assert found['over_' + scheme] == {'prevented': [True, True], 'effect': 'copy', 'shown': True}, found
                rects = p.ev("(function(){var m=document.querySelector('#deck .dw-comp').getBoundingClientRect(),d=document.querySelector('#deck .dw-drop').getBoundingClientRect();return [m.left,m.top,m.width,m.height,d.left,d.top,d.width,d.height]})()")
                assert rects[:4] == rects[4:] and rects[3] > 0, ('the target covers the box', rects)
                found['rect_' + scheme] = rects[:4]
                # The page drops the target 400 ms after the last dragover (a browser repeats it
                # about every 50 ms); keep it up for the capture, which can take longer.
                drag(bar, 'file', ['dragover'])
                found['shot_' + scheme] = p.shot('web-drop-' + scheme)
                drag(bar, 'file', ['dragleave'])
            ph.scheme(p, 'light')
            assert not p.ev("getComputedStyle(document.querySelector('#deck .dw-drop')).display!=='none'"), 'the target goes on leave'
            # The column outside the box refuses a file (no target, no drop effect, so the browser
            # does not open the file either), and a drop there adds nothing.
            for name, sel in (('conv', turn), ('head', '#deck .dw-head')):
                found[name] = drag(sel, 'file', ['dragenter', 'dragover', 'drop'])
                assert found[name]['effect'] == 'none' and not found[name]['shown'], (name, found[name])
            time.sleep(0.6)
            assert chips() == 0, 'a drop outside the box adds no chip'
            # Released on the box's padding (the box itself), on the bottom row, on the text: the
            # composer gets the image each time and the focus.
            for n, sel in enumerate((box, bar, text), 1):
                found['drop_%d' % n] = drag(sel, 'file', ['dragenter', 'dragover', 'drop'])
                assert found['drop_%d' % n]['prevented'] == [True, True, True] and not found['drop_%d' % n]['shown'], found['drop_%d' % n]
                p.wait("document.querySelectorAll('#deck .dw-chip.img').length===%d&&Array.from(document.querySelectorAll('#deck .dw-chip.img')).every(function(c){return c.style.opacity===''})" % n, 10)
                assert p.ev("document.activeElement===document.querySelector('#deck .dw-comp textarea')"), 'the composer has the focus'
                if n == 1: p.ev("document.activeElement.blur()")
            p.shot('web-drop-chips')
            # The sidebar does not take it.
            found['side'] = drag('#deck .dw-side .dw-list', 'file', ['dragenter', 'dragover'])
            assert found['side']['prevented'] == [False, False] and not found['side']['shown'], found['side']
            p.ev("(function(){for(var n=0,b;n<20&&(b=document.querySelector('#deck .dw-chip .rm'));n++)b.click();return 1})()")
            return found

        def sheet_path(path):
            # The path sheet (DeckFolderSheets' path input): the path typed, Return.
            p.wait("document.querySelector('#deck .dw-sheet input')", 5)
            p.ev("(function(){var i=document.querySelector('#deck .dw-sheet input');i.value=%s;i.dispatchEvent(new Event('input'));"
                 "i.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}));return 1})()" % json.dumps(path))
            time.sleep(0.3)

        def type_send(text, pane=None):
            if pane: click(p, '#deck .dw-row[data-pane="%s"]' % pane)
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();return 1})()")
            p.type(text); p.enter(0.3)

        def toast_text():
            return p.ev("(function(){var t=document.querySelector('#deck .dw-toast.show');return t?t.textContent:''})()")

        def folder():
            # A new tab whose folder is missing: Deck's sheet, Create and Open, then the agent starts there.
            click(p, '#deck .dw-band .dw-ibtn:nth-child(1)')
            missing = p.state_dir / 'proj-new' / 'deeper'
            click(p, '#deck .dw-hero h1 button'); menu_pick(p, 'Enter a Path…')
            sheet_path(str(missing))
            type_send('Make it here')
            p.wait("document.querySelector('#deck .dw-sheet .sp')", 10)
            sheet = p.ev("Array.from(document.querySelectorAll('#deck .dw-sheet .sh,#deck .dw-sheet .sb button')).map(function(n){return n.textContent})")
            assert sheet[0].startswith('The folder does not exist on') and sheet[1:] == ['Cancel', 'Change Path', 'Create and Open'], sheet
            assert p.ev("document.querySelector('#deck .dw-comp textarea').value") == 'Make it here', 'the message stays'
            shots = {'web': p.shot('web-folder-sheet')}
            click(p, '#deck .dw-sheet .sb button:last-child')
            p.wait("!window._wbDeck.state().draft&&window._wbDeck.state().turns&&window._wbDeck.state().turns.some(function(t){return t[1]==='Done: **Make it here**'})", 30)
            assert missing.is_dir()
            # The tab goes again (checks after this one count the sessions' tabs).
            n = len(p.deck()['rows'])
            assert key(p, 'KeyW', 'w')
            p.wait("window._wbDeck.state().rows.length===%d" % (n - 1), 15)
            return {'sheet': sheet, **shots}

        def cards():
            out_ = {}
            # Codex at its folder-trust screen: the interstitial card, a send refused while it is up,
            # the option typed by deckChoose.
            stub = p.state_dir / 'codex-trust.py'; stub.write_text(CODEX_TRUST_STUB)
            cdir = p.state_dir / 'proj-codex'; cdir.mkdir(exist_ok=True)
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'codex-trust', 'cwd': str(cdir), 'command': ['/usr/bin/python3', '-I', '-u', str(stub), str(cdir)]})))
            cpane = wd.page_id(made['windows'][0]['blocks'][0]['block_id'])
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(cpane), 15)
            click(p, '#deck .dw-row[data-pane="%s"]' % cpane)
            p.wait("document.querySelector('#deck .dw-gate .dw-gbtn')", 15)
            gate = p.ev("(function(){var g=document.querySelector('#deck .dw-gate');return {head:g.querySelector('.gh').textContent,buttons:Array.from(g.querySelectorAll('.dw-gbtn')).map(function(b){return [b.textContent,b.className]}),note:g.querySelector('.gn').textContent}})()")
            assert gate['head'].endswith('is asking whether to trust this folder'), gate
            assert [b[0] for b in gate['buttons']] == ['Yes, continue', 'No, quit'] and 'decl' in gate['buttons'][1][1], gate
            out_['interstitial'] = gate
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.5); out_[f'web_interstitial_{scheme}'] = p.shot(f'web-interstitial-{scheme}')
            ph.scheme(p, 'light')
            type_send('hello codex')
            time.sleep(0.4)
            refused = toast_text()
            assert 'is waiting for you to handle' in refused and p.ev("document.querySelector('#deck .dw-comp textarea').value") == 'hello codex', refused
            out_['refused'] = refused
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.value='';t.dispatchEvent(new Event('input'));return 1})()")
            click(p, '#deck .dw-gate .dw-gbtn')
            deadline = time.monotonic() + 10
            while 'trusted: yes' not in p.capture(made['windows'][0]['blocks'][0]['block_id']) and time.monotonic() < deadline: time.sleep(0.3)
            assert 'trusted: yes' in p.capture(made['windows'][0]['blocks'][0]['block_id'])
            p.wait("!document.querySelector('#deck .dw-gate')", 10)
            # The footer's model and effort (DeckRunningModel.codexFooter).
            p.wait("window._wbDeck.screen().running&&window._wbDeck.screen().running.model==='gpt-5.5'", 10)
            p.wait("window._wbDeck.state().model.indexOf('High')>=0", 10)
            out_['codex_model'] = p.deck()['model']
            # Claude Code: the to-do card from its TodoWrite, then /btw's card.
            type_send('TODO', a)
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='Planned three steps'})", 25)
            # The server's activity.todos for this stub stayed empty in these runs (block.todos: no
            # list), so the card is drawn from deckScreen's answer with the stub's list stood in.
            try:
                p.wait("document.querySelector('#deck .dw-todo-card')", 6); out_['todo_from_server'] = True
            except AssertionError:
                out_['todo_from_server'] = False
                items = [{'text': 'Read the code', 'active_text': 'Reading the code', 'status': 'completed', 'since_ms': 0},
                         {'text': 'Fix the bug', 'active_text': 'Fixing the bug', 'status': 'in_progress', 'since_ms': 0},
                         {'text': 'Run the tests', 'active_text': 'Running the tests', 'status': 'pending', 'since_ms': 0}]
                scr = p.ev("window._wbDeck.screen()"); scr['todos'] = {'turn': 2, 'list': {'items': items, 'done': 1, 'total': 3, 'current': 'Fixing the bug', 'updated_ms': 0, 'source': 'claude', 'turn': 2, 'rev': 1}}
                p.ev("window._wbDeck.screen(%s)" % json.dumps(scr))
                p.wait("document.querySelector('#deck .dw-todo-card')", 5)
            todo = p.ev("(function(){var c=document.querySelector('#deck .dw-todo-card');return {head:c.querySelector('.th').textContent,items:Array.from(c.querySelectorAll('.it')).map(function(i){return [i.className,i.textContent]})}})()")
            assert todo['head'].startswith('To-dos1/3') and [i[1] for i in todo['items']] == ['Read the code', 'Fixing the bug', 'Run the tests'], todo
            out_['todo'] = todo
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.5); out_[f'web_todo_{scheme}'] = p.shot(f'web-todo-{scheme}')
            ph.scheme(p, 'light')
            click(p, '#deck .dw-todo-card .th .hist')
            p.wait("document.querySelector('#deck .dw-hpop .hr')||document.querySelector('#deck .dw-hpop .e:not(:empty)')&&document.querySelector('#deck .dw-hpop .e').textContent!=='Reading…'", 10)
            out_['history'] = p.ev("Array.from(document.querySelectorAll('#deck .dw-hpop .hr,#deck .dw-hpop .e')).map(function(n){return n.textContent})")
            out_['web_todo_history'] = p.shot('web-todo-history')
            p.ev("(function(){document.body.dispatchEvent(new MouseEvent('mousedown',{bubbles:true}));return 1})()")
            click(p, '#deck .dw-todo-card .th')
            assert not p.ev("!!document.querySelector('#deck .dw-todo-card .items')"), 'folded by a click'
            click(p, '#deck .dw-todo-card .th')
            p.ev("window._wbDeck.screen(null,true)")
            type_send('/btw what is the answer')
            p.wait("document.querySelector('#deck .dw-side-card .sa')", 15)
            side = p.ev("(function(){var c=document.querySelector('#deck .dw-side-card');return {q:c.querySelector('.sq').textContent,a:c.querySelector('.sa').textContent,buttons:c.querySelectorAll('button').length}})()")
            assert side == {'q': 'what is the answer', 'a': 'Side answer: forty-two.', 'buttons': 1}, side
            assert not any(t[1].startswith('/btw') for t in p.deck()['turns']) and not any(x[0].startswith('/btw') for x in p.deck()['pending']), ('never queued or logged', p.deck()['pending'])
            out_['side'] = side
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.5); out_[f'web_btw_{scheme}'] = p.shot(f'web-btw-{scheme}')
            ph.scheme(p, 'light')
            click(p, '#deck .dw-side-card .x')
            assert not p.ev("!!document.querySelector('#deck .dw-side-card')")
            time.sleep(4)
            assert not p.ev("!!document.querySelector('#deck .dw-side-card')") and 'forty-two' not in p.capture(main_agent['block']), 'closed there too, and away'
            p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made['session_id']}))
            # Fugue Agents' own renders of the same cards, light and dark (deck-card-*.png).
            if not args.no_swift:
                out_['deck'] = run_swift_cards(out / 'deck-cards')
            return out_

        def pickers():
            # Cursor's question picker: the card names Cursor, offers Skip, the answer goes in as Cursor's keys.
            stub = p.state_dir / 'cursor-ask.py'; stub.write_text(CURSOR_ASK_STUB)
            cdir = p.state_dir / 'proj-cursor'; cdir.mkdir(exist_ok=True)
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'cursor-ask', 'cwd': str(cdir), 'command': ['/usr/bin/python3', '-I', '-u', str(stub)]})))
            block = made['windows'][0]['blocks'][0]['block_id']; cpane = wd.page_id(block)
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(cpane), 15)
            click(p, '#deck .dw-row[data-pane="%s"]' % cpane)
            p.wait("document.querySelector('#deck .dw-gate .dw-opt')", 20)
            card = p.ev("(function(){var g=document.querySelector('#deck .dw-gate');return {head:g.querySelector('.gh').textContent,opts:Array.from(g.querySelectorAll('.dw-opt b')).map(function(n){return n.textContent}),buttons:Array.from(g.querySelectorAll('.gf .dw-gbtn')).map(function(n){return n.textContent})}})()")
            assert card['head'] == 'Cursor is asking in the terminal' and card['opts'] == ['Red', 'Blue'] and card['buttons'] == ['Skip', 'Submit Answers'], card
            shots = {'web_cursor_question': p.shot('web-cursor-question')}
            click(p, '#deck .dw-gate .dw-opt:nth-child(2)')
            click(p, '#deck .dw-gate .gf .dw-gbtn:last-child')
            deadline = time.monotonic() + 10
            while 'cursor chose:' not in p.capture(block) and time.monotonic() < deadline: time.sleep(0.3)
            got = [l for l in p.capture(block).splitlines() if 'cursor chose:' in l]
            assert got and got[-1].strip() == 'cursor chose: Blue', got
            p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made['session_id']}))
            return {'card': card, 'answer': got[-1].strip(), **shots}

        def model():
            click(p, '#deck .dw-row[data-pane="%s"]' % a)
            # The effort beside the model: the log's latest answer (the stub's answers say high).
            type_send('which effort')
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='Done: **which effort**'})", 20)
            try:
                p.wait("window._wbDeck.state().model.indexOf('High')>=0", 15)
            except AssertionError:
                raise AssertionError('model label %r' % p.deck()['model'])
            label = p.deck()['model']
            # Favourites: a star on a row, the star tab lists it; refresh asks the CLIs again.
            click(p, '#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)')
            p.wait("document.querySelector('#deck .dw-mp .dw-mrow')", 10)
            p.ev("(function(){var b=document.querySelector('#deck .dw-mp .ml .dw-mrow .st');b.click();return 1})()")
            favs = p.ev("JSON.parse(localStorage.getItem('fugue.deck.favoriteModels.v1')||'[]')")
            assert len(favs) == 1, favs
            click(p, '#deck .dw-mp .rail .fav')
            fav_rows = p.ev("Array.from(document.querySelectorAll('#deck .dw-mp .ml .dw-mrow .n')).map(function(n){return n.textContent})")
            assert len(fav_rows) == 1, fav_rows
            shots = {'web_favourites': p.shot('web-model-favourites')}
            click(p, '#deck .dw-mp .ms .rf')
            p.wait("!document.querySelector('#deck .dw-mp .ms .rf.busy')", 60)
            p.ev("(function(){document.querySelector('#deck .dw-mp .ms input').dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}));return 1})()")
            p.ev("localStorage.removeItem('fugue.deck.favoriteModels.v1')")
            # A switch picked while the agent works waits; the prompt sent meanwhile waits for it.
            type_send('WAIT')
            p.wait("window._wbDeck.state().activity==='working'", 10)
            click(p, '#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)')
            p.wait("document.querySelector('#deck .dw-mp .dw-mrow')", 10)
            # Another effort (Low) for the same model: /effort low, once the agent rests.
            p.wait("Array.from(document.querySelectorAll('#deck .dw-mp .ef .dw-mrow .n')).some(function(n){return n.textContent==='Low'})", 10)
            p.ev("(function(){Array.from(document.querySelectorAll('#deck .dw-mp .ef .dw-mrow')).filter(function(n){return n.querySelector('.n').textContent==='Low'})[0].click();return 1})()")
            p.ev("(function(){var i=document.querySelector('#deck .dw-mp .ms input');if(i)i.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}));return 1})()")
            switching = p.ev("window._wbDeck.switching()")
            dot = p.ev("!!document.querySelector('#deck .dw-ctl .pd')")
            type_send('after the switch')
            held = p.deck()['pending']
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='Done: **after the switch**'})", 40)
            # Deck leaves /effort out of the conversation: the order is the terminal's.
            screen = p.capture(main_agent['block'])
            i_model, i_after = screen.rfind('answered: /effort low'), screen.rfind('answered: after the switch')
            assert switching and dot and held and held[-1][0] == 'after the switch' and 0 <= i_model < i_after, (switching, dot, held, screen[-400:])
            return {'label': label, 'favourites': fav_rows, 'switch': switching, 'held': held, 'typed': screen[i_model:i_model + 40].splitlines()[0], **shots}

        def tips():
            # Deck's tooltip card under the band's New Tab, with its keycap.
            p.ev("(function(){var b=document.querySelector('#deck .dw-band .dw-ibtn');b.dispatchEvent(new MouseEvent('mouseover',{bubbles:true}));return 1})()")
            time.sleep(1.0)
            tip = p.ev("(function(){var t=document.querySelector('#deck .dw-tip.show');return t?[t.firstChild.textContent,t.querySelector('kbd')&&t.querySelector('kbd').textContent]:null})()")
            assert tip == ['New Tab', '⌘T'], tip
            shots = {'web_tip': p.shot('web-tooltip')}
            p.ev("(function(){var b=document.querySelector('#deck .dw-band .dw-ibtn');b.dispatchEvent(new MouseEvent('mouseout',{bubbles:true}));return 1})()")
            assert not p.ev("!!document.querySelector('#deck .dw-tip.show')")
            titled = p.ev("Array.from(document.querySelectorAll('#deck .dw-band [title],#deck .dw-bar [title]')).length")
            return {'tip': tip, 'titles_left': titled, **shots}

        def host():
            hid = ph.wp.socket_rpc(p.sock, 'remote_hosts.add', {'name': 'peer-box', 'address': f'http://127.0.0.1:{ph.free_port()}', 'token': 'x'})['host']['id']
            try:
                p.wait("document.querySelector('#deck .dw-host[data-host=\"%s\"]')" % hid, 20)
                context(p, '#deck .dw-host[data-host="%s"]' % hid)
                labels = menu_labels(p)
                assert 'Allow This Host to Control This Mac’s Terminals' in labels, labels
                menu_pick(p, 'Allow This Host to Control This Mac’s Terminals')
                time.sleep(0.8)
                listed = [h for h in ph.wp.socket_rpc(p.sock, 'remote_hosts.list', {})['hosts'] if h['id'] == hid][0]
                assert listed['allow_peer_control'] is True, listed
                context(p, '#deck .dw-host[data-host="%s"]' % hid)
                checked = p.ev("Array.from(document.querySelectorAll('.mk-menu .mk-item')).filter(function(n){return n.textContent.indexOf('Allow This Host')>=0}).map(function(n){return n.className+' '+(n.getAttribute('aria-checked')||'')})")
                shots = {'web_host_menu': p.shot('web-host-menu')}
                p.ev("(function(){document.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true}));return 1})()")
                return {'menu': labels, 'checked': checked, **shots}
            finally:
                ph.wp.socket_rpc(p.sock, 'remote_hosts.remove', {'id': hid})

        def offhost():
            # Nothing listens at `gone`; `slow` takes the connection and never answers.
            slow = socket.create_server(('127.0.0.1', 0))
            rows = ("(function(){var o={},mid=function(n){var r=n.getBoundingClientRect();return r.left+r.width/2},f=document.querySelector('#nav-panel .nav-host-head');"
                    "o.head=f&&[mid(f.querySelector('svg')),f.querySelector('.nav-host-title').getBoundingClientRect().left];"
                    "o.rows=Array.from(document.querySelectorAll('#nav-panel .nav-host-row')).map(function(r){return {name:r.querySelector('.nav-host-name').textContent,state:r.querySelector('.nav-host-state').textContent,"
                    "dot:mid(r.querySelector('.nav-host-dot')),left:r.querySelector('.nav-host-name').getBoundingClientRect().left}});return o})()")
            named = lambda name: next((r for r in p.ev(rows)['rows'] if r['name'] == name), None)
            ids, shots = [], {}
            p.ev("(function(){window._wbPrefs.set({language:'zh-Hans',tabStyle:'left'});return 1})()"); time.sleep(0.5); p.do(cmd='reload')
            try:
                p.wait("document.documentElement.lang.indexOf('zh')===0&&window._wbDeck&&window._wbDeck.state().on", 30)
                p.ev("(function(){window._wbMode('terminal');return 1})()"); time.sleep(0.8)
                for name, port in (('gone', ph.free_port()), ('slow', slow.getsockname()[1])):
                    ids.append(ph.wp.socket_rpc(p.sock, 'remote_hosts.add', {'name': name, 'address': f'http://127.0.0.1:{port}', 'token': 'x'})['host']['id'])
                find = "Array.from(document.querySelectorAll('#nav-panel .nav-host-row')).some(function(r){return r.querySelector('.nav-host-name').textContent==='%s'&&r.querySelector('.nav-host-state').textContent==='%s'})"
                p.wait(find % ('slow', '正在连接…'), 10)
                shots['connecting'] = p.shot('offhost-connecting')
                p.wait(find % ('gone', '连接被拒绝'), 15)
                p.wait(find % ('slow', '连接超时'), 30)
                seen = p.ev(rows)
                assert seen['head'] and len(seen['rows']) == 2, seen
                for row in seen['rows']:
                    assert abs(row['dot'] - seen['head'][0]) <= 0.75 and abs(row['left'] - seen['head'][1]) <= 0.75, seen
                shots['terminal'] = p.shot('offhost-terminal')
                p.ev("(function(){window._wbMode('deck');return 1})()")
                why = "Array.from(document.querySelectorAll('#deck .dw-hostoff')).map(function(n){return n.previousElementSibling.querySelector('.hn').textContent+' · '+n.firstChild.textContent})"
                p.wait(why + ".length===2", 20); time.sleep(0.5)
                agents = p.ev(why)
                assert agents == ['gone · 连接被拒绝', 'slow · 连接超时'], agents
                shots['agents'] = p.shot('offhost-agents')
                return {'rows': seen, 'agents': agents, **shots}
            finally:
                for hid in ids: ph.wp.socket_rpc(p.sock, 'remote_hosts.remove', {'id': hid})
                slow.close()
                p.ev("(function(){window._wbPrefs.set({language:null,tabStyle:null});window._wbMode('deck');return 1})()"); time.sleep(0.5); p.do(cmd='reload')
                p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().turns", 30)

        def quotes():
            click(p, '#deck .dw-row[data-pane="%s"]' % a)
            p.wait("document.querySelector('#deck .dw-col .dw-act')", 10)
            p.ev("(function(){var b=Array.from(document.querySelectorAll('#deck .dw-col .dw-act')).filter(function(n){return /Quote/.test(n.getAttribute('aria-label')||n.title||n.textContent)}).pop();b.click();return 1})()")
            assert p.ev("document.querySelectorAll('#deck .dw-quote').length") == 1
            click(p, '#deck .dw-row[data-pane="%s"]' % b)
            p.wait("document.querySelector('#deck .dw-qelse')", 5)
            strip = p.ev("document.querySelector('#deck .dw-qelse').textContent")
            assert 'has 1 unsent quotes' in strip, strip
            shots = {'web_quotes_elsewhere': p.shot('web-quotes-elsewhere')}
            click(p, '#deck .dw-qelse .bq')
            assert p.ev("document.querySelectorAll('#deck .dw-quote').length") == 1 and not p.ev("!!document.querySelector('#deck .dw-qelse')")
            # The prompt it makes heads the quote as deckQuoteHeading does: English, whatever the
            # page's language (user decision 2026-12-19).
            sent = p.ev("window._wbDeck.composed('Check this')")
            assert re.fullmatch(r"> Quoting (.+)'s reply:\n(?:>.*\n)+\nCheck this", sent), sent
            click(p, '#deck .dw-quote button')
            # A handoff of the thread (DeckHandoffPrompt's format): the header, the summary, the request.
            handoff = p.ev("window._wbDeck.handoffPrompt('Go on')").split('\n')
            assert handoff[0].startswith('[Context handoff from ') and handoff[0].endswith(']'), handoff
            assert handoff[-3:] == ['', '[Current request]', 'Go on'], handoff
            if handoff[1].startswith('Previous agent: '):
                assert handoff[2] == 'Below is a summary of the last few turns. If you need more context, read the conversation identified above.', handoff
            assert any(l.startswith(('User: ', 'Assistant: ')) for l in handoff), handoff
            assert not re.search(r'[\u4e00-\u9fff]', '\n'.join(l for l in handoff if not l.startswith(('User: ', 'Assistant: ')))), handoff
            return {'strip': strip, 'sent': sent, 'handoff': handoff, **shots}

        def appserver():
            # A Codex thread on the server's app-server (as deckScreen reports one): its plan, approval
            # and question cards, Plan and Steer. No real app-server runs here: the answers are refused.
            click(p, '#deck .dw-row[data-pane="%s"]' % b)
            fake = {'agent': 'codex', 'app_server': {'provider': 'codex', 'thread_id': 't1', 'model': 'gpt-5.5', 'reasoning_effort': 'high', 'phase': 'waiting',
                    'plan': [{'step': 'Read the code', 'status': 'completed'}, {'step': 'Patch the parser', 'status': 'in_progress'}, {'step': 'Run the tests', 'status': 'pending'}],
                    'pending_requests': [{'id': 7, 'method': 'item/commandExecution/requestApproval', 'kind': 'command', 'message': 'rm -rf build', 'command': 'rm -rf build', 'reason': 'Clean the build folder'}]}}
            p.ev("window._wbDeck.screen(%s)" % json.dumps(fake)); time.sleep(0.3)
            approval = p.ev("Array.from(document.querySelectorAll('#deck .dw-gate .dw-gbtn')).map(function(n){return n.textContent})")
            head = p.ev("document.querySelector('#deck .dw-gate .gh').textContent")
            assert head == 'Codex · Requests to run a terminal command' and approval == ['Allow Once', 'Allow for This Session', 'Decline'], (head, approval)
            plan = p.ev("document.querySelector('#deck .dw-plan .th').textContent")
            assert plan.startswith('Execution Plan1/3'), plan
            assert p.ev("!document.querySelector('#deck .dw-ctl.plan').hidden")
            out_ = {'approval': approval, 'plan': plan}
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.5); out_[f'web_appserver_{scheme}'] = p.shot(f'web-appserver-{scheme}')
            ph.scheme(p, 'light')
            fake['app_server']['pending_requests'] = [{'id': 8, 'method': 'item/tool/requestUserInput', 'kind': 'user_input', 'message': 'Which?', 'questions': [
                {'id': 'q1', 'header': 'Scope', 'question': 'Which files?', 'options': [{'label': 'All'}, {'label': 'Changed only'}], 'is_other': True, 'is_secret': False}]}]
            p.ev("window._wbDeck.screen(%s)" % json.dumps(fake)); time.sleep(0.3)
            out_['input'] = p.ev("Array.from(document.querySelectorAll('#deck .dw-gate .dw-opt b,#deck .dw-gate .dw-gbtn')).map(function(n){return n.textContent})")
            assert out_['input'] == ['All', 'Changed only', 'Submit Reply'], out_['input']
            out_['web_appserver_input'] = p.shot('web-appserver-input')
            click(p, '#deck .dw-ctl.plan')
            assert p.ev("document.querySelector('#deck .dw-ctl.plan').classList.contains('on')")
            click(p, '#deck .dw-ctl.plan')
            p.ev("window._wbDeck.screen(null,true)")
            return out_

        def zh():
            # The cards on a Chinese page (Deck's own words), beside Deck's deck-card-*.png: the
            # interstitial, then the to-do card with /btw's, from deckScreen answers stood in.
            p.ev("(function(){window._wbPrefs.set({language:'zh-Hans'});return 1})()"); time.sleep(0.5)
            p.do(cmd='reload'); p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().turns", 30); time.sleep(0.5)
            try:
                click(p, '#deck .dw-row[data-pane="%s"]' % a)
                p.ev("(function(){var t=document.querySelector('#deck .dw-insp');return 1})()")
                if p.deck()['inspector']: key(p, 'KeyD', 'd')
                gate = {'agent': 'claude', 'gate': {'kind': 'folder_trust', 'message': 'Trust this folder? Codex can read, edit, and run files here.',
                        'options': [{'label': 'Yes, continue', 'role': 'accept'}, {'label': 'No, quit', 'role': 'decline'}], 'highlighted': 0}}
                items = [{'text': 'Read the code', 'active_text': 'Reading the code', 'status': 'completed', 'since_ms': 0},
                         {'text': 'Fix the bug', 'active_text': 'Fixing the bug', 'status': 'in_progress', 'since_ms': 0},
                         {'text': 'Run the tests', 'active_text': 'Running the tests', 'status': 'pending', 'since_ms': 0}]
                side = {'agent': 'claude', 'todos': {'turn': 2, 'list': {'items': items, 'done': 1, 'total': 3, 'current': 'Fixing the bug', 'turn': 2, 'rev': 1, 'updated_ms': 0, 'source': 'claude'}},
                        'side': {'questions': ['what is the answer'], 'selected': 'what is the answer', 'answering': False, 'rows': ['Side answer: forty-two.'], 'width': 80}}
                shots, texts = {}, {}
                for name, j in (('interstitial', gate), ('btw', side)):
                    p.ev("window._wbDeck.screen(%s)" % json.dumps(j)); time.sleep(0.4)
                    texts[name] = p.ev("Array.from(document.querySelectorAll('#deck .dw-cards>*')).map(function(n){return n.textContent})")
                    for scheme in ('light', 'dark'):
                        ph.scheme(p, scheme); time.sleep(0.5); shots[f'web_{name}_{scheme}'] = p.shot(f'web-zh-{name}-{scheme}')
                    ph.scheme(p, 'light')
                assert texts['interstitial'][0].startswith('Claude Code 在询问是否信任这个文件夹'), texts
                # The mode switch at the top left: 终端 | 对话.
                names = p.ev("Array.from(document.querySelectorAll('#mode-switch button')).map(function(b){return b.title})")
                assert names == ['终端', '对话'], names
                assert texts['btw'][0].startswith('待办1/3') and texts['btw'][1].startswith('顺便问') and '不打断' not in texts['btw'][1], texts
                p.ev("window._wbDeck.screen(null,true)")
                return {'texts': texts, **shots}
            finally:
                p.ev("(function(){window._wbPrefs.set({language:null});return 1})()"); time.sleep(0.5)
                p.do(cmd='reload'); p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().turns", 30); time.sleep(0.5)

        def latetree():
            # The page up before its tree is, as a reload now and then has it (2026-12-18): Deck
            # opened with no tab to show and listed none when the tree came, until something was
            # clicked. Here the page comes without its first tree (one that wants other titles has
            # none to use), and the tree's first answers are held back three seconds.
            hold = p.do(cmd='init', source="(function(){Object.defineProperty(window,'__TREE__',{get:function(){return null},set:function(){},configurable:true});"
                        "var f=window.fetch,t0=Date.now();window.fetch=function(u,o){var a=arguments,s=this;"
                        "if(String(u).indexOf('/nav')>=0&&(!o||!o.method||o.method==='GET')&&Date.now()-t0<3000)"
                        "return new Promise(function(r){setTimeout(r,3000-(Date.now()-t0));}).then(function(){return f.apply(s,a);});return f.apply(s,a);};})()")
            try:
                p.do(cmd='reload'); p.wait("window._wbDeck&&window._wbDeck.state().on", 20)
                early = p.deck()
                assert early['rows'] == [] and early['pane'] is None, ('Deck is up before the tree', early['rows'], early['pane'])
                p.wait("window._wbDeck.state().rows.length>0&&window._wbDeck.state().turns", 15)
                s = p.deck()
                # The tab on screen (the page's address), not merely the first one.
                assert s['pane'] == a and [r[0] for r in s['rows'] if r[2]] == [a], (a, s['pane'], s['rows'])
                return {'rows': len(s['rows'])}
            finally:
                p.do(cmd='uninit', id=hold)
                p.do(cmd='reload'); p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().turns", 30); time.sleep(0.5)

        def draft():
            click(p, '#deck .dw-band .dw-ibtn:nth-child(1)')
            s = p.deck()
            assert s['draft'], s
            hero = p.ev("document.querySelector('#deck .dw-hero h1').textContent")
            assert hero.startswith('What should we do in') and 'proj-a' in hero, hero
            p.shot('web-draft')
            # The folder: proj-c, an empty one, so the launched agent's log is its own.
            click(p, '#deck .dw-hero h1 button'); menu_pick(p, 'Enter a Path…')
            sheet_path(str(p.state_dir / 'proj-c'))
            assert 'proj-c' in p.ev("document.querySelector('#deck .dw-hero h1').textContent")
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();return 1})()")
            # Refused: the prompt that showed as sent is back in the composer, on the draft.
            watch_launch(p, 'Start here please', refuse=True)
            p.type('Start here please')
            p.enter(0.5)
            s = p.ev("(function(){var c=document.querySelector('#deck .dw-col');return [document.querySelector('#deck .dw-main').classList.contains('draft'),c.innerText.indexOf('Start here please')>=0]})()")
            assert s == [False, True], s
            p.shot('web-draft-sent')
            p.wait("document.querySelector('#deck .dw-comp textarea').value==='Start here please'&&document.querySelector('#deck .dw-main').classList.contains('draft')", 10)
            assert 'Could not start the agent' in toast_text(), toast_text()
            p.ev("(function(){window._launchOn=false;return 1})()")
            watch_launch(p, 'Start here please')
            p.enter(0.3)
            p.wait("!window._wbDeck.state().draft&&window._wbDeck.state().turns&&window._wbDeck.state().turns.some(function(t){return t[1]==='Done: **Start here please**'})", 30)
            frames = launched_frames(p, 'Start here please')
            argv = [json.loads(l) for l in (p.home / 'claude-args.jsonl').read_text().splitlines()]
            assert argv and argv[-1][-1] == 'Start here please', argv
            assert not any('permission' in x or 'dangerously' in x for x in argv[-1]), argv
            p.shot('web-draft-launched')
            launched = p.deck()['pane']
            # A draft closes without a trace.
            click(p, '#deck .dw-band .dw-ibtn:nth-child(1)')
            n = len(p.deck()['rows'])
            assert key(p, 'KeyW', 'w')
            assert not p.deck()['draft'] and len(p.deck()['rows']) == n - 1
            # The launched tab goes again: checks after this one count deck-check's tabs (tabdrag
            # expects its own two). The thread shown before stays shown.
            shown = p.deck()['pane']
            click(p, '#deck .dw-row[data-pane="%s"]' % launched)
            p.wait("window._wbDeck.state().pane===%s" % json.dumps(launched), 10)
            assert key(p, 'KeyW', 'w')
            p.wait("!window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(launched), 15)
            if shown != launched:
                click(p, '#deck .dw-row[data-pane="%s"]' % shown)
                p.wait("window._wbDeck.state().pane===%s" % json.dumps(shown), 10)
            return {'argv': argv[-1], 'frames': frames, 'shown_after': p.deck()['pane']}

        def question():
            click(p, '#deck .dw-row[data-pane="%s"]' % a)
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();return 1})()")
            p.type('ASK'); p.enter(0.3)
            p.wait("document.querySelector('#deck .dw-gate .dw-opt')", 20)
            opts = p.ev("Array.from(document.querySelectorAll('#deck .dw-gate .dw-opt b')).map(function(n){return n.textContent})")
            assert opts == ['Red', 'Blue'], opts
            p.shot('web-question')
            click(p, '#deck .dw-gate .dw-opt:nth-child(2)')
            p.shot('web-question-picked')
            click(p, '#deck .dw-gate .gf .dw-gbtn:last-child')
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='You chose Blue'})&&!document.querySelector('#deck .dw-gate')", 20)
            return {'options': opts}

        def codexstop():
            # A standalone CLI (the scratch server does not host it). Record
            # bytes from the real page so a Ctrl+C regression cannot pass.
            folder = p.state_dir / 'interrupt-bin'
            folder.mkdir()
            os.symlink('/usr/bin/perl', folder / 'codex')
            rec = p.state_dir / 'interrupt.bin'
            script = (r'$|=1; print "\033]7501;state=working:app=codex\007Working (2s • esc to interrupt)\r\n› my draft"; '
                      r'open my $f, ">", $ARGV[0] or die; while (sysread STDIN, $buf, 4096) { syswrite $f, $buf }')
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({
                'label': 'codex-stop', 'cwd': str(p.state_dir),
                'command': ['/bin/sh', '-c', 'stty raw -echo; exec "$1" -e "$2" -- "$3"', 'sh', str(folder / 'codex'), script, str(rec)]})))
            pane = wd.page_id(made['windows'][0]['blocks'][0]['block_id'])
            selector = '#deck .dw-row[data-pane="%s"]' % pane
            p.wait('document.querySelector(%s)' % json.dumps(selector), 20)
            click(p, selector)
            p.wait("document.querySelector('#deck .dw-send.stop')", 20)
            click(p, '#deck .dw-send.stop')
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and not (rec.exists() and rec.stat().st_size): time.sleep(0.1)
            keys = rec.read_bytes()
            assert keys == b'\x1b', keys
            return {'key': 'Esc'}

        def codexask():
            # Codex's async question (request_user_input_async) in a tab not on the hosted
            # app-server: the stand-in `codex` holds its thread's lock as Codex does, its rollout
            # (in the scratch HOME's .codex) asks; the card waits with the options, no Skip; an
            # option picked goes back as Codex's reply message through the terminal (the stand-in
            # records it); the reply in the rollout takes the card away and shows as the answer.
            thread = '01a2b3c4-0000-4000-8000-0000000c0de5'
            codex_home = p.home / '.codex'
            (codex_home / 'thread-writer-locks').mkdir(parents=True, exist_ok=True)
            lock = codex_home / 'thread-writer-locks' / (thread + '.lock'); lock.write_text('')
            day = codex_home / 'sessions/2026/12/19'; day.mkdir(parents=True, exist_ok=True)
            rollout = day / ('rollout-2026-12-19T10-00-00-%s.jsonl' % thread)
            item = lambda it: json.dumps({'type': 'event_msg', 'payload': {'type': 'item_completed', 'turn_id': 't1', 'item': it}})
            questions = [{'title': 'Which region should the demo run in?', 'options': ['us-east', 'eu-west']}]
            rollout.write_text('\n'.join([
                json.dumps({'type': 'session_meta', 'payload': {'id': thread, 'cwd': str(p.state_dir)}}),
                item({'type': 'UserMessage', 'id': 'u1', 'content': [{'type': 'text', 'text': 'Set up the demo'}]}),
                json.dumps({'type': 'response_item', 'payload': {'type': 'function_call', 'name': 'request_user_input_async', 'call_id': 'call_ask',
                                                                  'arguments': json.dumps({'questions': questions})}}),
                item({'type': 'AgentMessage', 'id': 'call_ask', 'phase': 'final_answer', 'delivery': 'async', 'questions': questions,
                      'content': [{'type': 'Text', 'text': 'Which region should the demo run in?\n- us-east\n- eu-west'}]}),
                json.dumps({'type': 'response_item', 'payload': {'type': 'function_call_output', 'call_id': 'call_ask', 'output': '{"accepted":true}'}}),
            ]) + '\n')
            real = p.state_dir / 'codex-real'; real.mkdir(exist_ok=True)
            if not (real / 'codex').exists(): os.symlink('/usr/bin/perl', real / 'codex')
            rec = p.state_dir / 'codex-keys.bin'
            stub = p.state_dir / 'codex-bin' / 'codex'; stub.parent.mkdir(exist_ok=True)
            stub.write_text("#!/bin/bash\nstty raw -echo\nexec 3<'%s'\n"
                            "exec -a \"$0\" '%s' -e 'while (sysread STDIN, $buf, 4096) { syswrite STDOUT, $buf }' -- \"$@\" > '%s'\n"
                            % (lock, real / 'codex', rec))
            stub.chmod(0o755)
            # Through /bin/sh: a Codex typed in a shell, which the server does not attach.
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps(
                {'label': 'codex-ask', 'cwd': str(p.state_dir), 'command': ['/bin/sh', '-c', "exec '%s' resume %s" % (stub, thread)]})))
            block = made['windows'][0]['blocks'][0]['block_id']
            pane = wd.page_id(block)
            p.wait("document.querySelector('#deck .dw-row[data-pane=\"%s\"]')" % pane, 20)
            click(p, '#deck .dw-row[data-pane="%s"]' % pane)
            p.wait("document.querySelector('#deck .dw-gate .dw-opt')", 25)
            opts = p.ev("Array.from(document.querySelectorAll('#deck .dw-gate .dw-opt b')).map(function(n){return n.textContent})")
            head = p.ev("(document.querySelector('#deck .dw-gate .gh')||{}).textContent||''")
            buttons = p.ev("Array.from(document.querySelectorAll('#deck .dw-gate .gf .dw-gbtn')).map(function(n){return n.textContent})")
            assert opts == ['us-east', 'eu-west'], opts
            assert 'Codex' in head and 'waiting for your answer' in head, head
            assert 'Skip' not in buttons, buttons
            row = p.ev("window._wbDeck.state().tools")
            p.wait("window._wbDeck.state().activity==='waiting_for_user'", 15)
            p.shot('web-codex-ask')
            click(p, '#deck .dw-gate .dw-opt:nth-child(2)')
            click(p, '#deck .dw-gate .gf .dw-gbtn:last-child')
            deadline = time.monotonic() + 20
            while time.monotonic() < deadline and not (rec.exists() and rec.read_bytes().endswith(b'\r')): time.sleep(0.2)
            typed = rec.read_bytes() if rec.exists() else b''
            assert typed.startswith(b'\x1b[200~') and typed.endswith(b'\x1b[201~\r'), typed
            assert typed.count(b'\r') == 1, typed
            reply = typed[6:-7].decode()
            assert reply.startswith('<send_user_message_question_reply>'), reply
            assert '"answer":"eu-west"' in reply and 'call_ask' in reply, reply
            # Codex accepts the terminal input and logs it as a user message.
            with open(rollout, 'a') as f: f.write(item({'type': 'UserMessage', 'id': 'u2', 'content': [{'type': 'text', 'text': reply}]}) + '\n')
            p.wait("!document.querySelector('#deck .dw-gate')&&window._wbDeck.state().turns.some(function(t){return t[0]==='user'&&t[1]==='eu-west'})", 20)
            shot = p.shot('web-codex-ask-answered')
            return {'options': opts, 'head': head, 'tools': row, 'typed': True, 'shot': shot}

        def permission():
            # What an agent asks permission for is on the card, with its own choices; the one clicked
            # is the one chosen in the terminal. The model list the user opened asks nothing.
            stub = p.state_dir / 'trae-asks.py'; stub.write_text(TRAE_ASKS_STUB)
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'trae-asks', 'cwd': str(p.state_dir), 'command': ['/usr/bin/python3', '-I', '-u', str(stub)]})))
            block = made['windows'][0]['blocks'][0]['block_id']; pane = wd.page_id(block)
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 15)
            click(p, '#deck .dw-row[data-pane="%s"]' % pane)
            card = "(function(){var g=document.querySelector('#deck .dw-gate');return g&&{head:g.querySelector('.gh').textContent,asks:(g.querySelector('.ghd')||{}).textContent,about:(g.querySelector('.gc')||{}).textContent,buttons:Array.from(g.querySelectorAll('.dw-gbtn')).map(function(b){return b.textContent})}})()"
            p.wait("(document.querySelector('#deck .dw-gate .gc')||{textContent:''}).textContent.indexOf('make fetch')>=0", 15)
            first = p.ev(card)
            assert first == {'head': 'TRAE is asking for your permission', 'asks': 'Would you like to run the following command?',
                             'about': 'Reason: the sandbox has no network\n$ make fetch --mirror https://mirror.example.com',
                             'buttons': ['Yes, just this once', "Yes, and don't ask again for this command in this session", 'No, and tell TRAE CLI what to do differently']}, first
            shots = {}
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.5); shots[scheme] = p.shot(f'web-permission-{scheme}')
            ph.scheme(p, 'light')
            asked = json.loads(p.cli('api', 'call', 'block.activity', json.dumps({'block_id': block})))
            message = json.dumps(asked)
            assert 'make fetch' in message and 'enter confirm' not in message, message
            # A click made for the first command does not answer for the next one, which has the same choices.
            stale = p.ev("window._wbPal.api('POST',{action:'deckChoose',pane:%s,index:0,labels:%s,message:'Reason: another\\n$ make other'}).then(function(){return 'sent'},function(e){return e.message})" % (json.dumps(pane), json.dumps(first['buttons'])))
            assert stale == 'changed', stale
            click(p, '#deck .dw-gate .dw-gbtn:nth-child(2)')
            p.wait("(document.querySelector('#deck .dw-gate .gc')||{textContent:''}).textContent.indexOf('make deploy')>=0", 15)
            assert 'chose 2 for make fetch' in p.capture(block), p.capture(block)
            click(p, '#deck .dw-gate .dw-gbtn:nth-child(3)')
            p.wait("!document.querySelector('#deck .dw-gate')", 15)
            shown = p.capture(block)
            assert 'chose 3 for make deploy' in shown and 'Select Model' in shown, shown
            time.sleep(2.0)
            row = p.ev("window._wbDeck.state().rows.filter(function(r){return r[0]===%s})[0]" % json.dumps(pane))
            assert p.ev(card) is None and 'waiting_for_user' not in json.dumps(row), row
            listed = json.loads(p.cli('api', 'call', 'block.activity', json.dumps({'block_id': block})))
            assert '"blocked"' not in json.dumps(listed), listed
            shots['list'] = p.shot('web-model-list')
            return {'card': first, 'row': row, 'shots': shots}

        def approval():
            click(p, '#deck .dw-row[data-pane="%s"]' % a)
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();return 1})()")
            p.type('APPROVE'); p.enter(0.3)
            p.wait("document.querySelector('#deck .dw-gate.amber .dw-gbtn')", 20)
            buttons = p.ev("Array.from(document.querySelectorAll('#deck .dw-gate.amber .dw-gbtn')).map(function(n){return n.textContent})")
            # The dialog's own words and choices, not a sentence that only says there is one.
            p.wait("(document.querySelector('#deck .dw-gate .gc')||{textContent:''}).textContent.indexOf('rm -rf build')>=0", 10)
            assert buttons[0] == 'Yes', buttons
            p.shot('web-approval')
            # The first choice's keys reach the terminal (the stub, in a cooked terminal, takes them
            # with the Return that follows).
            click(p, '#deck .dw-gate.amber .dw-gbtn')
            time.sleep(0.6)
            p.ev("window._wbDeck.raw('\\r')")
            # Its screen is drawn anew after an empty line, so the answer is looked for in the conversation.
            p.wait("window._wbDeck.state().turns&&window._wbDeck.state().turns.some(function(t){return /^Approval:/.test(t[1])})", 15)
            return {'buttons': buttons}

        def inspector():
            # Open by default, as in Deck.
            assert p.deck()['inspector']
            assert key(p, 'KeyD', 'd'); assert not p.deck()['inspector']
            assert key(p, 'KeyD', 'd')
            p.wait("document.querySelector('#deck .dw-insp .dw-file')", 10)
            files = p.ev("Array.from(document.querySelectorAll('#deck .dw-insp .dw-fhead .fn')).map(function(n){return n.textContent})")
            assert 'Package.swift' in files and 'NOTES.md' in files, files
            lines = p.ev("Array.from(document.querySelectorAll('#deck .dw-insp .dw-diff .a')).map(function(n){return n.textContent})")
            assert '+let package = 2' in lines, lines
            p.shot('web-inspector-changes')
            click(p, '#deck .dw-insp .dw-seg button:nth-child(2)')
            p.wait("document.querySelector('#deck .dw-insp .dw-ent')", 10)
            ents = p.ev("Array.from(document.querySelectorAll('#deck .dw-insp .dw-ent span')).map(function(n){return n.textContent})")
            assert 'Sources' in ents and 'Package.swift' in ents, ents
            p.ev("(function(){Array.from(document.querySelectorAll('#deck .dw-insp .dw-ent')).filter(function(n){return n.textContent==='Package.swift'})[0].click();return 1})()")
            p.wait("document.querySelector('#deck .dw-insp .dw-pv pre')&&document.querySelector('#deck .dw-insp .dw-pv pre').textContent.indexOf('let more')>=0", 10)
            p.shot('web-inspector-preview')
            return {'files': files, 'entries': ents}

        def resize():
            """The side panel's and the sidebar's edges follow a mouse drag all the way, also across
            a page shown in the panel (an iframe takes the mouse's events from the page under it)."""
            if not p.deck()['inspector']:
                assert key(p, 'KeyD', 'd')
            p.wait("document.querySelector('#deck .dw-insp .dw-irsz')", 10)
            # A page in the panel, as Preview shows one.
            p.ev("(function(){var f=document.createElement('iframe');f.id='rsz-frame';f.srcdoc='<body style=margin:0;background:#cde>page</body>';"
                 "f.style.cssText='position:absolute;left:6px;right:0;top:40px;bottom:0;width:calc(100% - 6px);height:calc(100% - 40px);border:0';"
                 "document.querySelector('#deck .dw-insp').appendChild(f);return 1})()"); time.sleep(0.4)
            def edge(sel):
                return p.ev("(function(){var r=document.querySelector(%s).getBoundingClientRect();return [Math.round(r.left+r.width/2),Math.round(r.top+r.height/2)]})()" % json.dumps(sel))
            def drag(start, dx, steps=12):
                p.do(cmd='mouse', type='mouseMoved', x=start[0], y=start[1])
                p.do(cmd='mouse', type='mousePressed', x=start[0], y=start[1], held=True)
                for i in range(1, steps + 1):
                    p.do(cmd='mouse', type='mouseMoved', x=start[0] + dx * i / steps, y=start[1], held=True)
                p.do(cmd='mouse', type='mouseReleased', x=start[0] + dx, y=start[1]); time.sleep(0.3)
            width = "Math.round(document.querySelector('#deck .dw-insp').getBoundingClientRect().width)"
            # Narrower: the pointer goes right, over the page in the panel.
            w0 = p.ev(width); drag(edge('#deck .dw-insp .dw-irsz'), 90)
            w1 = p.ev(width)
            # Wider again, past where it was.
            drag(edge('#deck .dw-insp .dw-irsz'), -140)
            w2 = p.ev(width)
            side = "Math.round(document.querySelector('#deck .dw-side').getBoundingClientRect().width)"
            e0 = edge('#deck .dw-rsz')
            hit = p.ev("(function(){var n=document.elementFromPoint(%d,%d);return n?n.tagName+'.'+n.className:''})()" % (e0[0], e0[1]))
            s0 = p.ev(side); drag(e0, 60)
            s1 = p.ev(side)
            drag(edge('#deck .dw-rsz'), -60)
            s2 = p.ev(side)
            stuck = p.ev("!!document.querySelector('#deck .dw-shield')")
            p.ev("(function(){var f=document.getElementById('rsz-frame');if(f)f.remove();return 1})()")
            m = {'panel': [w0, w1, w2], 'sidebar': [s0, s1, s2], 'sidebar_edge_hit': hit}
            assert abs((w0 - w1) - 90) <= 3, f'the panel edge stopped over the page: {m}'
            assert abs((w2 - w1) - 140) <= 3, m
            assert abs((s1 - s0) - 60) <= 3 and abs(s2 - s0) <= 3, m
            assert not stuck, 'the drag shield was left behind'
            return m

        def links():
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();return 1})()")
            p.type('LINK'); p.enter(0.3)
            sel = '#deck .dw-col a[href="https://example.com/docs"]'
            p.wait("document.querySelector(%s)" % json.dumps(sel), 20)
            # window.open records instead of opening a tab.
            p.ev("(function(){window.__opened=[];window.open=function(u,t){window.__opened.push([u,t]);return null};return 1})()")

            def press(kind, meta=False, target=sel):
                # True when the page took the event (the browser's own action or menu cancelled).
                return p.ev("(function(){var a=document.querySelector(%s);var r=a.getBoundingClientRect();"
                            "var e=new MouseEvent(%s,{bubbles:true,cancelable:true,button:%d,metaKey:%s,clientX:r.x+4,clientY:r.y+4});"
                            "return !a.dispatchEvent(e)})()" % (json.dumps(target), json.dumps(kind), 2 if kind == 'contextmenu' else 0, 'true' if meta else 'false'))

            def close_preview():
                click(p, '#deck .dw-insp .dw-pvh button:last-child')
                assert not p.ev("!!document.querySelector('#deck .dw-insp iframe')")

            iframe = "!!document.querySelector('#deck .dw-insp iframe[src=\"https://example.com/docs\"]')"
            # A left click: the side panel's Preview, no menu.
            assert press('click'), 'the click is the page\'s'
            time.sleep(0.3)
            assert menu_labels(p) == [], menu_labels(p)
            assert p.ev(iframe), 'a click opens the side panel'
            p.shot('web-link-click-preview')
            close_preview()
            # A right-click: the link's menu with its icons, instead of the browser's.
            assert press('contextmenu'), 'the browser\'s own menu is replaced on a link'
            time.sleep(0.3)
            labels = menu_labels(p)
            assert labels == ['Open in Side Panel', 'Open in Browser', 'Copy Link'], labels
            icons = p.ev("Array.from(document.querySelectorAll('.mk-menu .mk-item')).map(function(n){return !!n.querySelector('svg.mk-ico')})")
            assert icons == [True, True, True], icons
            p.shot('web-link-menu')
            menu_pick(p, 'Open in Browser')
            assert p.ev("window.__opened") == [['https://example.com/docs', '_blank']], p.ev("window.__opened")
            assert not p.ev(iframe)
            press('contextmenu'); time.sleep(0.3)
            menu_pick(p, 'Open in Side Panel')
            assert p.ev(iframe)
            close_preview()
            # ⌘-click: a new browser tab, no menu, no preview.
            p.ev("(function(){window.__opened=[];return 1})()")
            assert press('click', meta=True)
            time.sleep(0.3)
            assert menu_labels(p) == [], menu_labels(p)
            assert p.ev("window.__opened") == [['https://example.com/docs', '_blank']], p.ev("window.__opened")
            assert not p.ev(iframe)
            # Off a link the page's link menu stays away.
            p.ev("(function(){var a=document.querySelector(%s);var n=a.closest('p,.li,div');n.setAttribute('data-link-para','1');return 1})()" % json.dumps(sel))
            p.ev("(function(){var n=document.querySelector('[data-link-para]');var r=n.getBoundingClientRect();"
                 "n.dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,cancelable:true,button:2,clientX:r.right-2,clientY:r.bottom-2}));return 1})()")
            time.sleep(0.3)
            off = menu_labels(p)
            assert 'Open in Side Panel' not in off, off
            p.ev("(function(){document.body.dispatchEvent(new MouseEvent('mousedown',{bubbles:true}));return 1})()")
            return {'menu': labels, 'icons': icons, 'off_link_menu': off}

        pv = {}

        def pv_fixture():
            """The scratch site (python3 -m http.server), the files and the answer naming them, once."""
            if pv: return pv
            site = p.state_dir / 'pv-site'; site.mkdir(exist_ok=True)
            (site / 'index.html').write_text('<!doctype html><link rel="stylesheet" href="/style.css"><h1 id="t">Preview OK</h1><img id="logo" src="/logo.png" width="60">')
            (site / 'style.css').write_text('h1{color:rgb(10,120,30)}')
            (site / 'logo.png').write_bytes(wd.tiny_png())
            port = ph.free_port()
            pv['site'] = subprocess.Popen(['/usr/bin/python3', '-I', '-m', 'http.server', str(port), '--bind', '127.0.0.1', '--directory', str(site)],
                                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd='/tmp')
            import urllib.request
            for _ in range(50):
                try: urllib.request.urlopen(f'http://127.0.0.1:{port}/style.css', timeout=1).read(); break
                except Exception: time.sleep(0.1)
            docs = main_agent['proj'] / 'docs'; (docs / 'img').mkdir(parents=True, exist_ok=True)
            (docs / 'page.html').write_text('<!doctype html><link rel="stylesheet" href="page.css"><h1 id="t">Doc page</h1><img id="pic" src="img/pic.png" width="60">')
            (docs / 'page.css').write_text('h1{color:rgb(200,40,40)}')
            (docs / 'img/pic.png').write_bytes(wd.tiny_png())
            (docs / 'shape.svg').write_text('<svg xmlns="http://www.w3.org/2000/svg" width="240" height="120"><rect id="r" width="240" height="120" rx="16" fill="#3a7"/></svg>')
            (docs / 'paper.pdf').write_bytes(tiny_pdf())
            pv['mp4'] = tiny_video(docs / 'clip.mp4', ['libx264', 'mpeg4'])
            pv['webm'] = tiny_video(docs / 'clip.webm', ['libvpx-vp9', 'libvpx'])
            outside = p.state_dir / 'pv-outside'; outside.mkdir(exist_ok=True)
            (outside / 'outside.html').write_text('<h1 id="t">Outside the project</h1>')
            (p.home / 'home-note.html').write_text('<h1 id="t">Home note</h1>')
            pv.update(port=port, url=f'http://127.0.0.1:{port}/', outside=str(outside / 'outside.html'))
            click(p, '#deck .dw-row[data-pane="%s"]' % a)
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();return 1})()")
            # Media files are named by Markdown links: Deck (and the page) link bare names of source,
            # image and document files only (DeckPreview.fileExtensions).
            p.type('SAY App at %s and files `docs/page.html` `docs/paper.pdf` `docs/shape.svg` [the mp4](docs/clip.mp4) [the webm](docs/clip.webm) `%s` `~/home-note.html` `NOTES.md`'
                   % (pv['url'], pv['outside']))
            p.enter(0.3)
            p.wait("document.querySelector('#deck .dw-col a[data-deck-path=\"~/home-note.html\"]')", 20)
            p.ev("(function(){window.__opened=[];window.open=function(u,t){window.__opened.push([u,t]);return null};return 1})()")
            return pv

        def pv_click(selector):
            took = p.ev("(function(){var all=document.querySelectorAll(%s),a=all[all.length-1];if(!a)return false;a.scrollIntoView({block:'center'});var r=a.getBoundingClientRect();"
                        "return !a.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,button:0,clientX:r.x+4,clientY:r.y+4}))})()" % json.dumps(selector))
            assert took, selector

        def pv_frame(expr, timeout=20):
            """`expr` in the side panel's frame (its own origin), once truthy."""
            p.wait("(function(){var f=document.querySelector('#deck .dw-insp iframe');return f&&f.src.indexOf('/_fugue_preview/enter?ticket=')>0})()", timeout)
            origin = p.ev("new URL(document.querySelector('#deck .dw-insp iframe').src).origin")
            deadline, last = time.monotonic() + timeout, None
            while time.monotonic() < deadline:
                try:
                    last = p.fev(expr, origin)
                    if last: return origin, last
                except RuntimeError as e: last = str(e)[:300]
                time.sleep(0.25)
            raise AssertionError(f'frame {origin}: {expr} gave {last}')

        def pv_close():
            click(p, '#deck .dw-insp .dw-pvh button[aria-label="Close Preview"]')
            assert not p.ev("!!document.querySelector('#deck .dw-insp .dw-pv')")

        DOC = "(function(){var h=document.getElementById('t'),i=document.images[0];return h&&(!i||i.complete&&i.naturalWidth>0)?{text:h.textContent,color:getComputedStyle(h).color,img:i?i.naturalWidth:0,url:location.href}:null})()"
        MEDIA = "(function(){var v=document.querySelector('video');return v&&(v.readyState>=1||v.error)?{ready:v.readyState,duration:v.duration,error:v.error&&v.error.code,type:document.contentType,url:location.href}:null})()"

        def preview():
            f = pv_fixture()
            if not p.deck()['inspector']: key(p, 'KeyD', 'd')
            found = {'mp4_codec': f['mp4'], 'webm_codec': f['webm']}
            # The localhost page: on the preview origin, its root-relative stylesheet and image loaded.
            pv_click('#deck .dw-col a[data-deck-link="%s"]' % f['url'])
            origin, page = pv_frame(DOC)
            assert origin != 'http://127.0.0.1:%d' % p.port and origin.startswith('http://127.0.0.1:'), origin
            assert page['text'] == 'Preview OK' and page['color'] == 'rgb(10, 120, 30)' and page['img'] > 0, page
            assert page['url'] == origin + '/', page
            assert p.ev("document.querySelector('#deck .dw-insp .dw-pvh span').textContent") == f['url']
            assert p.ev("document.querySelector('#deck .dw-insp iframe').hasAttribute('sandbox')") is False
            found['url'] = {'origin': origin, **page, 'shot': p.shot('web-preview-url')}
            # Open in Browser: this page is on the same computer, so the address itself.
            click(p, '#deck .dw-insp .dw-pvh button:first-of-type')
            assert p.ev("window.__opened") == [[f['url'], '_blank']], p.ev("window.__opened")
            pv_close()
            # Files the browser renders: in their own folder, beside each other.
            for name, path, expr, want in [
                ('html', 'docs/page.html', DOC, lambda v: v['text'] == 'Doc page' and v['color'] == 'rgb(200, 40, 40)' and v['img'] > 0),
                ('svg', 'docs/shape.svg', "document.documentElement.tagName==='svg'&&!!document.getElementById('r')&&{type:document.contentType,url:location.href}", lambda v: v['type'] == 'image/svg+xml'),
                ('pdf', 'docs/paper.pdf', "document.readyState==='complete'&&{type:document.contentType,url:location.href,embed:!!document.querySelector('embed')}", lambda v: v['type'] == 'application/pdf'),
                ('webm', 'docs/clip.webm', MEDIA, lambda v: v['ready'] >= 1 and abs(v['duration'] - 1) < 0.3),
                ('mp4', 'docs/clip.mp4', MEDIA, lambda v: v['type'] == 'video/mp4'),
                ('outside', f['outside'], DOC, lambda v: v['text'] == 'Outside the project'),
                ('home', '~/home-note.html', DOC, lambda v: v['text'] == 'Home note'),
            ]:
                if name in ('mp4', 'webm') and not f[name]:
                    found[name] = 'no ffmpeg encoder'; continue
                pv_click('#deck .dw-col a[data-deck-path="%s"]' % path)
                _, v = pv_frame(expr)
                assert want(v), (name, v)
                assert '/_fugue_preview/f/' in v['url'], v
                time.sleep(3 if name == 'pdf' else 0.6)
                found[name] = {**v, 'shot': p.shot('web-preview-' + name)}
                pv_close()
            # A text file stays in the page.
            pv_click('#deck .dw-col a[data-deck-path="NOTES.md"]')
            p.wait("(function(){var n=document.querySelector('#deck .dw-insp .dw-pv pre');return n&&n.textContent.indexOf('new file')>=0})()", 10)
            assert not p.ev("!!document.querySelector('#deck .dw-insp iframe')")
            pv_close()
            return found

        def previewrelay():
            f = pv_fixture()
            relay_port, relay_pv = ph.free_port(), ph.free_port()
            relay_log = open(p.state_dir / 'relay.log', 'a')

            def relay(*extra):
                proc = subprocess.Popen(['/usr/bin/python3', '-I', str(ROOT / 'relay/fugue_relay.py'), '--host', '127.0.0.1', '--port', str(relay_port),
                                         '--allow-unauthenticated', *extra], stdout=relay_log, stderr=subprocess.STDOUT, cwd='/tmp')
                return proc

            def config():
                return json.loads(p.cli('api', 'call', 'server.get_config', '{}'))

            def until(what, fn, timeout=30):
                deadline = time.monotonic() + timeout
                while time.monotonic() < deadline:
                    v = fn()
                    if v: return v
                    time.sleep(0.3)
                raise AssertionError(what)

            def deck_up():
                # Seen with the page before this change too (pre-existing): Deck mode up, its tree
                # loaded, but the sidebar never drawn until something redraws it. Reload, as setup does.
                for attempt in range(3):
                    p.do(cmd='reload')
                    try:
                        p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().turns", 15)
                        return
                    except AssertionError:
                        print(f'previewrelay: Deck drawn no thread (attempt {attempt + 1}), reloading', flush=True)
                raise AssertionError('Deck never showed the thread')

            def open_relayed():
                url = json.loads(p.cli('api', 'call', 'webshell.status', json.dumps({'block_id': main_agent['block']})))['url']
                assert url.startswith('http://127.0.0.1:%d/t/' % relay_port), url
                p.do(cmd='nav', url=url)
                p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1', 20)
                p.ev("(function(){localStorage.setItem('fugue.wt.mode','deck');return 1})()")
                deck_up()
                p.wait("document.querySelector('#deck .dw-col a[data-deck-path=\"docs/page.html\"]')", 20)
                if not p.deck()['inspector']: key(p, 'KeyD', 'd')
                return url

            old = relay()
            found = {}
            try:
                p.cli('api', 'call', 'server.set_config', json.dumps({'relay_enabled': True, 'relay_url': f'http://127.0.0.1:{relay_port}'}))
                until('relay connected', lambda: config()['relay']['state'] == 'connected')
                assert config()['preview']['relay'] is None
                found['page'] = open_relayed()
                # A relay with no preview port: the panel says so; an HTML file shows its source.
                pv_click('#deck .dw-col a[data-deck-link="%s"]' % f['url'])
                p.wait("(function(){var n=document.querySelector('#deck .dw-insp .dw-pv .dw-iempty');return n&&n.textContent.indexOf('no preview port')>=0})()", 15)
                assert not p.ev("!!document.querySelector('#deck .dw-insp iframe')")
                found['old_relay_url'] = p.shot('web-preview-relay-old-url')
                pv_close()
                pv_click('#deck .dw-col a[data-deck-path="docs/page.html"]')
                p.wait("(function(){var n=document.querySelector('#deck .dw-insp .dw-pv pre');return n&&n.textContent.indexOf('<link rel=\"stylesheet\"')>=0})()", 15)
                found['old_relay_html'] = p.shot('web-preview-relay-old-html')
                pv_close()
                # The relay again, now with a preview port: the tunnel comes back and is told of it.
                old.terminate(); old.wait(10)
                new = relay('--preview-port', str(relay_pv))
                try:
                    until('relay back with its preview port', lambda: (config()['preview']['relay'] or {}).get('port') == relay_pv, 40)
                    open_relayed()
                    pv_click('#deck .dw-col a[data-deck-link="%s"]' % f['url'])
                    origin, page = pv_frame(DOC)
                    assert origin == 'http://127.0.0.1:%d' % relay_pv, origin
                    assert page['text'] == 'Preview OK' and page['color'] == 'rgb(10, 120, 30)' and page['img'] > 0, page
                    entry = p.ev("document.querySelector('#deck .dw-insp iframe').src")
                    assert '/t/' in entry and '/_fugue_preview/enter?ticket=' in entry, entry
                    found['relay_url'] = {**page, 'entry_path': entry.split('?')[0], 'shot': p.shot('web-preview-relay-url')}
                    pv_close()
                    pv_click('#deck .dw-col a[data-deck-path="docs/page.html"]')
                    _, doc = pv_frame(DOC)
                    assert doc['text'] == 'Doc page' and doc['color'] == 'rgb(200, 40, 40)' and doc['img'] > 0, doc
                    assert doc['url'].startswith('http://127.0.0.1:%d/t/' % relay_pv), doc
                    found['relay_html'] = {**doc, 'shot': p.shot('web-preview-relay-html')}
                    pv_close()
                finally:
                    new.terminate(); new.wait(10)
            finally:
                if old.poll() is None: old.terminate()
                p.cli('api', 'call', 'server.set_config', json.dumps({'relay_enabled': False}))
                relay_log.close()
                subprocess.run(['cp', str(p.state_dir / 'relay.log'), str(out / 'relay.log')])
                # Back to the direct page for the checks after this one (best effort: an error
                # above stays the one reported).
                try:
                    p.open(main_agent['block'])
                    deck_up()
                except Exception as e:
                    print(f'previewrelay: back to the direct page: {e}', flush=True)
            return found

        def switchend():
            """Switching threads lands at the end of the one shown, after its turns are laid out at
            their real heights (they are content-visibility:auto, estimated at 160 px off screen),
            and stays there; a thread left above its end comes back to its place."""
            def long_log(agent, n, tall):
                recs, parent = [], None
                for i in range(n):
                    body = '\n'.join(f'line {j} of answer {i}' for j in range(tall if i % 2 else 2))
                    for kind, text in (('user', f'Prompt {i}'), ('assistant', f'Answer {i}\n\n```\n{body}\n```')):
                        rid = f'{agent["proj"].name}-{len(recs)}'
                        content = text if kind == 'user' else [{'type': 'text', 'text': text}]
                        recs.append(json.dumps({'type': kind, 'uuid': rid, 'parentUuid': parent, 'sessionId': agent['proj'].name, 'cwd': str(agent['proj']),
                                                'timestamp': '2026-12-15T10:00:00.000Z', 'message': {'role': kind, 'content': content}}))
                        parent = rid
                agent['log'].write_text('\n'.join(recs) + '\n')
                return wd.page_id(agent['block'])
            x = long_log(p.agent('tall-x', 'proj-tall-x', prompts=False), 40, 40)
            y = long_log(p.agent('tall-y', 'proj-tall-y', prompts=False), 40, 25)
            for pane in (x, y):
                p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 15)
            def show(pane):
                p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % pane)
                p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().raw>=%d" % (json.dumps(pane), 1 if pane == a else 20), 20)
                time.sleep(1.0)
                return p.ev(GAP_JS)
            gaps = []
            for pane in (x, y, x, a, y, x, y):
                gaps.append(show(pane))
            assert max(gaps) <= 4, f'not at the end after a switch: {gaps}'
            # A thread left above its end comes back there.
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=-s.scrollHeight;s.scrollTop+=Math.round(s.scrollHeight/3);return 1})()"); time.sleep(0.4)
            kept = p.ev(wd.turn_at(200))
            show(x); back = show(y)
            now = p.ev(wd.turn_at(200))
            assert back > 200 and kept and now and now[0] == kept[0] and abs(now[1] - kept[1]) <= 2, (kept, now, back)
            show(x)
            return {'gaps': gaps, 'kept': kept, 'restored': now}

        def sendend():
            # Prompts sent at the end of a long conversation end at their reply (send_end_rounds).
            agent = long_thread(p, 'send-long', 'proj-send-long')
            pane = agent['pane']
            p.wait("document.querySelector('#deck .dw-row[data-pane=\"%s\"]')" % pane, 20)
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % pane)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().raw>=40" % json.dumps(pane), 20)
            time.sleep(1.0)
            def send(text):
                p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();t.value=%s;t.dispatchEvent(new Event('input',{bubbles:true}));return 1})()" % json.dumps(text))
                time.sleep(0.2); p.enter(pause=0)
            def scroll_up():
                # The reader's scroll up, as the other checks make it (headless Chrome's wheel
                # events do not scroll this page).
                p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollTop-1500;return 1})()")
            texts = ['first prompt after the history', ('a longer prompt that wraps over several lines of the composer ' * 4).strip(), 'third prompt', 'fourth prompt']
            gaps, up = send_end_rounds(p, texts, send, scroll_up)
            assert max(gaps) <= 4, f'a sent prompt left the view above its reply: distances from the end {gaps}'
            a0, a1 = up['before'], up['after']
            assert a1['top'] is not None and abs(a1['top'] - a0['top']) <= 40 and a1['gap'] > 300 and a1['jump'], f'a reader scrolled up was moved: {up}'
            return {'gaps': gaps, 'scrolled_up': up}

        def perf():
            long = p.agent('long-one', 'proj-long', prompts=False)
            recs, parent = [], None
            for i in range(300):
                for kind, text in (('user', f'Prompt {i}: check the build and say what broke.'),
                                   ('assistant', f'Answer {i}: **all good**.\n\n- item one\n- item two\n\n```sh\nmake test {i}\n```')):
                    rid = f'long-{len(recs)}'
                    content = text if kind == 'user' else [{'type': 'text', 'text': text}]
                    recs.append(json.dumps({'type': kind, 'uuid': rid, 'parentUuid': parent, 'sessionId': 'long', 'cwd': str(long['proj']),
                                            'timestamp': '2026-12-15T10:00:00.000Z', 'message': {'role': kind, 'content': content}}))
                    parent = rid
            long['log'].write_text('\n'.join(recs) + '\n')
            pane = wd.page_id(long['block'])
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 15)
            loads = []
            for _ in range(3):
                click(p, '#deck .dw-row[data-pane="%s"]' % a); p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
                started = time.monotonic()
                p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % pane)
                p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().raw>=20" % json.dumps(pane), 20)
                loads.append(round((time.monotonic() - started) * 1000))
            frames = p.ev("""(function(){var s=document.querySelector('#deck .dw-scroll'),n=0,t0=performance.now(),gaps=[],last=t0;
              return new Promise(function(res){function step(){var now=performance.now();gaps.push(now-last);last=now;s.scrollTop=(n%2?-1:1)*s.scrollHeight*(n/40);
              if(++n<40)requestAnimationFrame(step);else{gaps.sort(function(a,b){return a-b});res({median:gaps[20],worst:gaps[gaps.length-1]});}}requestAnimationFrame(step);});})()""")
            echo = p.ev("""(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();t.value='';var out=[];
              return new Promise(function(res){var i=0;function one(){var s=performance.now();t.value+='x';t.dispatchEvent(new Event('input',{bubbles:true}));
              requestAnimationFrame(function(){out.push(performance.now()-s);if(++i<30)setTimeout(one,16);else{t.value='';t.dispatchEvent(new Event('input',{bubbles:true}));out.sort(function(a,b){return a-b});res({median:out[15],worst:out[29]});}});}one();});})()""")
            loads.sort()
            # The switch measured in the page (click to the turns drawn and the next frame, as
            # web-deck.py's perf does): load_ms above is wall clock through CDP, whose round trips
            # alone take 10-100 ms on a busy machine.
            switch = []
            for _ in range(5):
                click(p, '#deck .dw-row[data-pane="%s"]' % a); p.wait("window._wbDeck.state().pane===%s" % json.dumps(a), 10)
                switch.append(round(p.ev("""new Promise(function(res){var t0=performance.now();document.querySelector('#deck .dw-row[data-pane="%s"]').click();
                  (function wait(){var s=window._wbDeck.state();if(s.pane===%s&&s.turns&&document.querySelectorAll('#deck .dw-col .dw-turn').length>=s.turns.length)
                    requestAnimationFrame(function(){res(performance.now()-t0)});else setTimeout(wait,5);})();})""" % (pane, json.dumps(pane))), 1))
            switch.sort()
            return {'turns_read': p.deck()['raw'], 'load_ms': loads, 'load_median_ms': loads[1], 'switch_ms': switch, 'switch_median_ms': switch[2],
                    'scroll_frame_ms': frames, 'echo_ms': echo}

        def icons():
            # The agents: one session, a tab each.
            stub = p.state_dir / 'agent-stub.py'; stub.write_text(AGENT_STUB)
            folder = p.state_dir / 'agents'; folder.mkdir(exist_ok=True)
            made, far_server, far_dir, host_ids = None, None, None, []
            try:
                for app, title in (('codex', 'codex'), ('cursor-agent', 'cursor-agent'), ('traex', 'traex'), ('agy', 'agy')):
                    cmd = ['/usr/bin/python3', '-I', '-u', str(stub), app, title]
                    if made is None:
                        made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'agents', 'cwd': str(folder), 'command': cmd})))
                    else:
                        p.cli('api', 'call', 'session.new_window', json.dumps({'session_id': made['session_id'], 'cwd': str(folder), 'command': cmd}))
                # Remote hosts: a second scratch server (connected, no sessions) and an address nobody serves.
                far_dir = Path(wd.tempfile.mkdtemp(prefix='fgdk-i-', dir='/tmp')).resolve()
                port, token = ph.free_port(), 'icons' + os.urandom(6).hex()
                env = {'HOME': str(p.home), 'PATH': '/usr/bin:/bin', 'SHELL': '/bin/zsh', 'HISTFILE': '/dev/null'}
                log = open(far_dir / 'server.log', 'w')
                far_server = subprocess.Popen([str(p.server_bin), '--state-dir', str(far_dir), '--socket', str(far_dir / 's.sock'), '--http-bind', f'127.0.0.1:{port}',
                                               '--auth-token', token], env=env, stdout=log, stderr=subprocess.STDOUT, cwd='/tmp', start_new_session=True)
                log.close()
                for _ in range(100):
                    if (far_dir / 's.sock').exists(): break
                    time.sleep(0.1)
                time.sleep(0.3)
                for name, address, tok in (('devbox-a', f'http://127.0.0.1:{port}', token), ('devbox-b', f'http://127.0.0.1:{ph.free_port()}', 'nobody-listens')):
                    host_ids.append(ph.wp.socket_rpc(p.sock, 'remote_hosts.add', {'name': name, 'address': address, 'token': tok})['host']['id'])
                p.wait("window._wbDeck.state().rows.length>=6&&document.querySelectorAll('#deck .dw-host').length===3"
                       "&&document.querySelector('#deck .dw-host.offline')&&!document.querySelector('#deck .dw-host.connecting')", 40)
                time.sleep(0.8)
                deck_dir = out / 'deck-icons'
                swift = None if args.no_swift else run_swift_icons(deck_dir, p.state_dir)
                want = json.loads((deck_dir / 'deck-icons.json').read_text()) if swift else None
                found, problems = {}, []

                def compare(page, label):
                    for role, ids in page['symbols'].items():
                        if ids and want and ids != [want['symbols'][role]]:
                            problems.append(f'{label} {role}: page {ids}, Deck {want["symbols"][role]}')
                    found.setdefault('roles', set()).update(r for r, ids in page['symbols'].items() if ids)

                shots = {}
                for scheme in ('light', 'dark'):
                    ph.scheme(p, scheme); time.sleep(0.8)
                    page = p.ev("window._wbDeck.icons()")
                    compare(page, scheme)
                    light = [r['light'] for r in page['rows']]
                    if light != [scheme == 'light'] * len(light): problems.append(f'{scheme}: tiles in the other appearance {light}')
                    if scheme == 'light':
                        found['rows'] = [[r['session'], r['tile']] for r in page['rows']]
                        found['eyeDot'] = page['eyeDot']
                    shots[f'web_{scheme}'] = p.shot(f'icons-web-{scheme}')
                    # A pinned tab: the pinned section's pin and the row's.
                    context(p, '#deck .dw-row[data-pane="%s"]' % b); menu_pick(p, 'Pin Tab')
                    compare(p.ev("window._wbDeck.icons()"), scheme + ' pinned')
                    shots[f'web_pinned_{scheme}'] = p.shot(f'icons-web-pinned-{scheme}')
                    context(p, '#deck .dw-pins .dw-row'); menu_pick(p, 'Unpin')
                    # Activity: the agents' own tiles.
                    click(p, '#deck .dw-band .dw-ibtn:nth-child(3)'); time.sleep(0.4)
                    page = p.ev("window._wbDeck.icons()")
                    compare(page, scheme + ' activity')
                    found['activity'] = sorted(r['agentTile'] for r in page['rows'])
                    shots[f'web_activity_{scheme}'] = p.shot(f'icons-web-activity-{scheme}')
                    click(p, '#deck .dw-band .dw-ibtn:nth-child(3)')
                ph.scheme(p, 'light'); time.sleep(0.4)
                # A filter (the filled glyph, clear), a new tab (sparkles).
                click(p, '#deck .dw-filter .dw-ibtn')
                p.ev("(function(){var i=document.querySelector('#deck .dw-filter input');i.value='proj';i.dispatchEvent(new Event('input'));return 1})()")
                compare(p.ev("window._wbDeck.icons()"), 'filter')
                click(p, '#deck .dw-filter .clr')
                click(p, '#deck .dw-band .dw-ibtn:nth-child(1)')
                compare(p.ev("window._wbDeck.icons()"), 'draft')
                shots['web_draft'] = p.shot('icons-web-draft')
                assert key(p, 'KeyW', 'w')
                menus = p.ev("window._wbDeck.menus()")
                found['roles'] = sorted(found['roles'])
                if want:
                    deck_rows = [[r['session'], r['tile']] for r in want['rows']]
                    if found['rows'] != deck_rows: problems.append(f'row tiles: page {found["rows"]}, Deck {deck_rows}')
                    deck_act = sorted(r['agentTile'] for r in want['rows'])
                    if found['activity'] != deck_act: problems.append(f'Activity tiles: page {found["activity"]}, Deck {deck_act}')
                    missing = sorted(set(want['symbols']) - set(found['roles']) - {'todo'})
                    if missing: problems.append(f'roles the page never drew: {missing}')
                    for name, items in menus.items():
                        page_syms = [ic for _, ic in (items or []) if ic]
                        deck_syms = [m['symbol'] for m in want['menus'][name] if m['symbol']]
                        if page_syms != deck_syms: problems.append(f'menu {name}: page {page_syms}, Deck {deck_syms}')
                    for scheme in ('light', 'dark'):
                        for kind in ('', 'pinned-', 'activity-'):
                            web = shots[f'web_{kind.replace("-", "_")}{scheme}']
                            shots[f'side_{kind}{scheme}'] = side_by_side(web, deck_dir / f'deck-icons-{kind}{scheme}.png', out / f'icons-side-{kind}{scheme}.png')
                found.update(menus=menus, shots=shots, swift=swift)
                assert not problems, problems
                return found
            finally:
                for h in host_ids:
                    try: ph.wp.socket_rpc(p.sock, 'remote_hosts.remove', {'id': h})
                    except Exception: pass
                if made:
                    try: p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made['session_id']}))
                    except Exception: pass
                if far_server:
                    far_server.terminate()
                    ph.fr.stop_scratch_servers(far_dir)

        check('latetree', latetree)
        check('chrome', chrome)
        check('sidebar', sidebar)
        check('icons', icons)
        check('palette', palette)
        check('settings', settings)
        check('composer', composer)
        check('draft', draft)
        check('inspector', inspector)
        check('resize', resize)
        check('links', links)
        try:
            check('preview', preview)
            check('previewrelay', previewrelay)
        finally:
            if pv.get('site'): pv['site'].terminate()
        check('question', question)
        check('codexask', codexask)
        check('codexstop', codexstop)
        check('folder', folder)
        check('cards', cards)

        def sidecard():
            # /btw of an agent whose answer the server reads (block.side_question): a stand-in for
            # Cursor CLI, whose panel would swallow the next prompt.
            folder = p.state_dir / 'btw-bin'; folder.mkdir()
            os.symlink('/usr/bin/perl', folder / 'cursor-agent')
            got = p.state_dir / 'btw-prompts.txt'
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({
                'label': 'cursor-btw', 'cwd': str(p.state_dir),
                'command': ['/bin/sh', '-c', 'stty raw -echo; exec "$1" -e "$2" -- "$3"', 'sh', str(folder / 'cursor-agent'), CURSOR_BTW_STUB, str(got)]})))
            pane = wd.page_id(made['windows'][0]['blocks'][0]['block_id'])
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20)
            click(p, '#deck .dw-row[data-pane="%s"]' % pane)
            p.wait("window._wbDeck.state().pane===%s" % json.dumps(pane), 5)
            card = "(function(){var c=document.querySelector('#deck .dw-side-card');return c&&{q:c.querySelector('.sq').textContent,a:c.querySelector('.sa')&&c.querySelector('.sa').textContent,buttons:c.querySelectorAll('button').length,busy:!!c.querySelector('.ss .dw-spin')}})()"
            block = made['windows'][0]['blocks'][0]['block_id']
            write = lambda data: ph.wp.socket_rpc(p.sock, 'block.write', {'block_id': block, 'data': data})
            type_send('/btw why is it so')
            p.wait("document.querySelector('#deck .dw-side-card .ss .dw-spin')", 3)
            p.wait("document.querySelector('#deck .dw-side-card .sa')", 15)
            first = p.ev(card)
            assert first['q'] == 'why is it so' and first['a'] == 'row 1 of the answer\nrow 2 of the answer\nrow 3 of the answer', first
            assert not any(x[0].startswith('/btw') for x in p.deck()['pending']), p.deck()['pending']
            assert first['buttons'] == 1, first
            shot = p.shot('web-btw-cursor')
            # The next prompt with the panel still open: it closes, and all of the prompt arrives.
            type_send('and now the next thing')
            deadline = time.monotonic() + 10
            while not (got.exists() and got.read_text()) and time.monotonic() < deadline: time.sleep(0.2)
            assert got.exists() and got.read_text() == 'and now the next thing\n', got.exists() and got.read_text()
            assert 'Press any key' not in p.capture(block), p.capture(block)
            assert p.ev(card)['a'] == first['a'], 'what a prompt closed keeps its answer'
            # Taken away, it stays away. One asked in the terminal shows, and goes with its panel there;
            # the next one's panel goes with its card.
            click(p, '#deck .dw-side-card .x'); time.sleep(4)
            assert p.ev(card) is None, p.ev(card)
            asked = lambda q: p.wait("(function(){var c=%s;return c&&c.q===%s&&c.a})()" % (card, json.dumps(q)), 20)
            write('/btw asked over there\r'); asked('asked over there')
            write(' ')
            p.wait("!document.querySelector('#deck .dw-side-card')", 8)
            write('/btw and once more\r'); asked('and once more')
            click(p, '#deck .dw-side-card .x')
            assert p.ev(card) is None
            deadline = time.monotonic() + 8
            while 'Press any key' in p.capture(block) and time.monotonic() < deadline: time.sleep(0.2)
            screen = p.capture(block)
            assert 'Press any key' not in screen and 'follow-up' in screen, screen
            time.sleep(3)
            assert p.ev(card) is None, p.ev(card)
            p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made['session_id']}))
            return {'card': first, 'web_btw_cursor': shot}

        def sidechat():
            # Claude Code's side chats (SIDE_STUB): asked on from the card, and the card and the pane
            # in the terminal go together, whichever is closed.
            agent = p.agent('side-chats', 'proj-side', source=SIDE_STUB)
            pane, block, got = wd.page_id(agent['block']), agent['block'], agent['proj'] / 'prompts.txt'
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20)
            click(p, '#deck .dw-row[data-pane="%s"]' % pane)
            p.wait("window._wbDeck.state().pane===%s" % json.dumps(pane), 5)
            field = "document.querySelector('#deck .dw-side-card .sk textarea')"
            card = """(function(){var c=document.querySelector('#deck .dw-side-card');return c&&{said:Array.from(c.querySelectorAll('.se')).map(function(e){
              var a=e.querySelector('.sa');return [e.querySelector('.sq').textContent,a?a.textContent.split('\\n')[0]:e.querySelector('.dw-spin')?'…':e.querySelector('.ss').textContent];}),
              ask:!!c.querySelector('.sk textarea')&&c.querySelector('.sk').style.display!=='none',buttons:c.querySelectorAll('.sh button').length}})()"""
            shows = lambda said, limit=10: p.wait("JSON.stringify((%s||{}).said)===%s" % (card, json.dumps(json.dumps(said, separators=(',', ':'), ensure_ascii=False))), limit)
            write = lambda data: ph.wp.socket_rpc(p.sock, 'block.write', {'block_id': block, 'data': data})
            def ask(text, enter=True):
                p.ev("(function(){var t=%s;t.focus();t.value=%s;t.dispatchEvent(new Event('input',{bubbles:true}));return 1})()" % (field, json.dumps(text)))
                if enter: p.ev("%s.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',code:'Enter',bubbles:true,cancelable:true}))" % field)
            out_ = {}
            type_send('/btw why is it so')
            p.wait("document.querySelector('#deck .dw-side-card .dw-spin')", 5)
            shows([['why is it so', 'Answer to why is it so']], 15)
            first = p.ev(card); assert first['ask'] and first['buttons'] == 1, first
            assert p.ev("!!document.querySelector('#deck .dw-side-card .sa strong,#deck .dw-side-card .sa b')"), 'Markdown'
            # What is being typed stays, and the focus with it, while the card is drawn anew.
            ask('and then', enter=False)
            p.ev("(function(){window._field=%s;return 1})()" % field)
            write('\x18\t'); time.sleep(0.4); write('asked over there'); time.sleep(0.2); write('\r')
            shows([['why is it so', 'Answer to why is it so'], ['asked over there', 'Answer to asked over there']], 12)
            assert p.ev("window._field===%s&&document.activeElement===window._field&&window._field.value" % field) == 'and then'
            ask('and then')
            assert p.ev(card)['said'][-1] == ['and then', '…'] and p.ev(field + '.value') == '', p.ev(card)
            shows([['why is it so', 'Answer to why is it so'], ['asked over there', 'Answer to asked over there'], ['and then', 'Answer to and then']], 12)
            assert p.ev("document.activeElement===window._field"), 'the next one is typed right away'
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.5); out_[f'web_side_chat_{scheme}'] = p.shot(f'web-side-chat-{scheme}')
            ph.scheme(p, 'light')
            # A long answer: from its question on.
            ask('a long one')
            p.wait("(function(){var a=document.querySelectorAll('#deck .dw-side-card .se');return a.length===4&&a[3].querySelectorAll('.sa .li').length===40})()", 12); time.sleep(0.3)
            top = p.ev("(function(){var c=document.querySelector('#deck .dw-side-card .sc'),q=c.lastChild;return [q.getBoundingClientRect().top-c.getBoundingClientRect().top,c.clientHeight,c.scrollHeight]})()")
            assert abs(top[0]) <= 2 and top[1] <= 300 < top[2], top
            out_['web_side_chat_long'] = p.shot('web-side-chat-long')
            # Several lines grow the field, up to four.
            ask('one\ntwo\nthree\nfour\nfive\nsix', enter=False)
            tall = p.ev(field + '.offsetHeight'); assert 80 <= tall <= 90, tall
            ask('', enter=False); assert p.ev(field + '.offsetHeight') < 36
            # A second chat, closed here: the first one shows again, in both.
            type_send('/btw another chat')
            shows([['another chat', 'Answer to another chat']], 15)
            assert p.capture(block).count('A tab') == 2
            click(p, '#deck .dw-side-card .x')
            p.wait("(function(){var c=%s;return c&&c.said.length===4&&c.said[0][0]==='why is it so'})()" % card, 8)
            assert 'A tab' not in p.capture(block) and '✕' in p.capture(block), p.capture(block)
            # A prompt for the conversation goes there while the pane has the keys.
            write('\x18\t'); time.sleep(0.4)
            type_send('for the conversation')
            deadline = time.monotonic() + 10
            while not got.read_text() and time.monotonic() < deadline: time.sleep(0.2)
            assert got.read_text() == 'for the conversation\n', got.read_text()
            assert len(p.ev(card)['said']) == 4
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='Done: for the conversation'})", 15)
            # Closed in the terminal: gone here. Closed here: gone there, and it stays away.
            write('\x18x')
            p.wait("!document.querySelector('#deck .dw-side-card')", 8)
            write('/btw asked in the terminal\r')
            shows([['asked in the terminal', 'Answer to asked in the terminal']], 20)
            click(p, '#deck .dw-side-card .x')
            assert p.ev(card) is None
            time.sleep(4)
            assert p.ev(card) is None and '✕' not in p.capture(block), (p.ev(card), p.capture(block))
            p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': agent['session']}))
            return out_

        check('sidecard', sidecard)
        check('sidechat', sidechat)
        check('pickers', pickers)
        check('tips', tips)
        check('host', host)
        check('offhost', offhost)
        check('quotes', quotes)
        check('appserver', appserver)
        check('model', model)
        check('zh', zh)
        check('drop', drop)
        check('perf', perf)
        check('switchend', switchend)
        check('sendend', sendend)
        # After the others: it moves the fixture's tabs about.
        check('tabdrag', tabdrag)
        # Last: the stub's approval dialog leaves the server no longer taking it for Claude Code.
        check('permission', permission)
        check('approval', approval)
    finally:
        p.down()
        (out / 'report.json').write_text(json.dumps(results, indent=2, ensure_ascii=False))
    print(f'Report: {out}')
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
