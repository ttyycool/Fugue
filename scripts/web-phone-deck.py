#!/usr/bin/env python3
"""Deck mode on a phone: the Web Shell page's phone layout of Deck, on a scratch server.

Built on web-deck-ui.py (its scratch server and HOME, the stub `claude` the server launches, the
stub agent keeping a synthetic Claude Code log and answering ASK / APPROVE / LINK / WAIT) with the
phone emulation of web-phone.py: an iPhone user agent, touch with five points, 390x844 at 3x (and
430x932, and 844x390 for landscape). Taps, long presses and swipes are touch events. A Codex and a
Cursor stub agent (they only report themselves) sit in a session of their own.

Checks:
  switch     one Terminal | Agents switch at the start of both modes' list screens (Terminal mode's
             tabs, Agents mode's conversations), the desktop's two icons, at the same place, none on a
             tab's or a thread's screen: its Agents segment turns Agents mode (internally Deck mode)
             on, its Terminal segment goes back to the tabs, both with the same fade, and Deck leaves
             the screen; the tabs screen has search and Activity, no Agents page; the settings panel's Mode row; the choice kept across a
             reload; on a Chinese page the switch is named 终端 | 对话 in both modes and the Mode row 对话
  switchsizes  320, 375, 390 and 430 px wide and two landscapes: the switch at the same place in
             both modes, every control of both list tops and of the tab screen's header whole and
             apart (phone-switch-*.png)
  listplace  the switch keeps the place in the list, though Agents mode leaves out the plain
             terminals: a session or tab both lists have, at a third of the list's height, keeps
             its height; in a run of plain terminals the line lands between its neighbours; further
             down one list is never further up the other; to and fro without a scroll is exact;
             the top stays the top (phone-place-*.png)
  settings   the settings panel shows only what acts in the mode and layout on screen: in Deck mode
             Mode, Keep screen awake, Notifications, Color scheme, Language, Remote Hosts, Reset (no
             terminal look, type, cursor, tab, pane or input rows); the Mode row switched to Terminal
             with the panel open brings the terminal rows back (Larger Screens stays hidden on the
             phone); a terminal setting's page open when Deck mode turns on gives way to the list; the
             window grown to desktop size with the panel open shows Larger Screens and drops Text size
             (phone-settings-deck.png, phone-settings-terminal.png, phone-settings-grown.png)
  list       hosts (a connected remote host and an offline one), sessions and a row per agent tab:
             tile, title, folder, age; a working agent's live state; Activity; search
  open       a tap opens the conversation (header: back, title, folder); back returns to the list
             with its scroll; a conversation left above its end opens at its latest again
  send       a prompt typed in the composer and sent with the send button reaches the agent
  stopbtn    while the agent works, Stop takes the send button's size and place: Fugue Agents' 32 pt
             red (90 %) circle with a centred 9 pt white square, as in the desktop layout
             (phone-composer-send.png, phone-composer-stop.png, desktop-composer-stop.png)
  stall      a thread's first read never answers: the page reads again and shows the conversation
             (it stayed on "Syncing the thread's context…" for good)
  deadlink   the connection goes silent (a TCP proxy that swallows, as after a phone's sleep or a change
             of networks) with six reads on their way, which hold every connection a browser opens to
             a server; once the network is back a prompt reaches the agent within 15 s (it waited for
             good, the terminal's own link being back). Sent while the server cannot be reached: "Not
             sent" and the text back in the composer; sent as the link goes: the words say it may have
             gone. No prompt reaches the agent twice (phone-dead-link.png)
  earlierbusy  "Load earlier records" while the agent writes: the part read goes above the conversation
             as it is by then (it was thrown away whenever the conversation had changed meanwhile)
  renderfail drawing the conversation throws once: the next tick draws it (the spinner stayed)
  bgswitch   Claude Code's own turn over with a background agent running: the send button (not
             Stop), a model picked goes in at once and the prompt after it; in its own turn a
             reasoning level alone goes into the turn with the prompt waiting
  placeholder  Codex's empty input box shows its faint placeholder ("Ask Codex to do anything"): it
             is not typed text, so the prompt is sent (read as input, it was never emptied and the
             prompt came back as "Not sent")
  goal       a paused goal's card, 继续目标: Codex and TRAE get their own `/goal resume` typed into
             the terminal (deckClear, deckSend), no prompt bubble, nothing to an app-server; Cursor
             still gets the prompt, in English (Continue working toward the goal)
  tools      a run of tool calls: its rows are compact (at most 28 px high, 30 px apart)
  keyboard   a 336 px keyboard (visualViewport): Deck takes what shows, the composer sits on the
             keyboard, the conversation's end stays in view
  question   AskUserQuestion's card: options tapped, Submit, the agent's answer
  approval   Claude Code's approval card typed into the terminal; an app-server approval's card
             (deckScreen stood in): its buttons at least 44 px high
  menus      long presses: a row (its actions sheet; rename through the prompt), a turn (Copy, Quote,
             Select Text; Quote puts a quote in the composer), a link; the thread's ⋯ sheet
  sidechat   a side chat's card (/btw): asked on by touch with the keyboard up, which stays; its ✕
             closes the pane in the terminal too (phone-side-chat-*.png)
  openterm   the thread's ⋯ › Open in Terminal: the tab's terminal screen; one back reaches Terminal
             mode's tabs, no second back
  model      the model chip's bottom sheet: agents, models, a star for a favourite, a pick
  picker     the same sheet on a Codex thread (web-deck.py's stub models; the thread stood in as one
             on the server's app-server): a fixed height, the same box after each pick; picks (a
             model low in the list after Show more, an effort chip, ⚡ Fast) apply without closing
             and keep the list's scroll; no Plan row; Done closes it; ⚡ on the model chip; the next
             prompt carries the speed
  attach     + : Photo Library, Take Photo, Choose Files (an image file given to the input becomes a
             chip, uploaded)
  pasteimg   an image pasted into the composer (a ClipboardEvent with a PNG file) and sent shows in
             the user's turn while the prompt waits, once the agent logged it and the transcript was
             read again, and after a reload (phone-paste-*.png)
  draft      New Conversation: host, session, folder (a path typed), agent rows; the first message
             starts the stub agent and the draft becomes its thread
  inspector  ⋯ › Changes and Files: full screen, a file's diff opened, Done
  heldfolder a folder that does not answer (macOS asking whether Fugue may read it): Changes, Files and
             Preview say so with Try Again, which reads them once it answers (they said "Loading…" for
             good); a read lost meanwhile is asked again when the page returns, and the composer's own
             read of the folder is on its way once, not once per tick (phone-held-folder.png)
  viewer     a prompt's image opens the viewer; a pinch zooms it
  landscape  844x390: the list and a conversation
  desktop    the window grown to desktop size: the desktop's Deck with the same thread; back to the
             phone's conversation screen
  workfold   the working strip with what runs in the background, pinned to the conversation's end:
             open at first; a tap on its heading (at least 44 px high, aria-expanded) folds it to one
             line with the state, the time and how many run, all still counting, and another opens it;
             a view at the end stays there, a reader above it keeps their rows, with and without the
             browser's own scroll anchoring; kept in other conversations and across a reload; a swipe
             from the heading scrolls; the agent's own turn over with shells running on says so, with
             no time, and once one of them wakes it, it is at work again, timed from there; nothing to fold without background work, nor in the desktop
             layout (phone-workfold-up*.png)
  workfoldlook  the same strip on a Chinese page at 390x844 and 360x780, light and dark: open, folded,
             another task started while folded, the keyboard up (the composer keeps the focus), the turn
             over with shells running on; 844x390;
             320 px wide with a retried request, where the count's words give way and its number stays
             (phone-workfold-*.png)
  restsend   a prompt sent once the agent's own turn is over with shells running on: "Thinking…",
             timed from then, and the stop button at once, before the agent says anything of it (phone-rest-send.png)
  perf       a 600-turn conversation: open, scroll frames (touch swipes), the list's redraw, the
             composer's typing echo
  back       back from a long conversation: no node of the transcript changes visibility as its
             screen hides (WebKit restyled them all, and the list took no input for seconds), the
             header and composer do hide; a row tapped right after the slide opens in under
             500 ms; the list and the conversation are not drawn again after the slide
  backidle   back from a conversation whose agent keeps working on a 1.4 MB turn: while the list
             shows, nothing of it is read or drawn and its screen stays off screen; a row tapped
             after the slide opens in under 500 ms; opening it again shows what was kept at once
  reopen     a conversation read to its end (a finished one of long turns, a working one), the list,
             the same conversation again: at its end, through the catch-up read and 3 s after; a
             reader who scrolled up comes back to the same place
  scrollup   up a conversation of more turns than the page reads at first, step by step, in a browser
             that keeps no place of its own as Safari does not: what is read moves by the step and no
             more while the turns above take their real heights, and the records before the first
             one read come by themselves, also under a finger
  scrollwork  the agent works on: a reader above the end is not moved, nothing is drawn while a
             finger is on the conversation, what was added is drawn once the finger has lifted
  expand     a tool row and folded steps opened and closed, at the end of the conversation and above
             it: the row stays where it is on screen, closed at the end the view is at the end again
  lastfirst  a long conversation opened for the first time: its last turns show alone, at the end,
             with "Loading earlier records…" above them; the rest comes above them a few turns a
             frame, at CPU 4x, and nothing on screen moves
  wholetool  what a row shows only once it is opened (a long output, the rest of a long command and of
             a diff) is not in the conversation read, and is read as the row opens: the row stays in
             place, says it is reading when that takes a moment, is not read twice, and one that could
             not be read can be tapped again; also in a turn read with "Load earlier records"
  ahead      at the list the last turns of the conversations are read before any is opened: one at a
             time, nothing drawn, nothing marked seen, again only when the agent did something; one
             opened while the network stands still shows them at once
  listhold   the list under a finger: not drawn again until the finger lifts (a tap on a row whose
             tab was renamed meanwhile still opens it, a finger scrolling opens no menu), and a title
             that changed is written into the row that is there
  firstlist  the list's first frame does not wait for a request: with every `/nav` answer held back,
             the tabs show from the tree the page came with, in both modes, on a reload and through
             the entry address (`/w`), which answers with the page under its terminal's address; a
             browser that wants other titles than the page came with waits for its own tree, drawn as
             it arrives, not at the next poll
  swipeback  the left-edge swipe back: no edge strip in an iOS browser tab (the browser's own swipe
             goes back, the list shows at once); where the strip stays, a browser back mid-drag or a
             touch the browser takes does not go back twice; the strip's own swipe goes back once
  swipesnap  the conversation screen's history entry is pushed once a frame was drawn with the
             conversation being opened in the page: back from a short conversation opened after a long
             one, the page is still at least half the size (in elements) it was at the push. iOS
             Safari's swipe back keeps its picture of the list over the page until the render tree is
             half that size (WebKit's RenderTreeSizeThreshold), else for 3 s
  diag       each return to the list keeps a record (how, the handler, a 3 s frame heartbeat, the
             page's own work and requests, the first touch; no text, title or pane) in localStorage;
             one that looks like a lock (a 400 ms task) is sent to the server's web-diag.jsonl at
             once; Settings ▸ Send Diagnostics sends them all; not shown in the desktop layout
  sendend    prompts sent with the send button at the end of a long conversation, a to-do card
             coming up under it as the agent starts: the view ends at each reply; swiped up after
             sending, it stays where the reader put it
  tour       every screen and sheet at 390x844 and 430x932, light and dark (phone-*.png)

Writes reports/web-phone-deck/<timestamp>/ (or --out): phone-*.png, report.json.

Usage:
  python3 scripts/web-phone-deck.py --server <fugue-server> --cli <fugue> --page clients/fugue-web/index.html [--only NAME]
"""
import argparse, datetime, importlib.util, json, os, re, socket, subprocess, sys, threading, time, traceback
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location('fugue_web_deck_ui', ROOT / 'scripts/web-deck-ui.py')
wu = importlib.util.module_from_spec(_spec)
_argv, sys.argv = sys.argv, [sys.argv[0]]
_spec.loader.exec_module(wu)
sys.argv = _argv
wd, ph = wu.wd, wu.ph

PNG = bytes.fromhex('89504e470d0a1a0a0000000d4948445200000010000000100806000000'
                    '1ff3ff610000001d4944415478da63fccfc0f09f8114c0448e1a3540'
                    '0d1a3568d4a041c00000c4b40f11d1b1a3b20000000049454e44ae426082')



def picture_png(w=240, h=160):
    """A picture to paste: a blue-to-orange band with a white square (big enough to see)."""
    import struct, zlib
    rows = []
    for y in range(h):
        row = bytearray([0])
        for x in range(w):
            if w // 3 < x < w // 3 + 60 and h // 4 < y < h // 4 + 60: row += bytes([255, 255, 255])
            else: row += bytes([int(40 + 200 * x / w), 110, int(230 - 200 * x / w)])
        rows.append(bytes(row))
    def chunk(kind, data): return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)
    return b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(b''.join(rows))) + chunk(b'IEND', b'')

# Codex at rest as its screen shows it: the input box between two rules, empty, with its
# placeholder faint; what reaches it is printed back.
CODEX_BOX_STUB = ph.wp.RAW_INPUT_PY + r'''import sys
sys.stdout.write('\033]0;codex\007\033]7501;state=done:app=codex\007')
rule = '\033[38;2;128;128;128m' + '─' * 40 + '\033[0m'
print('• Ready.\n\n' + rule + '\n\033[1m›\033[0m \033[2mAsk Codex to do anything\033[0m\n' + rule + '\n  gpt-5.5 high · 100% context left')
sys.stdout.flush()
for line in sys.stdin:
    print('codex got: ' + repr(line.strip())); sys.stdout.flush()
'''

# An agent (`app`, its first argument) whose goal is paused, its footer (the second argument)
# under an empty input box as Codex draws it; what reaches it is printed back, the screen redrawn.
GOAL_STUB = ph.wp.RAW_INPUT_PY + r'''import sys
app, footer = sys.argv[1], sys.argv[2]
sys.stdout.write('\033]0;%s\007\033]7501;state=done:app=%s\007' % (app, app))
rule = '\033[38;2;128;128;128m' + '─' * 40 + '\033[0m'
def screen():
    print('• Working on the goal.\n\n' + rule + '\n\033[1m›\033[0m \033[2mAsk Codex to do anything\033[0m\n' + rule + '\n  ' + footer)
    sys.stdout.flush()
screen()
for line in sys.stdin:
    print(app + ' got: ' + repr(line.strip())); screen()
'''


# Claude Code at work on a long turn, as a stand-in: its status `working` over OSC 7501 and a step
# (a command and its output, now and then a text with a code block) appended to its log every
# `interval` s, for good. Its path names claude, which is how the server knows it for Claude Code.
WORKING_STUB = ph.wp.RAW_INPUT_PY + r'''import sys, json, time, uuid
log, cwd, interval = sys.argv[1], sys.argv[2], float(sys.argv[3])
ask, over = (int(sys.argv[4]), int(sys.argv[5])) if len(sys.argv) > 5 else (None, None)  # the steps an approval and the answer's end come after
def say(state): sys.stdout.write('\033]7501;state=%s:app=claude-code\007' % state); sys.stdout.flush()
sys.stdout.write('\033]0;Claude Code\007\033]7501;state=working:app=claude-code\007'); print('working stand-in'); sys.stdout.flush()
n = 0
while True:
    time.sleep(interval)
    with open(log, 'rb') as f:
        f.seek(0, 2); size = f.tell(); f.seek(max(0, size - 65536)); parent = json.loads(f.read().decode().strip().splitlines()[-1])['uuid']
    tid, out = 'toolu_w_%d' % n, []
    def rec(o, par):
        o.update(uuid=str(uuid.uuid4()), parentUuid=par, sessionId='working', cwd=cwd, timestamp=time.strftime('%Y-%m-%dT%H:%M:%S.000Z', time.gmtime())); out.append(o); return o['uuid']
    a = rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'tool_use', 'id': tid, 'name': 'Bash', 'input': {'command': 'make live-step-%d' % n, 'description': 'Live step %d' % n}}]}}, parent)
    u = rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': ''.join('live %d.%d %s\n' % (n, j, 'q' * 70) for j in range(30))}]}}, a)
    if n % 4 == 3:
        rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': 'Progress %d:\n\n```swift\n%s\n```' % (n, '\n'.join('    let v%d = f(%d) // a line of code long enough to wrap on a phone' % (j, j) for j in range(30)))}]}}, u)
    with open(log, 'a') as f:
        for r in out: f.write(json.dumps(r) + '\n')
    sys.stdout.write('\033]7501;state=working:app=claude-code\007'); sys.stdout.flush()
    if n == ask: say('blocked:kind=permission'); time.sleep(2); say('working')
    if n == over: say('done'); time.sleep(3); say('working')
    n += 1
'''


def working_log(path, cwd, steps):
    """A Claude Code log ending in a turn still at work: `steps` commands with their output, a text
    with a code block every fourth (400 steps read as about 1.4 MB of transcript)."""
    recs, parent = [], None
    def rec(o):
        nonlocal parent
        o.update(uuid=f'{path.stem}-{len(recs)}', parentUuid=parent, sessionId=path.stem, cwd=cwd, timestamp='2026-12-15T10:00:00.000Z')
        parent = o['uuid']; recs.append(json.dumps(o))
    for i in range(20):
        rec({'type': 'user', 'message': {'role': 'user', 'content': f'Prompt {i}'}})
        rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': f'Answer {i}'}]}})
    rec({'type': 'user', 'message': {'role': 'user', 'content': 'Keep going on the long task until it is done.'}})
    for n in range(steps):
        tid = f'toolu_{path.stem}_{n}'
        rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'tool_use', 'id': tid, 'name': 'Bash', 'input': {'command': f'make step {n}', 'description': f'Step {n}'}}]}})
        rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': ''.join(f'out {n}.{j} ' + 'q' * 70 + '\n' for j in range(30))}]}})
        if n % 4 == 3:
            code = '\n'.join(f'    let v{j} = f({j}) // a line of code long enough to wrap on a phone' for j in range(30))
            rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': f'Progress {n}:\n\n```swift\n{code}\n```'}]}})
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('\n'.join(recs) + '\n')


# Claude Code with background work, as a stand-in: at work from the start, then what it is told, a
# line each. `shells N` runs that many shells beside its turn, `agents N` subagents, `retry` shows a
# request it retries. `rest` ends its own turn while its shells run on, in the words of its record;
# `rest done` as it does once a prompt came meanwhile; `wake` starts it again for a shell that ended
# (what Claude Code 2.1.354 was recorded doing). Anything else is a prompt, which it does not say a
# word about until `take` has it start on the last one.
BACKGROUND_STUB = ph.wp.RAW_INPUT_PY + r'''import sys, base64, time, json, uuid
TITLES = ['Wait for the round three stress test', 'Wait for the motion library work', 'Wait for the third attempt', 'Wait for the small follow-up fixes',
          'Wait for the review of the evaluation', 'Watch the build log', 'Serve the docs']
ran, prompt = set(), ''
def report(fields): sys.stdout.write('\033]7501;%s\007' % fields); sys.stdout.flush()
def b64(text): return base64.b64encode(text.encode()).decode().rstrip('=')
def rec(kind, message):
    with open(sys.argv[1]) as f: parent = json.loads(f.read().strip().splitlines()[-1])['uuid']
    with open(sys.argv[1], 'a') as f: f.write(json.dumps({'type': kind, 'uuid': str(uuid.uuid4()), 'parentUuid': parent, 'sessionId': 'background', 'cwd': sys.argv[2],
        'timestamp': time.strftime('%Y-%m-%dT%H:%M:%S.000Z', time.gmtime()), 'message': {'role': kind, **message}}) + '\n')
def run(kind, n):
    ids = ['%sfold%d' % (kind, i) for i in range(n)]
    for i in [x for x in ran if x[0] == kind and x not in ids]: ran.discard(i); report('state=clear:id=' + i)
    for k, i in enumerate(ids):
        if i not in ran: ran.add(i); report('state=working:id=%s:app=claude-code:title=%s' % (i, b64(TITLES[k]))); time.sleep(0.02)
sys.stdout.write('\033]0;Claude Code\007'); report('state=working:app=claude-code'); print('background stand-in')
for line in sys.stdin:
    word, _, n = line.strip().partition(' ')
    if word == 'shells': run('b', int(n))
    elif word == 'agents': run('a', int(n))
    elif word == 'rest':
        rec('assistant', {'stop_reason': 'end_turn', 'content': [{'type': 'text', 'text': 'Done; the rest runs on.'}]}); left = len([x for x in ran if x[0] == 'b'])
        report('state=done:app=claude-code' if n else 'state=working:app=claude-code:msg=' + b64('%d shell%s still running' % (left, '' if left == 1 else 's')))
    elif word == 'wake':
        rec('user', {'content': '<task-notification>\n<status>completed</status>\n</task-notification>'}); report('state=working:app=claude-code')
    elif word == 'take': rec('user', {'content': prompt}); report('state=working:app=claude-code')
    elif word == 'retry': print('\u273b Waiting for API response \u00b7 will retry in 3s \u00b7 check your network (attempt 2/10)'); sys.stdout.flush()
    elif word: prompt = line.strip(); print('got: ' + prompt); sys.stdout.flush()
'''

def long_turns_log(path, cwd, prompts=30):
    """A finished Claude Code conversation of long turns: prompts (some with an image), each
    answered by a dozen commands with their output, long Markdown texts and code blocks."""
    import base64, io, zlib, struct
    def png(w, h):
        raw = b''.join(b'\x00' + bytes((40, 90, 160)) * w for _ in range(h))
        def chunk(t, d): return struct.pack('>I', len(d)) + t + d + struct.pack('>I', zlib.crc32(t + d) & 0xffffffff)
        return base64.b64encode(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, h, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b'')).decode()
    img = png(600, 400)
    recs, parent = [], None
    def rec(o):
        nonlocal parent
        o.update(uuid=f'{path.stem}-{len(recs)}', parentUuid=parent, sessionId=path.stem, cwd=cwd, timestamp='2026-12-15T10:00:00.000Z')
        parent = o['uuid']; recs.append(json.dumps(o))
    for i in range(prompts):
        if i % 10 == 5:
            rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'text', 'text': f'Prompt {i}: what is in this screenshot? [Image #1]'},
                                                                         {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/png', 'data': img}}]}})
        else:
            rec({'type': 'user', 'message': {'role': 'user', 'content': f'Prompt {i}: fix the failing build and explain the change in detail.'}})
        for k in range(12):
            tid = f'toolu_{path.stem}_{i}_{k}'
            rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'tool_use', 'id': tid, 'name': 'Bash', 'input': {'command': f'make t{i}.{k}', 'description': f'Step {k}'}}]}})
            rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': ''.join(f'out {i}.{k}.{j} ' + 'q' * 60 + '\n' for j in range(20))}]}})
            if k % 4 == 3:
                para = ' '.join(f'This paragraph explains step {k} of prompt {i} in enough words to wrap over several lines on a phone.' for _ in range(4))
                code = '\n'.join(f'    let v{j} = f({j}) // a line of code long enough to wrap on a phone' for j in range(25))
                rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': f'### Step {k}\n\n{para}\n\n{para}\n\n```swift\n{code}\n```\n'}]}})
        rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': f'## Done {i}\n\n' + 'The build passes now. ' * 30}]}})
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('\n'.join(recs) + '\n')


def fold_log(path, cwd):
    """A short finished conversation: a few long texts, 24 commands in a row (folded), a long text."""
    recs, parent = [], None
    def rec(o):
        nonlocal parent
        o.update(uuid=f'{path.stem}-{len(recs)}', parentUuid=parent, sessionId=path.stem, cwd=cwd, timestamp='2026-12-15T10:00:00.000Z')
        parent = o['uuid']; recs.append(json.dumps(o))
    def say(content): rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': content}})
    for i in range(4):
        rec({'type': 'user', 'message': {'role': 'user', 'content': f'Question {i}?'}})
        say([{'type': 'text', 'text': '\n\n'.join(f'Answer {i}.{j}: ' + 'the build passes and the page shows it. ' * 6 for j in range(4))}])
    rec({'type': 'user', 'message': {'role': 'user', 'content': 'Run every step.'}})
    for n in range(24):
        tid = f'toolu_{path.stem}_{n}'
        say([{'type': 'tool_use', 'id': tid, 'name': 'Bash', 'input': {'command': f'make step {n}', 'description': f'Step {n}'}}])
        rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': f'out {n}\n' * 4}]}})
    say([{'type': 'text', 'text': '\n\n'.join(f'Paragraph {i}: ' + 'the build passes and the page shows it. ' * 6 for i in range(12))}])
    rec({'type': 'user', 'message': {'role': 'user', 'content': 'Thanks.'}})
    say([{'type': 'text', 'text': 'Done.'}])
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('\n'.join(recs) + '\n')


def opened_log(path, cwd):
    """A finished Claude Code conversation whose steps hold more than their rows show: a long output, a
    long command, an edit of 36 lines and a file read (the page reads those once they are opened), and a
    script that changed a file (its row opens by itself, to show the diff)."""
    recs, parent = [], None
    def rec(o):
        nonlocal parent
        o.update(uuid=f'{path.stem}-{len(recs)}', parentUuid=parent, sessionId=path.stem, cwd=cwd, timestamp='2026-12-15T10:00:00.000Z')
        parent = o['uuid']; recs.append(json.dumps(o))
    def say(content): rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': content}})
    def tool(name, args, output, **result):
        tid = f'toolu_{path.stem}_{len(recs)}'
        say([{'type': 'tool_use', 'id': tid, 'name': name, 'input': args}])
        rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': output}]}, **({'toolUseResult': result} if result else {})})
    rec({'type': 'user', 'message': {'role': 'user', 'content': 'Fix it and show me.'}})
    say([{'type': 'text', 'text': '\n\n'.join(f'Paragraph {i}: ' + 'the build passes and the page shows it. ' * 6 for i in range(8))}])
    tool('Bash', {'command': 'make all', 'description': 'Build'}, '\n'.join(f'build line {i}' for i in range(120)) + '\nLAST LINE OF THE BUILD')
    say([{'type': 'text', 'text': 'It builds. Next the notes.'}])
    tool('Bash', {'command': "cat > notes.md <<'EOF'\n" + '\n'.join(f'note {i}: something worth keeping' for i in range(40)) + '\nLAST NOTE\nEOF', 'description': 'Notes'}, 'ok')
    say([{'type': 'text', 'text': 'Then the edit.'}])
    tool('Edit', {'file_path': cwd + '/main.swift', 'old_string': 'a', 'new_string': 'b'}, 'The file has been updated.', filePath=cwd + '/main.swift',
         structuredPatch=[{'oldStart': 10, 'oldLines': 18, 'newStart': 10, 'newLines': 18, 'lines': [f'-let old{i} = {i}' for i in range(18)] + [f'+let new{i} = {i}' for i in range(17)] + ['+// LAST LINE OF THE EDIT']}])
    say([{'type': 'text', 'text': 'And the file.'}])
    tool('Read', {'file_path': cwd + '/main.swift'}, '\n'.join(f'{i}\tlet value{i} = {i}' for i in range(90)) + '\n91\t// LAST LINE OF THE FILE')
    say([{'type': 'text', 'text': 'And a script for the rest.'}])
    tool('Bash', {'command': "python3 - <<'PY'\n" + '\n'.join(f'rename({i}, "a name that is long enough")' for i in range(30)) + '\nPY', 'description': 'Rename'}, 'ok', stdout='ok',
         bashEditDiff={'files': [{'filePath': cwd + '/names.txt', 'hunks': [{'oldStart': 3, 'oldLines': 1, 'newStart': 3, 'newLines': 1, 'lines': ['-old name', '+new name']}]}]})
    say([{'type': 'text', 'text': 'Done.'}])
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('\n'.join(recs) + '\n')


class SilentProxy:
    """A TCP proxy to the scratch server that can go silent: what comes is swallowed and nothing is
    closed, for the connections open then and those opened meanwhile, also after it speaks again."""
    def __init__(self, to):
        self.to, self.silent = to, False
        self.listener = socket.create_server(('127.0.0.1', 0), backlog=128)
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            try: client, _ = self.listener.accept()
            except OSError: return
            threading.Thread(target=self.serve, args=(client,), daemon=True).start()

    def serve(self, client):
        try: server = socket.create_connection(('127.0.0.1', self.to))
        except OSError: client.close(); return
        dead = [self.silent]
        def pump(source, sink):
            try:
                while data := source.recv(16384):
                    dead[0] = dead[0] or self.silent
                    if not dead[0]: sink.sendall(data)
            except OSError: pass
            if not dead[0]:
                for end in (source, sink):
                    try: end.shutdown(socket.SHUT_RDWR)
                    except OSError: pass
        back = threading.Thread(target=pump, args=(server, client), daemon=True); back.start()
        pump(client, server); back.join(); client.close(); server.close()


class PhoneDeck(wu.Desk):
    def phone(self, width=390, height=844):
        self.do(cmd='emulate', width=width, height=height, scale=3)
        time.sleep(0.4)

    def deck_on(self):
        self.ev("(function(){localStorage.setItem('fugue.wt.mode','deck');return 1})()")
        self.do(cmd='reload')
        self.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 30)
        # The list is drawn once the page has its tabs, which can be after Deck is on.
        self.wait("document.querySelector('#deck .dw-list .dw-row')", 30)
        time.sleep(0.8)

    def st(self):
        return self.ev('window._wbDeck.state()')

    def shown_though_hidden(self):
        # Deck's elements marked hidden that a style rule still draws (their tag and classes).
        return self.ev("Array.from(document.querySelectorAll('#deck[hidden],#deck [hidden]')).filter(function(n){return getComputedStyle(n).display!=='none'})"
                       ".map(function(n){return n.tagName.toLowerCase()+(n.id?'#'+n.id:'')+(n.className&&n.className.baseVal===undefined?'.'+String(n.className).trim().replace(/\\s+/g,'.'):'')})")

    def rect(self, selector, i=0):
        return self.ev("(function(){var n=document.querySelectorAll(%s)[%d];if(!n)return null;var r=n.getBoundingClientRect();return [r.left,r.top,r.width,r.height]})()"
                       % (json.dumps(selector), i))

    def tap_at(self, selector, i=0, pause=0.35):
        r = self.rect(selector, i)
        assert r, f'nothing at {selector}'
        self.do(cmd='tap', x=round(r[0] + r[2] / 2), y=round(r[1] + r[3] / 2)); time.sleep(pause)

    def long_at(self, selector, i=0, pause=0.4):
        r = self.rect(selector, i)
        assert r, f'nothing at {selector}'
        self.do(cmd='long', x=round(r[0] + min(r[2] / 2, 120)), y=round(r[1] + r[3] / 2), ms=700); time.sleep(pause)

    def sheet_labels(self):
        return self.ev("Array.from(document.querySelectorAll('#ph-menu.show .pm-box button .pm-l')).map(function(n){return n.textContent})")

    def sheet_pick(self, label):
        i = self.ev("Array.from(document.querySelectorAll('#ph-menu.show .pm-box button')).findIndex(function(b){var l=b.querySelector('.pm-l');return l&&l.textContent===%s})" % json.dumps(label))
        assert i is not None and i >= 0, (label, self.sheet_labels())
        self.tap_at('#ph-menu.show .pm-box button', i, 0.5)

    def row(self, pane):
        return '#deck .dw-list .dw-row[data-pane="%s"]' % pane

    def open_thread(self, pane):
        if self.st()['screen'] == 'thread':
            self.tap_at('#deck .dp-back', pause=0.5)
        self.ev("(function(){var r=document.querySelector(%s);if(r)r.scrollIntoView({block:'center'});return 1})()" % json.dumps(self.row(pane)))
        time.sleep(0.2)
        self.tap_at(self.row(pane), pause=0.5)
        self.wait("window._wbDeck.state().screen==='thread'&&window._wbDeck.state().pane===%s" % json.dumps(pane), 10)

    def compose(self, text):
        self.tap_at('#deck .dw-comp textarea', pause=0.3)
        self.type(text)

    def send_button(self):
        self.tap_at('#deck .dw-send', pause=0.4)


# The settings panel's sections ('## …') and rows as shown, in order (the top page).
def settings_list(p):
    return p.ev("Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-sec,#set-sheet .ss-page:last-child .ss-row'))"
                ".map(function(n){return n.classList.contains('ss-sec')?'## '+n.firstChild.textContent:n.querySelector('.ss-l').textContent})")


def settings_row(p, label):
    found = p.ev("(function(){var r=Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-row')).filter(function(r){return r.querySelector('.ss-l').textContent===%s})[0];"
                 "if(!r)return 0;r.click();return 1})()" % json.dumps(label))
    assert found, (label, settings_list(p))
    time.sleep(0.5)


# What Deck mode's settings show (owner page, no remote host): what acts on Deck's view or every mode.
DECK_SETTINGS = ['## This Phone', 'Mode', 'Keep screen awake', 'Notifications', '## Appearance', 'Color scheme', '## Behaviour', 'Language',
                 '## Remote Hosts', 'Add Remote Host…', '## About', 'Send Diagnostics', "Reset this phone's settings"]
# Rows that act only on the terminals (Terminal mode, both layouts).
TERMINAL_ONLY = ['Terminal size', 'Interface style', 'Tint with theme', 'Theme', 'Show tab icons', 'Use color for tab icons', 'Sidebar text size',
                 'Customize pane behavior', 'Advanced', 'Improve text contrast', 'Cursor style', 'Blink speed', 'Force style', 'Copy on selection',
                 'Foreground', 'Background', 'Prefer generated titles', 'Confirm multi-line paste', 'Show activity in tabs']


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--only', action='append')
    parser.add_argument('--page', help='serve this file as the page (Debug fugue-server only)')
    parser.add_argument('--server', help="fugue-server binary")
    parser.add_argument('--cli', help="fugue CLI binary")
    parser.add_argument('--out')
    args = parser.parse_args()
    out = Path(args.out) if args.out else ROOT / 'reports/web-phone-deck' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
    out.mkdir(parents=True, exist_ok=True)
    p = PhoneDeck(out, args.page, args.server, args.cli)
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
        # The next check starts at the list, light, portrait, no sheet open.
        try:
            p.ev("(function(){var m=document.getElementById('ph-menu');if(m)m.classList.remove('show');var v=document.getElementById('dw-viewer');if(v)v.remove();"
                 "document.querySelectorAll('#deck .dw-sheet-scrim,#deck .dp-scrim').forEach(function(n){n.remove()});if(document.activeElement)document.activeElement.blur();return 1})()")
        except Exception: pass

    far = None
    try:
        p.up()
        main_agent = p.agent('deck-check', 'proj-a')
        other = p.agent('other-work', 'proj-b', prompts=False)
        proj = main_agent['proj']
        (proj / 'Package.swift').write_text('// swift-tools-version:6.0\nlet package = 1\n')
        (proj / 'Sources').mkdir(exist_ok=True); (proj / 'Sources/App.swift').write_text('print("hi")\n')
        g = ['git', '-C', str(proj), '-c', 'user.email=t@example.com', '-c', 'user.name=t']
        subprocess.run(g + ['init', '-q'], check=True); subprocess.run(g + ['add', '-A'], check=True)
        subprocess.run(g + ['commit', '-qm', 'init'], check=True)
        (proj / 'Package.swift').write_text('// swift-tools-version:6.0\nlet package = 2\nlet more = true\n')
        (proj / 'NOTES.md').write_text('new file\n')
        (p.state_dir / 'proj-c').mkdir()
        # Codex and Cursor: stubs that report themselves, in a session of their own.
        stub = p.state_dir / 'agent-stub.py'; stub.write_text(wu.AGENT_STUB)
        codex_stub = p.state_dir / 'codex-box-stub.py'; codex_stub.write_text(CODEX_BOX_STUB)
        folder = p.state_dir / 'agents'; folder.mkdir(exist_ok=True)
        made = None
        for app in ('codex', 'cursor-agent'):
            cmd = ['/usr/bin/python3', '-I', '-u', str(codex_stub if app == 'codex' else stub), app, app]
            if made is None:
                made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'agents', 'cwd': str(folder), 'command': cmd})))
            else:
                p.cli('api', 'call', 'session.new_window', json.dumps({'session_id': made['session_id'], 'cwd': str(folder), 'command': cmd}))
        time.sleep(2.5)
        codex_block = made['windows'][0]['blocks'][0]['block_id']
        a, b, c = wd.page_id(main_agent['block']), wd.page_id(other['block']), wd.page_id(codex_block)
        p.open(main_agent['block'])
        p.phone()
        p.do(cmd='reload')
        p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1', 20)
        time.sleep(1.0)

        # The mode switch (Terminal | Agents): its box, look and state in each mode's top bar.
        SEG_JS = ("(function(sel){var m=document.querySelector(sel);if(!m)return null;var r=m.getBoundingClientRect(),c=getComputedStyle(m),b=m.querySelector('button'),bc=getComputedStyle(b);"
                  "return {rect:[r.left,r.top,r.width,r.height].map(function(v){return Math.round(v*10)/10}),labels:Array.from(m.querySelectorAll('button')).map(function(x){return x.textContent+x.getAttribute('aria-label')}),"
                  "icons:Array.from(m.querySelectorAll('img')).map(function(i){return [i.src.split('/').pop().split('?')[0],i.complete&&i.naturalWidth>0,i.getBoundingClientRect().width,getComputedStyle(i).opacity]}),"
                  "checked:(m.querySelector('button[aria-checked=true]')||{}).getAttribute&&m.querySelector('button[aria-checked=true]').getAttribute('data-mode'),"
                  "look:[c.height,c.borderRadius,c.paddingTop,bc.width,bc.height,getComputedStyle(m.querySelector('i')).transitionDuration],"
                  "visible:c.display!=='none'&&c.visibility==='visible'&&r.width>0}})(%s)")
        TERM_SEG, DECK_SEG = '#nav-ltop .dp-r1>.mode-seg', '#deck .dp-r1>.mode-seg'

        def seg(sel):
            return p.ev(SEG_JS % json.dumps(sel))

        def watch_fades():
            # Agents mode's layer fading in or out (index.html's mode-in / mode-out), as they happen.
            p.ev("(function(){window.__fades=[];if(window.__fadeObs)window.__fadeObs.disconnect();window.__fadeObs=new MutationObserver(function(l){l.forEach(function(x){var t=x.target;"
                 "if(t.id==='deck'){['mode-in','mode-out'].forEach(function(c){if(t.classList.contains(c)&&window.__fades[window.__fades.length-1]!==c)window.__fades.push(c)})}})});"
                 "window.__fadeObs.observe(document.body,{attributes:true,attributeFilter:['class'],subtree:true});return 1})()")

        def switch():
            # Terminal mode first: the phone's own terminal layout, no Deck.
            p.ev("(function(){localStorage.removeItem('fugue.wt.mode');return 1})()")
            p.do(cmd='reload'); p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1', 20); time.sleep(0.8)
            assert p.ev("!document.getElementById('deck')||document.getElementById('deck').hidden"), 'Deck shown in terminal mode'
            # The tab's own screen has no switch (Agents mode's thread has none either); its tabs screen does.
            assert not p.ev("!!document.querySelector('#nav-bar .mode-seg')"), 'a mode switch on the tab screen'
            shots = {'terminal': p.shot('phone-terminal')}
            p.sheet(True)
            term = seg(TERM_SEG)
            assert term and term['visible'] and term['labels'] == ['Terminal', 'Agents'] and term['checked'] == 'terminal', term
            # The desktop switch's icons, the mode's own whole and the other faint; no words.
            assert term['icons'] == [['app-terminal.png', True, 28, '1'], ['app-deck.png', True, 28, '0.5']], term['icons']
            # It starts the tabs screen's top row (⋯ at its end), 12 px in, 6 px under the top of a 44 px line.
            more = p.rect('#nav-lmore')
            assert term['rect'][0] == 12 and term['rect'][0] + term['rect'][2] <= more[0] and abs(term['rect'][1] + term['rect'][3] / 2 - 22) <= 0.5, (term, more)
            # Under it: search and Activity (as Agents mode's list), no Agents page.
            sheet_seg = p.ev("[document.querySelector('#nav-psearch input').placeholder,document.getElementById('nav-pact').textContent,!!document.getElementById('nav-pseg')]")
            assert sheet_seg == ['Search', 'Activity', False], sheet_seg
            shots['sheet'] = p.shot('phone-tabs-sheet')
            # Agents: a tap on the switch's second segment; the layer fades in.
            watch_fades()
            p.tap_at(TERM_SEG + ' button[data-mode="deck"]', pause=0.05)
            p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone&&window._wbDeck.state().screen==='list'", 20)
            time.sleep(0.6)
            stored = p.ev("localStorage.getItem('fugue.wt.mode')")
            assert stored == 'deck', stored
            deck = seg(DECK_SEG)
            # The same control in the same place: box, look, labels; the thumb on Agents in both copies.
            assert deck and deck['visible'] and deck['rect'] == term['rect'] and deck['look'] == term['look'] and deck['labels'] == term['labels'], (term, deck)
            assert [i[3] for i in deck['icons']] == ['0.5', '1'] and all(i[1] for i in deck['icons']), deck['icons']
            assert deck['checked'] == 'deck' and seg(TERM_SEG)['checked'] == 'deck', (deck, seg(TERM_SEG))
            assert p.ev("!document.querySelector('#deck .dp-r1 h1')&&!document.querySelector('#deck .dp-seg')"), 'the old title and switch are gone'
            fades_in = p.ev('window.__fades')
            shots['list'] = p.shot('phone-list')
            # Kept across a reload.
            p.do(cmd='reload'); p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 30); time.sleep(0.6)
            # Back to the terminal from the same switch, the same way: the layer fades out.
            watch_fades()
            p.tap_at(DECK_SEG + ' button[data-mode="terminal"]', pause=0.6)
            assert not p.st()['on'] and p.ev("localStorage.getItem('fugue.wt.mode')") == 'terminal'
            assert p.ev("getComputedStyle(document.getElementById('workspace-shell')).visibility") == 'visible'
            fades_out = p.ev('window.__fades')
            assert fades_in == ['mode-in'] and fades_out == ['mode-out'], (fades_in, fades_out)
            back = seg(TERM_SEG)
            assert back['rect'] == term['rect'] and back['checked'] == 'terminal', back
            # Deck is off the screen, not only off: the terminal is what a tap at its middle reaches.
            shown = p.ev("[getComputedStyle(document.getElementById('deck')).display,!!document.elementFromPoint(195,420).closest('#deck')]")
            shots['after_terminal'] = p.shot('phone-after-terminal')
            assert shown == ['none', False], shown
            # The settings panel's Mode row still switches.
            p.ev("(function(){window._wbOpenSettings();return 1})()")
            p.wait("document.querySelector('#set-sheet.open .ss-row')", 10); time.sleep(0.5)
            rows = p.ev("Array.from(document.querySelectorAll('#set-sheet .ss-page:not(.off-r):not(.off-l) .ss-row')).map(function(r){return [r.querySelector('.ss-l').textContent,(r.querySelector('.ss-v')||{}).textContent||'']})")
            assert rows[0] == ['Mode', 'Terminal'], rows[:3]
            shots['settings'] = p.shot('phone-settings-mode')
            p.ev("(function(){document.querySelector('#set-sheet .ss-row').click();return 1})()"); time.sleep(0.5)
            p.ev("(function(){var r=Array.from(document.querySelectorAll('#set-sheet .ss-row')).filter(function(r){return r.querySelector('.ss-l').textContent==='Agents'})[0];r.click();return 1})()")
            p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 10)
            p.ev("(function(){window._wbSettingsPanel.close();return 1})()"); time.sleep(0.5)
            # (A language change reloads the page itself.)
            # A Chinese page names the modes 终端 | 对话 in both copies and the Mode row; the sheet has no 对话.
            p.ev("(function(){window._wbPrefs.set({language:'zh-Hans'});return 1})()"); time.sleep(0.5)
            try:
                p.wait("document.documentElement.lang.indexOf('zh')===0&&window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 30); time.sleep(0.8)
                zh = {'list': seg(DECK_SEG)['labels']}
                shots['zh_list'] = p.shot('phone-list-zh')
                p.ev("(function(){window._wbOpenSettings();return 1})()")
                p.wait("document.querySelector('#set-sheet.open .ss-row')", 10); time.sleep(0.5)
                zh['mode_row'] = p.ev("Array.from(document.querySelectorAll('#set-sheet .ss-page:not(.off-r):not(.off-l) .ss-row')).map(function(r){return (r.querySelector('.ss-v')||{}).textContent||''})[0]")
                p.ev("(function(){window._wbSettingsPanel.close();return 1})()"); time.sleep(0.5)
                p.tap_at(DECK_SEG + ' button[data-mode="terminal"]', pause=0.6)
                zh['terminal'] = seg(TERM_SEG)['labels']
                shots['zh_terminal'] = p.shot('phone-terminal-zh')
                p.sheet(True)
                zh['sheet'] = p.ev("[document.querySelector('#nav-psearch input').placeholder,document.getElementById('nav-pact').textContent]")
                shots['zh_sheet'] = p.shot('phone-tabs-sheet-zh')
                p.tap_at(TERM_SEG + ' button[data-mode="deck"]', pause=0.3)
                p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 20)
                assert zh['list'] == ['终端', '对话'] and zh['terminal'] == ['终端', '对话'] and zh['mode_row'] == '对话' and '对话' not in zh['sheet'] and len(zh['sheet']) == 2, zh
            finally:
                p.ev("(function(){window._wbPrefs.set({language:null});return 1})()"); time.sleep(0.5)
                p.wait("document.documentElement.lang.indexOf('zh')!==0&&window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 30); time.sleep(0.8)
            return {'switch': term, 'sheet': sheet_seg, 'fades': [fades_in, fades_out], 'settings_rows': rows[:2], 'zh': zh, **shots}

        check('switch', switch)

        def switch_sizes():
            """Phone widths 320, 375, 390, 430 and two landscapes: the switch sits at the same place in
            both modes, and every control of each top bar shows whole, without overlapping another."""
            BAR_JS = ("(function(sels){var out={};sels.forEach(function(s){var n=document.querySelector(s);if(!n)return;var r=n.getBoundingClientRect(),c=getComputedStyle(n);"
                      "if(c.display==='none'||r.width===0)return;out[s]=[r.left,r.top,r.right,r.bottom].map(function(v){return Math.round(v*10)/10})});"
                      "out.vw=innerWidth;return out})(%s)")
            def overlaps(boxes):
                keys = [k for k in boxes if k != 'vw']
                bad = [k for k in keys if boxes[k][0] < -0.5 or boxes[k][2] > boxes['vw'] + 0.5]
                for i, x in enumerate(keys):
                    for y in keys[i + 1:]:
                        a, b = boxes[x], boxes[y]
                        if a[0] < b[2] - 0.5 and b[0] < a[2] - 0.5 and a[1] < b[3] - 0.5 and b[1] < a[3] - 0.5: bad.append((x, y))
                return bad
            got, shots = {}, {}
            try:
                for w, h in ((320, 568), (375, 667), (390, 844), (430, 932), (844, 390), (667, 375)):
                    p.phone(w, h); time.sleep(0.4)
                    if p.ev("!!(window._wbDeck&&window._wbDeck.state().on)"):
                        p.ev("(function(){window._wbMode('terminal');return 1})()"); time.sleep(0.6)
                    # The tab screen's header: back, title, ⋯, the dot.
                    p.ev("(function(){window._wbTermScreen('tab',{still:true});return 1})()"); time.sleep(0.3)
                    tab_bar = p.ev(BAR_JS % json.dumps(['#nav-back', '#nav-open', '#nav-more', '#nav-bar>#status']))
                    shots[f'tab_{w}x{h}'] = p.shot(f'phone-switch-tab-{w}x{h}')
                    p.ev("(function(){window._wbTermScreen('list',{still:true});return 1})()"); time.sleep(0.3)
                    term_bar = p.ev(BAR_JS % json.dumps([TERM_SEG, '#nav-lmore', '#nav-psearch', '#nav-pact']))
                    t = seg(TERM_SEG)
                    shots[f'terminal_{w}x{h}'] = p.shot(f'phone-switch-terminal-{w}x{h}')
                    p.ev("(function(){window._wbMode('deck');return 1})()")
                    p.wait("window._wbDeck.state().on&&window._wbDeck.state().phone", 10); time.sleep(0.6)
                    if p.st()['screen'] == 'thread': p.tap_at('#deck .dp-back', pause=0.5)
                    deck_bar = p.ev(BAR_JS % json.dumps([DECK_SEG, '#deck .dp-r1 .dp-ib']))
                    d = seg(DECK_SEG)
                    shots[f'agents_{w}x{h}'] = p.shot(f'phone-switch-agents-{w}x{h}')
                    got[f'{w}x{h}'] = {'seg': t['rect'], 'title_w': round(tab_bar['#nav-open'][2] - tab_bar['#nav-open'][0])}
                    assert d['rect'] == t['rect'] and d['look'] == t['look'], (w, h, t, d)
                    assert not overlaps(term_bar) and not overlaps(deck_bar) and not overlaps(tab_bar), (w, h, overlaps(term_bar), overlaps(deck_bar), overlaps(tab_bar), term_bar, deck_bar, tab_bar)
                    assert len(term_bar) == 5 and len(deck_bar) == 3 and len(tab_bar) == 5, (w, h, term_bar, deck_bar, tab_bar)
                    assert d['icons'] and all(i[1] and i[2] >= 25 for i in d['icons']) and all(x['rect'][3] >= 32 for x in (t, d)), (w, d)
                    p.ev("(function(){window._wbMode('terminal');return 1})()"); time.sleep(0.6)
            finally:
                p.phone()
                p.ev("(function(){window._wbMode('deck');return 1})()"); time.sleep(0.6)
            return {'sizes': got, **shots}

        check('switchsizes', switch_sizes)

        def list_place():
            LISTS = """(function(){function read(sc){var o=sc.getBoundingClientRect().top,seen={},out=[];
              sc.querySelectorAll('.dw-ghead[data-session],.dw-row[data-pane]').forEach(function(n){if(n.closest('.dw-pins'))return;
                var b=n.getBoundingClientRect(),k=n.getAttribute('data-session')||n.getAttribute('data-pane');if(!seen[k]){seen[k]=1;out.push([k,Math.round((b.top-o)*10)/10,b.height]);}});
              return {top:sc.scrollTop,max:sc.scrollHeight-sc.clientHeight,h:sc.clientHeight,at:out};}
              return read(document.querySelector(window._wbDeck&&window._wbDeck.state().on?'#deck .dw-list':'#nav-panel'));})()"""
            def go(mode):
                p.ev("(function(){document.querySelector('%s .mode-seg button[data-mode=%s]').click();return 1})()" % ('#deck' if mode == 'terminal' else '#nav-ltop', mode))
                p.wait("(!!(window._wbDeck&&window._wbDeck.state().on))===%s" % ('true' if mode == 'deck' else 'false'), 10); time.sleep(0.35)
                return p.ev(LISTS)
            def scroll(mode, y):
                p.ev("(function(){document.querySelector('%s').scrollTop=%s;return 1})()" % ('#deck .dw-list' if mode == 'deck' else '#nav-panel', y)); time.sleep(0.05)
                return p.ev(LISTS)
            def kept(a, b, where):
                """What both lists have at a third of the height is still there; else (plain terminals
                there) its two neighbours are around it. An end of the list comes first."""
                line, by = a['h'] / 3, {r[0]: r for r in b['at']}
                both = [r for r in a['at'] if r[0] in by]
                was = next((r for r in both if r[1] <= line < r[1] + r[2]), None)
                low, high = b['top'] <= 1, b['top'] >= b['max'] - 1
                if was:
                    d = by[was[0]][1] - was[1]
                    assert abs(d) <= 1.5 or low and d < 0 or high and d > 0, (where, was, d, a['top'], b['top'], b['max'])
                    return 'same' if abs(d) <= 1.5 else 'end'
                up = [r for r in both if r[1] + r[2] <= line][-1:]; dn = [r for r in both if r[1] > line][:1]
                assert low or high or all(by[r[0]][1] + r[2] <= line + 1.5 for r in up) and all(by[r[0]][1] >= line - 1.5 for r in dn), (where, up, dn, a['top'], b['top'])
                return 'end' if low or high else 'between'
            made, how = [], []
            try:
                # Sessions of plain terminals and an agent here and there; one long run of terminals.
                for i, tabs in enumerate(['zaz', 'az', 'zzza', 'z' * 14 + 'a', 'zz', 'aza', 'za', 'azzz', 'za', 'zza']):
                    sid = None
                    for j, kind in enumerate(tabs):
                        cmd = ['/usr/bin/python3', '-I', '-u', str(stub), 'codex', 'codex'] if kind == 'a' else ['/bin/cat']
                        body = {'cwd': str(folder), 'command': cmd}
                        if sid: p.cli('api', 'call', 'session.new_window', json.dumps({'session_id': sid, **body}))
                        else: sid = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': f'place-{i}', **body})))['session_id']; made.append(sid)
                p.ev("(function(){window._wbMode('terminal');window._wbTermScreen('list',{still:true});return 1})()")
                p.wait("document.querySelectorAll('#nav-panel .dw-ghead').length>=12", 20)
                p.ev("(function(){window._wbMode('deck');return 1})()")
                p.wait("document.querySelectorAll('#deck .dw-list .dw-row').length>=14", 30); time.sleep(0.5)
                scroll('deck', 0)
                t = go('terminal'); assert t['top'] == 0, t['top']
                # From everywhere in the tabs: over, and back without a scroll.
                step, tops = 90, []
                for y in range(0, int(t['max']) + step, step):
                    a = scroll('terminal', y); b = go('deck'); tops.append(b['top'])
                    if a['top'] >= 24: how.append(kept(a, b, ('to agents', y)))
                    back = go('terminal'); assert abs(back['top'] - a['top']) <= 1, ('to and fro', y, a['top'], back['top'])
                assert how.count('same') > 5 and how.count('between') > 5 and tops == sorted(tops), (how, tops)
                # From everywhere in the conversations.
                scroll('terminal', 0); d = go('deck'); tops = []
                for y in range(0, int(d['max']) + step, step):
                    a = scroll('deck', y); b = go('terminal'); tops.append(b['top'])
                    if a['top'] >= 24: how.append(kept(a, b, ('to terminal', y)))
                    back = go('deck'); assert abs(back['top'] - a['top']) <= 1, ('to and fro', y, a['top'], back['top'])
                assert tops == sorted(tops), tops
                # A finger's scroll in between counts: the place goes with it.
                scroll('deck', 0); go('terminal'); p.do(cmd='swipe', x1=200, y1=700, x2=200, y2=260, ms=420, steps=12); time.sleep(1.2)
                a = p.ev(LISTS); assert a['top'] > 200, a['top']
                shots = {'terminal': p.shot('phone-place-terminal')}
                b = go('deck'); kept(a, b, 'after a swipe'); shots['agents'] = p.shot('phone-place-agents')
                # Activity against the tabs: another order, each list keeps its own place.
                scroll('deck', 200); p.ev("(function(){document.querySelector('#deck .dp-act').click();return 1})()"); time.sleep(0.3)
                back = go('terminal'); assert abs(back['top'] - a['top']) <= 1, (a['top'], back['top'])
                go('deck'); p.ev("(function(){document.querySelector('#deck .dp-act').click();return 1})()"); time.sleep(0.3)
                return {'how': {k: how.count(k) for k in ('same', 'between', 'end')}, **shots}
            finally:
                for sid in made: p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': sid}))
                p.ev("(function(){if(!window._wbDeck.state().on)window._wbMode('deck');return 1})()"); time.sleep(0.6)

        check('listplace', list_place)
        if not p.ev("window._wbDeck&&window._wbDeck.state().on"):
            p.deck_on()

        def settings():
            shots = {}
            p.ev("(function(){window._wbOpenSettings();return 1})()")
            p.wait("document.querySelector('#set-sheet.open .ss-row')", 10); time.sleep(0.5)
            got = settings_list(p)
            assert got == DECK_SETTINGS, got
            shots['deck'] = p.shot('phone-settings-deck')
            # The Mode row, Terminal, with the panel open: the list follows (back on the main page).
            settings_row(p, 'Mode'); settings_row(p, 'Terminal')
            p.wait("!window._wbDeck.state().on&&!document.body.classList.contains('deck-mode')", 10)
            p.ev("(function(){document.querySelector('#set-sheet .ss-back').click();return 1})()"); time.sleep(0.6)
            term = settings_list(p)
            labels = [x for x in term if not x.startswith('## ')]
            for want in TERMINAL_ONLY + ['Text size', 'Key bar']:
                assert want in labels, (want, term)
            for gone in ['## Larger Screens', 'Tab style', 'Pane style', 'Pane headers', 'Terminal font size']:
                assert gone not in term, (gone, term)
            shots['terminal'] = p.shot('phone-settings-terminal')
            # A terminal setting's page open when Deck mode turns on: back to the list, Deck's rows.
            settings_row(p, 'Cursor style')
            assert p.ev("window._wbSettingsPanel.page()") == 'cursorStyle'
            p.ev("(function(){window._wbMode('deck');return 1})()")
            p.wait("window._wbSettingsPanel.page()==='main'", 10); time.sleep(0.5)
            assert settings_list(p) == DECK_SETTINGS, settings_list(p)
            assert p.ev("window._wbSettingsPanel.isOpen()")
            # Terminal mode again, and the window grown to desktop size with the panel open: the
            # desktop layout's list (Larger Screens; no Text size, Key bar, Return key, Input mode).
            p.ev("(function(){window._wbMode('terminal');return 1})()"); time.sleep(0.6)
            p.do(cmd='desktop', width=1280, height=800, scale=2, ua=wd.UA)
            p.wait("document.body.classList.contains('desktop-workspace')", 10); time.sleep(0.8)
            assert p.ev("window._wbSettingsPanel.isOpen()")
            grown = settings_list(p)
            for want in ['## Larger Screens', 'Tab style', 'Pane style', 'Pane headers', 'Terminal font size', 'Terminal size', 'Cursor style']:
                assert want in grown, (want, grown)
            for gone in ['Text size', 'Key bar', 'Return key', 'Input mode', 'Keep size when keyboard opens', 'Send Diagnostics']:
                assert gone not in grown, (gone, grown)
            shots['grown'] = p.shot('phone-settings-grown')
            p.ev("(function(){window._wbSettingsPanel.close();return 1})()"); time.sleep(0.4)
            p.phone()
            p.deck_on()
            return {'deck': got, 'terminal': term, 'grown': grown, **shots}

        check('settings', settings)

        def tour():
            shots = {}
            for w, h in ((390, 844), (430, 932)):
                p.phone(w, h)
                for scheme in ('light', 'dark'):
                    ph.scheme(p, scheme); time.sleep(0.6)
                    tag = f'{w}-{scheme}'
                    if p.st()['screen'] == 'thread': p.tap_at('#deck .dp-back', pause=0.5)
                    shots[f'list_{tag}'] = p.shot(f'phone-list-{tag}')
                    p.open_thread(a); time.sleep(0.8)
                    shots[f'thread_{tag}'] = p.shot(f'phone-thread-{tag}')
                    p.tap_at('#deck .dw-head .dp-ib', pause=0.5)
                    shots[f'thread_menu_{tag}'] = p.shot(f'phone-thread-menu-{tag}')
                    p.ev("(function(){document.getElementById('ph-menu').classList.remove('show');return 1})()")
                    p.tap_at('#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)', pause=0.8)
                    shots[f'model_{tag}'] = p.shot(f'phone-model-sheet-{tag}')
                    p.ev("(function(){var d=document.querySelector('#deck .dp-sh button:last-child');if(d)d.click();return 1})()"); time.sleep(0.4)
                    p.tap_at('#deck .dw-ctl.plus', pause=0.5)
                    shots[f'plus_{tag}'] = p.shot(f'phone-plus-{tag}')
                    p.ev("(function(){document.getElementById('ph-menu').classList.remove('show');return 1})()")
                    p.tap_at('#deck .dp-back', pause=0.5)
                    p.tap_at('#deck .dp-fab', pause=0.8)
                    shots[f'draft_{tag}'] = p.shot(f'phone-new-{tag}')
                    p.tap_at('#deck .dw-head .dp-ib', pause=0.4); p.sheet_pick('Close Tab'); time.sleep(0.5)
            ph.scheme(p, 'light'); p.phone()
            return shots

        check('tour', tour)

        def nav_log():
            # The page's nav requests, recorded (the API's own fetch, wrapped once per page load).
            p.ev("(function(){if(window._navLog)return 1;window._navLog=[];var f=window.fetch;window.fetch=function(u,o){try{if(o&&o.body&&/\\/nav$/.test(String(u)))window._navLog.push(JSON.parse(o.body));}catch(_e){}return f.apply(this,arguments);};"
                 "window._opened=[];window.open=function(u){window._opened.push(String(u));return null};window.prompt=function(){return window._promptAnswer||null};return 1})()")

        def at_list():
            if p.st()['screen'] == 'thread':
                time.sleep(0.4); p.tap_at('#deck .dp-back', pause=0.5)
            p.wait("window._wbDeck.state().screen==='list'", 5)

        def heights(selector):
            return p.ev("Array.from(document.querySelectorAll(%s)).map(function(n){return Math.round(n.getBoundingClientRect().height)})" % json.dumps(selector))

        def submit(block, text):
            """A prompt typed into the agent's terminal. The server presses Enter once the agent shows the
            text; that can take longer than the CLI waits for its answer, which is then no failure."""
            try: p.cli('send', '-b', block, '--enter', text)
            except RuntimeError as e:
                if 'connection deadline' not in str(e): raise

        def lst():
            hosts, far_server, far_dir = [], None, None
            try:
                # Remote hosts: a second scratch server (connected) and an address nobody serves.
                far_dir = Path(wd.tempfile.mkdtemp(prefix='fgpd-', dir='/tmp')).resolve()
                port, token = ph.free_port(), 'pd' + os.urandom(6).hex()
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
                    hosts.append(ph.wp.socket_rpc(p.sock, 'remote_hosts.add', {'name': name, 'address': address, 'token': tok})['host']['id'])
                p.wait("document.querySelectorAll('#deck .dw-host').length===3&&document.querySelector('#deck .dw-host.offline')&&!document.querySelector('#deck .dw-host.connecting')", 40)
                time.sleep(0.6)
                found = {}
                found['hosts'] = p.ev("Array.from(document.querySelectorAll('#deck .dw-host')).map(function(h){return [h.querySelector('.hn').textContent,h.className.replace('dw-host','').trim()]})")
                found['groups'] = p.ev("Array.from(document.querySelectorAll('#deck .dw-ghead .gn')).map(function(n){return n.textContent})")
                found['rows'] = p.ev("Array.from(document.querySelectorAll('#deck .dw-list .dp-row')).map(function(r){return [r.querySelector('.dp-l1 b').textContent,r.querySelector('.dp-av').getAttribute('data-icon'),(r.querySelector('.dp-l2 .p')||{}).textContent]})")
                icons = sorted(r[1] for r in found['rows'])
                assert icons == sorted(['claude', 'claude', 'codex', 'cursor']), found['rows']
                assert [h[0] for h in found['hosts']] == ['This Mac', 'devbox-a', 'devbox-b'] and 'offline' in found['hosts'][2][1], found['hosts']
                assert {'deck-check', 'other-work', 'agents'} <= set(found['groups']), found['groups']
                assert min(heights('#deck .dw-list .dp-row')) >= 60, heights('#deck .dw-list .dp-row')
                shots = {}
                for scheme in ('light', 'dark'):
                    ph.scheme(p, scheme); time.sleep(0.6); shots[f'hosts_{scheme}'] = p.shot(f'phone-list-hosts-{scheme}')
                ph.scheme(p, 'light')
                # Live state: the other agent at work shows Working on its row, then not.
                submit(other['block'], 'WAIT')
                p.wait("document.querySelector(%s)" % json.dumps(p.row(b) + ' .dp-st.working'), 15)
                shots['working'] = p.shot('phone-list-working')
                found['working_text'] = p.ev("document.querySelector(%s).textContent" % json.dumps(p.row(b) + ' .dp-st.working'))
                p.wait("!document.querySelector(%s)" % json.dumps(p.row(b) + ' .dp-st.working'), 30)
                # Activity: the agents by state.
                eye = "document.querySelector('#deck .dp-act i').offsetWidth+' '+document.querySelector('#deck .dp-act').offsetWidth"; dot = p.ev(eye)
                p.tap_at('#deck .dp-act', pause=0.6)
                found['activity'] = p.ev("Array.from(document.querySelectorAll('#deck .dw-agroup span:first-child')).map(function(n){return n.textContent})")
                assert p.st()['activityMode'] and found['activity'], found['activity']
                shots['activity'] = p.shot('phone-list-activity')
                assert dot.startswith('7 ') and p.ev(eye) == dot, ('the dot goes while Activity shows', dot, p.ev(eye))
                p.tap_at('#deck .dp-act', pause=0.4)
                assert not p.st()['activityMode']
                # Search.
                p.tap_at('#deck .dp-search input', pause=0.3); p.type('other-work'); time.sleep(0.4)
                found['search'] = [r[1] for r in p.st()['rows']]
                assert found['search'] == ['Web Deck check'] and p.ev("document.querySelectorAll('#deck .dw-list .dp-row').length") == 1, p.st()['rows']
                shots['search'] = p.shot('phone-list-search')
                p.tap_at('#deck .dp-search .clr', pause=0.4)
                p.ev("(function(){document.activeElement.blur();return 1})()")
                assert p.ev("document.querySelectorAll('#deck .dw-list .dp-row').length") == 4
                return {**found, **shots}
            finally:
                for h in hosts:
                    try: ph.wp.socket_rpc(p.sock, 'remote_hosts.remove', {'id': h})
                    except Exception: pass
                if far_server: far_server.terminate()
                if far_dir: subprocess.run(['rm', '-rf', str(far_dir)])

        check('list', lst)

        def same_list():
            """Terminal mode's list and Agents mode's: every part of the same tabs at the same place, with the
            same words, fonts and colours; in light and dark, upright and on its side, English and Chinese,
            with and without Agents mode's styles on the page. The session's ＋ and ⋯ are in both."""
            # A part's place is told from its row's, session head's or host head's top (Terminal mode also
            # lists the tabs without an agent, so the rows after them are further down).
            LIST_JS = ("(function(box,top){var text=['color','fontSize','fontWeight','fontFamily','lineHeight','textAlign'],look=['backgroundColor','opacity','borderBottomWidth','borderBottomColor','borderRadius','boxShadow'];"
                       "function skip(n){return n.closest('.nav-close,.mode-seg,.ph-chips,.nav-working-dots')||n.matches('.nav-item')||getComputedStyle(n).display==='none'||!n.getBoundingClientRect().height}"
                       "function one(n,y){var r=n.getBoundingClientRect(),c=getComputedStyle(n),words=n.children.length?'':n.textContent,svg=n.tagName==='svg';return [n.tagName+'.'+(svg?'':n.className),[r.left,r.top-y,r.width,r.height].map(function(v){return Math.round(v*4)/4}),"
                       "words,n.tagName==='IMG'?n.src:svg?n.innerHTML:'',look.concat(words||n.tagName==='INPUT'?text:svg?['color']:[]).map(function(p){var v=c[p];return p==='backgroundColor'&&n.classList.contains('dw-row')&&v===getComputedStyle(document.querySelector(top)).backgroundColor?'rgba(0, 0, 0, 0)':v}).join('|')]}"
                       "var out={},keys={'data-pane':1,'data-session':1,'data-host':1};"
                       "function take(key,n,y){out[key]=[n].concat(Array.from(n.querySelectorAll('*')).filter(function(x){return !x.closest('svg')||x.tagName==='svg'})).filter(function(x){return !skip(x)}).map(function(x){return one(x,y)})}"
                       "take('top',document.querySelector(top),0);"
                       "document.querySelectorAll(box+' .dw-row,'+box+' .dw-ghead,'+box+' .dw-host').forEach(function(n){take(n.getAttribute('data-pane')||n.getAttribute('data-session')||n.getAttribute('data-host'),n,n.getBoundingClientRect().top)});"
                       "document.querySelectorAll(box+' .dw-hostoff').forEach(function(n){take('off '+n.previousElementSibling.getAttribute('data-host'),n,n.previousElementSibling.getBoundingClientRect().top)});"
                       "return out})(%s)")
            TERM, AGENTS = ('#nav-panel', '#nav-ltop'), ('#deck .dw-list', '#deck .dp-top')

            def read(which):
                return p.ev(LIST_JS % ','.join(json.dumps(x) for x in which))

            def terminal():
                p.ev("(function(){window._wbMode('terminal');window._wbTermScreen('list',{still:true});return 1})()"); time.sleep(0.7)

            def agents():
                p.ev("(function(){window._wbMode('deck');return 1})()")
                p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 20); time.sleep(0.8)
                at_list(); time.sleep(0.3)

            def compare(name):
                terminal(); t = read(TERM); shots[f'terminal_{name}'] = p.shot(f'phone-same-terminal-{name}')
                agents(); a = read(AGENTS); shots[f'agents_{name}'] = p.shot(f'phone-same-agents-{name}')
                both = [k for k in a if k in t]
                diff = [(k, x, y) for k in both for x, y in zip(t[k], a[k]) if x != y] + [(k, len(t[k]), len(a[k])) for k in both if len(t[k]) != len(a[k])]
                assert both == list(a) and not diff, (name, [k for k in a if k not in t], diff[:4])
                assert len(both) >= 9, both
                got[name] = {'heads and rows': len(both), 'parts': sum(len(t[k]) for k in both)}
                return t

            shots, got = {}, {}
            offline = ph.wp.socket_rpc(p.sock, 'remote_hosts.add', {'name': 'devbox-off', 'address': f'http://127.0.0.1:{ph.free_port()}', 'token': 'nobody-listens'})['host']['id']
            try:
                ph.scheme(p, 'light'); p.ev("(function(){localStorage.removeItem('fugue.wt.mode');return 1})()")
                p.do(cmd='reload'); p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1', 20)
                p.ev("(function(){window._wbTermScreen('list',{still:true});return 1})()")
                p.wait("document.querySelector('#nav-panel .dw-host.offline')&&document.querySelector('#nav-panel .dw-row')", 40); time.sleep(0.6)
                assert not p.ev("!!document.getElementById('deck-phone-css')"), 'Agents mode was opened before'
                first = read(TERM)
                t = compare('light')
                diff = [(k, x, y) for k in t for x, y in zip(first.get(k, []), t[k]) if x != y]
                assert list(first) == list(t) and not diff, ('before Agents mode was opened', diff[:4])
                heads = p.ev("[['#nav-panel'],['#deck .dw-list']].map(function(b){return Array.from(document.querySelectorAll(b[0]+' .dw-ghead[data-session]')).map(function(h){return Array.from(h.querySelectorAll('button')).map(function(x){return x.getAttribute('data-act')}).join()})})")
                assert set(heads[0]) == set(heads[1]) == {'newtab,sessmenu'}, heads
                ph.scheme(p, 'dark'); time.sleep(0.6)
                dark = compare('dark')
                assert dark['top'][0][4] != t['top'][0][4], ('one appearance only', dark['top'][0], t['top'][0])
                p.phone(844, 390); time.sleep(0.5); compare('landscape'); p.phone(); time.sleep(0.5)
                p.ev("(function(){window._wbPrefs.set({language:'zh-Hans'});return 1})()"); ph.scheme(p, 'light'); time.sleep(0.5)
                p.do(cmd='reload'); p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 30); time.sleep(0.8)
                compare('zh')
                # The session's ⋯ opens its actions in both, named after it.
                menus = {}
                for mode, go, sel in (('agents', agents, '#deck .dw-list'), ('terminal', terminal, '#nav-panel')):
                    go(); p.tap_at(sel + ' .dw-ghead [data-act=sessmenu]', pause=0.6)
                    menus[mode] = p.sheet_labels(); shots[f'menu_{mode}'] = p.shot(f'phone-same-menu-{mode}')
                    p.ev("(function(){var x=document.querySelector('#ph-menu .pm-x,#dw-menu .pm-x');if(x)x.click();return 1})()"); time.sleep(0.4)
                return {'parts': got, 'menus': menus, **shots}
            finally:
                ph.wp.socket_rpc(p.sock, 'remote_hosts.remove', {'id': offline})
                p.phone()
                p.ev("(function(){window._wbPrefs.set({language:null});return 1})()"); ph.scheme(p, 'light'); time.sleep(0.4)
                p.do(cmd='reload'); p.wait('window._wbPrimarySession', 20); time.sleep(0.8)
                agents(); p.wait("document.querySelectorAll('#deck .dw-list .dw-row').length>=4", 20)

        check('samelist', same_list)

        def opening():
            at_list(); nav_log()
            p.open_thread(a); time.sleep(0.6)
            head = p.ev("document.querySelector('#deck .dw-head .dp-ht').textContent")
            assert head.startswith('Web Deck check') and 'proj-a' in head, head
            assert p.st()['turns'], 'no turns'
            assert p.ev("history.state&&history.state.fugueDeck==='thread'")
            assert p.shown_though_hidden() == [], p.shown_though_hidden()
            # Up the conversation, back, open again: at its latest (the user's choice, 2026-12-21).
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=-s.scrollHeight;s.dispatchEvent(new Event('scroll'));return 1})()"); time.sleep(0.4)
            left = p.ev(wu.GAP_JS)
            p.tap_at('#deck .dp-back', pause=0.6)
            assert p.st()['screen'] == 'list'
            p.open_thread(a); time.sleep(0.5)
            again = p.ev(wu.GAP_JS)
            assert left > 20 and again <= 4, (left, again)
            # The browser's back (and iOS's own edge swipe) comes back to the list.
            p.ev("(function(){history.back();return 1})()"); time.sleep(0.6)
            assert p.st()['screen'] == 'list', p.st()['screen']
            # The edge swipe.
            p.open_thread(a); time.sleep(0.4)
            p.do(cmd='swipe', x1=4, y1=420, x2=300, y2=424, ms=260, steps=14); time.sleep(0.7)
            assert p.st()['screen'] == 'list', 'edge swipe'
            assert p.shown_though_hidden() == [], p.shown_though_hidden()
            # Another conversation opened, then back to this one.
            p.open_thread(b); time.sleep(0.4)
            assert p.st()['pane'] == b
            return {'head': head, 'from_end': [left, again]}

        check('open', opening)

        def sending():
            at_list(); nav_log()
            p.open_thread(a); time.sleep(0.4)
            p.compose('Hello from the phone')
            focused = p.ev("document.activeElement===document.querySelector('#deck .dw-comp textarea')")
            assert focused, 'the composer takes the focus on a tap'
            p.send_button()
            kept = p.ev("document.activeElement===document.querySelector('#deck .dw-comp textarea')")
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='Done: **Hello from the phone**'})", 25)
            sent = [x for x in p.ev('window._navLog') if x.get('action') == 'deckSend']
            assert sent and sent[-1].get('text') == 'Hello from the phone', sent
            p.ev("(function(){document.activeElement.blur();return 1})()")
            return {'focus_kept_after_send': kept, 'shot': p.shot('phone-sent')}

        check('send', sending)

        def stop_button():
            """While the agent works the send button turns into Stop. Fugue Agents draws both as one
            32 pt circle (DeckComposerView): send, or its red at 90 % with a 9 pt white square (corner
            2 pt) in the middle. The phone draws the same, at the same size and place as its send
            button, and as the page's desktop layout does."""
            BTN = ("(function(){var b=document.querySelector('#deck .dw-send'),r=b.getBoundingClientRect(),g=b.querySelector('svg rect,svg path'),q=g.getBoundingClientRect(),c=getComputedStyle(b);"
                   "var t=document.createElement('i');t.style.color='color-mix(in srgb,var(--d-red) 90%,transparent)';b.appendChild(t);var red=getComputedStyle(t).color;t.remove();"
                   "return {stop:b.classList.contains('stop'),rect:[r.left,r.top,r.width,r.height].map(function(v){return Math.round(v*10)/10}),bg:c.backgroundColor,red:red,radius:c.borderRadius,"
                   "glyph:[q.left-r.left,q.top-r.top,q.width,q.height].map(function(v){return Math.round(v*10)/10}),"
                   "corner:g.getAttribute('rx')?Math.round(+g.getAttribute('rx')*q.width/(+g.getAttribute('width'))*10)/10:null}})()")
            shots = {}
            at_list(); p.open_thread(a); time.sleep(0.4)
            p.compose('x'); time.sleep(0.2)
            send = p.ev(BTN)
            shots['send_shot'] = p.shot('phone-composer-send')
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.value='';t.dispatchEvent(new Event('input',{bubbles:true}));return 1})()")
            p.compose('HOLD'); p.send_button()
            p.wait("document.querySelector('#deck .dw-send').classList.contains('stop')", 15); time.sleep(0.3)
            p.ev("(function(){document.activeElement&&document.activeElement.blur();return 1})()"); time.sleep(0.4)
            stop = p.ev(BTN)
            shots['stop_shot'] = p.shot('phone-composer-stop')
            # The page's desktop layout, the same thread still at work.
            p.do(cmd='desktop', width=1280, height=800, scale=2, ua=wd.UA)
            p.wait("window._wbDeck.state().on&&!window._wbDeck.state().phone&&document.querySelector('#deck .dw-send.stop')", 10); time.sleep(0.5)
            desk = p.ev(BTN)
            shots['desktop_shot'] = p.shot('desktop-composer-stop')
            p.phone()
            p.wait("window._wbDeck.state().phone&&window._wbDeck.state().screen==='thread'", 10)
            p.wait("!document.querySelector('#deck .dw-send').classList.contains('stop')", 30)
            got = {'send': send, 'stop': stop, 'desktop': desk}
            assert stop['stop'] and desk['stop'] and not send['stop'], got
            # One size and place for send and stop; Fugue Agents' 32 pt on the phone as on the desktop.
            assert stop['rect'] == send['rect'] and stop['rect'][2:] == [32, 32] and desk['rect'][2:] == [32, 32], got
            # The red at 90 %, a 9 pt square with 2 pt corners, centred.
            for b in (stop, desk):
                assert b['bg'] == b['red'] and b['radius'] == '50%', got
                assert b['glyph'][2:] == [9, 9] and abs(b['glyph'][0] - 11.5) <= 0.5 and abs(b['glyph'][1] - 11.5) <= 0.5 and b['corner'] == 2, got
            return {**got, **shots}

        check('stopbtn', stop_button)

        def spinner():
            return p.ev("!!document.querySelector('#deck .dw-state0')")

        def stalled():
            # A read of a thread that never answers (a request lost on the way: a phone switching
            # networks, a relay tunnel reconnecting; fetch has no timeout of its own). The page held
            # every later read back for good and the thread stayed on "Syncing the thread's
            # context…" (user report 2026-12-19). It now reads again after 15 s.
            # The finger going down reads ahead of the tap: when that read is lost the opened thread
            # asks again after 1.5 s; when the one after it is lost too, after 15 s. No other
            # reading ahead here (saveData), which would have the thread before it is tapped.
            target = b if p.st()['pane'] != b else c
            took = []
            for lost in (1, 2):
                hold = p.do(cmd='init', source="(function(t,lost){Object.defineProperty(navigator,'connection',{configurable:true,value:{saveData:true}});"
                            "var f=window.fetch;window._stalled=0;window.fetch=function(u,o){try{var j=o&&o.body&&JSON.parse(o.body);"
                            "if(j&&j.action==='deckTranscript'&&j.pane===t&&!j.before&&!j.subagent&&window._stalled<lost){window._stalled++;return new Promise(function(){});}}catch(_e){}"
                            "return f.apply(this,arguments);}})(%s,%d)" % (json.dumps(target), lost))
                try:
                    p.deck_on(); at_list()
                    assert p.ev('window._stalled') == 0, 'nothing reads the thread before it is tapped'
                    started = time.monotonic(); p.open_thread(target)
                    assert p.ev('window._stalled') >= 1, 'the first read was held'
                    assert spinner(), 'the thread waits on its first read'
                    p.wait("(function(){var c=document.querySelector('#deck .dw-col');return !!c&&!document.querySelector('#deck .dw-state0')&&c.children.length>0})()", 30)
                    took.append(round(time.monotonic() - started, 1))
                    assert p.ev('window._stalled') == lost, 'every read meant to be lost was'
                finally:
                    p.do(cmd='uninit', id=hold)
            assert took[0] < 8 and 14 < took[1] < 24, took
            shot = p.shot('phone-stalled-read'); p.do(cmd='reload'); p.deck_on()
            return {'recovered_after_s': took, 'shot': shot}

        check('stall', stalled)

        def dead_link():
            proxy, port = SilentProxy(p.port), p.port
            log = main_agent['log']
            strip = "Array.from(document.querySelectorAll('#deck .dw-strip .e,#deck .e')).map(function(n){return n.textContent}).join('|')"
            box = "document.querySelector('#deck .dw-comp textarea').value"
            times = lambda text: sum(1 for l in log.read_text().splitlines() if json.loads(l)['type'] == 'user' and text in json.dumps(json.loads(l)['message']))
            def reaches(text, within):
                started = time.monotonic()
                while time.monotonic() - started < within:
                    if times(text): return round(time.monotonic() - started, 1)
                    time.sleep(0.2)
                raise AssertionError(f'{text} did not reach the agent in {within} s: {p.ev(strip)!r}, composer {p.ev(box)!r}')
            def back():
                proxy.silent = False
                p.ev("(function(){window.dispatchEvent(new Event('online'));return 1})()")
            try:
                p.port = proxy.port
                p.open(main_agent['block']); p.deck_on(); p.open_thread(a); time.sleep(1.5)
                # Every connection the browser has for the server held by a read that never ends.
                proxy.silent = True
                p.ev("(function(){for(var i=0;i<6;i++)window._wbPal.api('POST',{action:'deckTranscript',pane:%s}).catch(function(){});return 1})()" % json.dumps(b))
                time.sleep(7); back()
                p.compose('SAY after-the-silence'); p.send_button()
                out = {'reached_after_s': reaches('SAY after-the-silence', 15)}
                p.wait("!document.body.classList.contains('conn-down')", 15)
                p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='after-the-silence'})", 15)
                # The server cannot be reached, and the page knows nothing has answered for a while.
                proxy.silent = True; time.sleep(7)
                p.compose('SAY kept-in-the-composer'); p.send_button()
                p.wait(box + "==='SAY kept-in-the-composer'", 12)
                out['unreachable'] = p.ev(strip); out['shot'] = p.shot('phone-dead-link')
                assert 'Not sent: The server cannot be reached' in out['unreachable'], out
                back(); time.sleep(5)
                assert not times('kept-in-the-composer'), 'nothing is sent by itself'
                p.send_button(); out['sent_again_s'] = reaches('SAY kept-in-the-composer', 15)
                p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='kept-in-the-composer'})", 15); time.sleep(1.5)
                # Lost on its way, just after an answer: it may have gone, and the words say so.
                p.compose('SAY lost-on-the-way'); p.wait('Date.now()-window._wbPal.api.at<1200', 6)
                proxy.silent = True; p.send_button()
                p.wait(box + "==='SAY lost-on-the-way'", 40)
                out['unsure'] = p.ev(strip)
                assert out['unsure'].startswith('The server did not answer'), out
                back(); p.wait("!document.body.classList.contains('conn-down')", 20); time.sleep(3)
                sent = {text: times(text) for text in ('SAY after-the-silence', 'SAY kept-in-the-composer', 'SAY lost-on-the-way')}
                assert list(sent.values()) == [1, 1, 0], sent
                p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.value='';t.dispatchEvent(new Event('input',{bubbles:true}));return 1})()")
                return {**out, 'times_in_the_log': sent}
            finally:
                p.port = port; proxy.silent = False; proxy.listener.close()
                p.open(main_agent['block']); p.deck_on()

        check('deadlink', dead_link)

        def earlier_busy():
            agent = p.agent('earlier-busy', 'proj-earlier-busy', prompts=False)
            pane, log = wd.page_id(agent['block']), agent['log']
            words = ' '.join(f'word{n}' for n in range(900))
            recs, parent = [], None
            def rec(kind, content):
                nonlocal parent
                line = json.dumps({'type': kind, 'uuid': f'eb-{len(recs)}', 'parentUuid': parent, 'sessionId': 'earlier-busy', 'cwd': str(agent['proj']),
                                   'timestamp': '2026-12-15T10:00:00.000Z', 'message': {'role': kind, 'content': content}})
                parent = f'eb-{len(recs)}'; recs.append(line); return line
            for n in range(260):
                rec('user', f'Prompt {n}'); rec('assistant', [{'type': 'text', 'text': f'Answer {n}: {words}'}])
            log.write_text('\n'.join(recs) + '\n')
            # The part before takes 2.5 s to come, and the conversation is read again meanwhile.
            hold = p.do(cmd='init', source="(function(){var f=window.fetch;window._parts=0;window.fetch=function(u,o){var j=null;try{j=JSON.parse(o.body)}catch(e){}var r=f.apply(this,arguments);"
                                           "if(!j||j.before==null)return r;window._parts++;return r.then(function(x){return new Promise(function(y){setTimeout(function(){y(x)},2500)})})}})()")
            stop = threading.Event()
            def write():
                n = 0
                while not stop.is_set():
                    n += 1
                    with open(log, 'a') as f: f.write(rec('assistant', [{'type': 'text', 'text': f'Progress {n}'}]) + '\n')
                    stop.wait(0.4)
            writer = threading.Thread(target=write, daemon=True)
            try:
                p.deck_on(); p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20); p.open_thread(pane)
                p.wait("(function(){var e=document.querySelector('#deck .dw-earlier');return !!e&&!e.disabled})()", 20)
                before = p.ev('window._wbDeck.state().turns.length'); writer.start(); time.sleep(1)
                p.ev("(function(){document.querySelector('#deck .dw-earlier').click();return 1})()")
                p.wait('window._wbDeck.state().turns.length>%d' % (before + 20), 12)
                out = {'turns': [before, p.ev('window._wbDeck.state().turns.length')], 'parts_read': p.ev('window._parts')}
                prompts = p.ev("window._wbDeck.state().turns.filter(function(t){return /^Prompt /.test(t[1])}).map(function(t){return +t[1].slice(7)})")
                assert prompts == list(range(prompts[0], 260)), ('in order, none twice or missing', prompts[:5], prompts[-5:])
                return out
            finally:
                stop.set(); p.do(cmd='uninit', id=hold)

        check('earlierbusy', earlier_busy)

        def render_failure():
            # Drawing a conversation the page already had threw once, as the thread was selected (a
            # turn of an odd shape): the page kept the key of what it was drawing, so it never drew
            # it again while nothing changed, and the screen kept what it showed before. It now
            # says so and draws it on the next tick.
            p.deck_on(); nav_log()
            target = b
            p.open_thread(target); time.sleep(0.3)
            p.compose('SAY marker-for-the-render-check'); p.send_button()
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='marker-for-the-render-check'})", 25)
            p.open_thread(a); time.sleep(1.0)
            p.ev("(function(){var C=window._wbDeckConv,r=C.render;window._renderThrew=0;C.render=function(){if(!window._renderThrew){window._renderThrew=1;throw new Error('test: drawing failed');}return r.apply(this,arguments);};return 1})()")
            p.open_thread(target)
            p.wait('window._renderThrew===1', 15)
            p.wait("(function(){var c=document.querySelector('#deck .dw-col');return !!c&&/marker-for-the-render-check/.test(c.textContent)&&!/test: drawing failed/.test(c.textContent)})()", 15)
            return {'shot': p.shot('phone-render-failed-once')}

        check('renderfail', render_failure)

        def background_switch():
            # Claude Code's own turn over with only a background agent running (the server says
            # working, sub background_only): its input box takes /model and a prompt at once
            # (DeckStore.terminalAgentTakesInput). The page held a model switch, and the prompt
            # behind it, for that work to end, and ten minutes later put the prompt back with
            # "Not sent: switch" (user report 2026-12-19).
            at_list(); nav_log()
            p.open_thread(a); time.sleep(0.3)
            p.compose('BG'); p.send_button()
            p.wait("window._wbDeck.state().background==='waiting_for_agents'||/Waiting for 1 background agent/.test(document.querySelector('#deck').textContent)", 25)
            resting = p.st()
            stop_shown = p.ev("document.querySelector('#deck .dw-send').classList.contains('stop')")
            # A model of the thread's own agent other than the one it runs.
            p.tap_at('#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)', pause=0.6)
            p.wait("document.querySelector('#deck .dp-sheet .dw-mp .ml .dw-mrow')", 15)
            # The models the CLIs list (the stub's), asked again as the sheet's refresh does.
            p.ev("(function(){var b=document.querySelector('#deck .dp-sheet .dw-mp .ms .rf');if(b)b.click();return 1})()"); time.sleep(0.3)
            p.wait("!document.querySelector('#deck .dp-sheet .dw-mp .ms .rf.busy')", 60)
            picked = p.ev("(function(){var rows=Array.from(document.querySelectorAll('#deck .dp-sheet .dw-mp .ml .dw-mrow:not(.off)'));"
                          "for(var i=0;i<rows.length;i++){if(/CLI default/.test(rows[i].textContent))continue;rows[i].click();if(window._wbDeck.switching())return rows[i].querySelector('.n').textContent;}return null})()")
            assert picked, 'no other model to switch to'
            p.ev("(function(){var d=document.querySelector('#deck .dp-sh button:last-child');if(d&&document.querySelector('#deck .dp-sheet'))d.click();return 1})()"); time.sleep(0.4)
            p.compose('after the switch'); p.send_button()
            try:
                p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='Done: **after the switch**'})", 25)
            except Exception:
                st = p.st()
                raise AssertionError(('the prompt did not reach the agent', {'pending': st['pending'], 'switching': p.ev('window._wbDeck.switching()'),
                                      'sendErr': st['sendErr'], 'activity': st['activity'], 'background': st.get('background'), 'nav': p.ev('window._navLog')[-4:]}))
            assert resting['activity'] == 'working' and resting.get('inputActivity') == 'idle', (resting['activity'], resting.get('inputActivity'))
            assert not stop_shown, 'the send button, not Stop, while only background work runs'
            log = p.ev('window._navLog')
            settings = [x for x in log if x.get('action') == 'deckSettings']
            sends = [i for i, x in enumerate(log) if x.get('action') == 'deckSend' and x.get('text') == 'after the switch']
            assert settings and sends and log.index(settings[-1]) < sends[-1], ('the switch is typed before the prompt', log[-6:])
            assert not p.st()['sendErr'], p.st()['sendErr']
            # Its own turn again: the reasoning level alone goes into it with a prompt waiting.
            p.compose('WAIT'); p.send_button()
            p.wait("window._wbDeck.state().activity==='working'&&window._wbDeck.state().inputActivity==='working'", 15)
            p.tap_at('#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)', pause=0.6)
            p.wait("document.querySelector('#deck .dp-sheet .dw-mp .ef .dw-mrow')", 15)
            effort = p.ev("(function(){var rows=Array.from(document.querySelectorAll('#deck .dp-sheet .dw-mp .ef .dw-mrow:not(.on)'));"
                          "if(!rows.length)return null;rows[0].click();return rows[0].querySelector('.n').textContent})()")
            time.sleep(0.4)
            p.ev("(function(){var d=document.querySelector('#deck .dp-sh button:last-child');if(d&&document.querySelector('#deck .dp-sheet'))d.click();return 1})()"); time.sleep(0.3)
            into = None
            if effort:
                before = len(p.ev('window._navLog'))
                p.compose('during the turn'); p.send_button()
                p.wait("window._navLog.slice(%d).some(function(x){return x.action==='deckSettings'})" % before, 4)
                into = [x for x in p.ev('window._navLog')[before:] if x.get('action') == 'deckSettings'][-1]
                assert into.get('intoTurn') is True and 'model' not in into, into
                p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='Done: **during the turn**'})", 25)
            return {'picked': picked, 'effort': effort, 'into_turn': into, 'shot': p.shot('phone-background-switch')}

        check('bgswitch', background_switch)

        def placeholder():
            at_list(); nav_log()
            p.ev("(function(){window._navLog.length=0;return 1})()")
            p.wait("document.querySelector(%s)" % json.dumps(p.row(c)), 20)
            p.open_thread(c); time.sleep(0.5)
            p.compose('Hello Codex')
            # The answer with `left`, as the server gives it when the text still stands in Claude
            # Code's input box after its Enter (agent_input): the page says so.
            p.ev("(function(){var f=window.fetch;window.fetch=function(u,o){var sends=o&&o.body&&String(o.body).indexOf('\"deckSend\"')>=0;"
                 "return f.apply(this,arguments).then(function(r){if(!sends)return r;window.fetch=f;"
                 "return r.json().then(function(j){j.left=true;return new Response(JSON.stringify(j),{status:r.status,headers:{'Content-Type':'application/json'}})})})};return 1})()")
            p.send_button()
            p.wait("(function(){var t=document.querySelector('.dw-toast.show.warn');return !!t&&/可能没发出去|may not have been sent/.test(t.textContent)})()", 12)
            screen, deadline = '', time.monotonic() + 15
            while time.monotonic() < deadline and 'codex got:' not in screen:
                time.sleep(0.3)
                reply = json.loads(p.cli('api', 'call', 'block.capture', json.dumps({'block_id': codex_block})))
                screen = reply.get('result', reply).get('output', '')
            strip = p.ev("(document.querySelector('#deck .dw-strip .e')||{}).textContent||''")
            asked = [{k: x.get(k) for k in ('action', 'clear') if x.get(k) is not None}
                     for x in p.ev('window._navLog') if x.get('action') in ('deckClear', 'deckSend')]
            assert "codex got: 'Hello Codex'" in screen and not strip, (strip, asked, screen[-160:])
            # One deckSend: the server queues it for a Codex it can (`codex queue`), else empties
            # the input box (`clear`) and types it (agent_input).
            assert asked == [{'action': 'deckSend', 'clear': True}], asked
            assert not p.ev("document.querySelector('#deck .dw-comp textarea').value"), 'the prompt is back in the composer'
            return {'strip': strip, 'shot': p.shot('phone-codex-sent')}

        check('placeholder', placeholder)

        def goal():
            # A paused goal's card (DeckStore.resumePausedGoal): Codex and TRAE resume it with their
            # own `/goal resume`, typed into the terminal's input box after emptying it, as a
            # command: no prompt, no bubble, nothing to an app-server. A prompt only ran a turn and
            # left the goal paused (user report 2026-12-19). Cursor still gets the prompt, English
            # whatever the page's language (DeckStore.goalResumePrompt; it was 继续完成目标).
            at_list(); nav_log()
            gstub = p.state_dir / 'goal-stub.py'; gstub.write_text(GOAL_STUB)
            gdir = p.state_dir / 'goals'; gdir.mkdir(exist_ok=True)
            agents = [('codex', 'Goal paused (/goal resume) · gpt-5.5 high · 100% context left'),
                      ('traex', 'Goal paused (/goal resume) · 100% context left'),
                      ('cursor-agent', 'Goal paused (4m 10s)')]
            made, panes = None, {}
            try:
                for app, footer in agents:
                    cmd = ['/usr/bin/python3', '-I', '-u', str(gstub), app, footer]
                    if made is None:
                        made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'goals', 'cwd': str(gdir), 'command': cmd})))
                        block = made['windows'][0]['blocks'][0]['block_id']
                    else:
                        opened = json.loads(p.cli('api', 'call', 'session.new_window', json.dumps({'session_id': made['session_id'], 'cwd': str(gdir), 'command': cmd})))
                        block = opened.get('result', opened)['block_id']
                    panes[app] = (block, wd.page_id(block))
                found = {}
                for app, _ in agents:
                    block, pane = panes[app]
                    p.wait("document.querySelector(%s)" % json.dumps(p.row(pane)), 20)
                    p.open_thread(pane)
                    p.wait("document.querySelector('#deck .dw-goal .res')", 20)
                    before = len(p.ev('window._navLog'))
                    p.tap_at('#deck .dw-goal .res', pause=0.3)
                    screen, deadline = '', time.monotonic() + 15
                    while time.monotonic() < deadline and app + ' got:' not in screen:
                        time.sleep(0.3)
                        reply = json.loads(p.cli('api', 'call', 'block.capture', json.dumps({'block_id': block})))
                        screen = reply.get('result', reply).get('output', '')
                    time.sleep(0.4)
                    asked = [{k: x.get(k) for k in ('action', 'text', 'op', 'clear') if x.get(k) is not None}
                             for x in p.ev('window._navLog')[before:] if x.get('action') in ('deckClear', 'deckSend', 'deckAppServer')]
                    pending = p.st()['pending']
                    got = [l.strip() for l in screen.splitlines() if l.strip().startswith(app + ' got:')]
                    found[app] = {'asked': asked, 'typed': got, 'pending': pending}
                    if app in ('codex', 'traex'):
                        assert asked == [{'action': 'deckClear'}, {'action': 'deckSend', 'text': '/goal resume'}], (app, asked)
                        assert got == ["%s got: '/goal resume'" % app], (app, got, screen[-200:])
                        assert pending == [], (app, 'a command is no message', pending)
                    else:
                        prompt = 'Continue working toward the goal'
                        assert asked == [{'action': 'deckSend', 'text': prompt, 'clear': True}], (app, asked)
                        assert got == ["%s got: %r" % (app, prompt)], (app, got, screen[-200:])
                        assert [x[0] for x in pending] == [prompt], (app, pending)
                    assert not p.st()['sendErr'], (app, p.st()['sendErr'])
                found['shot'] = p.shot('phone-goal-resumed')
                return found
            finally:
                try: at_list()
                except Exception: pass
                if made:
                    try: p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made['session_id']}))
                    except Exception: pass

        check('goal', goal)

        def tools():
            at_list(); nav_log()
            p.open_thread(b); time.sleep(0.4)
            p.compose('LONGTODO')
            p.send_button()
            p.wait("document.querySelectorAll('#deck .dw-work .dw-sh').length>=4", 25); time.sleep(0.5)
            rows = p.ev("Array.from(document.querySelectorAll('#deck .dw-work .dw-sh')).map(function(n){var r=n.getBoundingClientRect();return [Math.round(r.top),Math.round(r.height)]})")
            high = max(h for _, h in rows)
            apart = [y - x for (x, _), (y, _) in zip(rows, rows[1:]) if 0 < y - x < 60]
            assert high <= 28 and apart and max(apart) <= 30, (high, apart)
            return {'row_heights': sorted(set(h for _, h in rows)), 'apart': sorted(set(apart)), 'shot': p.shot('phone-tool-rows')}

        check('tools', tools)

        def keyboard():
            at_list()
            p.open_thread(a); time.sleep(0.4)
            p.tap_at('#deck .dw-comp textarea', pause=0.3)
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()"); time.sleep(0.3)
            p.ev('(function(){var vv=window.visualViewport;Object.defineProperty(vv,"height",{configurable:true,get:function(){return window.innerHeight-336}});vv.dispatchEvent(new Event("resize"));return 1})()')
            time.sleep(0.6)
            got = p.ev("""(function(){var d=document.getElementById('deck'),c=document.querySelector('#deck .dw-comp').getBoundingClientRect(),s=document.querySelector('#deck .dw-scroll'),h=document.querySelector('#deck .dw-head').getBoundingClientRect();
              return {deck:Math.round(d.getBoundingClientRect().height),inner:window.innerHeight,kb:d.classList.contains('kb'),compBottom:Math.round(c.bottom),headTop:Math.round(h.top),gap:Math.round(%s)}})()""" % wd.FROM_END)
            shot = p.shot('phone-keyboard')
            p.ev('(function(){var vv=window.visualViewport;delete vv.height;vv.dispatchEvent(new Event("resize"));return 1})()'); time.sleep(0.6)
            after = p.ev("(function(){var d=document.getElementById('deck');return {deck:Math.round(d.getBoundingClientRect().height),kb:d.classList.contains('kb')}})()")
            p.ev("(function(){document.activeElement.blur();return 1})()")
            assert got['kb'] and got['deck'] == got['inner'] - 336 and got['compBottom'] <= got['inner'] - 336 and got['headTop'] >= 0 and got['gap'] < 12, got
            assert not after['kb'] and after['deck'] == got['inner'], after
            return {'open': got, 'closed': after, 'shot': shot}

        check('keyboard', keyboard)

        def question():
            at_list(); p.open_thread(a); time.sleep(0.3)
            p.compose('ASK'); p.send_button()
            p.wait("document.querySelector('#deck .dw-gate .dw-opt')", 25)
            time.sleep(0.4)
            opts = p.ev("Array.from(document.querySelectorAll('#deck .dw-gate .dw-opt b')).map(function(n){return n.textContent})")
            hs = heights('#deck .dw-gate .dw-opt') + heights('#deck .dw-gate .dw-gbtn')
            assert opts == ['Red', 'Blue'] and min(hs) >= 44, (opts, hs)
            p.ev("(function(){document.activeElement.blur();return 1})()"); time.sleep(0.3)
            shots = {'card': p.shot('phone-question')}
            p.tap_at('#deck .dw-gate .dw-opt', 1)
            shots['picked'] = p.shot('phone-question-picked')
            p.tap_at('#deck .dw-gate .gf .dw-gbtn:last-child', pause=0.5)
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='You chose Blue'})&&!document.querySelector('#deck .dw-gate')", 25)
            return {'options': opts, 'heights': hs, **shots}

        check('question', question)

        def sidechat():
            # A side chat's card (web-deck-ui.py's stand-in for Claude Code): asked on by touch with
            # the keyboard up, which stays; closed here, its pane in the terminal closes.
            agent = p.agent('side-chats', 'proj-side', source=wu.SIDE_STUB)
            pane = wd.page_id(agent['block'])
            at_list()
            p.wait("document.querySelector(%s)" % json.dumps(p.row(pane)), 20)
            p.open_thread(pane)
            p.compose('/btw why is it so'); p.send_button()
            said = "Array.from(document.querySelectorAll('#deck .dw-side-card .se')).map(function(e){var a=e.querySelector('.sa');return a?a.textContent.split('line')[0]:''}).join('|')"
            p.wait(said + "==='Answer to why is it so'", 20)
            assert p.ev("(function(){var t=document.querySelector('#deck .dw-side-card .sk textarea');return getComputedStyle(t).fontSize})()") == '16px'
            p.tap_at('#deck .dw-side-card .sk textarea', pause=0.3); p.type('and a long one')
            p.ev('(function(){var vv=window.visualViewport;Object.defineProperty(vv,"height",{configurable:true,get:function(){return window.innerHeight-336}});vv.dispatchEvent(new Event("resize"));return 1})()')
            time.sleep(0.6)
            field, comp, send = p.rect('#deck .dw-side-card .sk textarea'), p.rect('#deck .dw-comp'), p.rect('#deck .dw-side-card .sk .dw-send')
            shots = {'typing': p.shot('phone-side-chat-typing')}
            assert field[1] > 60 and field[1] + field[3] <= comp[1] and send[0] + send[2] <= 390 and send[2] >= 32, (field, comp, send)
            p.tap_at('#deck .dw-side-card .sk .dw-send', pause=0.3)
            assert p.ev("document.activeElement===document.querySelector('#deck .dw-side-card .sk textarea')"), 'the keyboard stays'
            p.wait(said + "==='Answer to why is it so|Answer to and a long one'", 20); time.sleep(0.4)
            field, card = p.rect('#deck .dw-side-card .sk textarea'), p.rect('#deck .dw-side-card')
            shots['keyboard'] = p.shot('phone-side-chat-keyboard')
            assert field[1] + field[3] <= p.rect('#deck .dw-comp')[1] and card[1] >= 40, (field, card)
            p.ev('(function(){var vv=window.visualViewport;delete vv.height;vv.dispatchEvent(new Event("resize"));document.activeElement.blur();return 1})()'); time.sleep(0.6)
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.4); shots[scheme] = p.shot(f'phone-side-chat-{scheme}')
            ph.scheme(p, 'light')
            p.tap_at('#deck .dw-side-card .x', pause=0.2)
            assert not p.ev("!!document.querySelector('#deck .dw-side-card')")
            time.sleep(4)
            assert not p.ev("!!document.querySelector('#deck .dw-side-card')") and '✕' not in p.capture(agent['block']), p.capture(agent['block'])
            p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': agent['session']}))
            return shots

        check('sidechat', sidechat)

        def approval():
            at_list(); nav_log(); p.open_thread(a); time.sleep(0.3)
            p.compose('APPROVE'); p.send_button()
            p.wait("document.querySelector('#deck .dw-gate.amber .dw-gbtn')", 25)
            p.ev("(function(){document.activeElement.blur();return 1})()"); time.sleep(0.4)
            buttons = p.ev("Array.from(document.querySelectorAll('#deck .dw-gate.amber .dw-gbtn')).map(function(n){return n.textContent})")
            hs = heights('#deck .dw-gate.amber .dw-gbtn')
            assert buttons and min(hs) >= 44, (buttons, hs)
            shots = {'claude': p.shot('phone-approval')}
            p.tap_at('#deck .dw-gate.amber .dw-gbtn', 0)
            time.sleep(0.6)
            p.ev("window._wbDeck.raw('\\r')")
            # Its screen is drawn anew after an empty line, so the answer is looked for in the conversation.
            p.wait("window._wbDeck.state().turns&&window._wbDeck.state().turns.some(function(t){return /^Approval:/.test(t[1])})", 15)
            # The app-server's approval (deckScreen stood in, as web-deck-ui.py's appserver does).
            at_list(); p.open_thread(b); time.sleep(0.3)
            fake = {'agent': 'codex', 'app_server': {'provider': 'codex', 'thread_id': 't1', 'model': 'gpt-5.5', 'reasoning_effort': 'high', 'phase': 'waiting',
                    'plan': [{'step': 'Read the code', 'status': 'completed'}, {'step': 'Patch the parser', 'status': 'in_progress'}],
                    'pending_requests': [{'id': 7, 'method': 'item/commandExecution/requestApproval', 'kind': 'command', 'message': 'rm -rf build', 'command': 'rm -rf build', 'reason': 'Clean the build folder'}]}}
            p.ev("window._wbDeck.screen(%s)" % json.dumps(fake)); time.sleep(0.4)
            app = p.ev("Array.from(document.querySelectorAll('#deck .dw-gate .dw-gbtn')).map(function(n){return n.textContent})")
            ahs = heights('#deck .dw-gate .dw-gbtn')
            assert app == ['Allow Once', 'Allow for This Session', 'Decline'] and min(ahs) >= 44, (app, ahs)
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.5); shots[f'appserver_{scheme}'] = p.shot(f'phone-appserver-{scheme}')
            ph.scheme(p, 'light')
            p.tap_at('#deck .dw-gate .dw-gbtn', 0, 0.6)
            sent = [x for x in p.ev('window._navLog') if x.get('action') == 'deckAppServer' and x.get('op') == 'respond']
            assert sent and sent[-1].get('decision') == 'accept' and sent[-1].get('request_id') == 7, sent
            p.ev("window._wbDeck.screen(null,true)")
            return {'claude_buttons': buttons, 'app_buttons': app, 'heights': hs + ahs, **shots}

        check('approval', approval)

        def menus():
            at_list(); nav_log()
            shots = {}
            p.long_at(p.row(b))
            labels = p.sheet_labels()
            assert {'Rename Tab…', 'Mute Tab', 'Pin Tab', 'Copy Working Directory', 'Focus in Terminal', 'Close Tab'} <= set(labels), labels
            assert p.st()['screen'] == 'list', 'a long press does not open the row'
            shots['row'] = p.shot('phone-row-menu')
            p.sheet_pick('Pin Tab'); time.sleep(0.4)
            assert p.ev("!!document.querySelector('#deck .dw-pins .dp-row')"), 'pinned section'
            shots['pinned'] = p.shot('phone-list-pinned')
            p.long_at('#deck .dw-pins .dp-row'); p.sheet_pick('Unpin'); time.sleep(0.3)
            assert not p.ev("!!document.querySelector('#deck .dw-pins')")
            # Rename through the system prompt.
            p.ev("(function(){window._promptAnswer='Renamed on the phone';return 1})()")
            p.long_at(p.row(b)); p.sheet_pick('Rename Tab…')
            p.wait("document.querySelector(%s)&&document.querySelector(%s).textContent==='Renamed on the phone'" % (json.dumps(p.row(b) + ' .dp-l1 b'), json.dumps(p.row(b) + ' .dp-l1 b')), 10)
            p.ev("(function(){window._promptAnswer='';return 1})()")
            p.long_at(p.row(b)); p.sheet_pick('Rename Tab…'); time.sleep(0.6)
            # A turn: Copy, Quote, Select Text; Quote puts it in the composer.
            p.open_thread(a); time.sleep(0.4)
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()"); time.sleep(0.3)
            n = p.ev("document.querySelectorAll('#deck .dw-col>.dw-turn.dw-asst').length")
            p.ev("(function(){var t=document.querySelectorAll('#deck .dw-col>.dw-turn.dw-asst')[%d];t.scrollIntoView({block:'center'});return 1})()" % (n - 1)); time.sleep(0.3)
            p.long_at('#deck .dw-col>.dw-turn.dw-asst .dw-md', n - 1)
            turn = p.sheet_labels()
            assert {'Quote', 'Copy', 'Select Text'} <= set(turn), turn
            shots['turn'] = p.shot('phone-turn-menu')
            p.sheet_pick('Quote'); time.sleep(0.4)
            assert p.ev("document.querySelectorAll('#deck .dw-quote').length") == 1
            shots['quote'] = p.shot('phone-quote')
            p.ev("(function(){document.activeElement.blur();return 1})()")
            p.tap_at('#deck .dw-quote button', pause=0.3)
            assert p.ev("document.querySelectorAll('#deck .dw-quote').length") == 0
            p.long_at('#deck .dw-col>.dw-turn.dw-asst .dw-md', n - 1); p.sheet_pick('Select Text'); time.sleep(0.5)
            sel = p.ev("(function(){var t=document.querySelector('#deck .dp-text');return t?[getComputedStyle(t).userSelect||getComputedStyle(t).webkitUserSelect,t.textContent.length]:null})()")
            assert sel and sel[0] == 'text' and sel[1] > 0, sel
            shots['select'] = p.shot('phone-select-text')
            p.tap_at('#deck .dp-sh button', pause=0.5)
            # A link: a tap opens the browser, a long press its sheet.
            p.compose('LINK'); p.send_button()
            p.wait("document.querySelector('#deck .dw-col a[href^=\"https://example.com\"]')", 25)
            p.ev("(function(){document.activeElement.blur();var a=document.querySelector('#deck .dw-col a[href^=\"https://example.com\"]');a.scrollIntoView({block:'center'});return 1})()"); time.sleep(0.4)
            p.tap_at('#deck .dw-col a[href^="https://example.com"]', pause=0.4)
            opened = p.ev('window._opened')
            assert opened and opened[-1].startswith('https://example.com/docs'), opened
            p.long_at('#deck .dw-col a[href^="https://example.com"]')
            link = p.sheet_labels()
            assert link == ['Open in Browser', 'Copy Link'], link
            shots['link'] = p.shot('phone-link-menu')
            p.ev("(function(){document.getElementById('ph-menu').classList.remove('show');return 1})()")
            # The thread's ⋯.
            p.tap_at('#deck .dw-head .dp-ib', pause=0.4)
            thread = p.sheet_labels()
            assert {'Model and Effort', 'Changes and Files', 'Open in Terminal', 'Copy Conversation ID', 'Rename Tab…', 'Pin Tab', 'Close Tab', 'Settings'} <= set(thread), thread
            p.ev("(function(){document.getElementById('ph-menu').classList.remove('show');return 1})()")
            # The list's ⋯.
            at_list(); p.tap_at('#deck .dp-r1 .dp-ib', pause=0.4)
            listm = p.sheet_labels()
            assert {'New Conversation', 'New Session', 'Add Remote Host…', 'Settings'} <= set(listm), listm
            # The list has no current session: no Rename/Close Session naming the first one.
            assert not [l for l in listm if l.startswith(('Rename Session', 'Close Session'))], listm
            shots['list_menu'] = p.shot('phone-list-menu')
            p.ev("(function(){document.getElementById('ph-menu').classList.remove('show');return 1})()")
            return {'row': labels, 'turn': turn, 'link': link, 'thread': thread, 'list': listm, **shots}

        check('menus', menus)

        def openterm():
            """The thread's ⋯ › Open in Terminal: Terminal mode on the thread's tab, its own screen (not
            the tabs, where the mode switch lands); the thread's history entry became the tab's, so one
            back reaches Terminal mode's tabs and the page stays (no second back)."""
            at_list(); p.open_thread(a); time.sleep(0.3)
            p.ev("(function(){window.__alive=1;return 1})()")
            try:
                p.tap_at('#deck .dw-head .dp-ib', pause=0.4)
                p.sheet_pick('Open in Terminal')
                p.wait("!window._wbDeck.state().on&&!document.body.classList.contains('ph-list')", 10); time.sleep(0.6)
                got = p.ev("(function(){var e=document.elementFromPoint(195,420);return {pane:location.pathname.split('/').pop(),state:history.state&&history.state.fugueTerm,"
                           "hit:e&&(e.closest('#deck')?'deck':e.closest('#pane-stage')?'tab':e.closest('#nav-sheet-inner')?'list':e.tagName),deckDisplay:getComputedStyle(document.getElementById('deck')).display}})()")
                assert got['pane'] == a and got['state'] == 'tab' and got['hit'] == 'tab' and got['deckDisplay'] == 'none', got
                shots = {'tab': p.shot('phone-open-in-terminal')}
                # One back: the entry under the thread's (Agents mode's list) shows Terminal mode's tabs.
                p.ev("(function(){history.back();return 1})()")
                p.wait("document.body.classList.contains('ph-list')", 10); time.sleep(0.8)
                back = p.ev("(function(){var e=document.elementFromPoint(195,420);return {alive:!!window.__alive,tab:!!(history.state&&history.state.fugueTerm==='tab'),list:document.body.classList.contains('ph-list'),"
                            "hit:e&&(e.closest('#nav-sheet-inner')?'list':e.tagName),deck:window._wbDeck.state().on}})()")
                assert back == {'alive': True, 'tab': False, 'list': True, 'hit': 'list', 'deck': False}, back
                shots['back'] = p.shot('phone-open-in-terminal-back')
            finally:
                # Agents mode again from the tabs' switch, for the checks after this one.
                if not p.ev("document.body.classList.contains('ph-list')"): p.ev("(function(){window._wbTermScreen('list',{still:true});return 1})()")
                p.tap_at('#nav-ltop .mode-seg button[data-mode="deck"]', pause=0.3)
                p.wait("window._wbDeck.state().on&&window._wbDeck.state().screen==='list'", 15); time.sleep(0.5)
            return {'tab': got, 'back': back, **shots}

        check('openterm', openterm)

        def model():
            at_list(); p.open_thread(a); time.sleep(0.3)
            p.ev("localStorage.removeItem('fugue.deck.favoriteModels.v1')")
            p.tap_at('#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)', pause=0.6)
            p.wait("document.querySelector('#deck .dp-sheet .dw-mp .dw-mrow')", 15)
            rail = p.ev("document.querySelectorAll('#deck .dp-sheet .dw-mp .rail button').length")
            assert rail >= 3, rail
            shots = {'sheet': p.shot('phone-model')}
            p.tap_at('#deck .dp-sheet .dw-mp .ml .dw-mrow .st', pause=0.3)
            favs = p.ev("JSON.parse(localStorage.getItem('fugue.deck.favoriteModels.v1')||'[]')")
            assert len(favs) == 1, favs
            p.tap_at('#deck .dp-sheet .dw-mp .rail .fav', pause=0.3)
            fav_rows = p.ev("Array.from(document.querySelectorAll('#deck .dp-sheet .dw-mp .ml .dw-mrow .n')).map(function(n){return n.textContent})")
            assert len(fav_rows) == 1, fav_rows
            shots['favourites'] = p.shot('phone-model-favourites')
            # Codex's first model: a handoff staged (the conversation goes on with Codex on send).
            i = p.ev("Array.from(document.querySelectorAll('#deck .dp-sheet .dw-mp .rail button')).findIndex(function(b){return b.title==='Codex'})")
            assert i > 0, 'no Codex in the rail'
            p.tap_at('#deck .dp-sheet .dw-mp .rail button', i, 0.4)
            p.tap_at('#deck .dp-sheet .dw-mp .ml .dw-mrow .n', 0, 0.4)
            p.ev("(function(){var r=document.querySelector('#deck .dp-sheet .dw-mp .ef .dw-mrow');if(r)r.click();return 1})()"); time.sleep(0.5)
            handoff = p.ev("!!document.querySelector('#deck .dw-ctl.handoff')&&!!document.querySelector('#deck .dw-handoff')")
            gone = p.ev("!document.querySelector('#deck .dp-sheet')")
            if not gone: p.ev("(function(){document.querySelector('#deck .dp-sh button:last-child').click();return 1})()"); time.sleep(0.4)
            assert handoff, 'handoff staged'
            shots['handoff'] = p.shot('phone-handoff')
            p.tap_at('#deck .dw-handoff button', pause=0.3)
            assert not p.ev("!!document.querySelector('#deck .dw-handoff.dw-handoff .cap')")
            p.ev("localStorage.removeItem('fugue.deck.favoriteModels.v1')")
            return {'rail': rail, 'favourites': fav_rows, **shots}

        check('model', model)

        def picker():
            at_list(); nav_log()
            wd.codex_catalog_stub(p)
            stub_py = p.state_dir / 'codex-picker-stub.py'; stub_py.write_text(wd.CODEX_STUB)
            made_ = json.loads(p.cli('api', 'call', 'session.create', json.dumps(
                {'label': 'codex-picker', 'cwd': str(p.state_dir), 'command': ['/usr/bin/python3', '-I', '-u', str(stub_py)]})))
            pane = wd.page_id(made_['windows'][0]['blocks'][0]['block_id'])
            hosted = {'agent': 'codex', 'running': {'model': 'gpt-x1', 'effort': 'medium'},
                      'app_server': {'provider': 'codex', 'thread_id': 't-picker', 'model': 'gpt-x1', 'reasoning_effort': 'medium', 'phase': 'idle', 'service_tier': 'default'}}
            st_ = lambda: p.ev(wd.PICKER_STATE_JS)
            sheet = lambda: [round(v) for v in p.rect('#deck .dp-sheet')]
            def row_at(name):
                i = p.ev("Array.from(document.querySelectorAll('#deck .dp-sheet .mr .dw-mrow[data-k]')).findIndex(function(n){return n.querySelector('.n').textContent===%s})" % json.dumps(name))
                assert i is not None and i >= 0, name
                return i
            try:
                p.wait("document.querySelector(%s)" % json.dumps(p.row(pane)), 20)
                p.open_thread(pane)
                p.ev("window._wbDeck.screen(%s)" % json.dumps(hosted)); time.sleep(0.3)
                p.tap_at('#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)', pause=0.6)
                p.wait("document.querySelector('#deck .dp-sheet .dw-mp')", 10)
                p.tap_at('#deck .dp-sheet .ms .rf', pause=0.3)
                p.wait("!document.querySelector('#deck .dp-sheet .ms .rf.busy')&&Array.from(document.querySelectorAll('#deck .dp-sheet .mr .n')).some(function(n){return n.textContent==='GPT-X1'})", 60)
                time.sleep(0.5)
                # The list of this conversation's own provider, not the host's.
                asked = p.ev("window._navLog.filter(function(r){return r.action==='deckCatalog'}).map(function(r){return r.pane||''})")
                assert asked and asked[-1] == pane, asked
                box0, s0 = sheet(), st_()
                assert [r[0] for r in s0['rows']] == [f'GPT-X{i}' for i in range(1, 9)] and s0['more'], s0['rows']
                assert all(r[2] == '' for r in s0['rows']), 'no ⌘ badges on a phone'
                assert 'Plan' not in s0['text'], s0['text']
                assert s0['speedShown'] and [x[0] for x in s0['speeds']] == ['default', 'priority'], s0['speeds']
                shots = {'open': p.shot('phone-picker-open')}
                p.ev("(function(){document.querySelector('#deck .dp-sheet .mr .dw-mrow.more').scrollIntoView({block:'nearest'});return 1})()"); time.sleep(0.3)
                p.tap_at('#deck .dp-sheet .mr .dw-mrow.more', pause=0.4)
                s1 = st_()
                assert len(s1['rows']) == 12 and sheet() == box0, (box0, sheet(), s1['rows'])
                p.ev("(function(){var m=document.querySelector('#deck .dp-sheet .mr');m.scrollTop=m.scrollHeight;return 1})()"); time.sleep(0.3)
                top = st_()['scroll']
                assert top > 0, top
                p.tap_at('#deck .dp-sheet .mr .dw-mrow[data-k]', row_at('GPT-X11'), 0.5)
                s2 = st_()
                assert s2 and sheet() == box0 and s2['scroll'] == top and [r[0] for r in s2['rows'] if r[1]] == ['GPT-X11'], ('the sheet moved, closed or scrolled', box0, sheet(), top, s2)
                assert not s2['speedShown'] and s2['bar'] == s0['bar'], s2
                p.tap_at('#deck .dp-sheet .er .dw-mrow[data-effort="high"]', pause=0.5)
                s3 = st_()
                assert sheet() == box0 and s3['scroll'] == top and ['high', True] in s3['efforts'], s3
                p.ev("(function(){document.querySelector('#deck .dp-sheet .mr').scrollTop=0;return 1})()"); time.sleep(0.3)
                p.tap_at('#deck .dp-sheet .mr .dw-mrow[data-k]', row_at('GPT-X3'), 0.5)
                p.tap_at('#deck .dp-sheet .spd button[data-speed="priority"]', pause=0.5)
                s4 = st_()
                assert sheet() == box0 and [r[0] for r in s4['rows'] if r[1]] == ['GPT-X3'] and [x[0] for x in s4['speeds'] if x[2]] == ['priority'], s4
                shots['fast'] = p.shot('phone-picker-fast')
                # Done closes it; the chip says Fast.
                p.tap_at('#deck .dp-sh button', pause=0.6)
                assert not p.ev("!!document.querySelector('#deck .dw-mp')")
                assert '⚡' in p.st()['model'], p.st()['model']
                p.wait("!window._wbDeck.switching()", 40)
                p.compose('phone fast'); p.send_button(); time.sleep(0.6)
                sent = [[x.get('text'), x.get('speed')] for x in p.ev('window._navLog') if x.get('action') == 'deckAppServer' and x.get('op') == 'prompt']
                assert sent and sent[-1] == ['phone fast', 'priority'], sent
                return {'sheet': box0, 'scroll': top, 'sent': sent[-1], **shots}
            finally:
                p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');if(t)t.value='';window._wbDeck.screen(null,true);return 1})()")
                p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made_['session_id']}))

        check('picker', picker)

        def attach():
            at_list(); nav_log(); p.open_thread(a); time.sleep(0.3)
            p.tap_at('#deck .dw-ctl.plus', pause=0.4)
            labels = p.sheet_labels()
            assert labels[:4] == ['Photo Library', 'Take Photo', 'Choose Files', 'Reference a File or Folder…'], labels
            p.sheet_pick('Take Photo')
            cam = p.ev("(function(){var i=Array.from(document.querySelectorAll('body>input[type=file]')).pop();return i?[i.accept,i.getAttribute('capture'),i.multiple]:null})()")
            assert cam == ['image/*', 'environment', False], cam
            p.ev("(function(){Array.from(document.querySelectorAll('body>input[type=file]')).forEach(function(i){i.remove()});return 1})()")
            p.tap_at('#deck .dw-ctl.plus', pause=0.4); p.sheet_pick('Photo Library')
            got = p.ev("""(function(){var i=Array.from(document.querySelectorAll('body>input[type=file]')).pop();if(!i)return null;var b=atob(%s),u=new Uint8Array(b.length);for(var k=0;k<b.length;k++)u[k]=b.charCodeAt(k);
              var dt=new DataTransfer();dt.items.add(new File([u],'phone.png',{type:'image/png'}));i.files=dt.files;i.dispatchEvent(new Event('change'));return [i.accept,i.multiple]})()""" % json.dumps(__import__('base64').b64encode(PNG).decode()))
            assert got == ['image/*', True], got
            p.wait("document.querySelector('#deck .dw-chip.img')", 10)
            time.sleep(1.0)
            shots = {'chip': p.shot('phone-attach')}
            uploads = [x.get('action') for x in p.ev('window._navLog') if x.get('action') == 'deckUpload']
            p.ev("(function(){var b=document.querySelector('#deck .dw-chip.img .rm');b.click();return 1})()"); time.sleep(0.3)
            assert not p.ev("!!document.querySelector('#deck .dw-chip')")
            return {'sheet': labels, 'camera_input': cam, 'uploads': len(uploads), **shots}

        check('attach', attach)

        def paste_image():
            """An image pasted into the composer (a ClipboardEvent with a PNG file, as iOS Safari
            and desktop browsers send one) and sent shows in the user's turn at once, while the
            prompt waits for the agent, after the agent has logged it and the transcript is read
            again, and after the page is loaded again."""
            def turn_images():
                # The last user turns (this prompt's: a real agent logs it as one turn; the stub
                # reads it line by line, the `@path` line and the question as two), their bubbles'
                # text and their images, shown (decoded) or not.
                return p.ev("(function(){var ts=Array.from(document.querySelectorAll('#deck .dw-col .dw-turn.dw-user')).slice(-3);if(!ts.length)return null;"
                            "return {text:ts.map(function(t){return (t.querySelector('.dw-bubble')||{}).textContent||''}).join('\\n'),"
                            "imgs:[].concat.apply([],ts.map(function(t){return Array.from(t.querySelectorAll('.dw-istrip img')).map(function(i){return [i.complete&&i.naturalWidth>0,i.naturalWidth]})}))}})()")
            at_list(); nav_log(); p.open_thread(a); time.sleep(0.3)
            p.ev("""(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();var b=atob(%s),u=new Uint8Array(b.length);for(var k=0;k<b.length;k++)u[k]=b.charCodeAt(k);
              var dt=new DataTransfer();dt.items.add(new File([u],'image.png',{type:'image/png'}));t.dispatchEvent(new ClipboardEvent('paste',{clipboardData:dt,bubbles:true,cancelable:true}));return 1})()"""
                 % json.dumps(__import__('base64').b64encode(picture_png()).decode()))
            # Uploaded: the chip at full opacity (a busy one is dimmed).
            p.wait("document.querySelector('#deck .dw-chip.img')&&!document.querySelector('#deck .dw-chip.img').style.opacity", 10)
            time.sleep(0.3)
            up = [x for x in p.ev('window._navLog') if x.get('action') == 'deckUpload']
            assert up, 'the pasted image was not uploaded'
            p.compose('What is in this picture?')
            p.send_button()
            time.sleep(0.6)
            pending = turn_images()
            shots = {'pending_shot': p.shot('phone-paste-pending')}
            # The agent logs the prompt; the transcript is read again and drawn from it.
            p.wait("window._wbDeck.state().turns.some(function(t){return /What is in this picture\\?\\*\\*$/.test(t[1]||'')})", 25)
            time.sleep(1.5)
            logged = turn_images()
            shots['logged_shot'] = p.shot('phone-paste-logged')
            # A page loaded again draws it from the transcript alone.
            p.deck_on(); p.open_thread(a); time.sleep(1.5)
            reloaded = turn_images()
            shots['reloaded_shot'] = p.shot('phone-paste-reloaded')
            got = {'pending': pending, 'logged': logged, 'reloaded': reloaded}
            for k, v in got.items():
                # The question in a bubble, the picture under it (decoded, 240 px wide), no temporary path.
                assert v and 'What is in this picture?' in v['text'] and 'FugueWeb-pasted' not in v['text'], (k, got)
                assert any(i[0] and i[1] == 240 for i in v['imgs']), (k, got)
            return {**got, **shots}

        check('pasteimg', paste_image)

        def draft():
            at_list(); nav_log()
            p.tap_at('#deck .dp-fab', pause=0.6)
            s = p.st()
            assert s['draft'] and s['screen'] == 'thread', s
            rows = p.ev("Array.from(document.querySelectorAll('#deck .dp-fr .l')).map(function(n){return n.textContent})")
            assert rows == ['Session', 'Folder', 'Agent'], rows
            shots = {'form': p.shot('phone-new')}
            p.tap_at('#deck .dp-fr', 1); p.sheet_pick('Enter a Path…'); time.sleep(0.4)
            p.wait("document.querySelector('#deck .dw-sheet-scrim .dw-sheet input')", 5)
            shots['path'] = p.shot('phone-new-path')
            p.ev("(function(){var i=document.querySelector('#deck .dw-sheet-scrim .dw-sheet input');i.value=%s;i.dispatchEvent(new Event('input'));return 1})()" % json.dumps(str(p.state_dir / 'proj-c')))
            p.tap_at('#deck .dw-sheet-scrim .sb .dw-gbtn:last-child', pause=0.6)
            folder = p.ev("document.querySelectorAll('#deck .dp-fr .v span')[1].textContent")
            assert folder.endswith('proj-c'), folder
            # Codex as the agent, then back to Claude Code (the stub the server launches).
            p.tap_at('#deck .dp-fr', 2, 0.6)
            p.wait("document.querySelector('#deck .dp-sheet .dw-mp .dw-mrow')", 10)
            p.ev("(function(){var r=Array.from(document.querySelectorAll('#deck .dp-sheet .dw-mp .rail button')).filter(function(b){return b.title==='Claude Code'})[0];r.click();return 1})()"); time.sleep(0.3)
            p.tap_at('#deck .dp-sheet .dw-mp .ml .dw-mrow .n', 0, 0.5)
            if p.ev("!!document.querySelector('#deck .dp-sheet')"): p.ev("(function(){document.querySelector('#deck .dp-sh button:last-child').click();return 1})()"); time.sleep(0.4)
            agent = p.ev("document.querySelectorAll('#deck .dp-fr .v span')[2].textContent")
            assert agent.startswith('Claude Code'), agent
            wu.watch_launch(p, 'Start from the phone')
            p.compose('Start from the phone'); p.send_button(); shots['sent'] = p.shot('phone-new-sent')
            p.wait("!window._wbDeck.state().draft&&window._wbDeck.state().screen==='thread'&&window._wbDeck.state().turns&&window._wbDeck.state().turns.some(function(t){return t[1]==='Done: **Start from the phone**'})", 40)
            frames = wu.launched_frames(p, 'Start from the phone')
            launch = [x for x in p.ev('window._navLog') if x.get('action') == 'deckLaunch'][-1]
            assert launch['cwd'].endswith('proj-c') and launch['prompt'] == 'Start from the phone' and launch['agent'] == 'claude', launch
            p.ev("(function(){document.activeElement.blur();return 1})()"); time.sleep(0.3)
            shots['launched'] = p.shot('phone-new-launched')
            pane = p.st()['pane']
            # Closed from its ⋯: back at the list, the row gone.
            p.tap_at('#deck .dw-head .dp-ib', pause=0.4); p.sheet_pick('Close Tab')
            p.wait("window._wbDeck.state().screen==='list'&&!window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 15)
            # A draft closed from its ⋯.
            p.tap_at('#deck .dp-fab', pause=0.5); p.tap_at('#deck .dw-head .dp-ib', pause=0.4); p.sheet_pick('Close Tab'); time.sleep(0.4)
            assert p.st()['screen'] == 'list' and not p.st()['draft'], p.st()
            return {'rows': rows, 'launch': launch, 'frames': frames, **shots}

        check('draft', draft)

        def inspector():
            at_list(); p.open_thread(a); time.sleep(0.3)
            p.tap_at('#deck .dw-head .dp-ib', pause=0.4); p.sheet_pick('Changes and Files')
            p.wait("document.querySelector('#deck .dw-insp:not([hidden]) .dw-fhead')", 15)
            box = p.rect('#deck .dw-insp')
            assert box[2] >= 389 and box[3] >= 840, box
            files = p.ev("Array.from(document.querySelectorAll('#deck .dw-insp .dw-fhead .fn')).map(function(n){return n.textContent})")
            assert 'Package.swift' in files, files
            shots = {'changes': p.shot('phone-changes')}
            i = files.index('Package.swift')
            p.tap_at('#deck .dw-insp .dw-fhead', i, 0.5)
            lines = p.ev("Array.from(document.querySelectorAll('#deck .dw-insp .dw-diff div.a')).map(function(n){return n.textContent})")
            assert any('let more = true' in x for x in lines), lines
            for scheme in ('light', 'dark'):
                ph.scheme(p, scheme); time.sleep(0.5); shots[f'diff_{scheme}'] = p.shot(f'phone-diff-{scheme}')
            ph.scheme(p, 'light')
            p.tap_at('#deck .dw-insp .dw-seg button', 1, 0.8)
            p.wait("document.querySelector('#deck .dw-insp .dw-ent')", 10)
            ents = p.ev("Array.from(document.querySelectorAll('#deck .dw-insp .dw-ent span')).map(function(n){return n.textContent})")
            assert 'Package.swift' in ents, ents
            j = ents.index('Package.swift')
            p.tap_at('#deck .dw-insp .dw-ent', j, 0.8)
            p.wait("document.querySelector('#deck .dw-insp .dw-pv pre')&&document.querySelector('#deck .dw-insp .dw-pv pre').textContent.indexOf('let more')>=0", 10)
            shots['preview'] = p.shot('phone-file-preview')
            p.tap_at('#deck .dp-ihead button', pause=0.5)
            assert not p.st()['inspector']
            return {'files': files, 'entries': ents, **shots}

        check('inspector', inspector)

        def held_folder():
            # The page's own requests answered as the server answers for such a folder ('held'), or not at all.
            hold = p.do(cmd='init', source="""(function(){
              var f=window.fetch;window._hold={deckGit:'held',deckFiles:'held',deckFile:'held',deckPreview:'held',deckInfo:'silent'};window._asked=[];
              window.fetch=function(u,o){
                var j=null;try{j=JSON.parse(o.body)}catch(e){}var a=j&&j.action,h=a&&window._hold[a];if(a)window._asked.push(a);
                if(h==='held')return Promise.resolve(new Response('{"ok":false,"error":"held"}',{status:409,headers:{'Content-Type':'application/json'}}));
                if(h==='silent')return new Promise(function(y,n){o.signal.addEventListener('abort',function(){n(new DOMException('aborted','AbortError'))})});
                return f.apply(this,arguments)}})()""")
            said = "(function(){var e=document.querySelector('#deck .dw-insp .dw-iempty.big');return e&&e.querySelector('button')?e.querySelector('span').textContent:''})()"
            asked = lambda action: p.ev("window._asked.filter(function(a){return a===%s}).length" % json.dumps(action))
            hold_now = lambda **how: p.ev('(function(){window._hold=%s;return 1})()' % json.dumps(how))
            again = lambda: p.tap_at('#deck .dw-insp .dw-iempty .dw-gbtn', pause=0.3)
            try:
                p.open(main_agent['block']); p.deck_on(); p.open_thread(a); time.sleep(0.3)
                p.tap_at('#deck .dw-head .dp-ib', pause=0.4); p.sheet_pick('Changes and Files')
                p.wait(said, 10); out = {'changes': p.ev(said), 'shot': p.shot('phone-held-folder')}
                assert 'The folder does not answer' in out['changes'], out
                p.tap_at('#deck .dw-insp .dw-seg button', 1, 0.5); p.wait(said, 10); out['files'] = p.ev(said)
                assert 'The folder does not answer' in out['files'], out
                time.sleep(6); out['info_asked'] = asked('deckInfo')
                assert out['info_asked'] == 1, out
                # Allowed: Try Again reads it.
                hold_now(deckFile='held'); again(); p.wait("document.querySelector('#deck .dw-insp .dw-ent')", 10)
                ents = p.ev("Array.from(document.querySelectorAll('#deck .dw-insp .dw-ent span')).map(function(n){return n.textContent})")
                p.tap_at('#deck .dw-insp .dw-ent', ents.index('Package.swift'), 0.5); p.wait(said, 10); out['preview'] = p.ev(said)
                assert 'The folder does not answer' in out['preview'], out
                # Allowed while the page was away: read again by itself when it returns.
                hold_now(); p.ev("(function(){window.dispatchEvent(new Event('online'));return 1})()")
                p.wait("(document.querySelector('#deck .dw-insp .dw-pv pre')||{textContent:''}).textContent.indexOf('let more')>=0", 10)
                # A read lost on its way: given up 4 s after the page is back, then asked again.
                hold_now(deckGit='silent'); p.tap_at('#deck .dw-insp .dw-seg button', 0, 0.3)
                p.ev("(function(){document.querySelector('#deck .dw-insp .dw-itools button:last-child').click();return 1})()"); time.sleep(1)
                before = asked('deckGit'); hold_now(); started = time.monotonic()
                p.ev("(function(){window.dispatchEvent(new Event('online'));return 1})()")
                p.wait("document.querySelector('#deck .dw-insp .dw-fhead')", 10)
                out['back_after_s'] = round(time.monotonic() - started, 1); out['asked_again'] = asked('deckGit') - before
                assert out['asked_again'] == 1, out
                p.tap_at('#deck .dp-ihead button', pause=0.5)
                return out
            finally:
                p.do(cmd='uninit', id=hold); p.open(main_agent['block']); p.deck_on()

        check('heldfolder', held_folder)

        def viewer():
            at_list(); p.open_thread(a); time.sleep(0.3)
            n = p.ev("document.querySelectorAll('#deck .dw-col .dw-img').length")
            assert n, 'no image in the conversation'
            # The jump goes to turns never laid out: they take their real heights as they come near
            # and move the picture off again (a finger comes to them step by step). Until it rests.
            for _ in range(8):
                p.ev("(function(){document.querySelector('#deck .dw-col .dw-img').scrollIntoView({block:'center'});return 1})()"); time.sleep(0.4)
                if abs(p.rect('#deck .dw-col .dw-img')[1] - 400) < 200: break
            p.tap_at('#deck .dw-col .dw-img', pause=0.5)
            p.wait("document.getElementById('dw-viewer')", 5)
            # A pinch, as touch events (two fingers apart).
            z = p.ev("""(function(){var v=document.getElementById('dw-viewer');function T(id,x,y){return new Touch({identifier:id,target:v,clientX:x,clientY:y});}
              function ev(type,list){v.dispatchEvent(new TouchEvent(type,{touches:list,targetTouches:list,changedTouches:list,bubbles:true,cancelable:true}));}
              ev('touchstart',[T(1,180,420),T(2,210,420)]);for(var k=1;k<=10;k++)ev('touchmove',[T(1,180-k*8,420),T(2,210+k*8,420)]);ev('touchend',[]);
              return document.querySelector('#dw-viewer img').style.transform})()""")
            assert 'scale(' in z, z
            shot = p.shot('phone-viewer-zoomed')
            p.ev("(function(){var v=document.getElementById('dw-viewer');if(v)v.remove();return 1})()")
            return {'transform': z, 'shot': shot}

        check('viewer', viewer)

        def landscape():
            shots = {}
            try:
                p.phone(844, 390); time.sleep(0.5)
                at_list()
                shots['list'] = p.shot('phone-landscape-list')
                p.open_thread(a); time.sleep(0.5)
                comp = p.rect('#deck .dw-comp')
                assert comp and comp[1] + comp[3] <= 390, comp
                shots['thread'] = p.shot('phone-landscape-thread')
            finally:
                p.phone()
            return shots

        check('landscape', landscape)

        def desktop():
            at_list(); p.open_thread(a); time.sleep(0.3)
            p.do(cmd='desktop', width=1280, height=800, scale=2, ua=wd.UA)
            p.wait("window._wbDeck.state().on&&!window._wbDeck.state().phone&&window._wbDeck.state().pane===%s" % json.dumps(a), 10)
            time.sleep(0.6)
            got = p.ev("(function(){var d=document.getElementById('deck');return {phone:d.classList.contains('phone'),side:getComputedStyle(document.querySelector('#deck .dw-side')).display,head:document.querySelector('#deck .dw-head').textContent.slice(0,40),sel:(document.querySelector('#deck .dw-row.sel')||{}).getAttribute&&document.querySelector('#deck .dw-row.sel').getAttribute('data-pane')}})()")
            assert not got['phone'] and got['side'] != 'none' and got['sel'] == a, got
            shot = p.shot('phone-grown-desktop')
            p.phone()
            p.wait("window._wbDeck.state().phone&&window._wbDeck.state().screen==='thread'&&window._wbDeck.state().pane===%s" % json.dumps(a), 10)
            back = p.shot('phone-back-from-desktop')
            return {'desktop': got, 'shot': shot, 'back': back}

        check('desktop', desktop)

        def overlap():
            """Long to-dos wrap without running into each other (the list scrolls instead), and the
            working strip pinned to the bottom of a thread scrolled up hides what is under it and
            leaves no gap below itself."""
            at_list(); nav_log()
            p.open_thread(a); time.sleep(0.6)
            submit(main_agent['block'], 'LONGTODO')
            p.wait("document.querySelector('#deck .dw-col>.dw-end')&&document.querySelector('#deck .dw-col>.dw-end').offsetHeight>0", 20)
            p.wait("window._wbDeck.state().turns.some(function(t){return /Todo/.test(t[1]||'')})||window._wbDeck.state().raw>0", 15)
            # The server keeps no activity to-dos for the stub (web-deck-ui.py's cards check says the
            # same), so the card's list is the stub's, stood in through deckScreen's answer.
            texts = [
                ('建立 V18 Pages 全站点首屏加载耗时基线（26 个常用浅/深色页面、47 个全量页面、Firefox 1496、Safari 1200、CI run）并确认最快构建机器', 'completed'),
                ('在 src/render/list_view.py 实现 100% WebKit 13 项兼容性清单合规的 V19 Viewport-Guided 14×14 Virtual 2D 列表渲染层并升级 <10ms 滚动帧的增量重排算法', 'completed'),
                ('基于线上访问集（已剔除 15,143 条重复记录）与低端机型长时间压测 V19 Pages-Virtual2D（8 轮 + 弱网/横竖屏切换），持续迭代直至 2D 列表首屏压进 1 秒以内', 'in_progress'),
                ('优化列表页滚动位置滞后（消除 settings_page 等常用页面 +6~7ms 重排滞后，同时严守 p95 <= 1.80s）并双端同步 Python/JS 与 js_browser Replay 校验', 'pending'),
                ('全量验收与交付：6 语言 82 页面 8/8 门禁 + 47 页面/26 常用页面 + Firefox/Safari/EDGE + 6 主题对比度 + WebKit 13 项目校验 + 218 ScreenShots 快照与 DEMO 文档包更新', 'pending')]
            items = [{'text': t, 'active_text': t, 'status': st, 'since_ms': 0} for t, st in texts]
            def stand_in():
                scr = p.ev("window._wbDeck.screen()") or {}
                scr['todos'] = {'turn': 9, 'list': {'items': items, 'done': 2, 'total': 5, 'current': texts[2][0], 'updated_ms': 0, 'source': 'claude', 'turn': 9, 'rev': 1}}
                p.ev("window._wbDeck.screen(%s)" % json.dumps(scr))
            stand_in()
            p.wait("!!document.querySelector('#deck .dw-todo-card .th')", 5)
            if not p.ev("document.querySelectorAll('#deck .dw-todo-card .it').length"):
                p.tap_at('#deck .dw-todo-card .th', pause=0.4)
            p.wait("document.querySelectorAll('#deck .dw-todo-card .it').length===5", 5)
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;s.scrollTop-=260;s.dispatchEvent(new Event('scroll'));return 1})()"); time.sleep(0.5)
            if p.ev("document.querySelectorAll('#deck .dw-todo-card .it').length") != 5:
                stand_in(); p.wait("document.querySelectorAll('#deck .dw-todo-card .it').length===5", 5)
            m = p.ev("""(function(){
              var its=Array.from(document.querySelectorAll('#deck .dw-todo-card .it')),r=its.map(function(n){return n.getBoundingClientRect()});
              var spill=its.map(function(n){return n.scrollHeight-n.clientHeight}),cross=[];
              for(var i=0;i+1<r.length;i++)cross.push(Math.round((r[i].bottom-r[i+1].top)*10)/10);
              var s=document.querySelector('#deck .dw-scroll'),e=document.querySelector('#deck .dw-col>.dw-end'),sr=s.getBoundingClientRect(),er=e.getBoundingClientRect();
              var cs=getComputedStyle(e),strip=e.firstElementChild.getBoundingClientRect();
              return {spill:spill,cross:cross,gapBelowEnd:Math.round((sr.bottom-er.bottom)*10)/10,endBg:cs.backgroundColor,endBgImage:cs.backgroundImage,
                      stripTopInEnd:Math.round(strip.top-er.top),endH:Math.round(er.height),scrolledUp:Math.round(GAP)};})()""".replace('GAP', wd.FROM_END))
            shot = p.shot('phone-overlap')
            assert max(m['spill']) <= 1 and max(m['cross']) <= 0.5, f'to-dos run into each other: {m}'
            assert m['scrolledUp'] > 100, m
            assert abs(m['gapBelowEnd']) <= 1, f'a gap under the working strip: {m}'
            assert m['endBgImage'] == 'none' and m['endBg'] not in ('rgba(0, 0, 0, 0)', 'transparent'), f'the working strip lets the rows under it show: {m}'
            p.wait("!document.querySelector('#deck .dw-col>.dw-end')||document.querySelector('#deck .dw-col>.dw-end').offsetHeight===0", 40)
            return {**m, 'shot': shot}

        check('overlap', overlap)

        def perf():
            at_list()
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
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20)
            opens = []
            for _ in range(3):
                at_list()
                p.ev("(function(){var r=document.querySelector(%s);r.scrollIntoView({block:'center'});return 1})()" % json.dumps(p.row(pane))); time.sleep(0.3)
                ms = p.ev("""(function(){var r=document.querySelector(%s),t0=performance.now();r.click();
                  return new Promise(function(res){(function w(){var s=window._wbDeck.state();if(s.screen==='thread'&&s.pane===%s&&s.raw>=20)requestAnimationFrame(function(){res(performance.now()-t0)});else setTimeout(w,5);})();});})()""" % (json.dumps(p.row(pane)), json.dumps(pane)))
                opens.append(round(ms))
                time.sleep(0.6)
            time.sleep(0.5)
            # Touch swipes over the conversation while the page counts its frames.
            p.ev("""(function(){window._gaps=[];var last=performance.now();window._frames=true;(function f(){var n=performance.now();window._gaps.push(n-last);last=n;if(window._frames)requestAnimationFrame(f);})();return 1})()""")
            for k in range(6):
                if k % 2 == 0: p.do(cmd='swipe', x1=200, y1=300, x2=200, y2=700, ms=250, steps=12)
                else: p.do(cmd='swipe', x1=200, y1=700, x2=200, y2=250, ms=250, steps=12)
            frames = p.ev("""(function(){window._frames=false;var g=window._gaps.slice(2).sort(function(a,b){return a-b});return {n:g.length,median:Math.round(g[Math.floor(g.length/2)]*10)/10,p95:Math.round(g[Math.floor(g.length*.95)]*10)/10,worst:Math.round(g[g.length-1]*10)/10}})()""")
            moved = p.ev(wu.GAP_JS)
            # The list's redraw (renderSide, nothing cached) and the composer's typing echo.
            at_list()
            side = p.ev("""(function(){var out=[];for(var i=0;i<10;i++){var t0=performance.now();window._wbDeck._redrawList&&window._wbDeck._redrawList();out.push(performance.now()-t0);}out.sort(function(a,b){return a-b});return Math.round(out[5]*100)/100})()""")
            p.open_thread(pane); time.sleep(0.3)
            echo = p.ev("""(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();t.value='';var out=[];
              return new Promise(function(res){var i=0;function one(){var s=performance.now();t.value+='x';t.dispatchEvent(new Event('input',{bubbles:true}));
              requestAnimationFrame(function(){out.push(performance.now()-s);if(++i<30)setTimeout(one,16);else{t.value='';t.dispatchEvent(new Event('input',{bubbles:true}));out.sort(function(a,b){return a-b});res({median:Math.round(out[15]*10)/10,worst:Math.round(out[29]*10)/10});}});}one();});})()""")
            p.ev("(function(){document.activeElement.blur();return 1})()")
            opens.sort()
            assert frames['median'] < 25, frames
            return {'open_ms': opens, 'open_median_ms': opens[1], 'scroll_frames_ms': frames, 'scrolled_to': moved, 'list_redraw_ms': side, 'echo_ms': echo}

        check('perf', perf)

        def back_lock():
            """Back from a long conversation to the list (user report 2026-12-19: the list took no
            input for 2-3 s after the slide, then flashed). Hiding the conversation's screen at the
            end of the slide changed `visibility`, an inherited property, on every node of the
            transcript; WebKit restyles them all (about 140 ms for 54,000 nodes in the iOS
            Simulator, seconds on a phone), Blink takes a shortcut, so this checks the cause: no
            node of the transcript changes visibility, while the header and the composer still go
            hidden. Then a row tapped right after the slide opens its thread at once, and the list
            is not drawn again after the slide."""
            at_list()
            agent = p.agent('back-check', 'proj-back', prompts=False)
            recs, parent = [], None
            code = '\n'.join(f'    let value{j} = compute({j}) // a long line of code that wraps on a phone' for j in range(60))
            for i in range(80):
                tid = f'toolu_back_{i}'
                for kind, content in (('user', f'Step {i}: fix the build and explain it.'),
                                      ('assistant', [{'type': 'tool_use', 'id': tid, 'name': 'Bash', 'input': {'command': f'swift build --target T{i}', 'description': 'Build'}}]),
                                      ('user', [{'type': 'tool_result', 'tool_use_id': tid, 'content': (f'compile line {i} ' + 'y' * 60 + '\n') * 20}]),
                                      ('assistant', [{'type': 'text', 'text': f'## Step {i}\n\nThe build failed on **a missing import**:\n\n```swift\n{code}\n```\n\n- one\n- two\n'}])):
                    rid = f'back-{len(recs)}'
                    recs.append(json.dumps({'type': kind, 'uuid': rid, 'parentUuid': parent, 'sessionId': 'back', 'cwd': str(agent['proj']),
                                            'timestamp': '2026-12-15T10:00:00.000Z', 'message': {'role': kind, 'content': content}}))
                    parent = rid
            agent['log'].write_text('\n'.join(recs) + '\n')
            pane = wd.page_id(agent['block'])
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20)
            p.open_thread(pane)
            p.wait("window._wbDeck.state().raw>=40&&document.querySelectorAll('#deck .dw-col .dw-codeblock').length>=40", 30)
            time.sleep(1.0)
            other = b if p.ev("!!document.querySelector(%s)" % json.dumps(p.row(b))) else a
            # The page's own record of the back: touches, the screen's class, the list's mutations.
            p.ev("""(function(){var d=document.getElementById('deck'),R=window._bk={touch:[],cls:[],mut:[],turns:Array.from(document.querySelectorAll('#deck .dw-col>*'))};
              document.addEventListener('touchstart',function(){R.touch.push(performance.now());},true);
              new MutationObserver(function(){R.cls.push([performance.now(),d.classList.contains('on-thread')]);}).observe(d,{attributes:true,attributeFilter:['class']});
              new MutationObserver(function(ms){R.mut.push(performance.now());}).observe(d.querySelector('.dw-list'),{childList:true,subtree:true});return 1})()""")
            p.tap_at('#deck .dp-back', pause=0)
            # The end of the slide: the header goes hidden (0.32 s after the class leaves).
            end = p.ev("""(function(){var h=document.querySelector('#deck .dw-head'),t0=performance.now();return new Promise(function(res){(function w(){
              if(getComputedStyle(h).visibility==='hidden'||performance.now()-t0>3000){var R=window._bk,col=document.querySelector('#deck .dw-col'),all=col.querySelectorAll('*'),hid=0;
                for(var i=0;i<all.length;i++)if(getComputedStyle(all[i]).visibility!=='visible')hid++;
                var ta=document.querySelector('#deck .dw-comp textarea');ta.focus();var focused=document.activeElement===ta;if(focused)ta.blur();
                var w0=innerWidth,h0=innerHeight,pts=[[w0/2,h0/2],[w0*0.8,h0*0.3],[w0*0.8,h0*0.85],[20,h0/2]].map(function(q){var n=document.elementFromPoint(q[0],q[1]);return n?(n.closest('.dw-main')?'main':n.closest('.dw-side')?'side':n.tagName):null;});
                res({sinceTap:Math.round(performance.now()-R.touch[0]),now:performance.now(),nodes:all.length,colVisibility:getComputedStyle(col).visibility,hiddenNodes:hid,
                     head:getComputedStyle(h).visibility,foot:getComputedStyle(document.querySelector('#deck .dw-foot')).visibility,composerTakesFocus:focused,hits:pts,screen:window._wbDeck.state().screen});}
              else requestAnimationFrame(w);})();});})()""")
            # A row tapped right after the slide: its thread opens (its screen slides in two frames
            # after the tap, once the conversation is drawn: pushThread).
            p.tap_at(p.row(other), pause=0)
            opened = p.ev("""(function(){var R=window._bk,t0=performance.now();return new Promise(function(res){(function w(){var s=window._wbDeck.state();
              if((s.screen==='thread'&&s.pane===%s&&document.getElementById('deck').classList.contains('on-thread'))||performance.now()-t0>3000){var tap=R.touch[R.touch.length-1],on=R.cls.filter(function(c){return c[1]&&c[0]>=tap;})[0];
                res({tapAfterSlideMs:Math.round(tap-%f),openMs:on?Math.round(on[0]-tap):null,screen:s.screen,pane:s.pane});}else setTimeout(w,10);})();});})()""" % (json.dumps(other), end['now']))
            time.sleep(0.6)
            # Back again from the long thread; the list is not drawn again after the slide, nor the
            # conversation (a minute turning over redraws the list's ages: that window is tried again).
            for _ in range(2):
                p.open_thread(pane); time.sleep(0.6)
                p.ev("(function(){window._bk.turns=Array.from(document.querySelectorAll('#deck .dw-col>*'));return 1})()")
                p.tap_at('#deck .dp-back', pause=0)
                after = p.ev("""(function(){var h=document.querySelector('#deck .dw-head'),R=window._bk;return new Promise(function(res){(function w(){
                  if(getComputedStyle(h).visibility==='hidden'){var t=performance.now(),m0=Math.floor(Date.now()/60000);setTimeout(function(){
                    res({mutationsAfterSlide:R.mut.filter(function(x){return x>t;}).length,minuteTurned:Math.floor(Date.now()/60000)!==m0});},1500);}
                  else requestAnimationFrame(w);})();});})()""")
                if not after['minuteTurned']: break
            kept = p.ev("(function(){var R=window._bk;return R.turns.length>0&&R.turns.every(function(n){return n.isConnected;})})()")
            shot = p.shot('phone-back-list')
            result = {'transcript_nodes': end['nodes'], 'transcript_nodes_hidden': end['hiddenNodes'], 'slide_end_after_tap_ms': end['sinceTap'],
                      'header': end['head'], 'composer': end['foot'], 'composer_takes_focus': end['composerTakesFocus'], 'hits': end['hits'],
                      'row_tap_after_slide_ms': opened['tapAfterSlideMs'], 'row_open_ms': opened['openMs'], 'list_mutations_after_slide': after['mutationsAfterSlide'],
                      'transcript_nodes_kept': kept, 'shot': shot}
            assert end['screen'] == 'list' and end['nodes'] > 5000, result
            assert end['colVisibility'] == 'visible' and end['hiddenNodes'] == 0, f'hiding the conversation restyles its {end["hiddenNodes"]} nodes: {result}'
            assert end['head'] == 'hidden' and end['foot'] == 'hidden' and not end['composerTakesFocus'], f'the hidden screen\'s header or composer still shows: {result}'
            assert all(h == 'side' for h in end['hits']), f'taps on the list reach something else: {result}'
            assert opened['screen'] == 'thread' and opened['pane'] == other and opened['openMs'] is not None and opened['openMs'] < 500, f'a row tapped after the slide: {result}'
            assert after['mutationsAfterSlide'] == 0, f'the list was drawn again after the slide: {result}'
            assert kept, f'the conversation was drawn again: {result}'
            return result

        check('back', back_lock)

        def send_end():
            # Prompts sent with the send button at the end of a long conversation end at their
            # reply; a swipe up after sending is kept (web-deck-ui.py's send_end_rounds).
            at_list()
            agent = wu.long_thread(p, 'send-long', 'proj-send-long')
            pane = agent['pane']
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20)
            p.open_thread(pane)
            p.wait("window._wbDeck.state().raw>=40", 20); time.sleep(1.0)
            def send(text):
                p.compose(text); p.send_button()
                p.ev("(function(){document.activeElement.blur();return 1})()")
            def scroll_up():
                p.do(cmd='swipe', x1=200, y1=250, x2=200, y2=650, ms=250, steps=12)
            texts = ['first prompt after the history', ('a longer prompt that wraps over several lines of the composer ' * 4).strip(), 'third prompt', 'fourth prompt']
            gaps, up = wu.send_end_rounds(p, texts, send, scroll_up)
            assert max(gaps) <= 4, f'a sent prompt left the view above its reply: distances from the end {gaps}'
            a0, a1 = up['before'], up['after']
            assert a1['top'] is not None and abs(a1['top'] - a0['top']) <= 40 and a1['gap'] > 300 and a1['jump'], f'a reader scrolled up was moved: {up}'
            return {'gaps': gaps, 'scrolled_up': up}

        check('sendend', send_end)

        def back_idle():
            """Back to the list from a conversation whose agent keeps working (user report
            2026-12-19 on build 853: the list took no input for 1-2 s, and the conversation could
            flash back half slid). A stand-in works on a turn of 400 steps (about 1.4 MB of
            transcript), a step every 0.7 s. Only the segments of that turn near the view are laid out
            (laid out whole, sliding its screen took Safari's main thread for 0.4-0.6 s on the iOS
            Simulator). While the list shows, the page reads nothing of that
            conversation and draws nothing into it; the conversation screen stays off screen every
            frame of the second after the slide; a row tapped right after the slide opens in under
            500 ms; opening the conversation again shows what was kept at once and then the steps
            added meanwhile."""
            at_list()
            proj = (p.state_dir / 'proj-working').resolve(); proj.mkdir(exist_ok=True)
            log = p.home / '.claude/projects' / wd.encode(str(proj)) / 'working-0000.jsonl'
            working_log(log, str(proj), 400)
            stub = p.state_dir / 'claude-working.py'; stub.write_text(WORKING_STUB)
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'working', 'cwd': str(proj), 'command': ['/usr/bin/python3', '-u', str(stub), str(log), str(proj), '0.7']})))
            pane = wd.page_id(made['windows'][0]['blocks'][0]['block_id'])
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 30)
            other = b if p.ev("!!document.querySelector(%s)" % json.dumps(p.row(b))) else a
            p.open_thread(pane)
            p.wait("window._wbDeck.state().raw>=20&&document.querySelectorAll('#deck .dw-col .dw-codeblock').length>=10", 30)
            time.sleep(2.5)
            # The page's reads of that pane, the conversation's and its footer's mutations, and every
            # frame: the conversation screen's transform, its header's visibility, what taps reach.
            p.ev("""(function(pane){var d=document.getElementById('deck'),main=d.querySelector('.dw-main'),R=window._bi={reads:[],col:[],foot:[],frames:[],touch:[],cls:[]};
              var f=window.fetch;window.fetch=function(u,o){try{var j=o&&o.body&&JSON.parse(o.body);if(j&&j.pane===pane)R.reads.push([performance.now(),j.action]);}catch(_e){}return f.apply(this,arguments);};
              new MutationObserver(function(ms){R.col.push(performance.now());}).observe(d.querySelector('.dw-col'),{childList:true,subtree:true,characterData:true});
              new MutationObserver(function(ms){R.foot.push(performance.now());}).observe(d.querySelector('.dw-foot'),{childList:true,subtree:true,characterData:true,attributes:true});
              new MutationObserver(function(){R.cls.push([performance.now(),d.classList.contains('on-thread')]);}).observe(d,{attributes:true,attributeFilter:['class']});
              document.addEventListener('touchstart',function(){R.touch.push(performance.now());},true);
              R.on=true;(function fr(){var w=innerWidth,h=innerHeight,cs=getComputedStyle(main),hits=[[w*.5,h*.5],[w*.9,h*.3],[w*.9,h*.85],[8,h*.5]].map(function(q){var n=document.elementFromPoint(q[0],q[1]);return n?(n.closest('.dw-main')?'main':n.closest('.dw-side')?'side':n.tagName):null;});
                R.frames.push([performance.now(),cs.transform,getComputedStyle(d.querySelector('.dw-head')).visibility,hits.join(','),d.classList.contains('on-thread')]);if(R.on)requestAnimationFrame(fr);})();return 1})(%s)""" % json.dumps(pane))
            steps_before = p.ev("window._wbDeck.state().tools.length")
            turns_before = p.ev("document.querySelectorAll('#deck .dw-col>*').length")
            # The working turn's segments laid out (their content not skipped by content-visibility):
            # only those near the view. Laid out whole, sliding its screen took Safari's main thread.
            laid = p.ev("(function(){var t=Array.from(document.querySelectorAll('#deck .dw-col>.dw-asst')).pop(),segs=Array.from(t.querySelectorAll(':scope>.dw-work,:scope>.dw-md,:scope>.dw-remark'));"
                        "return {segments:segs.length,laidOut:segs.filter(function(n){var c=n.firstElementChild;return !c||c.checkVisibility({contentVisibilityAuto:true});}).length}})()")
            p.tap_at('#deck .dp-back', pause=0)
            end = p.ev("""(function(){var R=window._bi,h=document.querySelector('#deck .dw-head'),t0=performance.now();return new Promise(function(res){(function w(){
              if(getComputedStyle(h).visibility==='hidden'||performance.now()-t0>3000)res({tap:R.touch[0],end:performance.now()});else requestAnimationFrame(w);})();});})()""")
            # The list left alone for 3 s while the agent works on.
            time.sleep(3.0)
            idle = p.ev("""(function(b){var R=window._bi,from=b.end+50,to=b.end+3000,W=innerWidth,inw=function(t){return t>=from&&t<=to;};
              var frames=R.frames.filter(function(f){return inw(f[0]);}),bad=frames.filter(function(f){var m=/^matrix\\(1, 0, 0, 1, ([\\d.]+)/.exec(f[1]);return f[3].indexOf('main')>=0||f[4]||f[2]!=='hidden'||!m||+m[1]<W-1;});
              return {reads:R.reads.filter(function(r){return inw(r[0]);}).map(function(r){return [Math.round(r[0]-b.tap),r[1]];}),colChanges:R.col.filter(inw).length,
                footChanges:R.foot.filter(inw).length,frames:frames.length,offFrames:bad.slice(0,5).map(function(f){return [Math.round(f[0]-b.tap)].concat(f.slice(1));})};})(%s)""" % json.dumps(end))
            # A row tapped: it opens at once.
            p.tap_at(p.row(other), pause=0)
            opened = p.ev("""(function(o){var R=window._bi,t0=performance.now();return new Promise(function(res){(function w(){var s=window._wbDeck.state();
              if(s.screen==='thread'&&s.pane===o&&document.getElementById('deck').classList.contains('on-thread')||performance.now()-t0>3000){var tap=R.touch[R.touch.length-1],on=R.cls.filter(function(c){return c[1]&&c[0]>=tap;})[0];res({openMs:on?Math.round(on[0]-tap):null,pane:s.pane});}else setTimeout(w,10);})();});})(%s)""" % json.dumps(other))
            p.ev("(function(){window._bi.on=false;return 1})()")
            time.sleep(0.6)
            # The working conversation opened again: what was kept shows at once, then the steps
            # added meanwhile.
            p.tap_at('#deck .dp-back', pause=0.8)
            p.ev("(function(){window._reopen=null;var d=document.getElementById('deck');new MutationObserver(function(ms,o){if(d.classList.contains('on-thread')&&window._reopen==null){window._reopen=document.querySelectorAll('#deck .dw-col>*').length;o.disconnect();}}).observe(d,{attributes:true,attributeFilter:['class']});return 1})()")
            p.open_thread(pane)
            shown_at_once = p.ev("window._reopen")
            p.wait("window._wbDeck.state().tools.length>%d" % steps_before, 10)
            caught_up = p.ev("window._wbDeck.state().tools.length")
            shot = p.shot('phone-back-idle')
            result = {'working_turn_segments': laid['segments'], 'segments_laid_out': laid['laidOut'], 'reads_while_list': idle['reads'], 'conversation_changes_while_list': idle['colChanges'], 'footer_changes_while_list': idle['footChanges'],
                      'frames_checked': idle['frames'], 'frames_on_screen': idle['offFrames'], 'row_open_ms': opened['openMs'],
                      'turns_before_back': turns_before, 'turns_at_reopen': shown_at_once, 'tool_rows_before': steps_before, 'tool_rows_after_reopen': caught_up, 'shot': shot}
            assert laid['segments'] > 150 and laid['laidOut'] <= 40, f'the working turn is laid out whole: {result}'
            assert not idle['reads'], f'the conversation was read while the list showed: {result}'
            assert idle['colChanges'] == 0 and idle['footChanges'] == 0, f'the hidden conversation was drawn again: {result}'
            assert idle['frames'] > 20 and not idle['offFrames'], f'the conversation screen came back on screen: {result}'
            assert opened['pane'] == other and opened['openMs'] is not None and opened['openMs'] < 500, f'a row tapped after the slide: {result}'
            assert shown_at_once and shown_at_once >= turns_before > 10, f'the conversation was not shown at once on opening: {result}'
            return result

        check('backidle', back_idle)

        def reopen():
            """A conversation read to its end, the list, the same conversation again: it opens at its
            end and stays there through the read that catches up and the seconds after (user report
            2026-12-20: it opened in the middle). A finished conversation of long turns (images,
            commands, long texts, code) and one whose agent keeps working on a turn of 200 steps.
            In Safari a turn drawn again (the working one, every read) started at content-visibility's
            160 px estimate: the column shrank by most of the turn and grew back a frame later, the
            clamped scroll position read as the reader scrolling up, and the view stopped following
            the end. Headless Chrome lays the new node out at once, so the check also asserts the
            causes: the working turn is drawn again in the node it has, and content that shrinks under
            the view and grows back before the browser's scroll event (Safari's order) leaves the view
            at the end. A reader who scrolled up finds the conversation at its latest again."""
            at_list()
            proj = (p.state_dir / 'proj-reopen-idle').resolve(); proj.mkdir(exist_ok=True)
            log = p.home / '.claude/projects' / wd.encode(str(proj)) / 'reopen-idle-0000.jsonl'
            long_turns_log(log, str(proj))
            stub = p.state_dir / 'claude-stub.py'
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'reopen-idle', 'cwd': str(proj), 'command': ['/usr/bin/python3', '-Iu', str(stub), str(log), str(proj)]})))
            idle = wd.page_id(made['windows'][0]['blocks'][0]['block_id'])
            proj = (p.state_dir / 'proj-reopen-working').resolve(); proj.mkdir(exist_ok=True)
            log = p.home / '.claude/projects' / wd.encode(str(proj)) / 'reopen-working-0000.jsonl'
            working_log(log, str(proj), 200)
            wstub = p.state_dir / 'claude-working.py'; wstub.write_text(WORKING_STUB)
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'reopen-working', 'cwd': str(proj), 'command': ['/usr/bin/python3', '-u', str(wstub), str(log), str(proj), '0.7']})))
            working = wd.page_id(made['windows'][0]['blocks'][0]['block_id'])
            gap = wu.GAP_JS
            out = {}
            for name, pane in (('finished', idle), ('working', working)):
                p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 30)
                p.open_thread(pane); p.wait("window._wbDeck.state().raw>=20", 30); time.sleep(2.0)
                p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()"); time.sleep(1.5)
                before = p.ev(gap)
                # The last answer and the steps it has.
                p.ev("(function(){var t=Array.from(document.querySelectorAll('#deck .dw-col>.dw-asst')).pop();window._last={turn:t,rows:Array.from(t.querySelectorAll('.dw-sh'))};return 1})()")
                p.tap_at('#deck .dp-back', pause=1.5)
                p.ev("(function(){var r=document.querySelector(%s);r.scrollIntoView({block:'center'});return 1})()" % json.dumps(p.row(pane))); time.sleep(0.3)
                p.tap_at(p.row(pane), pause=0)
                gaps = []
                for wait in (0.5, 1.5, 1.5):
                    time.sleep(wait); gaps.append(p.ev(gap))
                kept = p.ev("(function(){var t=Array.from(document.querySelectorAll('#deck .dw-col>.dw-asst')).pop(),L=window._last;return {same_turn:t===L.turn,rows:[L.rows.length,t.querySelectorAll('.dw-sh').length],rows_kept:L.rows.filter(function(n){return n.isConnected}).length}})()")
                out[name] = {'before': before, 'after_reopen': gaps, 'last_answer': kept}
                p.tap_at('#deck .dp-back', pause=0.8)
            # Safari's order, played in Chrome: the last turn shrinks for a frame (the column too, the
            # scroll position is clamped) and grows back before the browser's scroll event.
            p.open_thread(idle); time.sleep(1.0)
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()"); time.sleep(1.0)
            p.ev("""(function(){var t=Array.from(document.querySelectorAll('#deck .dw-col>.dw-asst')).pop(),armed=true;
              new ResizeObserver(function(e,o){if(!armed)return;armed=false;o.disconnect();setTimeout(function(){t.style.height='';t.style.overflow='';},0);}).observe(t);
              t.style.height='160px';t.style.overflow='hidden';return 1})()""")
            time.sleep(1.5)
            out['shrunk_and_grown_back'] = p.ev(gap)
            # A reader who scrolled up (a finger): on a phone the conversation opens at its latest all
            # the same (the user's choice, 2026-12-21).
            r = p.rect('#deck .dw-scroll')
            for _ in range(3):
                p.do(cmd='swipe', x1=round(r[0] + r[2] / 2), y1=round(r[1] + 80), x2=round(r[0] + r[2] / 2), y2=round(r[1] + r[3] - 80), ms=250, steps=12)
                time.sleep(0.3)
            time.sleep(0.8)
            up = p.ev(gap)
            p.tap_at('#deck .dp-back', pause=1.2)
            p.open_thread(idle); time.sleep(1.5)
            out['scrolled_up'] = [up, p.ev(gap)]
            out['shot'] = p.shot('phone-reopen')
            for name in ('finished', 'working'):
                r = out[name]
                assert r['before'] <= 4 and max(r['after_reopen']) <= 4, f'{name}: not at the end after reopening: {out}'
            k = out['working']['last_answer']
            assert k['same_turn'] and k['rows'][1] > k['rows'][0] and k['rows_kept'] >= k['rows'][0] - 1, f'the working turn was made anew: {out}'
            assert out['shrunk_and_grown_back'] <= 4, f'content that shrank and grew back under the view let go of the end: {out}'
            assert out['scrolled_up'][0] > 300 and out['scrolled_up'][1] <= 4, f'a conversation left above its end did not open at its latest: {out}'
            return out

        check('reopen', reopen)

        def scroll_hold():
            """At the end of a conversation, only the reader lets go of it (user report 2026-12-21: on a
            phone it often opened in the middle, and the button to the end did nothing while the view
            was still gliding). Heights that change under it (a turn above the view, one in view, the
            card over the composer) leave it at the end in the same frame. A finger dragging the conversation down leaves the end and shows the button. The button
            pressed while the view still glides (played here by script after the finger lifts) ends
            at the end and stays there through what is left of the glide."""
            at_list()
            proj = (p.state_dir / 'proj-scroll-hold').resolve(); proj.mkdir(exist_ok=True)
            log = p.home / '.claude/projects' / wd.encode(str(proj)) / 'scroll-hold-0000.jsonl'
            long_turns_log(log, str(proj))
            stub = p.state_dir / 'claude-stub.py'
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': 'scroll-hold', 'cwd': str(proj), 'command': ['/usr/bin/python3', '-Iu', str(stub), str(log), str(proj)]})))
            pane = wd.page_id(made['windows'][0]['blocks'][0]['block_id'])
            gap = wu.GAP_JS
            jump = "(function(){var b=document.querySelector('#deck .dw-jump');return !!b&&!b.hidden})()"
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 30)
            p.open_thread(pane); p.wait("window._wbDeck.state().raw>=20", 30); time.sleep(2.0)
            out = {'opened': p.ev(gap)}
            # Not the reader: a turn above the view, the last one, and the foot, each taller and back.
            # The largest distance from the end over every frame.
            out['heights_changed'] = [p.ev("""(function(sel){var all=document.querySelectorAll(sel),n=all[Math.max(0,all.length-(sel.indexOf('turn')>0?12:1))],s=document.querySelector('#deck .dw-scroll'),worst=0,t0=performance.now(),back=false;
              n.style.paddingTop='420px';return new Promise(function(res){(function f(){worst=Math.max(worst,GAP);var t=performance.now()-t0;if(t>300&&!back){back=true;n.style.paddingTop='';}if(t<700)requestAnimationFrame(f);else res(Math.round(worst));})();});})(%s)"""
              .replace('GAP', wd.FROM_END) % json.dumps(sel)) for sel in ('#deck .dw-col>.dw-turn', '#deck .dw-col>.dw-asst:last-of-type', '#deck .dw-foot')] + [p.ev(jump)]
            # A finger: leaves the end.
            r = p.rect('#deck .dw-scroll'); x = round(r[0] + r[2] / 2)
            p.do(cmd='swipe', x1=x, y1=round(r[1] + 80), x2=x, y2=round(r[1] + r[3] - 80), ms=250, steps=12); time.sleep(0.8)
            out['finger_up'] = [p.ev(gap), p.ev(jump)]
            # Again, and the view still gliding up when the button is pressed.
            p.do(cmd='swipe', x1=x, y1=round(r[1] + 80), x2=x, y2=round(r[1] + r[3] - 80), ms=200, steps=10)
            p.ev("""(function(){var s=document.querySelector('#deck .dw-scroll'),t0=Date.now();
              (function f(){if(Date.now()-t0>700)return;s.scrollTop=s.scrollTop-25;requestAnimationFrame(f);})();return 1})()""")
            time.sleep(0.12)
            p.tap_at('#deck .dw-jump', pause=0)
            time.sleep(1.2)
            out['button_mid_glide'] = [p.ev(gap), p.ev(jump)]
            out['shot'] = p.shot('phone-scroll-hold')
            assert out['opened'] <= 4, f'not at the end on opening: {out}'
            assert max(out['heights_changed'][:3]) <= 4 and not out['heights_changed'][3], f'a height that changed moved the view off the end: {out}'
            assert out['finger_up'][0] > 72 and out['finger_up'][1], f'a finger scrolling up did not leave the end: {out}'
            assert out['button_mid_glide'][0] <= 4 and not out['button_mid_glide'][1], f'the button pressed mid-glide did not stay at the end: {out}'
            return out

        check('scrollhold', scroll_hold)

        # Safari keeps no place of its own when a height above the view changes (it has no
        # overflow-anchor); Chrome does unless it is told not to.
        def as_safari(on=True):
            p.ev("(function(){var n=document.getElementById('no-anchor');if(n)n.remove();if(%s){n=document.createElement('style');n.id='no-anchor';n.textContent='*{overflow-anchor:none!important}';document.head.appendChild(n);}return 1})()" % json.dumps(on))

        def log_agent(name, write, stub_name='claude-stub.py', *args):
            """A stand-in agent on a log written by `write(path, cwd)`: its pane, block and window."""
            proj = (p.state_dir / f'proj-{name}').resolve(); proj.mkdir(exist_ok=True)
            log = p.home / '.claude/projects' / wd.encode(str(proj)) / f'{name}-0000.jsonl'
            write(log, str(proj))
            stub = {'claude-working.py': WORKING_STUB, 'claude-background.py': BACKGROUND_STUB}.get(stub_name)
            if stub: (p.state_dir / stub_name).write_text(stub)
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps({'label': name, 'cwd': str(proj), 'command': ['/usr/bin/python3', '-Iu', str(p.state_dir / stub_name), str(log), str(proj), *args]})))
            window = made['windows'][0]; pane = wd.page_id(window['blocks'][0]['block_id'])
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 30)
            return {'pane': pane, 'block': window['blocks'][0]['block_id'], 'window': window['window_id']}

        # A finger on the page, step by step: down, moved, lifted.
        def finger(type, x=0, y=0): p.do(cmd='touch', type=type, x=round(x), y=round(y))
        TURNS = "document.querySelectorAll('#deck .dw-col>.dw-turn').length"

        def scroll_up():
            at_list(); as_safari()
            pane = log_agent('scroll-up', lambda log, cwd: long_turns_log(log, cwd, 45))['pane']
            p.open_thread(pane); p.wait("window._wbDeck.state().raw>=20", 30); time.sleep(1.5)
            first = p.st(); out = {'turns_read': len(first['turns']), 'at_end': p.ev(wu.GAP_JS)}
            # Up by 400 px at a time until the first prompt is there: the row in the middle of the view
            # goes down by the step (a row, not its turn: a turn's top moves as the steps above the view
            # take their heights).
            out['up'] = p.ev("""(function(){var s=document.querySelector('#deck .dw-scroll'),r=s.getBoundingClientRect(),R={steps:0,wrong:0,moved_wrong:[]},t0=performance.now();
              function at(){for(var y=r.top+r.height/2;y<r.bottom-60;y+=12){var n=document.elementFromPoint(r.left+r.width/2,y);n=n&&n.closest('.dw-sh,.dw-codeblock,.dw-md>*,.dw-bubble');if(n)return n;}return null;}
              return new Promise(function(res){(function step(){
                var n=at(),y=n&&n.getBoundingClientRect().top,turns=TURNS,room=TOP;s.scrollTop-=400;
                requestAnimationFrame(function(){requestAnimationFrame(function(){
                  var top=document.querySelector('#deck .dw-col>.dw-turn'),done=/^Prompt 0:/.test(top.textContent)&&top.getBoundingClientRect().top>=r.top-1;
                  if(n&&n.isConnected&&room>400){var d=n.getBoundingClientRect().top-y-400;R.steps++;if(Math.abs(d)>2&&++R.wrong<6)R.moved_wrong.push([R.steps,Math.round(d),turns,TURNS,Math.round(room),n.className||n.tagName]);}
                  if(done||performance.now()-t0>45000){R.done=done;R.turns=TURNS;R.ms=Math.round(performance.now()-t0);res(R);}
                  else setTimeout(step,room<=400?150:0);
                });});})();});})()""".replace('TOP', wd.FROM_TOP).replace('TURNS', TURNS))
            # The records before the first turn read come under a finger that stays on the screen too.
            pane = log_agent('scroll-held', lambda log, cwd: long_turns_log(log, cwd, 45))['pane']
            at_list(); p.open_thread(pane); p.wait("window._wbDeck.state().raw>=20", 30); time.sleep(1.5)
            r = p.rect('#deck .dw-scroll'); x, y = r[0] + r[2] / 2, r[1] + r[3] / 2
            for _ in range(3):
                p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');window._own=1;s.scrollTop+=-(%s)+%d;return 1})()" % (wd.FROM_TOP, 3.5 * r[3])); time.sleep(0.3)
            n0 = p.ev(TURNS)
            finger('touchStart', x, y)
            for i in range(1, 16): finger('touchMove', x, y + i * 18); time.sleep(0.02)
            row = "(function(){var n=window._held;if(!n){var r=document.querySelector('#deck .dw-scroll').getBoundingClientRect();n=window._held=document.elementFromPoint(r.left+r.width/2,r.top+r.height/2);}return Math.round(n.getBoundingClientRect().top)})()"
            y0 = p.ev(row); grew = None
            for _ in range(40):
                time.sleep(0.1)
                if p.ev(TURNS) > n0: grew = p.ev(TURNS); break
            y1 = p.ev(row); finger('touchEnd'); time.sleep(0.8)
            out['held'] = {'turns_before': n0, 'turns_under_the_finger': grew, 'row': [y0, y1]}
            out['shot'] = p.shot('phone-scroll-up'); as_safari(False)
            u, h = out['up'], out['held']
            assert out['turns_read'] == 80 and out['at_end'] <= 4, out
            assert u['done'] and u['turns'] == 90, f'the first prompt was not reached by scrolling: {out}'
            assert u['steps'] > 100 and not u['wrong'], f'what is read jumped while it was scrolled: {out}'
            assert h['turns_before'] == 80 and h['turns_under_the_finger'] == 90 and abs(h['row'][1] - h['row'][0]) <= 1, f'earlier records under a finger: {out}'
            return out

        check('scrollup', scroll_up)

        # Background work under a working agent (BACKGROUND_STUB), told a line at a time.
        def background_agent(name): return log_agent(name, lambda log, cwd: long_turns_log(log, cwd, 4), 'claude-background.py')
        def tell(which, line): p.cli('api', 'call', 'block.write', json.dumps({'block_id': which['block'], 'data': line + '\r'}))
        # The strip as it shows: its height, the heading's box, state and visible parts, the rows,
        # and what of its line is cut off.
        STRIP = """(function(){var e=document.querySelector('#deck .dw-col>.dw-end'),b=e&&e.querySelector('.dw-fd'),s=document.querySelector('#deck .dw-scroll'),j=document.querySelector('#deck .dw-jump');if(!e)return null;
          function box(n){var r=n.getBoundingClientRect();return [r.left,r.top,r.width,r.height].map(function(v){return Math.round(v*10)/10});}
          var parts=b?Array.from(b.querySelectorAll('span,svg')).filter(function(n){return n.getClientRects().length}):[];
          return {h:box(e)[3],rows:Array.from(e.querySelectorAll('.dw-bgr')).filter(function(n){return n.offsetHeight}).length,gap:Math.round(FROM_END*10)/10,
            head:b&&{box:box(b),open:b.getAttribute('aria-expanded'),text:parts.filter(function(n){return n.tagName==='SPAN'&&n.offsetWidth>0}).map(function(n){return n.textContent}).join(' ').replace(/\\s+/g,' ').trim(),
              spread:(function(m){return Math.max.apply(null,m)-Math.min.apply(null,m)})(parts.map(function(n){var r=n.getBoundingClientRect();return r.top+r.height/2})),cut:parts.filter(function(n){return n.scrollWidth>n.clientWidth+1&&n.tagName==='SPAN'}).map(function(n){return n.textContent}),
              right:Math.max.apply(null,parts.map(function(n){return n.getBoundingClientRect().right})),mark:(function(c){var m=new DOMMatrix(getComputedStyle(c).transform);return [Math.round(m.b)?'right':'down',c.getAttribute('width'),getComputedStyle(c).color]})(b.querySelector('.cv')),jump:j.hidden?null:box(j)[0]}}})()""".replace('FROM_END', wd.FROM_END)
        def strip(): return p.ev(STRIP)
        def fold(want):
            p.tap_at('#deck .dw-fd', pause=0.25); got = strip()
            assert got['head']['open'] == ('false' if want else 'true') and bool(got['rows']) != want and got['head']['mark'][0] == ('right' if want else 'down'), (want, got)
            return got
        def running(n): p.wait("(document.querySelector('#deck .dw-fd .num')||{}).textContent===%s" % json.dumps(str(n)), 15)

        def work_fold():
            at_list(); out, shots = {}, {}
            p.ev("(function(){localStorage.removeItem('fugue.deck.workFolded');return 1})()"); p.deck_on()
            one, two = background_agent('work-fold'), background_agent('work-other')
            # Nothing runs in the background: the strip as it was, nothing to tap.
            p.open_thread(one['pane']); p.wait("document.querySelector('#deck .dw-end .dw-live')", 20)
            plain = strip(); assert plain['head'] is None, plain
            # Open the first time.
            tell(one, 'shells 5'); running(5); time.sleep(0.4)
            opened = strip(); out['open'] = opened
            assert opened['head']['open'] == 'true' and opened['rows'] == 5 and opened['head']['box'][3] >= 44 and opened['gap'] <= 1, opened
            assert re.fullmatch(r'Thinking… (\d+m )?\d+s 5 shell\(s\) running in the background', opened['head']['text']), opened
            folded = fold(True); out['folded'] = folded
            assert re.fullmatch(r'Thinking… (\d+m )?\d+s · 5 in the background', folded['head']['text']) and folded['head']['spread'] <= 3 and not folded['head']['cut'], folded
            assert 44 <= folded['head']['box'][3] and folded['h'] <= plain['h'] + 6 and folded['gap'] <= 1, (folded, plain)
            # The time and the number go on.
            t0 = folded['head']['text']; time.sleep(1.3); assert strip()['head']['text'] != t0, t0
            tell(one, 'shells 3'); running(3); three = strip(); assert '· 3 in the' in three['head']['text'] and three['rows'] == 0 and three['gap'] <= 1, three
            # At the end of the conversation it stays at the end; above it, what is read stays.
            MID = "(function(){var r=document.querySelector('#deck .dw-scroll').getBoundingClientRect(),n=window._mid;if(!n||!n.isConnected)for(var y=r.top+40;y<r.bottom;y+=10){n=document.elementFromPoint(r.left+r.width/2,y);n=n&&n.closest('.dw-sh,.dw-md>*');if(n){window._mid=n;break;}}return Math.round(n.getBoundingClientRect().top*10)/10})()"
            tell(one, 'shells 7'); running(7)
            for anchored in (True, False):
                as_safari(not anchored)
                got = fold(False); assert got['gap'] <= 1 and got['rows'] == 5, got
                got = fold(True); assert got['gap'] <= 1, got
                r = p.rect('#deck .dw-scroll'); p.do(cmd='swipe', x1=200, y1=r[1] + 80, x2=200, y2=r[1] + 480, ms=300, steps=12); time.sleep(1.2)
                p.ev("(function(){window._mid=null;return 1})()"); y = p.ev(MID); up = strip()
                assert up['gap'] > 200 and up['head']['jump'] is not None and up['head']['right'] <= up['head']['jump'], up
                for want in (False, True, False, True):
                    fold(want); time.sleep(0.2); assert abs(p.ev(MID) - y) <= 1, (anchored, want, y, p.ev(MID))
                # More of them start while it is open or folded: the same.
                tell(one, 'shells 2'); running(2); time.sleep(0.3); assert abs(p.ev(MID) - y) <= 1, (y, p.ev(MID))
                shots[f'up_{anchored}'] = p.shot(f'phone-workfold-up{"" if anchored else "-safari"}')
                tell(one, 'shells 7'); running(7); time.sleep(0.3); assert abs(p.ev(MID) - y) <= 1, (y, p.ev(MID))
                p.tap_at('#deck .dw-jump', pause=1.0); assert strip()['gap'] <= 1, strip()
            as_safari(False)
            # A swipe that starts on the heading scrolls and folds nothing.
            h = strip()['head']['box']; p.do(cmd='swipe', x1=150, y1=h[1] + 20, x2=150, y2=h[1] - 100, ms=250, steps=10)
            p.do(cmd='swipe', x1=150, y1=h[1] - 200, x2=150, y2=h[1] + 20, ms=250, steps=10); time.sleep(1.0)
            swiped = strip(); assert swiped['head']['open'] == 'false' and swiped['gap'] > 50, swiped
            p.tap_at('#deck .dw-jump', pause=0.8)
            # Another conversation, and the page read again: folded as it was left.
            tell(two, 'agents 2'); tell(two, 'shells 1'); p.open_thread(two['pane']); running(3); time.sleep(0.3)
            waits = strip(); assert re.fullmatch(r'Waiting for agents (\d+m )?\d+s · 3 in the background', waits['head']['text']) and waits['rows'] == 0, waits
            got = fold(False); assert got['rows'] == 3 and got['head']['text'].startswith('Waiting for 2 background agent(s) to finish (1 more background task(s))') and got['head']['box'][3] >= 44 and not got['head']['cut'], got
            fold(True)
            p.deck_on(); p.open_thread(one['pane']); running(7); assert strip()['head']['open'] == 'false', strip()
            # Its own turn over with shells running on: said so, with no time, folded or open; whichever
            # way Claude Code reports it.
            def seconds(): m = re.search(r'(?:(\d+)m )?(\d+)s', strip()['head']['text']); return int(m[1] or 0) * 60 + int(m[2])
            ENDED = "document.querySelector('#deck .dw-bg.turn_ended')&&!document.querySelector('#deck .dw-live,#deck .dw-work.live')"
            before = seconds(); assert before > 15, before
            for how, n in (('rest', 2), ('rest done', 3)):
                tell(one, f'shells {n}'); running(n); tell(one, how); p.wait(ENDED, 15); rest = strip()
                assert rest['head']['text'] == f'Turn finished · {n} in the background' and rest['h'] <= plain['h'] + 6 and rest['gap'] <= 1, rest
                assert not p.ev("document.querySelector('#deck .dw-send').classList.contains('stop')")
                got = fold(False); assert got['rows'] == n and got['head']['text'] == f'Claude Code finished its turn; {n} shell(s) still running in the background' and got['head']['box'][3] >= 44 and not got['head']['cut'], got
                fold(True); time.sleep(2.5); assert strip()['head']['text'] == rest['head']['text'], strip()
                # A shell ends and wakes it: at work again, the time counted from here.
                tell(one, f'shells {n - 1}'); tell(one, 'wake'); p.wait("document.querySelector('#deck .dw-end .dw-live')", 15); running(n - 1)
                woken = strip(); assert re.fullmatch(rf'Thinking… \d+s · {n - 1} in the background', woken['head']['text']) and seconds() <= 3, woken
                out[how] = [before, rest, woken]; time.sleep(1.2)
            # The last one ends: nothing in the background, nothing to fold.
            tell(one, 'rest'); p.wait(ENDED, 15); tell(one, 'shells 0'); tell(one, 'wake'); p.wait("document.querySelector('#deck .dw-end .dw-live')&&!document.querySelector('#deck .dw-bg')", 15)
            assert strip()['head'] is None and re.fullmatch(r'[0-3]s', p.ev("document.querySelector('#deck .dw-live .t').textContent"))
            out['waiting'] = waits
            tell(one, 'shells 5'); running(5)
            # The desktop's layout has every row and no heading to tap, whatever the phone's choice.
            p.do(cmd='desktop', width=1280, height=800, scale=2, ua=wd.UA); p.wait("!window._wbDeck.state().phone&&document.querySelectorAll('#deck .dw-bgr').length===5", 10); time.sleep(0.3)
            wide = strip(); assert wide['head'] is None and wide['rows'] == 5, wide
            p.phone(); p.wait("window._wbDeck.state().phone&&!!document.querySelector('#deck .dw-fd')", 10); assert strip()['head']['open'] == 'false', strip()
            p.ev("(function(){localStorage.removeItem('fugue.deck.workFolded');return 1})()"); p.deck_on()
            return {**out, **shots}

        check('workfold', work_fold)

        def rest_send():
            at_list(); one = background_agent('rest-send'); tell(one, 'shells 2')
            p.open_thread(one['pane']); running(2); tell(one, 'rest')
            LOOK = "(function(){var s=window._wbDeck.state(),q=document.querySelector.bind(document);return {thinking:!!q('#deck .dw-end .dw-live'),ended:!!q('#deck .dw-bg.turn_ended'),stop:q('#deck .dw-send').classList.contains('stop'),server:s.background}})()"
            p.wait("document.querySelector('#deck .dw-bg.turn_ended')", 15); before = p.ev(LOOK)
            assert before == {'thinking': False, 'ended': True, 'stop': False, 'server': 'turn_ended'}, before
            # The agent has not said anything of the prompt: what the server knows is the turn before,
            # and since when the terminal is at work, which is not when this answer began.
            time.sleep(4); p.compose('Stop them when you can.'); p.send_button(); time.sleep(0.6)
            sent, shot, clock = p.ev(LOOK), p.shot('phone-rest-send'), p.ev("(document.querySelector('#deck .dw-live .t')||{}).textContent")
            assert sent == {'thinking': True, 'ended': False, 'stop': True, 'server': 'turn_ended'}, sent
            assert re.fullmatch(r'[0-2]s', clock), clock
            # It takes the prompt up, once Enter was pressed on it, and its turn ends in turn.
            deadline = time.monotonic() + 20
            while 'got: Stop them' not in p.capture(one['block']) and time.monotonic() < deadline: time.sleep(0.2)
            assert p.ev(LOOK) == sent, p.ev(LOOK)
            tell(one, 'take'); p.wait("window._wbDeck.state().background==='alongside'", 15); time.sleep(0.3)
            taken = p.ev(LOOK); assert taken == {'thinking': True, 'ended': False, 'stop': True, 'server': 'alongside'}, taken
            tell(one, 'rest done'); p.wait("document.querySelector('#deck .dw-bg.turn_ended')", 15); time.sleep(0.3)
            after = p.ev(LOOK); assert after == before, after
            return {'before': before, 'sent': sent, 'taken': taken, 'shot': shot}

        check('restsend', rest_send)

        def work_fold_look():
            at_list(); out, shots = {}, {}
            one = background_agent('work-look'); tell(one, 'shells 5')
            # On a Chinese page: 390 and 360 px wide, light and dark, open and folded, the number going
            # up while it is folded, the keyboard up; on its side; and no room for the words.
            KB = '(function(){var vv=window.visualViewport;Object.defineProperty(vv,"height",{configurable:true,get:function(){return window.innerHeight-336}});vv.dispatchEvent(new Event("resize"));return 1})()'
            NO_KB = '(function(){var vv=window.visualViewport;delete vv.height;vv.dispatchEvent(new Event("resize"));document.activeElement.blur();return 1})()'
            p.ev("(function(){window._wbPrefs.set({language:'zh-Hans'});return 1})()"); time.sleep(0.5)
            try:
                p.wait("document.documentElement.lang.indexOf('zh')===0&&window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 30); time.sleep(0.8)
                p.open_thread(one['pane']); running(5); fold(True)
                for look in ('light', 'dark'):
                    ph.scheme(p, look)
                    for w, h in ((390, 844), (360, 780)):
                        name = f'phone-workfold-{w}-{look}'; p.phone(w, h); time.sleep(0.4)
                        got = fold(False); assert got['head']['text'].endswith('后台 5 个 shell 运行中') and not got['head']['cut'] and got['gap'] <= 1, got
                        shots[f'{w}-{look}-open'] = p.shot(name + '-open')
                        got = fold(True); assert re.fullmatch(r'思考中 (\d+m )?\d+s · 后台 5 个', got['head']['text']) and not got['head']['cut'], got
                        shots[f'{w}-{look}-folded'] = p.shot(name + '-folded')
                        tell(one, 'shells 6'); running(6); shots[f'{w}-{look}-updated'] = p.shot(name + '-updated'); tell(one, 'shells 5'); running(5)
                        p.tap_at('#deck .dw-comp textarea', pause=0.3); p.ev(KB); time.sleep(0.6)
                        for want in (False, True):
                            got = fold(want)
                            at = p.ev("(function(){var d=document.getElementById('deck').getBoundingClientRect(),c=document.querySelector('#deck .dw-comp').getBoundingClientRect(),e=document.querySelector('#deck .dw-end').getBoundingClientRect();return {focus:document.activeElement===document.querySelector('#deck .dw-comp textarea'),kb:document.getElementById('deck').classList.contains('kb'),above:c.bottom<=innerHeight-336,end:e.bottom<=c.top}})()")
                            assert all(at.values()) and got['gap'] <= 1, (at, got)
                            shots[f'{w}-{look}-keyboard-{want}'] = p.shot(name + '-keyboard' + ('' if want else '-open'))
                        p.ev(NO_KB); time.sleep(0.5)
                    p.phone(); tell(one, 'rest'); p.wait("document.querySelector('#deck .dw-bg.turn_ended')", 15); time.sleep(0.4)
                    got = strip(); assert got['head']['text'] == '本轮已结束 · 后台 5 个', got; shots[f'ended-{look}-folded'] = p.shot(f'phone-workfold-ended-{look}-folded')
                    got = fold(False); assert got['head']['text'] == 'Claude Code 本轮已结束，后台仍有 5 个 shell 在运行' and not got['head']['cut'], got; shots[f'ended-{look}-open'] = p.shot(f'phone-workfold-ended-{look}-open')
                    fold(True); tell(one, 'wake'); p.wait("document.querySelector('#deck .dw-end .dw-live')", 15)
                ph.scheme(p, 'light'); p.phone(844, 390); time.sleep(0.5)
                got = fold(False); shots['landscape_open'] = p.shot('phone-workfold-landscape-open'); got = fold(True); assert got['gap'] <= 1 and got['head']['spread'] <= 3, got
                shots['landscape'] = p.shot('phone-workfold-landscape')
                # A retried request says a whole sentence: the count's words go, the time and the number stay.
                p.phone(320, 568); tell(one, 'retry'); p.wait("document.querySelector('#deck .dw-live.retry')", 20); time.sleep(0.4)
                tight = strip(); out['tight'] = tight; shots['tight'] = p.shot('phone-workfold-320-retry')
                assert tight['head']['spread'] <= 3 and re.search(r'\d+s · 5$', tight['head']['text']) and tight['head']['right'] <= 320 - 14 - 40, tight
            finally:
                p.phone(); ph.scheme(p, 'light')
                p.ev("(function(){localStorage.removeItem('fugue.deck.workFolded');window._wbPrefs.set({language:null});return 1})()"); time.sleep(0.5)
                p.wait("document.documentElement.lang.indexOf('zh')!==0&&window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 30); time.sleep(0.8)
            return {**out, **shots}

        check('workfoldlook', work_fold_look)

        def scroll_work():
            at_list(); as_safari()
            pane = log_agent('scroll-work', lambda log, cwd: working_log(log, cwd, 200), 'claude-working.py', '0.7')['pane']
            p.open_thread(pane); p.wait("window._wbDeck.state().raw>=20", 30); time.sleep(2.0)
            tools = "window._wbDeck.state().tools.length"
            r = p.rect('#deck .dw-scroll'); x, top, bottom = r[0] + r[2] / 2, r[1] + 80, r[1] + r[3] - 80
            for _ in range(2): p.do(cmd='swipe', x1=round(x), y1=round(top), x2=round(x), y2=round(bottom), ms=250, steps=12); time.sleep(0.5)
            time.sleep(1.0)
            # Every frame of 3.5 s: where the row in the middle of the view is, and what is drawn.
            watch = """(function(ms){var s=document.querySelector('#deck .dw-scroll'),r=s.getBoundingClientRect(),n=document.elementFromPoint(r.left+r.width/2,r.top+r.height/2),y=n.getBoundingClientRect().top,R={worst:0,drawn:0,frames:0},t0=performance.now();
              var m=new MutationObserver(function(q){R.drawn+=q.filter(function(x){return !x.target.closest||!x.target.closest('.dw-end');}).length;});m.observe(document.querySelector('#deck .dw-col'),{childList:true,subtree:true});
              return new Promise(function(res){(function f(){R.frames++;R.worst=Math.max(R.worst,n.isConnected?Math.abs(n.getBoundingClientRect().top-y):9999);if(performance.now()-t0<ms)requestAnimationFrame(f);else{m.disconnect();R.worst=Math.round(R.worst*10)/10;R.from_end=Math.round(GAP);res(R);}})();});})(%d)""".replace('GAP', wd.FROM_END)
            t0 = p.ev(tools); out = {'reading': p.ev(watch % 3500)}; t1 = p.ev(tools)
            out['reading']['steps_added'] = t1 - t0
            # A finger put down and moved a little, then still.
            finger('touchStart', x, top + 100)
            for i in range(1, 9): finger('touchMove', x, top + 100 + i * 5); time.sleep(0.02)
            time.sleep(0.2)
            out['finger_down'] = p.ev(watch % 2600); out['finger_down']['steps_shown'] = p.ev("Array.from(document.querySelectorAll('#deck .dw-col .dw-sh')).length") - 0
            before = out['finger_down']['steps_shown']; finger('touchEnd'); time.sleep(1.2)
            out['after_lift'] = p.ev("document.querySelectorAll('#deck .dw-col .dw-sh').length") - before
            out['shot'] = p.shot('phone-scroll-work'); as_safari(False)
            a0, d0 = out['reading'], out['finger_down']
            assert a0['steps_added'] >= 3 and a0['drawn'] > 0 and a0['from_end'] > 300, out
            assert a0['worst'] <= 1, f'a reader above the end was moved: {out}'
            assert d0['drawn'] == 0 and d0['worst'] <= 1, f'drawn under a finger: {out}'
            assert out['after_lift'] >= 2, f'what was added was not drawn after the lift: {out}'
            return out

        check('scrollwork', scroll_work)

        def clock():
            """The time beside "Thinking…" counts the whole answer: not again at each step the agent
            writes (every second here) or at an approval, but at the next answer."""
            at_list()
            pane = log_agent('clock', lambda log, cwd: working_log(log, cwd, 8), 'claude-working.py', '1', '6', '14')['pane']
            p.open_thread(pane); p.wait("document.querySelector('#deck .dw-live .t')", 30)
            seen, phases, end = [], set(), time.time() + 26
            while time.time() < end:
                t, phase = p.ev("[(document.querySelector('#deck .dw-live .t')||{}).textContent||'',window._wbPal.tree().sessions.reduce(function(a,s){s.tabs.forEach(function(t){t.panes.forEach(function(x){if(x.id===%s)a=x.activity})});return a},'')]" % json.dumps(pane))
                phases.add(phase)
                if re.fullmatch(r'\d+s', t): seen.append(int(t[:-1]))
                time.sleep(0.3)
            shot = p.shot('phone-clock')
            starts = [i for i, (a, b) in enumerate(zip(seen, seen[1:])) if b < a - 1]
            assert {'working', 'blocked', 'done'} <= phases, phases
            assert len(starts) == 1, ('it starts again once, at the second answer', seen)
            assert seen[starts[0]] >= 12 and seen[starts[0] + 1] <= 3 and seen[-1] >= 4, seen
            return {'clock': seen, 'shot': shot}

        check('clock', clock)

        def expand():
            at_list(); as_safari()
            pane = log_agent('expand', lambda log, cwd: working_log(log, cwd, 38))['pane']
            p.open_thread(pane); p.wait("window._wbDeck.state().raw>=20", 30); time.sleep(1.5)
            def press(sel, place, label):
                """The node `sel` finds nearest `place` px down the view, tapped: where it is on screen in
                every frame of the 700 ms after, and the distance from the end then."""
                at = p.ev("""(function(sel,place){var r=document.querySelector('#deck .dw-scroll').getBoundingClientRect(),best=null;
                  document.querySelectorAll(sel).forEach(function(n){var b=n.getBoundingClientRect(),y=b.top-r.top;if(b.height&&y>4&&b.bottom<r.bottom-40&&(!best||Math.abs(y-place)<Math.abs(best[1]-place)))best=[n,y];});
                  if(!best)return null;var n=best[0],b=n.getBoundingClientRect(),box=n.parentNode;while(box.children.length<2)n=box,box=box.parentNode;window._box=box;window._nth=Array.prototype.indexOf.call(box.children,n);return [b.left+Math.min(b.width/2,60),b.top+b.height/2,b.top,n.textContent.slice(0,50)]})(%s,%d)""" % (json.dumps(sel), place))
                assert at, f'{label}: no {sel} in view'
                # An opened row is drawn anew: what is at its place among its neighbours.
                p.ev("""(function(){var R=window._pr={tops:[]};
                  (function f(){if(window._pr!==R)return;R.tops.push(Math.round(window._box.children[window._nth].getBoundingClientRect().top*10)/10);requestAnimationFrame(f);})();return 1})()""")
                p.do(cmd='tap', x=round(at[0]), y=round(at[1])); time.sleep(0.7)
                got = p.ev("(function(){var t=window._pr.tops;window._pr=null;return t})()")
                return {'what': at[3], 'frames': len(got), 'moved': round(max(abs(t - at[2]) for t in got), 1), 'from_end': p.ev(wu.GAP_JS), 'height': p.ev('window._box.children[window._nth].offsetHeight')}
            out = {}
            row = '#deck .dw-col .dw-sh'
            out['open_at_end'] = a0 = press(row, 9999, 'at the end')
            assert a0['moved'] <= 1 and a0['height'] > 100 and a0['from_end'] > 40, f'a row opened at the end did not stay: {out}'
            r = p.ev("(function(){var b=window._box.children[window._nth].getBoundingClientRect();return [b.left+60,b.top+14]})()")
            p.do(cmd='tap', x=round(r[0]), y=round(r[1])); time.sleep(0.7)
            out['closed_at_end'] = {'from_end': p.ev(wu.GAP_JS), 'height': p.ev('window._box.children[window._nth].offsetHeight')}
            # Above the end.
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop-=900;return 1})()"); time.sleep(0.6)
            out['open_above'] = press(row, 250, 'above the end')
            out['shot'] = p.shot('phone-expand')
            # Folded steps: the row above them stays, "Show N more steps" becomes "Collapse N steps" below them.
            folded = log_agent('expand-fold', lambda log, cwd: fold_log(log, cwd))['pane']
            at_list(); p.open_thread(folded); p.wait("window._wbDeck.state().raw>=4", 30); time.sleep(1.2)
            fold = "(function(){var b=document.querySelector('#deck .dw-col .dw-fold'),q=b.previousElementSibling;return [b.textContent,Math.round(b.getBoundingClientRect().top),Math.round(q.getBoundingClientRect().top),b.parentNode.querySelectorAll('.dw-sh').length]})()"
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll'),b=document.querySelector('#deck .dw-col .dw-fold');s.scrollTop+=b.getBoundingClientRect().top-s.getBoundingClientRect().top-260;return 1})()"); time.sleep(0.5)
            f0 = p.ev(fold); p.ev("(function(){window._above=document.querySelector('#deck .dw-col .dw-fold').previousElementSibling;return 1})()")
            p.tap_at('#deck .dw-col .dw-fold', pause=0.6)
            f1 = p.ev(fold); above = p.ev("Math.round(window._above.getBoundingClientRect().top)")
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll'),b=document.querySelector('#deck .dw-col .dw-fold');s.scrollTop+=b.getBoundingClientRect().top-s.getBoundingClientRect().top-300;return 1})()"); time.sleep(0.5)
            f2 = p.ev(fold); p.tap_at('#deck .dw-col .dw-fold', pause=0.6); f3 = p.ev(fold)
            out['fold'] = {'folded': f0, 'open': f1, 'row_above': [f0[2], above], 'collapse_from': f2, 'collapsed': f3}
            as_safari(False)
            c0, u0, q = out['closed_at_end'], out['open_above'], out['fold']
            assert c0['height'] < 40 and c0['from_end'] <= 4, f'the row closed again, the view is not at the end: {out}'
            assert u0['moved'] <= 1 and u0['height'] > 100 and u0['from_end'] > 300, f'a row opened above the end did not stay: {out}'
            assert q['open'][3] > q['folded'][3] and abs(q['row_above'][1] - q['row_above'][0]) <= 1, f'opening folded steps moved what is above them: {out}'
            assert q['collapsed'][3] == q['folded'][3] and abs(q['collapsed'][1] - q['collapse_from'][1]) <= 1, f'collapsing steps moved the row pressed: {out}'
            return out

        check('expand', expand)

        def reads():
            """The page's readings from here on, in window._reads: what was asked, when, and what came. window._slow(request)
            may return the ms an answer is kept back for, or 'fail'."""
            p.ev("""(function(){window._slow=null;if(window._reads){window._reads.length=0;return 1;}window._reads=[];var f=window.fetch;
              window.fetch=function(u,o){var b=null;try{b=JSON.parse(o.body);}catch(_e){}if(!b||!/^deck(Transcript|Tool|Seen)$/.test(b.action))return f.apply(this,arguments);
                var r={action:b.action,pane:b.pane,tail:b.tail||0,before:b.before||0,step:b.step||'',from:performance.now(),to:0},late=window._slow&&window._slow(b);window._reads.push(r);
                if(late==='fail'){r.kind='failed';return Promise.reject(new Error('made to fail'));}
                return f(u,o).then(function(res){return new Promise(function(ok){setTimeout(ok,late||0);}).then(function(){return res.clone().json();}).then(function(j){var t=j.transcript||j.patch;r.to=performance.now();
                  r.kind=j.same?'same':j.patch?'patch':j.transcript?(j.transcript.partial?'last turns':'whole'):j.page?'page':j.tool?'tool':j.key||'ok';r.turns=t?t.turns.length:0;return res;});});};return 1})()""")
        words = lambda text, *n: p.ev("window._wbDeckConv.F(%s,%s)" % (json.dumps(text), json.dumps(n[0] if n else '')))
        def no_ahead(off=True):
            # Reading ahead off: as on a connection that saves data.
            p.ev("(function(){Object.defineProperty(navigator,'connection',{configurable:true,value:{saveData:%s}});return 1})()" % json.dumps(off))

        def last_first():
            # A long conversation not held yet: its last turns show first, at the end; the rest comes
            # above them a few turns a frame, and nothing on screen moves.
            at_list(); as_safari(); no_ahead(); reads()
            pane = log_agent('last-first', lambda log, cwd: long_turns_log(log, cwd, 45))['pane']
            p.ev("(function(){window._slow=function(b){return b.action==='deckTranscript'&&!b.tail&&!b.before?1500:0};return 1})()")
            p.open_thread(pane); p.wait("window._wbDeck.state().raw>0", 20); time.sleep(0.5)
            now = """(function(){var c=document.querySelector('#deck .dw-col'),e=c.querySelector('.dw-earlier'),t=c.querySelectorAll(':scope>.dw-turn');
              return {held:window._wbDeck.state().raw,drawn:t.length,label:e&&[e.textContent,e.disabled],from_end:%s,text:t.length?t[t.length-1].textContent.slice(0,40):''}})()""" % wu.GAP_JS
            out = {'first': p.ev(now), 'first_shot': p.shot('phone-last-turns')}
            p.ev("""(function(){var R=window._lf={tops:[],tasks:[],most:0},turn=Array.from(document.querySelectorAll('#deck .dw-col>.dw-turn')).pop(),n0=0;
              R.po=new PerformanceObserver(function(l){l.getEntries().forEach(function(e){R.tasks.push(Math.round(e.duration));});});R.po.observe({entryTypes:['longtask']});
              (function f(){if(window._lf!==R)return;var n=TURNS;R.tops.push(Math.round(turn.getBoundingClientRect().top*10)/10);R.most=Math.max(R.most,n-(n0||n));n0=n;requestAnimationFrame(f);})();return 1})()""".replace('TURNS', TURNS))
            p.do(cmd='cpu', rate=4)
            p.wait("window._wbDeck.state().raw===80&&%s===80" % TURNS, 20); time.sleep(0.6)
            p.do(cmd='cpu', rate=1)
            got = p.ev("(function(){var R=window._lf;window._lf=null;R.po.disconnect();return {frames:R.tops.length,moved:Math.max.apply(null,R.tops)-Math.min.apply(null,R.tops),most_a_frame:R.most,tasks:R.tasks}})()")
            out.update(rest=p.ev(now), while_it_came=got, reads=p.ev("window._reads.filter(function(r){return r.pane===%s&&r.action==='deckTranscript'&&r.kind!=='same'}).map(function(r){return [r.kind,r.turns,!!r.tail]})" % json.dumps(pane)))
            as_safari(False); no_ahead(False)
            f, r = out['first'], out['rest']
            assert 0 < f['held'] < 12 and f['drawn'] == f['held'] and f['label'] == [words('Loading earlier records…'), True] and f['from_end'] <= 4, f'the last turns alone at first: {out}'
            assert r['drawn'] == 80 and r['label'] == [words('Load earlier records'), False] and r['from_end'] <= 4 and r['text'] == f['text'], f'the rest did not come: {out}'
            assert got['moved'] <= 1 and got['most_a_frame'] < 60, f'the rest moved what is on screen, or came in one go: {out}'
            assert [x[0] for x in out['reads'][:2]] == ['last turns', 'patch'], out
            return out

        check('lastfirst', last_first)

        def whole_tool():
            # What a row shows only once it is opened is read then: a long output, the rest of a long
            # command and of a diff. The row stays where it is, and one that could not be read says so.
            at_list(); as_safari(); no_ahead(); reads()
            pane = log_agent('opened', opened_log)['pane']
            p.open_thread(pane); p.wait("window._wbDeck.state().raw>=2", 20); time.sleep(1.0)
            held = p.ev("JSON.stringify(window._wbDeck.state().tools)")
            tools = lambda: p.ev("window._reads.filter(function(r){return r.action==='deckTool'}).map(function(r){return r.kind})")
            def steps(i): return "document.querySelectorAll('#deck .dw-col .dw-step')[%d]" % i
            def look(i): return p.ev("(function(){var n=%s,w=n.querySelector('.dw-wait'),f=n.querySelector('.dw-dfoot');return {text:n.innerText.slice(-60),height:n.offsetHeight,top:Math.round(n.getBoundingClientRect().top),wait:w&&[w.textContent,getComputedStyle(w).visibility],foot:f&&f.textContent}})()" % steps(i))
            def center(i): p.ev("(function(){var n=%s,s=document.querySelector('#deck .dw-scroll');s.scrollTop+=n.getBoundingClientRect().top-s.getBoundingClientRect().top-200;return 1})()" % steps(i)); time.sleep(0.6)
            def tap(i, sel='.dw-sh', wait=0.0):
                # At the row's end: a file's name in it is a link of its own.
                r = p.ev("(function(){var b=%s.querySelector(%s).getBoundingClientRect();return [b.right-14,b.top+b.height/2]})()" % (steps(i), json.dumps(sel)))
                p.do(cmd='tap', x=round(r[0]), y=round(r[1])); time.sleep(wait)
            slow = lambda what: p.ev("(function(){window._slow=function(b){return b.action==='deckTool'?%s:0};return 1})()" % json.dumps(what))
            out = {}
            # A long output, its answer kept back: the row opens at once, says it is reading after a moment.
            slow(1200); center(0); top = look(0)['top']
            tap(0, wait=0.05); a = look(0); time.sleep(0.6); b = look(0)
            p.wait("%s.innerText.indexOf('LAST LINE OF THE BUILD')>=0" % steps(0), 10); c = look(0)
            out['output'] = {'at_once': a, 'later': b, 'read': c, 'asked': tools()}
            # Closed and opened again: held.
            slow(0); tap(0, wait=0.4); closed = look(0)['height']; tap(0, wait=0.3); out['again'] = {'closed': closed, 'opened': look(0), 'asked': tools()}
            tap(0, wait=0.4)
            # A long command: six lines, then the others. Closing it keeps the button where it is.
            center(1); before = len(tools()); tap(1); p.wait("!!%s.querySelector('.dw-cfoot')" % steps(1), 10); time.sleep(0.3); c0 = look(1); asked = [before, len(tools())]
            tap(1, '.dw-cfoot'); p.wait("%s.innerText.indexOf('LAST NOTE')>=0" % steps(1), 10); time.sleep(0.2); c1 = look(1); asked.append(len(tools()))
            foot = lambda i: p.ev("Math.round(%s.querySelector('.dw-cfoot').getBoundingClientRect().top)" % steps(i))
            p.ev("(function(){var n=%s.querySelector('.dw-cfoot'),s=document.querySelector('#deck .dw-scroll');s.scrollTop+=n.getBoundingClientRect().top-s.getBoundingClientRect().top-300;return 1})()" % steps(1)); time.sleep(0.6)
            f1 = foot(1); tap(1, '.dw-cfoot', wait=0.4); out['command'] = {'asked': asked, 'folded': c0, 'whole': c1, 'closed': look(1), 'foot': [f1, foot(1)]}
            center(1); tap(1, wait=0.4)
            # A script that changed a file: open by itself, with its diff and its first lines.
            center(4); p.wait("!!%s.querySelector('.dw-cfoot')" % steps(4), 10); time.sleep(0.2)
            out['script'] = {**look(4), 'lines': p.ev("%s.querySelector('.dw-shell>div>span').textContent.split('\\n').length" % steps(4)), 'diff': p.ev("%s.querySelectorAll('.dw-dl').length" % steps(4)), 'shot': p.shot('phone-script')}
            # A diff: fourteen lines, then the others.
            center(2); d0 = look(2); tap(2, '.dw-dfoot'); p.wait("%s.innerText.indexOf('LAST LINE OF THE EDIT')>=0" % steps(2), 10); time.sleep(0.2)
            out['diff'] = {'before': d0, 'after': look(2), 'lines': p.ev("%s.querySelectorAll('.dw-dl').length" % steps(2)), 'asked': tools()}
            # One that could not be read, then read by a tap on what says so.
            slow('fail'); center(3); tap(3, wait=0.7); e0 = look(3); out['shot'] = p.shot('phone-tool-not-read'); slow(0)
            tap(3, '.dw-wait'); p.wait("%s.innerText.indexOf('LAST LINE OF THE FILE')>=0" % steps(3), 10); out['failed'] = {'said': e0, 'asked': tools()}
            # In a turn read with "load earlier": no longer in the part of the log the server reads.
            at_list(); pane = log_agent('opened-earlier', lambda log, cwd: long_turns_log(log, cwd, 45))['pane']
            p.open_thread(pane); p.wait("window._wbDeck.state().raw===80&&%s===80" % TURNS, 30); time.sleep(0.8)
            p.ev("(function(){document.querySelector('#deck .dw-earlier').click();return 1})()"); p.wait("%s===90" % TURNS, 20); time.sleep(0.5)
            for _ in range(40):   # the turns on the way take their heights as they come near
                if p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=-s.scrollHeight;return %s})()" % wd.FROM_TOP) < 1 and look(0)['top'] > 0: break
                time.sleep(0.15)
            time.sleep(0.6); tap(0); p.wait("%s.innerText.indexOf('out 0.0.19')>=0" % steps(0), 10)
            out['earlier'] = p.ev("window._reads.filter(function(r){return r.action==='deckTool'}).slice(-1).map(function(r){return [r.kind,r.before>0]})[0]")
            as_safari(False); no_ahead(False)
            assert 'LAST' not in held, f'the page got what its rows do not show: {held[:300]}'
            o = out['output']
            assert o['at_once']['height'] > 40 and 'make all' in o['at_once']['text'] + o['later']['text'] and o['at_once']['wait'][1] == 'hidden', f'the row did not open at once: {out}'
            assert o['later']['wait'] == [words('Reading…'), 'visible'], f'the row did not say it was reading: {out}'
            assert o['read']['wait'] is None and o['read']['height'] > 1000 and abs(o['read']['top'] - top) <= 1 and abs(o['at_once']['top'] - top) <= 1, f'the output, or where its row is: {out}'
            assert out['again']['closed'] < 40 and out['again']['opened']['height'] > 1000 and len(out['again']['asked']) == len(o['asked']) == 1, f'opened again: {out}'
            c = out['command']
            assert c['asked'] == [1, 1, 2], f'the command is read once the rest of it is asked for: {out}'
            assert c['folded']['foot'] == words('Show the other {0} lines', 37) and c['folded']['height'] < 330 and 'LAST NOTE' not in c['folded']['text'], f'a long command: {out}'
            assert c['whole']['foot'] == words('Collapse') and c['whole']['height'] > 700 and abs(c['whole']['top'] - c['folded']['top']) <= 1, f'the whole command: {out}'
            assert c['closed']['height'] == c['folded']['height'] and abs(c['foot'][0] - c['foot'][1]) <= 1, f'the command folded again: {out}'
            assert out['script']['foot'] == words('Show the other {0} lines', 26) and out['script']['lines'] == 6 and out['script']['diff'] == 2, f'a script that changed a file: {out}'
            d = out['diff']
            assert d['before']['foot'] == words('Show the other {0} lines', 22) and d['lines'] == 36 and d['after']['foot'] == words('Collapse') and abs(d['after']['top'] - d['before']['top']) <= 1, f'the diff: {out}'
            assert out['failed']['said']['wait'] == [words('Could not read it; tap to try again'), 'visible'] and out['failed']['asked'][3] == 'failed' and out['failed']['asked'][-1] == 'tool', f'one that could not be read: {out}'
            assert out['earlier'] == ['tool', True], out
            return out

        check('wholetool', whole_tool)

        def read_ahead():
            # At the list the last turns of the conversations are read before any is opened, one at a
            # time and drawing nothing; an opened one shows without waiting for the network.
            at_list(); no_ahead(); reads()
            made = [log_agent(f'ahead-{i}', lambda log, cwd: long_turns_log(log, cwd, 45)) for i in range(3)]
            panes = [m['pane'] for m in made]
            p.ev("(function(){var R=window._ra={added:0},o=new MutationObserver(function(l){l.forEach(function(m){R.added+=m.addedNodes.length;});});o.observe(document.querySelector('#deck .dw-col'),{childList:true,subtree:true});R.o=o;return 1})()")
            of = lambda pane: "window._reads.filter(function(r){return r.pane===%s&&r.action==='deckTranscript'})" % json.dumps(pane)
            reads(); no_ahead(False)
            p.wait('&&'.join("%s.some(function(r){return r.to})" % of(x) for x in panes), 20)
            out = {'reads': p.ev("window._reads.map(function(r){return [r.action,r.kind,r.turns,!!r.tail,Math.round(r.from),Math.round(r.to)]})"), 'drawn': p.ev("(function(){var R=window._ra;R.o.disconnect();return R.added})()")}
            # Not again while nothing changes; again once the agent worked and answered.
            n = p.ev(of(panes[0]) + ".length"); time.sleep(5.5); out['still'] = [n, p.ev(of(panes[0]) + ".length")]
            p.cli('api', 'call', 'block.write', json.dumps({'block_id': made[0]['block'], 'data': 'one more thing\r'}))
            p.wait("(window._wbPal.tree().sessions.some(function(s){return s.tabs.some(function(t){return t.panes.some(function(x){return x.id===%s&&x.activity==='working'})})}))" % json.dumps(panes[0]), 10)
            p.wait("!(window._wbPal.tree().sessions.some(function(s){return s.tabs.some(function(t){return t.panes.some(function(x){return x.id===%s&&x.activity==='working'})})}))" % json.dumps(panes[0]), 15)
            time.sleep(4.0); out['worked'] = p.ev(of(panes[0]) + ".slice(%d).map(function(r){return [r.kind,r.turns,!!r.tail]})" % n)
            # Opened with the network at a standstill: its last turns are on screen with the screen itself.
            p.ev("(function(){window._slow=function(b){return b.action==='deckTranscript'?4000:0};return 1})()")
            p.ev("(function(){document.querySelector(%s).scrollIntoView({block:'center'});return 1})()" % json.dumps(p.row(panes[0]))); time.sleep(0.3)
            out['opened'] = p.ev("""(function(){var t0=performance.now();document.querySelector(%s).click();
              return {ms:Math.round(performance.now()-t0),turns:TURNS,held:window._wbDeck.state().raw,waiting:!!document.querySelector('#deck .dw-col .dw-spin'),last:document.querySelector('#deck .dw-col').textContent.slice(-40)}})()""".replace('TURNS', TURNS) % json.dumps(p.row(panes[0])))
            time.sleep(0.8); out['shot'] = p.shot('phone-read-ahead')
            p.ev("(function(){window._slow=null;return 1})()"); p.wait("window._wbDeck.state().raw===80&&%s===80" % TURNS, 20)
            asked = [r for r in out['reads'] if r[0] == 'deckTranscript' and r[3]]
            spans = sorted((r[4], r[5]) for r in asked)
            assert len(asked) >= 3 and all(r[1] == 'last turns' and r[2] < 12 for r in asked), f'the last turns of each were not read: {out}'
            assert all(b[0] >= a[1] for a, b in zip(spans, spans[1:])), f'more than one at a time: {out}'
            assert out['drawn'] == 0 and not [r for r in out['reads'] if r[0] == 'deckSeen'], f'reading ahead drew something or marked it seen: {out}'
            assert out['still'][0] == out['still'][1] and 1 <= len(out['worked']) <= 4 and all(r[1] < 12 and r[2] for r in out['worked']), f'read again without need, not when its state changed, or more than its last turns: {out}'
            assert 2 <= out['opened']['turns'] < 12 and not out['opened']['waiting'] and 'one more thing' in out['opened']['last'], f'an opened conversation waited for the network: {out}'
            return out

        check('ahead', read_ahead)

        def list_hold():
            at_list()
            made = [log_agent(f'held-{i}', lambda log, cwd: fold_log(log, cwd)) for i in range(12)]
            one, last = made[3], made[-1]
            title = lambda w, text: p.cli('window', 'rename', w['window'], text)
            named = lambda text: "window._wbPal.tree().sessions.some(function(s){return s.tabs.some(function(t){return t.title===%s})})" % json.dumps(text)
            shown = lambda w: p.ev("(function(){var n=document.querySelector(%s);return n?n.textContent:null})()" % json.dumps(p.row(w['pane'])))
            p.ev("(function(){document.querySelector(%s).scrollIntoView({block:'center'});return 1})()" % json.dumps(p.row(one['pane']))); time.sleep(0.4)
            # A title that changes: the rows stay the nodes they are.
            reads = lambda w, text: "(document.querySelector(%s)||{textContent:''}).textContent.indexOf(%s)>=0" % (json.dumps(p.row(w['pane'])), json.dumps(text))
            p.ev("(function(){window._rows=Array.from(document.querySelectorAll('#deck .dw-list .dw-row'));return 1})()")
            title(one, 'renamed once'); p.wait(reads(one, 'renamed once'), 10)
            out = {'rows': p.ev("window._rows.length"), 'rows_kept': p.ev("window._rows.filter(function(n){return n.isConnected}).length"), 'title': shown(one)}
            # A finger scrolling the list: its rows stay, no menu opens, the title comes once it lifted
            # (the page draws its list each second or so).
            r = p.rect('#deck .dw-list'); x, y = r[0] + r[2] / 2, r[1] + r[3] / 2
            finger('touchStart', x, y); finger('touchMove', x, y - 15)   # past a press at once, however slow the driver
            for i in range(3, 13): finger('touchMove', x, y - i * 6); time.sleep(0.02)
            title(one, 'renamed twice'); p.wait(named('renamed twice'), 10); time.sleep(3.0)
            out['under_finger'] = {'title': shown(one), 'menu': p.ev("!!document.querySelector('#ph-menu.show')")}
            finger('touchEnd'); time.sleep(0.5)
            out['after_lift'] = shown(one)
            # A tap on a row that is drawn again, with another title, between the finger's down and its lift.
            p.ev("(function(){document.querySelector(%s).scrollIntoView({block:'center'});return 1})()" % json.dumps(p.row(one['pane']))); time.sleep(0.6)
            r = p.rect(p.row(one['pane'])); finger('touchStart', r[0] + 90, r[1] + r[3] / 2 - 8)
            out['title_mid_tap'] = p.ev("(function(){window._wbPal.tree().sessions.forEach(function(s){s.tabs.forEach(function(t){if(t.title==='renamed twice')t.title='renamed under a tap';});});window._wbDeck._redrawList();return document.querySelector(%s).textContent})()" % json.dumps(p.row(one['pane'])))
            finger('touchEnd'); time.sleep(0.8)
            st = p.st(); out['tap'] = {'screen': st['screen'], 'right_one': st['pane'] == one['pane']}
            assert out['rows'] >= 12 and out['rows_kept'] == out['rows'] and 'renamed once' in out['title'], f'a title that changed made the rows anew: {out}'
            assert 'renamed once' in out['under_finger']['title'] and not out['under_finger']['menu'], f'the list was drawn under a finger: {out}'
            assert 'renamed twice' in out['after_lift'], f'the title was not drawn after the lift: {out}'
            assert out['tap'] == {'screen': 'thread', 'right_one': True}, f'the tap was lost: {out}'
            assert 'renamed under a tap' in out['title_mid_tap'], out
            return out

        check('listhold', list_hold)

        def swipe_back():
            """The left-edge swipe back (user report 2026-12-20 on build 854: a lock and a flash).
            In an iOS browser tab (navigator.standalone false) the browser has its own edge swipe
            back: the page's edge strip is not there, so a touch at the edge drags nothing and the
            page calls no history.back(); the browser's back (history.back() here) shows the list at
            once. Where the strip stays (a home-screen web app, other platforms): a browser back
            arriving mid-drag ends the drag and the touch's end does not go back again; a touch the
            browser takes (touchcancel) does not go back; the strip's own swipe still goes back once."""
            at_list()
            drag = """(function(o){var e=document.querySelector('#deck .dp-edge'),y=Math.round(innerHeight/2),d=document.getElementById('deck');
              function T(x){return new Touch({identifier:9,target:e,clientX:x,clientY:y,pageX:x,pageY:y,screenX:x,screenY:y});}
              function fire(type,x){var t=T(x);e.dispatchEvent(new TouchEvent(type,{bubbles:true,cancelable:true,touches:type==='touchend'||type==='touchcancel'?[]:[t],targetTouches:type==='touchend'||type==='touchcancel'?[]:[t],changedTouches:[t]}));}
              window._backs=0;if(!window._hb){window._hb=history.back.bind(history);history.back=function(){window._backs++;return window._hb();};}
              var seen={};return new Promise(function(res){fire('touchstart',2);seen.dragging=d.classList.contains('dragging');var k=0;(function step(){k++;fire('touchmove',2+k*30);
                if(k<10){requestAnimationFrame(step);return;}
                var go=function(){fire(o.end,302);setTimeout(function(){res({draggingAtStart:seen.dragging,draggingAfter:d.classList.contains('dragging'),backs:window._backs,screen:window._wbDeck.state().screen});},500);};
                if(o.popFirst){window._hb();setTimeout(function(){seen.draggingAfterPop=d.classList.contains('dragging');seen.screenAfterPop=window._wbDeck.state().screen;go();},300);}else go();})();
              }).then(function(r){r.draggingAfterPop=seen.draggingAfterPop;r.screenAfterPop=seen.screenAfterPop;return r;});})(%s)"""
            out = {}
            # The strip's own cases (navigator.standalone undefined in Chrome: as a home-screen app).
            p.open_thread(a); time.sleep(0.6)
            out['strip'] = p.ev("getComputedStyle(document.querySelector('#deck .dp-edge')).display")
            out['browser_back_mid_drag'] = m = p.ev(drag % json.dumps({'end': 'touchend', 'popFirst': True})); time.sleep(0.5)
            assert m['draggingAtStart'] and m['draggingAfterPop'] is False and m['screenAfterPop'] == 'list' and m['backs'] == 0 and not m['draggingAfter'], f'a browser back during the strip drag: {out}'
            p.open_thread(a); time.sleep(0.6)
            out['taken_by_browser'] = t = p.ev(drag % json.dumps({'end': 'touchcancel', 'popFirst': False})); time.sleep(0.3)
            # (The page going back here too, the browser's own back below left the page: two back.)
            assert t['draggingAtStart'] and not t['draggingAfter'] and t['backs'] == 0 and t['screen'] == 'thread', f'a touch the browser took went back: {out}'
            out['taken_then_browser_back'] = p.ev("(function(){window._hb();return new Promise(function(r){setTimeout(function(){r({screen:window._wbDeck.state().screen,dragging:document.getElementById('deck').classList.contains('dragging'),backs:window._backs});},500);});})()")
            p.open_thread(a); time.sleep(0.6)
            out['strip_swipe'] = p.ev(drag % json.dumps({'end': 'touchend', 'popFirst': False})); time.sleep(0.5)
            # An iOS Safari tab.
            ident = p.do(cmd='init', source="Object.defineProperty(navigator,'standalone',{get:function(){return false},configurable:true});")
            try:
                p.do(cmd='reload'); p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 30)
                p.wait("document.querySelector('#deck .dw-list .dw-row')", 30); time.sleep(0.8)
                p.open_thread(a); time.sleep(0.6)
                tab = {'strip': p.ev("getComputedStyle(document.querySelector('#deck .dp-edge')).display")}
                p.ev("(function(){window._backs=0;window._hb=history.back.bind(history);history.back=function(){window._backs++;return window._hb();};return 1})()")
                p.do(cmd='swipe', x1=2, y1=420, x2=320, y2=424, ms=260, steps=14); time.sleep(0.7)
                tab['after_edge_touch'] = p.ev("({screen:window._wbDeck.state().screen,dragging:document.getElementById('deck').classList.contains('dragging'),backs:window._backs})")
                # The browser's back: the list at once (the next frame), without the page's slide.
                tab['browser_back'] = p.ev("""(function(){var d=document.getElementById('deck');window._hb();return new Promise(function(r){window.addEventListener('popstate',function(){requestAnimationFrame(function(){
                  var m=getComputedStyle(d.querySelector('.dw-main')),sd=getComputedStyle(d.querySelector('.dw-side'));r({screen:window._wbDeck.state().screen,mainTransform:m.transform,sideTransform:sd.transform,sideTransition:sd.transitionDuration,backs:window._backs});});},{once:true});});})()""")
                out['ios_tab'] = tab
            finally:
                p.do(cmd='uninit', id=ident)
                p.do(cmd='reload'); p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().phone", 30); time.sleep(0.8)
            out['shot'] = p.shot('phone-swipe-back')
            s2, ios = out['strip_swipe'], out['ios_tab']
            assert out['strip'] != 'none', out
            assert out['taken_then_browser_back']['screen'] == 'list' and out['taken_then_browser_back']['backs'] == 0, out
            assert s2['backs'] == 1 and s2['screen'] == 'list' and not s2['draggingAfter'], f"the strip's own swipe: {out}"
            assert ios['strip'] == 'none', f'the strip is there in an iOS browser tab: {out}'
            assert ios['after_edge_touch'] == {'screen': 'thread', 'dragging': False, 'backs': 0}, f'an edge touch in an iOS browser tab: {out}'
            bb = ios['browser_back']
            assert bb['screen'] == 'list' and bb['backs'] == 0 and bb['mainTransform'].startswith('matrix(1, 0, 0, 1, 3'), f"the browser's back did not show the list at once: {out}"
            return out

        check('swipeback', swipe_back)

        def swipe_snapshot():
            """Back from a short conversation opened after a long one (user report 2026-12-20 on build
            857: after Safari's swipe back the list took no input for 1-2 s). iOS Safari's swipe back
            covers the page with the picture of the list it took when the conversation's history entry
            was pushed, and takes it away once the page's render tree is at least half the size it had
            then, else after a 3 s watchdog (WebKit's ViewGestureController; on the iOS Simulator the
            picture stayed 2.5 s after the swipe, its log naming RenderTreeSizeThreshold). Pushed at
            once on the tap, that size still counted the long conversation left in the page. Headless
            Chrome has no such picture, so this checks the cause, elements standing in for renderers:
            at the push, the conversation being opened is in the page and a frame was drawn after it
            went in; back at the list, the page is more than half the size it was at the push."""
            at_list()
            big = wu.long_thread(p, 'snap-long', 'proj-snap-long')
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(big['pane']), 20)
            p.open_thread(big['pane'])
            p.wait("window._wbDeck.state().raw>=40&&document.querySelectorAll('#deck .dw-col .dw-codeblock').length>=40", 30)
            time.sleep(1.0)
            long_els = p.ev("document.getElementsByTagName('*').length")
            p.tap_at('#deck .dp-back', pause=1.0)
            # Every push from here on: the page's size then, and the frames since the conversation last changed.
            p.ev("""(function(){var col=document.querySelector('#deck .dw-col'),R=window._ps={pushes:[],frame:0,colFrame:-1};
              new MutationObserver(function(){R.colFrame=R.frame;}).observe(col,{childList:true,subtree:true,characterData:true});
              (function f(){R.frame++;if(window._ps===R)requestAnimationFrame(f);})();
              var ps=window._ps0||(window._ps0=history.pushState);history.pushState=function(){R.pushes.push({els:document.getElementsByTagName('*').length,framesSinceDraw:R.colFrame<0?null:R.frame-R.colFrame});return ps.apply(this,arguments);};return 1})()""")
            p.open_thread(b); time.sleep(1.0)
            thread_els = p.ev("document.getElementsByTagName('*').length")
            # The browser's back (as Safari's swipe ends: popstate), then the list.
            p.ev("(function(){history.back();return 1})()")
            p.wait("window._wbDeck.state().screen==='list'", 10); time.sleep(0.8)
            back_els = p.ev("document.getElementsByTagName('*').length")
            pushes = p.ev("(function(){var R=window._ps;history.pushState=window._ps0;window._ps=null;return R.pushes})()")
            out = {'long_conversation_elements': long_els, 'pushes': pushes, 'short_conversation_elements': thread_els, 'back_elements': back_els, 'shot': p.shot('phone-swipe-snapshot')}
            assert long_els > 4000 and len(pushes) == 1, out
            push = pushes[0]
            assert push['framesSinceDraw'] is not None and push['framesSinceDraw'] >= 1, f'the entry was pushed before a frame drew the conversation opened: {out}'
            assert back_els * 2 > push['els'], f'back at the list the page is under half its size at the push (Safari keeps its picture 3 s): {out}'
            return out

        check('swipesnap', swipe_snapshot)

        def diag():
            """Every return to the list keeps a short record (the phone's diagnostics, for a lock seen
            on a phone): kept in localStorage with timings and labels only; one that looks like a lock
            goes to the server's web-diag.jsonl at once; Settings ▸ Send Diagnostics sends them all."""
            at_list()
            touch = "(function(){var t=new Touch({identifier:7,target:document.body,clientX:200,clientY:400});document.body.dispatchEvent(new TouchEvent('touchstart',{bubbles:true,touches:[t],changedTouches:[t]}));return 1})()"
            records = "(function(){try{return JSON.parse(localStorage.getItem('fugue.deck.diag')||'[]')}catch(e){return []}})()"
            # A record still open (a return of an earlier check) closes with its heartbeat and a touch.
            time.sleep(3.2); p.ev(touch); time.sleep(0.3)
            p.ev("(function(){localStorage.removeItem('fugue.deck.diag');return 1})()")
            # The back button, a touch 0.5 s later: the record closes after its 3 s heartbeat.
            p.open_thread(a); time.sleep(0.8)
            p.tap_at('#deck .dp-back', pause=0)
            time.sleep(0.5); p.ev(touch)
            p.wait("(%s).length>=1" % records, 8)
            first = p.ev(records)[0]
            # The browser's back with a 400 ms task of the page's own soon after (no label: not one of
            # the functions it times): a lock, sent at once.
            p.open_thread(a); time.sleep(0.8)
            diag_file = p.state_dir / 'web-diag.jsonl'
            before = len(diag_file.read_text().splitlines()) if diag_file.exists() else 0
            p.ev("(function(){history.back();setTimeout(function(){var t=performance.now();while(performance.now()-t<400){}},300);return 1})()")
            time.sleep(1.5); p.ev(touch)
            p.wait("(%s).length>=2" % records, 8)
            second = p.ev(records)[1]
            deadline = time.time() + 8
            while time.time() < deadline and not (diag_file.exists() and len(diag_file.read_text().splitlines()) > before): time.sleep(0.2)
            sent = [json.loads(l) for l in diag_file.read_text().splitlines()] if diag_file.exists() else []
            # Settings ▸ Send Diagnostics: both records.
            p.ev("(function(){window._wbOpenSettings();return 1})()")
            p.wait("window._wbSettingsPanel&&window._wbSettingsPanel.isOpen()", 10); time.sleep(0.5)
            settings_row(p, 'Send Diagnostics')
            p.wait("Array.from(document.querySelectorAll('#set-sheet .ss-page:last-child .ss-row')).some(function(r){return r.querySelector('.ss-l').textContent==='Send Diagnostics'&&/Sent 2/.test(r.textContent)})", 10)
            p.ev("(function(){window._wbSettingsPanel.close();return 1})()"); time.sleep(0.4)
            all_sent = [json.loads(l) for l in diag_file.read_text().splitlines()]
            text = json.dumps([first, second, all_sent])
            out = {'button_return': first, 'lock_return': second, 'sent_at_once': len(sent) - before, 'lines': len(all_sent)}
            assert first['how'] == 'button' and first['handler'] is not None and first['frames'] > 20 and first['f0'] is not None, out
            assert 400 <= first['touch'] <= 800 and first['backEls'] > 0 and first['pushEls'] > 0 and 'renderSide' in first['sum'] and first['lock'] == 0, out
            assert second['how'] == 'popstate' and second['maxGap'] >= 380 and any(g[1] >= 380 for g in second['gaps']) and second['lock'] == 1, out
            assert len(sent) - before == 1 and sent[-1]['report']['how'] == 'popstate' and sent[-1]['report']['lock'] == 1 and sent[-1]['received'], out
            assert len(all_sent) == len(sent) + 2 and [l['report']['how'] for l in all_sent[-2:]] == ['button', 'popstate'], out
            # Timings and labels only: no pane, title or conversation text.
            for word in (a, b, 'deck-check', 'other-work', 'Say hello', 'proj-a'):
                assert word not in text, (word, out)
            return out

        check('diag', diag)

        def first_list():
            # When a list shows its first row, from the navigation on, with the answers of `/nav`
            # held back until HOLD ms (each request goes out at once).
            HOLD = 3000
            watch = ("(function(){if(window!==top)return;var F=window.__first={sent:0,answered:0},f=window.fetch;"
                     "window.fetch=function(u,o){var r=f.apply(this,arguments);if(!/\\/nav(\\?|$)/.test(String(u))||o&&o.method&&o.method!=='GET')return r;F.sent=F.sent||Math.round(performance.now());"
                     "return r.then(function(x){return new Promise(function(y){setTimeout(function(){F.answered=F.answered||Math.round(performance.now());y(x)},Math.max(0,%d-performance.now()))})})};"
                     "(function g(){var l=document.querySelectorAll(document.body&&document.body.classList.contains('deck-mode')?'#deck .dw-list .dw-row':'#nav-panel .dw-row');"
                     "if(l.length&&l[0].getBoundingClientRect().height>1&&l[0].checkVisibility()){F.list=Math.round(performance.now());F.rows=l.length;return}requestAnimationFrame(g)})()})()") % HOLD
            own = "(function(){%s;return 1})()"
            hold = p.do(cmd='init', source=watch)
            out = {}

            def load(name, **command):
                p.ev("(function(){window.__left=1;return 1})()")
                p.do(**command)
                p.wait("!window.__left&&window.__first&&window.__first.list", 12)
                out[name] = p.ev("Object.assign({path:location.pathname,entries:performance.getEntriesByType('navigation')[0].redirectCount},window.__first)")
                return out[name]
            try:
                p.ev(own % "localStorage.setItem('fugue.wt.mode','deck')")
                for name, command in (('reload', {'cmd': 'reload'}), ('entry', {'cmd': 'nav', 'url': f'http://127.0.0.1:{p.port}/w'})):
                    r = load(name, **command)
                    assert r['list'] < HOLD - 500 and not r['answered'] and r['rows'] >= 3, (name, r)
                    assert re.fullmatch(r'/s/[0-9a-f-]{36}', r['path']) and r['entries'] == 0, (name, r)
                # A browser that wants the tabs' own titles: the page's tree has the generated ones.
                p.ev(own % "localStorage.setItem('fugue.wt.prefs.local.phone','{\"preferGeneratedTitles\":false}')")
                r = load('titles', cmd='reload')
                assert r['answered'] and r['answered'] <= r['list'] <= r['answered'] + 600, ('drawn as its tree arrives', r)
                p.ev(own % "localStorage.removeItem('fugue.wt.prefs.local.phone')")
                # Terminal mode, reloaded at its tabs.
                p.ev(own % "localStorage.setItem('fugue.wt.mode','terminal')"); load_at = "window._wbTermScreen&&document.querySelector('#nav-panel')"
                p.do(cmd='reload'); p.wait(load_at, 20); time.sleep(0.5)
                p.ev(own % "window._wbTermScreen('list',{still:true});history.replaceState({fugueTerm:'list'},'')")
                r = load('terminal', cmd='reload')
                assert r['list'] < HOLD - 500 and not r['answered'] and r['rows'] >= 3, ('terminal', r)
                return out
            finally:
                p.do(cmd='uninit', id=hold)
                p.ev(own % "localStorage.removeItem('fugue.wt.prefs.local.phone')")
                p.deck_on()

        check('firstlist', first_list)
    finally:
        try: p.down()
        except Exception: pass
        (out / 'report.json').write_text(json.dumps(results, indent=2, ensure_ascii=False))
    print(f'Report: {out}')
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
