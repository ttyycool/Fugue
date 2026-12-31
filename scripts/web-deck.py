#!/usr/bin/env python3
"""Deck mode of the Web Shell page against Fugue Agents, on a scratch server.

Built on web-phone.py (its scratch fugue-server, Web Shell and CDP-driven headless browser), with a
desktop-size page (1280x800 at 2x) and a scratch HOME for the server. A stub agent stands in for
Claude Code: a Python script that reports itself as `claude-code` (OSC 7501), keeps a synthetic
Claude Code log under the scratch HOME's ~/.claude/projects (never the user's), and answers each
line typed into it by appending a prompt and an answer to that log.

Checks:
  switch      the switch at the top left: Terminal ⇄ Agents (its tooltip 终端 / 对话 on a Chinese page),
              remembered by the browser across a reload; Terminal mode shows the tab Deck had selected
  sidebar     the threads: tabs with an agent, by session; a shell tab is not one
  parity      the page's conversation equals the server's block.deck_transcript and Fugue Agents' own
              reading of the same log (DeckLocalTrackAReader, through the Swift probe test
              DeckWebParityProbeTests): [kind, text] per turn, and every step with its tool's
              output, exit code, duration, diff, to-dos and subagent log; captures of both, light
              and dark
  render      markdown (table, highlighted code block, list), the folded thinking and tool rows
              (exit badge, diff opened, to-dos, result summaries, a subagent's steps), a prompt's
              image, a slash command's output, an interrupt, the goal card in Deck's words
  earlier     a log longer than the 4 MB Deck reads at once: "加载更早的记录" back to its start
  perf        a 600-turn conversation: load, scroll, a keystroke's echo in the composer
  seen        showing a conversation marks the tab's report seen
  remote      a remote host's agent tab (a second scratch server over HTTP): its conversation read on
              the host, drawn the same way, its prompt's image fetched from the host
  retry       Claude Code's "Waiting for API response · will retry" line shows in the working strip
  background  Claude Code waiting on background subagents (nested) and a shell: the strip under the
              conversation, each subagent's whole conversation over the window (from the strip and
              from 查看完整过程), the work still running after the turn; Deck's own strip and sheet
  cursor      a Cursor chat (store.db held open by cursor-agent): the server's reading equals Fugue
              Deck's (DeckWebCursorProbeTests), drawn with its tools and image, its earlier page
  carried     after a handoff, the earlier agent's turns stay above the new agent's with "A → B"
  agy         the same for an Antigravity transcript (presence lock held by agy)
  preview     an agent with no log the server reads: the terminal's screen, live, as Deck shows it
  quotes      a prompt sent with quotes shows them as cards; one sent with a handoff, its request
  scroll      the button to the end of the conversation, and a thread's place kept across a switch
  images      image files named by path in a prompt and its answer: under the answer wherever they
              are, under the prompt only one inside the conversation's folder (web-deck-images.py
              has the rest)
  composer    a prompt typed in Deck mode reaches the agent (pending, then in the conversation with
              its answer); one sent while the agent works shows as queued first; updates come as
              patches
  inputbox    a message goes to a Claude Code whose input box shows a grey suggestion of its own, and
              to one holding lines typed there with the cursor in front of them (emptied first),
              both with scrollback above the screen; refused, and kept, by a box that takes no key
  picker      the model picker on a Codex thread (a stub `codex` lists twelve models, five with Fast;
              the thread stood in as one on the server's app-server): placed once over the model
              button at a fixed size, the same box after every pick; picks (a model low in the
              list after Show more, an effort, ⌘2) apply without closing and keep the list's
              scroll; hover never changes the right column; a star keeps the order; no Plan row;
              the speed bar (Standard | ⚡ Fast) follows the selection, ⚡ on the model button, the
              next prompt carries the speed until the thread reports it; disabled for a Codex
              not on the app-server; a click outside, the button again and Esc close it
  agymodel    an agy thread (a stub `agy` handing its status payload to `fugue __internal
              statusline`, a HUD that names no model, and `agy models` for the catalog): the model
              button and context show what agy reports, not the list's default; the picker marks it
              and is not locked; an effort and a model picked are typed as `/effort` and `/model`,
              and the button follows agy's report after
  cursor      a Cursor thread while its agent works (a stub `cursor-agent` keeping Cursor's chat
              store under the scratch HOME, redrawing its screen as Ink does): what each poll
              redraws (turn nodes made anew, nodes added, scroll position) and the sidebar

Writes reports/web-deck/<timestamp>/ (or --out): web-*.png, deck-*.png (Fugue Agents' rows),
report.json. Everything it started is stopped at the end.

Usage:
  python3 scripts/web-deck.py --server <fugue-server> --cli <fugue> [--page apps/web/index.html]
  python3 scripts/web-deck.py ... --no-swift      # skip Fugue Agents' side (no `swift test`)
  python3 scripts/web-deck.py ... --lang en       # the page in English (Deck mode's texts in English)
"""
import argparse, datetime, importlib.util, json, os, re, subprocess, sys, tempfile, time, traceback
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
_spec = importlib.util.spec_from_file_location('fugue_web_phone', ROOT / 'scripts/web-phone.py')
ph = importlib.util.module_from_spec(_spec)
_argv, sys.argv = sys.argv, [sys.argv[0]]
_spec.loader.exec_module(ph)
sys.argv = _argv

UA = ('Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/131.0.0.0 Safari/537.36')

# The stub agent: reports Claude Code's activity (OSC 7501), shows a goal banner on its screen, and
# for each line typed answers in its log after a moment of work.
STUB = ph.wp.RAW_INPUT_PY + r'''import base64, json, os, sys, time, uuid
log, cwd = sys.argv[1], sys.argv[2]
def osc(state):
    sys.stdout.write('\033]7501;state=%s:app=claude-code\007' % state); sys.stdout.flush()
def report(fields):
    sys.stdout.write('\033]7501;%s\007' % fields); sys.stdout.flush()
def b64(text):
    return base64.b64encode(text.encode()).decode().rstrip('=')
# Background work (Claude Code's program status records): two subagents, the second started by the
# first, and a shell, each with its own record; the subagents' logs and metas beside the session's.
SUBAGENTS = [('a7f3e1', 'Survey the web page', 'Explore', None), ('a8c2d4', 'Read the server side', 'general-purpose', 'a7f3e1')]
def start_background(waiting):
    # A clean screen: a retry line an earlier check left there would still be read as said now.
    sys.stdout.write('\033[2J\033[H'); sys.stdout.flush()
    subs = log[:-len('.jsonl')] + '/subagents'
    os.makedirs(subs, exist_ok=True)
    for aid, title, kind, parent in SUBAGENTS:
        meta = {'agentType': kind, 'description': title, 'model': 'claude-haiku-4-5'}
        if parent: meta['parentAgentId'] = parent
        open(subs + '/agent-%s.meta.json' % aid, 'w').write(json.dumps(meta))
        lines = [{'type': 'user', 'isSidechain': True, 'message': {'role': 'user', 'content': title + ': list what you find, file by file.'}},
                 {'type': 'assistant', 'isSidechain': True, 'message': {'role': 'assistant', 'content': [{'type': 'tool_use', 'id': 'toolu_%s' % aid, 'name': 'Grep', 'input': {'pattern': 'deck'}}]}},
                 {'type': 'user', 'isSidechain': True, 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': 'toolu_%s' % aid, 'content': 'palette.js\ndeck_log.rs'}]}},
                 {'type': 'assistant', 'isSidechain': True, 'message': {'role': 'assistant', 'content': [{'type': 'text', 'text': 'Found **2** files so far.'}]}}]
        with open(subs + '/agent-%s.jsonl' % aid, 'w') as f:
            for i, l in enumerate(lines):
                l.update(uuid='%s-%d' % (aid, i), parentUuid=('%s-%d' % (aid, i - 1)) if i else None, sessionId='web-deck', cwd=cwd)
                f.write(json.dumps(l) + '\n')
    if waiting:
        # Its own reply is done; it waits for the subagents (main record working, no message).
        rec({'type': 'assistant', 'message': {'role': 'assistant', 'stop_reason': 'end_turn', 'content': [{'type': 'text', 'text': 'Two explorers are on it.'}]}})
        report('state=working:app=claude-code')
        for aid, title, _, _ in SUBAGENTS:
            report('state=working:id=%s:app=claude-code:title=%s' % (aid, b64(title)))
    else:
        # The turn is over; a shell it started runs on.
        rec({'type': 'assistant', 'message': {'role': 'assistant', 'stop_reason': 'end_turn', 'content': [{'type': 'text', 'text': 'The watcher runs on.'}]}})
        report('state=working:app=claude-code:msg=%s' % b64('1 shell still running'))
    report('state=working:id=bq9x2:app=claude-code:title=%s' % b64('sleep 90'))
def stop_background():
    for aid, _, _, _ in SUBAGENTS:
        report('state=clear:id=%s' % aid)
    report('state=clear:id=bq9x2')
    osc('done')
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
sys.stdout.write('\033]0;Web Deck check\007')
print('FAKE-CLAUDE ready')
print('Goal active (3m 10s)')
osc('done')
for line in sys.stdin:
    text = line.strip()
    if not text:
        continue
    if text == 'bg stop':
        stop_background()
        continue
    osc('working')
    rec({'type': 'user', 'message': {'role': 'user', 'content': text}})
    if text.startswith('bg '):
        start_background(text == 'bg wait')
        continue
    if text.startswith('slow'):
        print('\u273b Waiting for API response \u00b7 will retry in 3s \u00b7 check your network (attempt 2/10)')
    time.sleep(3.5)
    tid = 'toolu_' + uuid.uuid4().hex[:12]
    rec({'type': 'assistant', 'message': {'role': 'assistant', 'content': [
        {'type': 'tool_use', 'id': tid, 'name': 'Bash', 'input': {'command': 'echo ' + text[:20], 'description': 'Echo'}}]}})
    rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': text}]}})
    rec({'type': 'assistant', 'message': {'role': 'assistant', 'content': [{'type': 'text', 'text': 'Done: **' + text + '**'}]}})
    print('answered: ' + text)
    osc('done')
'''

ANSWER = """## Build status

The build passes on all three targets:

| Target | Result | Time |
| --- | --- | ---: |
| FugueDeck | ok | 41 s |
| fugue-server | ok | 1 m 12 s |
| Web Shell | ok | 3 s |

Next steps:

1. Add the Deck mode tests
2. Measure the page load

```swift
let deck = DeckStore()
deck.sendPrompt("hello")
```

> Nothing was published."""


def tiny_png():
    """A 3x2 PNG, as a pasted image's bytes."""
    import struct, zlib
    def chunk(kind, data):
        return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind + data) & 0xffffffff)
    raw = b''.join(b'\x00' + b'\xff\x30\x30' * 3 for _ in range(2))
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', 3, 2, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(raw)) + chunk(b'IEND', b''))


def fixture_log(path, cwd):
    """A Claude Code log: prompts (one with an image), a thought, a remark, tool calls with their
    results (a failed command, an edit with its patch, a to-do list, a subagent with its own log),
    a slash command with its output, an interrupt, a goal and a Markdown answer."""
    import base64
    records, parent = [], None

    def rec(obj):
        nonlocal parent
        obj.update(uuid=f'fixture-{len(records) + 1}', parentUuid=parent, sessionId='web-deck', cwd=cwd,
                   timestamp='2026-12-15T10:00:00.000Z')
        parent = obj['uuid']
        records.append(json.dumps(obj))

    def tool(name, args, output, result=None, error=False):
        tid = f'toolu_fix_{len(records)}'
        rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'tool_use', 'id': tid, 'name': name, 'input': args}]}})
        r = {'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': tid, 'content': output, 'is_error': error}]}}
        if result is not None: r['toolUseResult'] = result
        rec(r)

    rec({'type': 'user', 'message': {'role': 'user', 'content': '<command-name>/goal</command-name>\n<command-args>Ship Deck mode on the web</command-args>'}})
    rec({'type': 'attachment', 'attachment': {'type': 'goal_status', 'condition': 'Ship Deck mode on the web', 'met': False, 'sentinel': True}})
    rec({'type': 'user', 'message': {'role': 'user', 'content': 'How is the build doing? Check every target.'}})
    rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [
        {'type': 'thinking', 'thinking': 'I should run the build for each target, then read the manifest to see which targets exist.', 'signature': 'x'}]}})
    tool('Bash', {'command': 'swift build 2>&1 | tail -3', 'description': 'Build'}, '\x1b[32mBuild complete!\x1b[0m (41.2s)', {'durationMs': 41230})
    tool('Read', {'file_path': cwd + '/Package.swift'}, '// swift-tools-version:6.0', {'file': {'startLine': 1, 'numLines': 3, 'totalLines': 3}})
    rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [
        {'type': 'thinking', 'thinking': 'The build passes; next I check the server and the page.\n\n', 'signature': 'x'}]}})
    tool('Bash', {'command': 'cargo build -p fugue-server', 'description': 'Build the server'}, 'Exit code 101\nerror[E0425]: cannot find value `deck`', error=True)
    tool('Edit', {'file_path': cwd + '/Sources/App/main.swift', 'old_string': 'let a = 1\nprint(a)', 'new_string': 'let a = 2\nprint(a)'},
         'The file has been updated.', {'filePath': cwd + '/Sources/App/main.swift', 'structuredPatch': [
             {'oldStart': 10, 'oldLines': 2, 'newStart': 10, 'newLines': 2, 'lines': ['-let a = 1', '+let a = 2', ' print(a)']}]})
    tool('TodoWrite', {'todos': [{'content': 'Build every target', 'status': 'completed', 'activeForm': 'Building'},
                                 {'content': 'Fix the server', 'status': 'in_progress', 'activeForm': 'Fixing'},
                                 {'content': 'Run the web tests', 'status': 'pending', 'activeForm': 'Testing'}]}, 'Todos have been modified')
    tool('Grep', {'pattern': 'deckTranscript', 'path': cwd}, 'apps/web/palette.js\nscripts/web-deck.py', {'mode': 'files_with_matches', 'numFiles': 2})
    tool('Glob', {'pattern': '**/*.swift'}, 'Sources/FugueDeck/Core/DeckStore.swift')
    tool('Read', {'file_path': cwd + '/Sources/App/main.swift', 'offset': 10, 'limit': 20}, '    10\tlet a = 2')
    tool('WebFetch', {'url': 'https://example.com/deck', 'prompt': 'What does the page say?'}, 'An example page.', {'durationMs': 1520})
    tool('Task', {'description': 'Explore the page', 'prompt': 'Find where Deck mode draws tool rows.', 'subagent_type': 'Explore'},
         [{'type': 'text', 'text': 'Tool rows are drawn in palette.js.'}],
         {'status': 'completed', 'agentId': 'a1b2c3', 'agentType': 'Explore', 'content': [{'type': 'text', 'text': 'Tool rows are drawn in palette.js.'}],
          'totalToolUseCount': 2, 'totalTokens': 1500, 'totalDurationMs': 4200})
    tool('Bash', {'command': 'sh scripts/build-web-shell.sh', 'description': 'Build the page'}, 'Wrote index.html.gz', {'durationMs': 820})
    rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': ANSWER}]}})
    rec({'type': 'user', 'message': {'role': 'user', 'content': [
        {'type': 'text', 'text': 'What is in this screenshot? [Image #1]'},
        {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/png', 'data': base64.b64encode(tiny_png()).decode()}}]}})
    rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': 'A red square.'}]}})
    rec({'type': 'user', 'message': {'role': 'user', 'content': '<command-name>/review</command-name>\n<command-message>review</command-message>\n<command-args></command-args>'}})
    rec({'type': 'user', 'message': {'role': 'user', 'content': '<local-command-stdout>Reviewed 3 files: no issues</local-command-stdout>'}})
    rec({'type': 'user', 'message': {'role': 'user', 'content': 'Start the long checks'}})
    rec({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'text', 'text': '[Request interrupted by user]'}]}})
    rec({'type': 'user', 'message': {'role': 'user', 'content': 'Thanks. Keep the tests targeted.'}})
    rec({'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': 'Will do: only the affected test classes, with `swift test --filter`.'}]}})
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('\n'.join(records) + '\n')
    # The subagent's own log, beside the conversation's.
    sub = path.with_suffix('') / 'subagents' / 'agent-a1b2c3.jsonl'
    sub.parent.mkdir(parents=True, exist_ok=True)
    sub_records = [
        {'type': 'user', 'isSidechain': True, 'message': {'role': 'user', 'content': 'Find where Deck mode draws tool rows.'}},
        {'type': 'assistant', 'isSidechain': True, 'message': {'role': 'assistant', 'content': [{'type': 'tool_use', 'id': 'toolu_sub_1', 'name': 'Grep', 'input': {'pattern': 'toolRow'}}]}},
        {'type': 'user', 'isSidechain': True, 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': 'toolu_sub_1', 'content': 'apps/web/palette.js'}]}},
        {'type': 'assistant', 'isSidechain': True, 'message': {'role': 'assistant', 'content': [{'type': 'text', 'text': 'Tool rows are drawn in palette.js.'}]}},
    ]
    for i, r in enumerate(sub_records):
        r.update(uuid=f'sub-{i}', parentUuid=f'sub-{i - 1}' if i else None, sessionId='web-deck', cwd=cwd)
    sub.write_text('\n'.join(json.dumps(r) for r in sub_records) + '\n')


def long_log(path, cwd, prompts):
    """A long conversation: `prompts` prompts, each answered after a command whose output is about
    10 KB, so the log is longer than the 4 MB Deck reads at once."""
    records, parent = [], None
    for i in range(prompts):
        for obj in ({'type': 'user', 'message': {'role': 'user', 'content': f'Step {i}: run the check'}},
                    {'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [
                        {'type': 'tool_use', 'id': f'toolu_long_{i}', 'name': 'Bash', 'input': {'command': f'./check {i}', 'description': 'Check'}}]}},
                    {'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'tool_result', 'tool_use_id': f'toolu_long_{i}',
                                                                               'content': (f'line {i} ' + 'x' * 90 + '\n') * 100}]}},
                    {'type': 'assistant', 'message': {'role': 'assistant', 'model': 'claude-opus-5-5', 'content': [{'type': 'text', 'text': f'Check {i} passed.'}]}}):
            obj.update(uuid=f'long-{len(records)}', parentUuid=parent, sessionId='web-deck-long', cwd=cwd)
            parent = obj['uuid']
            records.append(json.dumps(obj))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('\n'.join(records) + '\n')


# A stand-in for Cursor's CLI: node under the name `cursor-agent` (as Cursor's launcher runs it), its
# chat store open (Cursor's ~/.cursor/chats/<hash>/<id>/store.db: blobs, and meta's root naming the
# messages in order), its screen redrawn as Ink does 30 times a second. Each line typed is a turn: a
# user message, then an assistant message whose steps grow every 0.6 s, then its answer.
CURSOR_STUB = r'''
// Raw input, as Cursor's terminal UI reads it: the server names the pane's agent only then.
require('node:child_process').execSync('stty -icanon -echo', { stdio: 'inherit' });
const { DatabaseSync } = require('node:sqlite'); const crypto = require('node:crypto'); const fs = require('node:fs');
const [store, history] = [process.argv[2], +process.argv[3]];
const db = new DatabaseSync(store); db.exec('PRAGMA journal_mode=WAL');
db.exec('CREATE TABLE IF NOT EXISTS blobs (id TEXT PRIMARY KEY, data BLOB); CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)');
const keep = fs.openSync(store, 'r');
const ids = [];
function blob(msg) { const data = Buffer.from(JSON.stringify(msg)); const id = crypto.createHash('sha256').update(data).digest();
  db.prepare('INSERT OR REPLACE INTO blobs (id, data) VALUES (?, ?)').run(id.toString('hex'), data); return id; }
function commit() { const root = Buffer.concat(ids.flatMap(id => [Buffer.from([0x0a, 0x20]), id]));
  const rid = crypto.createHash('sha256').update(root).digest('hex');
  db.prepare('INSERT OR REPLACE INTO blobs (id, data) VALUES (?, ?)').run(rid, root);
  db.prepare('INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)').run('0', Buffer.from(JSON.stringify({ latestRootBlobId: rid })).toString('hex')); }
const user = t => ({ role: 'user', content: '<user_query>' + t + '</user_query>' });
for (let k = 0; k < history; k++) {
  ids.push(blob(user('Earlier question ' + k)));
  ids.push(blob({ role: 'assistant', content: [{ type: 'reasoning', text: 'Thinking about question ' + k }, { type: 'tool-call', toolName: 'Shell', args: { command: 'ls src/' + k } },
    { type: 'text', text: 'Answer ' + k + ':\n\n- a point\n- another point\n\n```js\nconst x = ' + k + ';\n```' }] }));
}
commit();
const out = s => process.stdout.write(s);
const osc = st => out('\x1b]7501;state=' + st + ':app=cursor-agent\x07');
let frame = 0, prev = 0, working = false, status = 'Ready';
function draw() { const cols = process.stdout.columns || 100, lines = [];
  lines.push((working ? '\u2b21 Generating' + '.'.repeat(frame % 4) : '\u2192 Cursor Agent') + '  ' + status);
  for (let i = 0; i < 6; i++) lines.push('\x1b[2m' + ('line ' + i + ' frame ' + frame + ' ').padEnd(cols - 2, '\u2500') + '\x1b[0m');
  lines.push(working ? 'ctrl+c to stop' : '/ commands \u00b7 @ files');
  let s = ''; for (let i = 0; i < prev; i++) s += '\x1b[2K' + (i < prev - 1 ? '\x1b[1A' : ''); if (prev) s += '\x1b[G';
  out(s + lines.join('\n') + '\n'); prev = lines.length + 1; frame++; }
setInterval(draw, 33);
osc('done');
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function turn(text) {
  working = true; osc('working'); ids.push(blob(user(text))); commit();
  const content = []; ids.push(null);
  for (let k = 0; k < 8; k++) {
    await sleep(600); status = 'step ' + k;
    content.push(k % 3 === 0 ? { type: 'reasoning', text: 'Considering step ' + k + ' of the task' } : { type: 'tool-call', toolName: k % 3 === 1 ? 'Read' : 'Shell', args: k % 3 === 1 ? { path: 'src/file' + k + '.ts' } : { command: 'npm test -- part' + k } });
    ids[ids.length - 1] = blob({ role: 'assistant', content: content.slice() }); commit();
  }
  await sleep(600); content.push({ type: 'text', text: 'Done: **' + text + '**' }); ids[ids.length - 1] = blob({ role: 'assistant', content }); commit();
  working = false; status = 'Ready'; osc('done');
}
let queue = Promise.resolve(); let buf = '';
process.stdin.setEncoding('utf8'); process.stdin.on('data', d => { buf += d; let i; while ((i = buf.search(/[\r\n]/)) >= 0) { const line = buf.slice(0, i).trim(); buf = buf.slice(i + 1);
  if (line) queue = queue.then(() => turn(line)); } });
'''

# The conversation's scroller runs from its end (palette.js: a column-reverse box, its scrollTop 0 at
# the end and negative above it). In the page, for that scroller `s`: how many px the view is from the
# end and from the top. A position past either end is clamped, so s.scrollTop=s.scrollHeight goes to
# the end and s.scrollTop=-s.scrollHeight to the top.
FROM_END = "(getComputedStyle(s).flexDirection==='column-reverse'?-s.scrollTop:s.scrollHeight-s.clientHeight-s.scrollTop)"
FROM_TOP = "(getComputedStyle(s).flexDirection==='column-reverse'?s.scrollHeight-s.clientHeight+s.scrollTop:s.scrollTop)"
def view_js(what): return "(function(){var s=document.querySelector('#deck .dw-scroll');return Math.round(%s)})()" % what
# The turn `y` px down the view and where it starts there: the place as its reader sees it.
def turn_at(y): return ("(function(){var r=document.querySelector('#deck .dw-scroll').getBoundingClientRect(),n=document.elementFromPoint(r.left+r.width/2,r.top+%d);n=n&&n.closest('.dw-turn');"
                        "return n?[n.textContent.slice(0,40),Math.round(n.getBoundingClientRect().top-r.top)]:null})()" % y)

# In the page: what each conversation draw replaces (wrapping the conversation's render), the nodes
# the column gets, the scroll position against the end, and sidebar rebuilds.
DECK_PROBE = r'''(function(){var C=window._wbDeckConv,col=document.querySelector('#deck .dw-col'),sc=document.querySelector('#deck .dw-scroll'),list=document.querySelector('#deck .dw-list');
var st=window.__dm={draws:[],added:0,imgs:0,jumps:0,sideRebuilds:0};
if(!C.__orig)C.__orig=C.render;
C.render=function(c,s,ctx){var before=Array.prototype.slice.call(c.children),atEnd=fromEnd(sc)<4;
  C.__orig.apply(this,arguments);var after=Array.prototype.slice.call(c.children),fresh=after.filter(function(n){return before.indexOf(n)<0;});
  st.draws.push({nodes:after.length,fresh:fresh.length,classes:fresh.map(function(n){return n.className;}),turns:s.t?s.t.turns.length:0,atEnd:atEnd});
  setTimeout(function(){if(atEnd&&fromEnd(sc)>=4)st.jumps++;},0);};
function fromEnd(s){return FROM_END;}
if(window.__dmObs)window.__dmObs.forEach(function(o){o.disconnect();});
var o1=new MutationObserver(function(ms){ms.forEach(function(m){m.addedNodes.forEach(function(n){st.added++;if(n.querySelectorAll)st.imgs+=(n.tagName==='IMG'?1:0)+n.querySelectorAll('img').length;});});});
o1.observe(col,{childList:true,subtree:true});
var o2=new MutationObserver(function(ms){if(ms.some(function(m){return m.target===list&&m.removedNodes.length;}))st.sideRebuilds++;});
o2.observe(list,{childList:true});
window.__dmObs=[o1,o2];return 1})()'''.replace('FROM_END', FROM_END)


def cursor_store(home):
    """Cursor's chat store path under the scratch HOME (the stub makes it)."""
    store = home / '.cursor/chats/0a1b2c3d/47919ce0-c42d-4b01-9e1e-9bc7002f36f4/store.db'
    store.parent.mkdir(parents=True, exist_ok=True)
    return store


def encode(cwd):
    return ''.join(c if c.isascii() and c.isalnum() else '-' for c in cwd)


class Desk(ph.Phone):
    """web-phone.py's scratch server and browser, with a scratch HOME and a desktop-size page."""

    def __init__(self, out, page=None, server=None, cli=None):
        super().__init__(out, page, server, cli)
        self.home = Path(tempfile.mkdtemp(prefix='fgdk-home-', dir='/tmp')).resolve()
        # The server's temporary files too (the composer's uploads): not the user's own $TMPDIR,
        # whose FugueDeck-pasted folder the Mac's Fugue Agents keeps.
        (self.home / 'tmp').mkdir()
        self.extra_env = {'HOME': str(self.home), 'CLAUDE_CONFIG_DIR': str(self.home / '.claude'), 'TMPDIR': str(self.home / 'tmp') + '/'}

    def up(self):
        super().up()
        self.desktop()
        return self

    def desktop(self, width=1280, height=800):
        self.do(cmd='desktop', width=width, height=height, scale=2, ua=UA)
        self.do(cmd='reload')
        self.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1', 15)
        time.sleep(0.8)

    def down(self):
        super().down()
        subprocess.run(['rm', '-rf', str(self.home)])

    def agent(self, label, name, prompts=True, long=0):
        """A session running the stub agent in a project folder of its own, with its log."""
        proj = (self.state_dir / name).resolve()
        proj.mkdir(exist_ok=True)
        log = self.home / '.claude/projects' / encode(str(proj)) / f'{name}-0000.jsonl'
        if long:
            long_log(log, str(proj), long)
        elif prompts:
            fixture_log(log, str(proj))
        else:
            log.parent.mkdir(parents=True, exist_ok=True)
            log.write_text(json.dumps({'type': 'user', 'uuid': 'u1', 'parentUuid': None, 'sessionId': 'web-deck', 'cwd': str(proj),
                                       'timestamp': '2026-12-15T10:00:00.000Z', 'message': {'role': 'user', 'content': 'Say hello'}}) + '\n')
        stub = self.state_dir / 'claude-stub.py'
        stub.write_text(STUB)
        s = json.loads(self.cli('api', 'call', 'session.create', json.dumps(
            {'label': label, 'cwd': str(proj), 'command': ['/usr/bin/python3', '-I', '-u', str(stub), str(log), str(proj)]})))
        return {'session': s['session_id'], 'block': s['windows'][0]['blocks'][0]['block_id'], 'log': log, 'proj': proj}

    def deck(self):
        return self.ev('window._wbDeck?window._wbDeck.state():null')


def page_id(block):
    return block.split(':')[-1].lower()


# The model picker's checks (here and web-phone-deck.py): the stub `codex` on the scratch server's
# PATH lists these models for `codex debug models --bundled` (the catalog), the first five with
# Codex's Fast tier; anything else it is asked prints and waits, as before.
PICKER_MODELS = [{'slug': f'gpt-x{i}', 'display_name': f'GPT-X{i}', 'default_reasoning_level': 'medium',
                  'supported_reasoning_levels': [{'effort': e} for e in ('low', 'medium', 'high', 'xhigh')],
                  **({'service_tiers': [{'id': 'priority', 'name': 'Fast', 'description': '2x speed, increased usage'}]} if i <= 5 else {})}
                 for i in range(1, 13)]

# An agent that reports itself as Codex (OSC 7501) and draws Codex's input box: what is typed
# shows in it, Enter prints it above as received (so the server's typed /model goes through).
CODEX_STUB = ph.wp.RAW_INPUT_PY + r'''import os, sys
sys.stdout.write('\033]0;codex\007\033]7501;state=done:app=codex\007')
rule = '\033[38;2;128;128;128m' + '─' * 40 + '\033[0m'
got, buf = [], ''
def draw():
    box = ('\033[1m›\033[0m ' + buf) if buf else '\033[1m›\033[0m \033[2mAsk Codex to do anything\033[0m'
    sys.stdout.write('\033[2J\033[H' + ''.join('codex got: %r\n' % g for g in got[-8:]) + '\n' + rule + '\n' + box + '\n' + rule + '\n  gpt-x1 medium · 100% context left')
    sys.stdout.flush()
draw()
while True:
    ch = os.read(0, 1024).decode('utf-8', 'replace')
    if not ch: break
    for c in ch:
        if c in '\r\n':
            if buf: got.append(buf)
            buf = ''
        elif c in '\x7f\b': buf = buf[:-1]
        elif c >= ' ': buf += c
    draw()
'''


# An agent that reports itself as Claude Code and draws its input box under a hundred rows of
# output, on the normal screen: a grey suggestion while it is empty (2.1.354 in its light theme),
# else what is typed, edited with Backspace, Delete and ⌃E. `sys.argv`: the file the messages it
# is sent go to, the suggestion, the text it starts with (the cursor in front), and `stuck` for
# one that takes no key.
CLAUDE_BOX_STUB = ph.wp.RAW_INPUT_PY + r'''import json, os, re, sys
got, hint, buf, stuck = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:] == ['stuck']
sys.stdout.write('\033]7501;state=done:app=claude-code\007' + ''.join('output %d\n' % i for i in range(100)))
rule, at, sent, rows = '\033[38;2;138;138;138m' + '─' * 40 + '\033[0m', 0, [], 0
def draw():
    global rows
    lines = buf.split('\n')
    body = ['❯ ' + (lines[0] if buf else '\033[38;2;95;95;95m' + hint + '\033[0m')] + ['  ' + l for l in lines[1:]]
    out = ('\033[%dA' % rows if rows else '') + '\r\033[J' + '\n'.join([rule] + body + [rule, '  bypass permissions on'])
    before = buf[:at].split('\n')
    up = len(lines) - len(before) + 2
    sys.stdout.write(out + '\033[%dA\r\033[%dC' % (up, 2 + len(before[-1])))
    rows = len(before)
    sys.stdout.flush()
draw()
while True:
    data = os.read(0, 4096).decode('utf-8', 'replace')
    if not data: break
    for key in [] if stuck else re.findall(r'\033\[[0-9;]*[~A-Za-z]|[\s\S]', data):
        if key in '\r\n':  # the terminal gives Enter as a line break
            if buf.strip(): sent.append(buf); open(got, 'w').write(json.dumps(sent))
            buf, at = '', 0
        elif key == '\x7f': buf, at = buf[:max(at - 1, 0)] + buf[at:], max(at - 1, 0)
        elif key == '\033[3~': buf = buf[:at] + buf[at + 1:]
        elif key == '\x05': at = (buf + '\n').index('\n', at)
        elif key[0] != '\033' and key >= ' ': buf, at = buf[:at] + key + buf[at:], at + 1
    draw()
'''


# agy's list (`agy models`): `<id> <title>` rows, an effort family per model (`parse_antigravity`).
AGY_MODELS = '\n'.join(['gemini-9-stub-%s Gemini Stub (%s)' % (e, t) for e, t in (('low', 'Low'), ('high', 'High'), ('xhigh', 'XHigh'))]
                       + ['gemini-9-other-%s Gemini 9 Other (%s)' % (e, t) for e, t in (('low', 'Low'), ('high', 'High'))]) + '\n'

# An agent that reports itself as agy (OSC 7501) and draws agy's screen: its input box (`>`
# between two rules) and, under it, a status line that names neither the model nor the level
# (whatever a user's HUD prints is not read). On every draw it hands its status payload to
# `fugue __internal statusline` (argv[1]), as agy does through the side-tap Fugue installs around
# a user's `statusLine` command. `/model <id>` and `/effort <level>` typed there switch it (a new
# model at its own default level, as agy does); anything sent shows above as received.
AGY_STUB = ph.wp.RAW_INPUT_PY + r'''import os, sys, json, subprocess
sys.stdout.write('\033]0;agy\007\033]7501;state=done:app=agy\007')
rule = '\033[38;5;8m' + '─' * 40 + '\033[0m'
titles = {'gemini-9-stub': 'Gemini Stub', 'gemini-9-other': 'Gemini 9 Other'}
words = {'low': 'Low', 'medium': 'Medium', 'high': 'High', 'xhigh': 'XHigh', 'max': 'Max'}
model, effort, got, buf = 'gemini-9-stub', 'xhigh', [], ''
def draw():
    status = '\033[96m◆ some HUD\033[0m | 📁 proj | ctx ?'
    payload = {'product': 'antigravity', 'model': {'id': model + '-' + effort, 'display_name': '%s (%s)' % (titles.get(model, model), words.get(effort, effort))},
               'context_window': {'context_window_size': 1000000, 'used_percentage': 42.0, 'current_usage': {'input_tokens': 1000, 'cache_read_tokens': 419000}}}
    subprocess.run([sys.argv[1], '__internal', 'statusline', '--agent', 'agy'], input=json.dumps(payload).encode(), capture_output=True, timeout=10)
    sys.stdout.write('\033[2J\033[H' + ''.join('agy got: %r\n' % g for g in got[-8:]) + '\n' + rule + '\n\033[94m>\033[0m' + (' ' + buf if buf else '') + '\n' + rule + '\n' + status)
    sys.stdout.flush()
draw()
while True:
    ch = os.read(0, 1024).decode('utf-8', 'replace')
    if not ch: break
    for c in ch:
        if c in '\r\n':
            if buf:
                got.append(buf)
                cmd = buf.split()
                if cmd[0] == '/model' and len(cmd) == 2: model, effort = cmd[1], 'low'
                if cmd[0] == '/effort' and len(cmd) == 2: effort = cmd[1]
            buf = ''
        elif c in '\x7f\b': buf = buf[:-1]
        elif c >= ' ': buf += c
    draw()
'''


def agy_catalog_stub(p):
    """A stub `agy` on the scratch server's PATH: its `--help` and `agy models` for the catalog."""
    models = p.state_dir / 'agy-models.txt'
    models.write_text(AGY_MODELS)
    stub = p.state_dir / 'stubs' / 'agy'
    stub.write_text("#!/bin/sh\nif [ \"$1\" = models ]; then cat '%s'; exit 0; fi\n"
                    "if [ \"$1\" = --help ]; then echo '  --effort  Reasoning effort for the current CLI session (none|low|medium|high|xhigh|max)'; exit 0; fi\n"
                    "printf \"FAKE-AGY[%%s]\\n\" \"$*\"\nexec cat\n" % models)
    stub.chmod(0o755)


def codex_catalog_stub(p):
    """Points the scratch server's `codex` stub at PICKER_MODELS (asked again with a refresh)."""
    models = p.state_dir / 'codex-models.json'
    models.write_text(json.dumps({'models': PICKER_MODELS}))
    stub = p.state_dir / 'stubs' / 'codex'
    stub.write_text("#!/bin/sh\nif [ \"$1\" = debug ]; then cat '%s'; exit 0; fi\nprintf \"FAKE-CODEX[%%s]\\n\" \"$*\"\nexec cat\n" % models)
    stub.chmod(0o755)


# The picker's box, its list's scroll, the rows' names and marks, the right column's header, the
# speed bar, as the page shows them.
PICKER_STATE_JS = ("(function(){var b=document.querySelector('#deck .dw-mp');if(!b)return null;var r=b.getBoundingClientRect(),mr=b.querySelector('.mr'),bar=b.querySelector('.mpb'),spd=b.querySelector('.spd');"
                   "return {rect:[r.left,r.top,r.width,r.height].map(function(v){return Math.round(v)}),scroll:Math.round(mr.scrollTop),"
                   "rows:Array.from(b.querySelectorAll('.mr .dw-mrow[data-k]')).map(function(n){return [n.querySelector('.n').textContent,n.classList.contains('on'),n.querySelector('.kb').textContent,n.querySelector('.st').classList.contains('on')]}),"
                   "more:!!b.querySelector('.mr .dw-mrow.more'),head:Array.from(b.querySelectorAll('.eh span')).map(function(n){return n.textContent}),"
                   "efforts:Array.from(b.querySelectorAll('.er .dw-mrow')).map(function(n){return [n.getAttribute('data-effort'),n.classList.contains('on')]}),"
                   "bar:Math.round(bar.getBoundingClientRect().height),speedShown:getComputedStyle(spd).visibility==='visible',"
                   "speeds:Array.from(spd.querySelectorAll('button')).map(function(n){return [n.getAttribute('data-speed'),n.textContent,n.classList.contains('on'),n.disabled]}),"
                   "text:b.textContent}})()")


def point_in(p, selector, text=None):
    """The centre of the element `selector` (with `text` in its `.n`), checked to be what a click there reaches."""
    r = p.ev("(function(sel,txt){var n=Array.from(document.querySelectorAll(sel)).filter(function(x){return txt==null||(x.querySelector('.n')||x).textContent===txt})[0];if(!n)return null;"
             "var r=n.getBoundingClientRect(),x=r.left+r.width/2,y=r.top+r.height/2,hit=document.elementFromPoint(x,y);return [Math.round(x),Math.round(y),!!hit&&(hit===n||n.contains(hit))]})(%s,%s)"
             % (json.dumps(selector), json.dumps(text)))
    assert r and r[2], ('not clickable', selector, text, r)
    return r[0], r[1]


def mouse_click(p, x, y, pause=0.35):
    for kind in ('mouseMoved', 'mousePressed', 'mouseReleased'):
        p.do(cmd='mouse', type=kind, x=x, y=y)
    time.sleep(pause)


def transcript(p, block):
    return json.loads(p.cli('api', 'call', 'block.deck_transcript', json.dumps({'block_id': block})))


def steps_of(turns):
    """Each turn as Deck shows it, for comparing the server's reading with Deck's: its kind, text,
    output, model and images, and its steps with their tools (the summary fields left out)."""
    out = []
    for t in turns:
        steps = [{k: v for k, v in s.items() if v is not None} for s in t.get('steps') or []]
        out.append({'id': t['id'], 'kind': t['kind'], 'text': t['text'], 'output': t.get('output'), 'model': t.get('model'),
                    'effort': t.get('effort'), 'images': t.get('images') or [], 'steps': steps})
    return out


def kinds_texts(turns):
    return [[t[0], t[1]] if isinstance(t, list) else [t['kind'], t['text']] for t in turns]


def run_swift(log, out, goal):
    env = {k: v for k, v in os.environ.items() if not k.startswith('FUGUE_')}
    env.update(FUGUE_DECK_PARITY_LOG=str(log), FUGUE_DECK_PARITY_OUT=str(out))
    if goal: env['FUGUE_DECK_PARITY_GOAL'] = json.dumps(goal)
    r = subprocess.run(['swift', 'test', '--filter', 'DeckWebParityProbeTests'], cwd=ROOT / 'apps/macos', env=env, capture_output=True, text=True, timeout=3600)
    tail = '\n'.join((r.stdout + r.stderr).strip().splitlines()[-6:])
    if r.returncode != 0: raise RuntimeError(f'swift test DeckWebParityProbeTests failed:\n{tail}')
    return json.loads((out / 'deck-turns.json').read_text()), json.loads((out / 'deck-full.json').read_text()), tail


def named_program(folder, name):
    """A program the server sees by this name (its process name): /bin/sleep, copied and signed
    again (an unsigned copy is killed; a link keeps sleep's name)."""
    path = Path(folder) / name
    if not path.exists():
        import shutil
        shutil.copy('/bin/sleep', path)
        subprocess.run(['codesign', '-s', '-', '-f', str(path)], capture_output=True, check=True)
    return path


def load_fixture(name):
    """scripts/web-deck-fixtures/<name>.py: an agent's conversation written where it keeps it."""
    spec = importlib.util.spec_from_file_location(f'web_deck_fixture_{name}', ROOT / 'scripts/web-deck-fixtures' / f'{name}.py')
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def run_swift_background(out, background, sheet):
    """Fugue Agents' own strip for the same background work, and its subagent sheet, light and dark
    (DeckWebParityProbeTests.testRenderDecksBackgroundWork)."""
    env = {k: v for k, v in os.environ.items() if not k.startswith('FUGUE_')}
    env.update(FUGUE_DECK_BG_OUT=str(out), FUGUE_DECK_BG=json.dumps(background), FUGUE_DECK_BG_SHEET=json.dumps(sheet))
    r = subprocess.run(['swift', 'test', '--filter', 'DeckWebParityProbeTests/testRenderDecksBackgroundWork'], cwd=ROOT / 'apps/macos', env=env,
                       capture_output=True, text=True, timeout=3600)
    tail = '\n'.join((r.stdout + r.stderr).strip().splitlines()[-4:])
    if r.returncode != 0: raise RuntimeError(f'swift test DeckWebParityProbeTests failed:\n{tail}')
    return tail


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--page', help='serve this file as the page (Debug fugue-server only)')
    parser.add_argument('--server', help="fugue-server binary (default: the Debug app's)")
    parser.add_argument('--cli', help="fugue CLI binary (default: the Debug app's)")
    parser.add_argument('--no-swift', action='store_true', help="skip Fugue Agents' side")
    parser.add_argument('--long', type=int, default=600, help='prompts in the long conversation (earlier, perf)')
    parser.add_argument('--lang', default='zh-Hans', choices=['zh-Hans', 'en'],
                        help="the page's language (default Chinese, as Fugue Agents shows its texts)")
    parser.add_argument('--only', action='append', help='run only this check (repeatable)')
    parser.add_argument('--out')
    args = parser.parse_args()
    out = Path(args.out) if args.out else ROOT / 'reports/web-deck' / datetime.datetime.now().strftime('%Y%m%d-%H%M%S')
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
        long_agent = p.agent('long-work', 'proj-c', long=args.long)
        shell = p.window('plain shell', main_agent['session'], '/bin/zsh', '-f')
        time.sleep(2.5)
        a, b, c = page_id(main_agent['block']), page_id(other['block']), page_id(long_agent['block'])
        p.open(main_agent['block'])
        # The page's language (the scratch server's web preference), read by the server on reload.
        p.ev("(function(){localStorage.removeItem('fugue.wt.mode');window._wbPrefs.set({language:%s});return 1})()" % json.dumps(args.lang))
        time.sleep(0.6)
        p.do(cmd='reload'); p.wait('window._wbPrimarySession&&window._wbPrimarySession.ws&&window._wbPrimarySession.ws.readyState===1', 15)
        time.sleep(1.0)

        def switch():
            before = p.ev("[document.body.classList.contains('deck-mode'),document.getElementById('mode-switch').getAttribute('data-mode'),"
                          "getComputedStyle(document.getElementById('mode-switch')).display]")
            assert before == [False, 'terminal', 'flex'], before
            names = p.ev("Array.from(document.querySelectorAll('#mode-switch button')).map(function(b){return [b.title,b.getAttribute('aria-label')]})")
            want = [['终端', '终端'], ['对话', '对话']] if args.lang == 'zh-Hans' else [['Terminal', 'Terminal'], ['Agents', 'Agents']]
            assert names == want, names
            p.shot('web-terminal-mode')
            p.ev("(function(){document.querySelector('#mode-switch [data-mode=deck]').click();return 1})()")
            p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().turns", 15)
            on = p.ev("[document.body.classList.contains('deck-mode'),localStorage.getItem('fugue.wt.mode'),getComputedStyle(document.getElementById('workspace-shell')).visibility]")
            assert on == [True, 'deck', 'hidden'], on
            # Remembered by the browser.
            p.do(cmd='reload'); p.wait("window._wbDeck&&window._wbDeck.state().on&&window._wbDeck.state().turns", 20)
            state = p.deck()
            assert state['pane'] == a, state['pane']
            # Another thread, then Terminal mode: the page shows that tab.
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % b)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(b), 10)
            p.ev("(function(){document.querySelector('#mode-switch [data-mode=terminal]').click();return 1})()")
            time.sleep(0.8)
            back = p.ev("[document.body.classList.contains('deck-mode'),document.getElementById('deck').hidden,window._wbPal.focusedPaneId(),location.pathname,localStorage.getItem('fugue.wt.mode')]")
            assert back[:3] == [False, True, b] and back[3].endswith('/' + b) and back[4] == 'terminal', back
            p.shot('web-terminal-after-deck')
            p.ev("(function(){document.querySelector('#mode-switch [data-mode=deck]').click();return 1})()")
            p.wait("window._wbDeck.state().on", 10)
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % a)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
            return {'reloaded_on': state['pane'], 'terminal_after': back}

        def sidebar():
            rows = p.deck()['rows']
            panes = [r[0] for r in rows]
            assert a in panes and b in panes and page_id(shell) not in panes, rows
            groups = p.ev("Array.from(document.querySelectorAll('#deck .dw-ghead')).map(function(n){return n.textContent})")
            assert groups == ['deck-check', 'other-work', 'long-work'], groups
            # An agent's program that has not opened its terminal UI (`claude update`: here `sleep`
            # under Claude Code's name, reading its input by the line) is no conversation: the
            # server names no agent for it, and the page does not go by the program's glyph.
            bins = p.state_dir / 'no-ui-bin'
            bins.mkdir(exist_ok=True)
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps(
                {'label': 'claude-update', 'cwd': str(p.state_dir), 'command': [str(named_program(bins, 'claude')), '600']})))
            # A stand-in agent started after it: once the page lists this one, it has drawn the tree
            # that holds both.
            later = p.agent('after-update', 'proj-u', prompts=False)
            try:
                pane = page_id(made['windows'][0]['blocks'][0]['block_id'])
                p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(page_id(later['block'])), 20)
                # Several more polls of the process, and of the tree by the page.
                time.sleep(2.0)
                update = p.ev("(function(){var out=null;window._wbPal.tree().sessions.forEach(function(s){s.tabs.forEach(function(t){t.panes.forEach(function(x){"
                              "if(x.id===%s)out=[x.icon,x.agent||null,typeof x.exited];});});});return out})()" % json.dumps(pane))
                assert update == ['claude', None, 'undefined'], update
                rows_now = p.deck()['rows']
                assert pane not in [r[0] for r in rows_now], rows_now
            finally:
                p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made['session_id']}))
                p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': later['session']}))
            return {'rows': rows, 'groups': groups, 'update': update}

        def parity():
            state = p.deck()
            server = transcript(p, main_agent['block'])
            web = kinds_texts(state['turns'])
            srv = kinds_texts(server['turns'])
            assert web == srv, {'web': web, 'server': srv}
            assert server['source'] == 'track_a_claude' and server.get('earlier_offset') is None, server.get('source')
            # What the page draws: each prompt is on the page.
            shown = p.ev("document.querySelector('#deck .dw-col').innerText")
            for kind, text in srv:
                if kind == 'user': assert text.replace(' [Image #1]', '') in shown, text
            found = {'turns': web, 'source': server['source'], 'goal': server.get('goal_state')}
            for scheme_name in ('light', 'dark'):
                ph.scheme(p, scheme_name)
                time.sleep(0.6)
                p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=-s.scrollHeight;return 1})()")
                time.sleep(0.2)
                found[f'web_{scheme_name}'] = p.shot(f'web-deck-{scheme_name}')
                p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()")
                time.sleep(0.2)
                found[f'web_{scheme_name}_end'] = p.shot(f'web-deck-{scheme_name}-end')
            ph.scheme(p, 'light')
            if not args.no_swift:
                deck, full, tail = run_swift(main_agent['log'], out, server.get('goal_state'))
                found['deck'] = deck
                found['swift'] = tail
                assert kinds_texts(deck) == web, {'deck': deck, 'web': web}
                # Every step, with its tool's output, diff, to-dos, duration: the server reads the log as Deck does.
                mine, deck_steps = steps_of(server['turns']), steps_of(full)
                for m, d in zip(mine, deck_steps):
                    assert m == d, {'server': m, 'deck': d}
                assert len(mine) == len(deck_steps)
                found['steps_equal'] = len(mine)
            return found

        def render():
            info = p.ev("""(function(){var c=document.querySelector('#deck .dw-col');return {
              tables:c.querySelectorAll('.dw-table table').length,headers:Array.from(c.querySelectorAll('.dw-table th')).map(function(n){return n.textContent}),
              code:Array.from(c.querySelectorAll('.dw-codeblock pre')).map(function(n){return n.textContent}),
              keywords:Array.from(c.querySelectorAll('.dw-codeblock pre .k')).map(function(n){return n.textContent}),
              lists:c.querySelectorAll('.dw-md .ol .li').length,names:Array.from(c.querySelectorAll('.dw-sh .nm')).map(function(n){return n.textContent}),
              folded:Array.from(c.querySelectorAll('.dw-fold')).map(function(n){return n.textContent}),
              remark:Array.from(c.querySelectorAll('.dw-remark')).map(function(n){return n.textContent}),
              badges:Array.from(c.querySelectorAll('.dw-badge')).map(function(n){return n.textContent}),
              summaries:Array.from(c.querySelectorAll('.dw-sh .rs')).map(function(n){return n.textContent}),
              durations:Array.from(c.querySelectorAll('.dw-sh .du')).map(function(n){return n.textContent}),
              diffs:Array.from(c.querySelectorAll('.dw-diff .dw-dl')).map(function(n){return n.textContent}),
              adds:Array.from(c.querySelectorAll('.dw-sh .ad')).map(function(n){return n.textContent}),
              cmd:Array.from(c.querySelectorAll('.dw-cmd')).map(function(n){return n.textContent}),
              notice:Array.from(c.querySelectorAll('.dw-notice')).map(function(n){return n.textContent}),
              images:Array.from(c.querySelectorAll('.dw-img img')).map(function(n){return n.src.slice(0,22)}),
              thoughtFont:(c.querySelector('.dw-sh .pv')?getComputedStyle(c.querySelector('.dw-sh .pv')).fontFamily:''),
              goal:(document.querySelector('#deck .dw-goal')||{}).textContent||null,bubbles:c.querySelectorAll('.dw-bubble').length}})()""")
            assert info['tables'] == 1 and info['headers'] == ['Target', 'Result', 'Time'], info
            assert info['code'] == ['let deck = DeckStore()\ndeck.sendPrompt("hello")'], info
            assert info['keywords'] == ['let'], info
            assert info['lists'] == 2 and info['bubbles'] == 4, info
            assert info['goal'] and 'Goal 进行中' in info['goal'] and 'Ship Deck mode on the web' in info['goal'] and '3m 10s' in info['goal'], info
            assert 'exit 101' in info['badges'], info
            assert '3 行' in info['summaries'] and '1/3' in info['summaries'], info
            assert '41.2s' in info['durations'], info
            assert info['adds'] == ['+1−1'] and len(info['diffs']) == 3, info
            assert any('/review' in x and 'Reviewed 3 files' in x for x in info['cmd']), info
            assert info['notice'] == ['已中断'], info
            assert info['images'] == ['data:image/png;base64,'], info
            assert 'mono' not in info['thoughtFont'].lower(), info
            assert any('展开其余' in f for f in info['folded']), info
            p.shot('web-deck-render')
            # Every step shown, the command and the subagent opened.
            p.ev("(function(){document.querySelector('#deck .dw-fold').click();return 1})()")
            time.sleep(0.2)
            p.ev("(function(){Array.from(document.querySelectorAll('#deck .dw-sh')).filter(function(h){var n=h.querySelector('.nm');return n&&(n.textContent==='Agent'||n.textContent==='Todo'||n.textContent==='Bash')}).forEach(function(h){h.click()});return 1})()")
            p.wait("(function(){var h=document.querySelector('#deck .dw-sub .hd');return h&&/1 次工具/.test(h.textContent)})()", 10)
            opened = p.ev("""(function(){var c=document.querySelector('#deck .dw-col');return {
              sub:Array.from(c.querySelectorAll('.dw-sub')).map(function(n){return n.textContent}),
              todos:Array.from(c.querySelectorAll('.dw-todos > div')).map(function(n){return [n.className,n.textContent]}),
              shell:Array.from(c.querySelectorAll('.dw-shell')).map(function(n){return n.textContent}),
              summaries:Array.from(c.querySelectorAll('.dw-sh .rs')).map(function(n){return n.textContent}),
              colored:Array.from(c.querySelectorAll('.dw-shell pre span')).map(function(n){return [n.textContent,n.style.color]})}})()""")
            assert opened['todos'] == [['completed', 'Build every target'], ['in_progress', 'Fix the server'], ['pending', 'Run the web tests']], opened
            assert any('Grep' in x and 'Tool rows are drawn' in x for x in opened['sub']), opened
            assert '2 个文件' in opened['summaries'] and 'L10–29' in opened['summaries'], opened
            assert any('error[E0425]' in x for x in opened['shell']), opened
            assert opened['colored'] and opened['colored'][0][0] == 'Build complete!' and opened['colored'][0][1], opened
            for scheme_name in ('light', 'dark'):
                ph.scheme(p, scheme_name); time.sleep(0.5)
                p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');var t=document.querySelector('#deck .dw-work');s.scrollTop+=t.getBoundingClientRect().top-s.getBoundingClientRect().top-20;return 1})()")
                time.sleep(0.3)
                p.shot(f'web-deck-open-{scheme_name}')
            ph.scheme(p, 'light')
            return {**info, 'opened': opened}

        def earlier():
            # A thread never shown: from the click to its latest 80 turns drawn (read and parsed on the server).
            cold = p.ev("""new Promise(function(res){var t0=performance.now();document.querySelector('#deck .dw-row[data-pane="%s"]').click();
              (function wait(){var s=window._wbDeck.state();if(s.pane===%s&&s.turns&&s.turns.length&&document.querySelectorAll('#deck .dw-col .dw-turn').length>=s.turns.length)
                requestAnimationFrame(function(){res(performance.now()-t0)});else setTimeout(wait,5);})();})""" % (c, json.dumps(c)))
            first = p.deck()
            assert first['earlier'] is not None and len(first['turns']) == 80, (first['earlier'], len(first['turns']))
            label = p.ev("document.querySelector('#deck .dw-earlier').textContent")
            assert label == '加载更早的记录', label
            pages = 0
            while p.deck()['earlier'] is not None:
                before = len(p.deck()['turns'])
                p.ev("(function(){document.querySelector('#deck .dw-earlier').click();return 1})()")
                p.wait("(function(){var s=window._wbDeck.state();return s.turns.length>%d||s.earlier===null})()" % before, 20)
                pages += 1
                assert pages < 20
            state = p.deck()
            texts = [t[1] for t in state['turns'] if t[0] == 'user']
            assert texts == [f'Step {i}: run the check' for i in range(args.long)], (len(texts), texts[:3])
            assert not p.ev("!!document.querySelector('#deck .dw-earlier')")
            return {'pages': pages, 'turns': len(state['turns']), 'log_bytes': long_agent['log'].stat().st_size, 'cold_load_ms': round(cold, 1)}

        def perf():
            # Load: from the click on the thread to its conversation drawn (all of it already read, then a fresh read).
            times = []
            for _ in range(3):
                p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % a)
                p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
                t = p.ev("""new Promise(function(res){var t0=performance.now();document.querySelector('#deck .dw-row[data-pane="%s"]').click();
                  (function wait(){var s=window._wbDeck.state();if(s.pane===%s&&s.turns&&document.querySelectorAll('#deck .dw-col .dw-turn').length>=s.turns.length)
                    requestAnimationFrame(function(){res(performance.now()-t0)});else setTimeout(wait,5);})();})""" % (c, json.dumps(c)))
                times.append(round(t, 1))
            # Scroll: from the end to the top and back, frame by frame.
            scroll = p.ev("""new Promise(function(res){var s=document.querySelector('#deck .dw-scroll'),frames=[],last=performance.now(),step=0,H;s.scrollTop=-s.scrollHeight;var top=s.scrollTop;s.scrollTop=s.scrollHeight;
              function f(){var now=performance.now();frames.push(now-last);last=now;step++;H=s.scrollHeight-s.clientHeight;s.scrollTop=(top<0?-H:0)+Math.abs(60-step)/60*H;
                if(step<120)requestAnimationFrame(f);else{frames.sort(function(a,b){return a-b});res({n:frames.length,median:frames[frames.length>>1],p95:frames[Math.floor(frames.length*.95)],max:frames[frames.length-1]});}}
              requestAnimationFrame(f);})""")
            # A keystroke's echo: keydown to the next frame with the text in the composer.
            p.ev("(function(){document.querySelector('#deck .dw-comp textarea').focus();return 1})()")
            p.ev("""(function(){var t=document.querySelector('#deck .dw-comp textarea');window.__echo=[];t.addEventListener('keydown',function(){var t0=performance.now();
              requestAnimationFrame(function(){window.__echo.push(performance.now()-t0)})});return 1})()""")
            for ch in 'echo check':
                p.do(cmd='key', key=ch if ch != ' ' else ' ', vk=ord(ch.upper()) if ch != ' ' else 32)
                time.sleep(0.05)
            echo = p.ev("window.__echo.slice().sort(function(a,b){return a-b})")
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.value='';t.dispatchEvent(new Event('input'));return 1})()")
            dom = p.ev("document.querySelectorAll('#deck .dw-col *').length")
            p.shot('web-deck-long')
            return {'load_ms': times, 'scroll': scroll, 'echo_ms': {'median': round(echo[len(echo) // 2], 2), 'max': round(echo[-1], 2)} if echo else None,
                    'turns': len(p.deck()['turns']), 'dom_nodes': dom}

        def seen():
            # The other agent answers a line while Deck mode shows another thread: its report is unseen.
            unseen = "(function(){var t=window._wbPal.tree(),out=null;t.sessions.forEach(function(s){s.tabs.forEach(function(tab){tab.panes.forEach(function(x){if(x.id===%s)out=x.unseen||null})})});return out})()" % json.dumps(b)
            p.cli('api', 'call', 'block.write', json.dumps({'block_id': other['block'], 'data': 'ping\r'}))
            p.wait(unseen, 20)
            before = p.ev(unseen)
            p.shot('web-deck-unseen')
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % b)
            p.wait("window._wbDeck.state().pane===%s" % json.dumps(b), 10)
            p.wait("!" + unseen, 10)
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % a)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
            return {'unseen_before': before}

        def remote():
            # A remote host (a second scratch server, over HTTP) with the stub agent and the fixture log:
            # its conversation is read on the host (block.deck_transcript there) and drawn the same way.
            rdir = Path(tempfile.mkdtemp(prefix='fgdk-r-', dir='/tmp')).resolve()
            port, token = ph.free_port(), 'deck' + os.urandom(6).hex()
            env = {'HOME': str(p.home), 'CLAUDE_CONFIG_DIR': str(p.home / '.claude'), 'PATH': '/usr/bin:/bin', 'SHELL': '/bin/zsh', 'HISTFILE': '/dev/null'}
            log = open(rdir / 'server.log', 'w')
            server = subprocess.Popen([str(p.server_bin), '--state-dir', str(rdir), '--socket', str(rdir / 's.sock'), '--http-bind', f'127.0.0.1:{port}',
                                       '--auth-token', token], env=env, stdout=log, stderr=subprocess.STDOUT, cwd='/tmp', start_new_session=True)
            log.close()
            host = None
            try:
                for _ in range(100):
                    if (rdir / 's.sock').exists(): break
                    time.sleep(0.1)
                time.sleep(0.3)
                proj = rdir / 'proj-r'
                proj.mkdir()
                rlog = p.home / '.claude/projects' / encode(str(proj)) / 'proj-r-0000.jsonl'
                fixture_log(rlog, str(proj))
                made = ph.wp.socket_rpc(rdir / 's.sock', 'session.create', {'label': 'far-work', 'cwd': str(proj), 'command': [
                    '/usr/bin/python3', '-I', '-u', str(p.state_dir / 'claude-stub.py'), str(rlog), str(proj)]})
                raw = made['windows'][0]['blocks'][0]['block_id']
                host = ph.wp.socket_rpc(p.sock, 'remote_hosts.add', {'name': 'devbox-r', 'address': f'http://127.0.0.1:{port}', 'token': token})['host']['id']
                known = json.dumps([a, b, c])
                p.wait("window._wbDeck.state().rows.some(function(r){return %s.indexOf(r[0])<0})" % known, 40)
                pane = p.ev("window._wbDeck.state().rows.filter(function(r){return %s.indexOf(r[0])<0})[0][0]" % known)
                hosts = p.ev("Array.from(document.querySelectorAll('#deck .dw-host')).map(function(n){return n.textContent})")
                p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"'+%s+'\"]').click();return 1})()" % json.dumps(pane))
                p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns&&window._wbDeck.state().turns.length>3" % json.dumps(pane), 20)
                state = p.deck()
                far = ph.wp.socket_rpc(rdir / 's.sock', 'block.deck_transcript', {'block_id': raw})
                assert kinds_texts(state['turns']) == kinds_texts(far['turns']), {'page': state['turns'], 'host': kinds_texts(far['turns'])}
                bash = [t for t in state['tools'] if t.get('exit') == 101]
                assert bash and 'error[E0425]' in (bash[0]['output'] or ''), state['tools']
                p.wait("(function(){var i=document.querySelector('#deck .dw-img img');return i&&/^data:image/.test(i.src)})()", 10)
                p.shot('web-deck-remote')
                # Links: the host's own page opens at the preview origin, which gets it through the host,
                # from its conversation and from its terminal alike; a public one as it is.
                site, site_port = rdir / 'site', ph.free_port()
                site.mkdir()
                (site / 'index.html').write_text('<title>far page</title>far page')
                web = subprocess.Popen(['/usr/bin/python3', '-I', '-m', 'http.server', str(site_port), '--bind', '127.0.0.1', '--directory', str(site)],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
                try:
                    local = f'http://127.0.0.1:{site_port}/index.html'
                    for _ in range(100):
                        if subprocess.run(['/usr/bin/curl', '-sf', '-o', '/dev/null', local]).returncode == 0: break
                        time.sleep(0.1)
                    p.ev("(function(){window._opened=[];window._realOpen=window.open;window.open=function(u){var w={location:{href:u},close:function(){w.closed=true;}};window._opened.push(w);return w;};return 1})()")
                    opened, at = {}, json.dumps(pane)
                    # Its terminal on the page: Terminal mode shows the tab Agents had selected.
                    p.ev("(function(){document.querySelector('#mode-switch [data-mode=terminal]').click();return 1})()")
                    p.wait(f"(window._wbPal.entry({at})||{{}}).session", 15)
                    for name, call in (('conversation', f"window._wbPal.openWeb({json.dumps(local)},{at},failed)"),
                                       ('terminal', f"window._wbOpenWeb({json.dumps(local)},window._wbPal.entry({at}).session)"),
                                       ('public', f"window._wbPal.openWeb('https://example.com/docs',{at},failed)")):
                        p.ev("(function(){window._opened=[];window._failed='';function failed(e){window._failed=String(e.message);}%s;return 1})()" % call)
                        p.wait("window._failed||window._opened[0]&&window._opened[0].location.href", 15)
                        assert not p.ev("window._failed"), (name, p.ev("window._failed"))
                        opened[name] = p.ev("window._opened[0].location.href")
                    assert opened['public'] == 'https://example.com/docs', opened
                    for name in ('conversation', 'terminal'):
                        assert f':{site_port}/' not in opened[name], opened
                        jar = str(rdir / f'jar-{name}')
                        page = subprocess.run(['/usr/bin/curl', '-sL', '--max-time', '15', '-c', jar, '-b', jar, opened[name]], capture_output=True, text=True).stdout
                        assert 'far page' in page, (name, page[:300])
                finally:
                    p.ev("(function(){if(window._realOpen)window.open=window._realOpen;document.querySelector('#mode-switch [data-mode=deck]').click();return 1})()")
                    web.terminate()
                return {'hosts': hosts, 'pane': pane, 'turns': len(state['turns']), 'source': state['source'], 'link': 'through the host'}
            finally:
                if host:
                    try: ph.wp.socket_rpc(p.sock, 'remote_hosts.remove', {'id': host})
                    except Exception: pass
                server.terminate()
                ph.fr.stop_scratch_servers(rdir)

        def composer():
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % a)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
            # The first prompt: shown at once (pending), then read back from the log with its answer.
            p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();return 1})()")
            p.type('Run the web tests please')
            p.enter(0)
            first = p.deck()
            # Shown at once: still pending, or (a fast agent) already read back from its log.
            assert ([q[0] for q in first['pending']] == ['Run the web tests please'] or
                    any(t[1] == 'Run the web tests please' for t in first['turns'])), first
            assert 'Run the web tests please' in p.ev("document.querySelector('#deck .dw-col').innerText")
            # While the agent works, a second prompt is queued.
            p.wait("window._wbDeck.state().activity==='working'", 10)
            p.type('Then the phone ones')
            p.enter(0)
            queued = p.deck()['pending']
            note = p.ev("Array.from(document.querySelectorAll('#deck .dw-queued')).map(function(n){return n.textContent})")
            p.shot('web-deck-queued')
            assert any(q[0] == 'Then the phone ones' and q[1] for q in queued), queued
            assert note and ('Queued' in note[-1] or '排队中' in note[-1]), note
            # Its buttons: a refused Send Now says why, Edit puts the text back into the composer.
            # The server's side is answered here (block.agent_queue is tested in fugue-conversations).
            p.ev("""(function(){var P=window._wbPal,real=P.api;window._queueAsked=[];P.api=function(m,b){
              if(!b||b.action!=='deckQueue')return real.apply(P,arguments);
              window._queueAsked.push([b.op,b.text||null]);
              return b.op==='edit'?Promise.resolve({ok:true,text:'Then the phone ones'}):Promise.reject(new Error('first'));};
              window._queueReal=function(){P.api=real;};return 1})()""")
            buttons = p.ev("Array.from(document.querySelectorAll('#deck .dw-qact button')).map(function(b){return b.textContent})")
            assert buttons in (['Edit', 'Send Now'], ['编辑', '立即发送']), buttons
            press = lambda n: p.ev("(function(){document.querySelectorAll('#deck .dw-qact button')[%d].click();return 1})()" % n)
            press(1)
            p.wait("(function(){var t=document.querySelector('#deck .dw-toast.show');return t&&/goes before this one|前面还有一条排队消息/.test(t.textContent)})()", 5)
            press(0)
            p.wait("document.querySelector('#deck .dw-comp textarea').value==='Then the phone ones'", 5)
            asked = p.ev("(function(){window._queueReal();var t=document.querySelector('#deck .dw-comp textarea');t.value='';t.dispatchEvent(new Event('input',{bubbles:true}));return window._queueAsked})()")
            assert asked == [['sendNow', 'Then the phone ones'], ['edit', None]], asked
            p.wait("(function(){var s=window._wbDeck.state();return !s.pending.length&&s.turns.some(function(t){return t[1]==='Done: **Then the phone ones**'})})()", 25)
            state = p.deck()
            texts = [t[1] for t in state['turns']]
            for want in ('Run the web tests please', 'Done: **Run the web tests please**', 'Then the phone ones', 'Done: **Then the phone ones**'):
                assert want in texts, (want, texts)
            p.wait("window._wbDeck.state().activity!=='working'", 10)
            screen = p.capture(main_agent['block'])
            assert 'answered: Run the web tests please' in screen and 'answered: Then the phone ones' in screen, screen[-400:]
            p.shot('web-deck-after-send')
            stats = p.ev("window._wbDeckConv.stats")
            assert stats['patch'] > 0, stats
            return {'first_pending': first['pending'], 'queued': queued, 'queued_note': note, 'buttons': buttons, 'turns': state['turns'][-4:], 'answers': stats}

        def inputbox():
            stub = p.state_dir / 'claude-box-stub.py'; stub.write_text(CLAUDE_BOX_STUB)
            if not p.ev("!!(window._wbDeck&&window._wbDeck.state().on)"):
                p.ev("(function(){document.querySelector('#mode-switch [data-mode=deck]').click();return 1})()")
                p.wait("window._wbDeck&&window._wbDeck.state().on", 15)
            shown = {}
            for name, args in (('suggestion', ['run the tests again', '']), ('moved back', ['', 'typed there\nsecond line']), ('stuck', ['', 'typed there', 'stuck'])):
                got = p.state_dir / f'claude-box-{name.replace(" ", "-")}.json'
                made = json.loads(p.cli('api', 'call', 'session.create', json.dumps(
                    {'label': f'box {name}', 'cwd': str(p.state_dir), 'command': ['/usr/bin/python3', '-I', '-u', str(stub), str(got), *args]})))
                pane = page_id(made['windows'][0]['blocks'][0]['block_id'])
                p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20)
                p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % pane)
                p.wait("window._wbDeck.state().pane===%s" % json.dumps(pane), 10)
                time.sleep(0.5)
                # What the desktop app reads (`block.format`, the screen alone): its closing cursor
                # position is on the box's first row, counted from the text's first line.
                vt = json.loads(p.cli('api', 'call', 'block.format', json.dumps({'block_id': made['windows'][0]['blocks'][0]['block_id'], 'format': 'vt', 'screen': True})))['output']
                row = int(re.findall(r'\x1b\[(\d+);\d+H', vt)[-1])
                assert '❯' in vt.split('\n')[row - 1] and 'output 1\r' not in vt, (row, vt[-600:])
                p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();return 1})()")
                p.type('from the page'); p.enter(0.3)
                deadline = time.time() + 10
                toast = lambda: p.ev("(function(){var t=document.querySelector('#deck .dw-toast.show');return t&&t.textContent})()")
                said = None
                while time.time() < deadline and not got.exists() and not said:
                    said = toast(); time.sleep(0.1)
                shown[name] = {'sent': json.loads(got.read_text()) if got.exists() else None, 'said': said}
                if name == 'stuck':
                    kept = p.ev("document.querySelector('#deck .dw-comp textarea').value")
                    assert said and not got.exists() and kept == 'from the page', (shown, kept)
                    p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.value='';t.dispatchEvent(new Event('input',{bubbles:true}));return 1})()")
                else:
                    assert shown[name] == {'sent': ['from the page'], 'said': None}, (name, shown[name], p.cli('api', 'call', 'block.capture', json.dumps({'block_id': made['windows'][0]['blocks'][0]['block_id']}))[-400:])
            return shown

        def picker():
            codex_catalog_stub(p)
            stub = p.state_dir / 'codex-stub.py'; stub.write_text(CODEX_STUB)
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps(
                {'label': 'codex-picker', 'cwd': str(p.state_dir), 'command': ['/usr/bin/python3', '-I', '-u', str(stub)]})))
            pane = page_id(made['windows'][0]['blocks'][0]['block_id'])
            # The page's nav requests, recorded.
            p.ev("(function(){if(window._navLog)return 1;window._navLog=[];var f=window.fetch;window.fetch=function(u,o){try{if(o&&o.body&&/\\/nav$/.test(String(u)))window._navLog.push(JSON.parse(o.body));}catch(_e){}return f.apply(this,arguments);};return 1})()")
            # A Codex thread on the server's app-server (deckScreen stood in: no real app-server runs).
            hosted = {'agent': 'codex', 'running': {'model': 'gpt-x1', 'effort': 'medium'},
                      'app_server': {'provider': 'codex', 'thread_id': 't-picker', 'model': 'gpt-x1', 'reasoning_effort': 'medium', 'phase': 'idle', 'service_tier': 'default'}}
            st = lambda: p.ev(PICKER_STATE_JS)
            names = lambda s_: [r[0] for r in s_['rows']]
            def btn():
                return p.ev("(function(){var r=document.querySelector('#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)').getBoundingClientRect();return [r.left,r.top,r.width,r.height]})()")
            try:
                # Agents mode on (it is when the checks before this one ran).
                if not p.ev("!!(window._wbDeck&&window._wbDeck.state().on)"):
                    p.ev("(function(){document.querySelector('#mode-switch [data-mode=deck]').click();return 1})()")
                    p.wait("window._wbDeck&&window._wbDeck.state().on", 15)
                p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20)
                p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % pane)
                p.wait("window._wbDeck.state().pane===%s" % json.dumps(pane), 10)
                p.ev("window._wbDeck.screen(%s)" % json.dumps(hosted)); time.sleep(0.3)
                # Opened by a click on the model button; the catalog asked again (the stub's models).
                mouse_click(p, *point_in(p, '#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)'))
                p.wait("document.querySelector('#deck .dw-mp')", 5)
                p.ev("(function(){document.querySelector('#deck .dw-mp .ms .rf').click();return 1})()")
                p.wait("!document.querySelector('#deck .dw-mp .ms .rf.busy')&&Array.from(document.querySelectorAll('#deck .dw-mp .mr .n')).some(function(n){return n.textContent==='GPT-X1'})", 60)
                time.sleep(0.3)
                s0 = st()
                b = btn()
                # A fixed box over the model button, right edges aligned, 6 px above it.
                assert s0['rect'][2:] == [528, 372], s0['rect']
                assert abs(s0['rect'][0] + 528 - (b[0] + b[2])) <= 1 and abs(s0['rect'][1] + 372 + 6 - b[1]) <= 1, (s0['rect'], b)
                # Eight rows, then Show more; ⌘1–⌘8 on them; the current model ticked; no Plan row.
                assert names(s0) == [f'GPT-X{i}' for i in range(1, 9)] and s0['more'], (p.ev('window._wbDeck.picker()'), s0['rows'])
                assert [r[2] for r in s0['rows']] == [f'⌘{i}' for i in range(1, 9)], s0['rows']
                assert [r[1] for r in s0['rows']].index(True) == 0, s0['rows']
                assert 'Plan' not in s0['text'] and '协作模式' not in s0['text'], s0['text']
                assert s0['bar'] == 40 and s0['speedShown'] and [x[0] for x in s0['speeds']] == ['default', 'priority'], s0
                assert s0['speeds'][0][2] and '⚡' in s0['speeds'][1][1] and 'Fast' in s0['speeds'][1][1], s0['speeds']
                shots = {'open': p.shot('web-picker-open')}
                # Show more: all twelve; the list scrolled to its end; a pick there keeps the scroll and the box.
                mouse_click(p, *point_in(p, '#deck .dw-mp .mr .dw-mrow.more'))
                s1 = st()
                assert names(s1) == [f'GPT-X{i}' for i in range(1, 13)] and not s1['more'] and s1['rect'] == s0['rect'], (s0['rect'], s1)
                p.ev("(function(){var m=document.querySelector('#deck .dw-mp .mr');m.scrollTop=m.scrollHeight;return 1})()"); time.sleep(0.2)
                top = st()['scroll']
                assert top > 0, top
                mouse_click(p, *point_in(p, '#deck .dw-mp .mr .dw-mrow[data-k]', 'GPT-X11'))
                s2 = st()
                assert s2 and s2['rect'] == s0['rect'] and s2['scroll'] == top, ('the picker moved, closed or scrolled', s0['rect'], s2, top)
                assert [r[0] for r in s2['rows'] if r[1]] == ['GPT-X11'] and s2['head'][-1] == 'GPT-X11', s2
                assert 'GPT-X11' in p.deck()['model'], p.deck()['model']
                # GPT-X11 offers no Fast: the bar stays, the speeds hide.
                assert s2['bar'] == 40 and not s2['speedShown'], s2
                # The pointer over other rows on its way to the efforts changes nothing there.
                for name in ('GPT-X9', 'GPT-X10'):
                    x, y = point_in(p, '#deck .dw-mp .mr .dw-mrow[data-k]', name)
                    p.do(cmd='mouse', type='mouseMoved', x=x, y=y); time.sleep(0.1)
                assert st()['head'][-1] == 'GPT-X11'
                mouse_click(p, *point_in(p, '#deck .dw-mp .er .dw-mrow[data-effort="high"]'))
                s3 = st()
                assert s3['rect'] == s0['rect'] and s3['scroll'] == top and ['high', True] in s3['efforts'] and s3['head'][-1] == 'GPT-X11', s3
                sw = p.ev("window._wbDeck.switching()")
                typed = p.ev("window._navLog.filter(function(x){return x.action==='deckSettings'}).map(function(x){return [x.model||null,x.effort||null]})")
                # The model typed once; its effort after it names that model (Codex's
                # /model <model> --reasoning=…), never the CLI's default.
                p.wait("!window._wbDeck.switching()", 30)
                typed = p.ev("window._navLog.filter(function(x){return x.action==='deckSettings'}).map(function(x){return [x.model||null,x.effort||null]})")
                assert typed in ([['gpt-x11', None], ['gpt-x11', 'high']], [['gpt-x11', 'high']]), (sw, typed)
                # A star: the row marked, nothing moves.
                x, y = point_in(p, '#deck .dw-mp .mr .dw-mrow[data-k]', 'GPT-X12')
                p.do(cmd='mouse', type='mouseMoved', x=x, y=y); time.sleep(0.15)
                mouse_click(p, *point_in(p, '#deck .dw-mp .mr .dw-mrow[data-k="codex::gpt-x12"] .st'))
                s4 = st()
                assert names(s4) == names(s2) and s4['scroll'] == top and s4['rect'] == s0['rect'] and s4['rows'][-1][3], s4
                # Back up: GPT-X3 offers Fast; ⚡ Fast picked; the model button says so.
                p.ev("(function(){document.querySelector('#deck .dw-mp .mr').scrollTop=0;return 1})()"); time.sleep(0.15)
                mouse_click(p, *point_in(p, '#deck .dw-mp .mr .dw-mrow[data-k]', 'GPT-X3'))
                s5 = st()
                assert s5['speedShown'] and s5['speeds'][0][2], s5['speeds']
                mouse_click(p, *point_in(p, '#deck .dw-mp .spd button[data-speed="priority"]'))
                s6 = st()
                assert s6['rect'] == s0['rect'] and [x_[0] for x_ in s6['speeds'] if x_[2]] == ['priority'], s6
                assert p.ev("!!document.querySelector('#deck .dw-bar .dw-ctl .fz')") and '⚡' in p.deck()['model'], p.deck()['model']
                shots['fast'] = p.shot('web-picker-fast')
                # ⌘2 picks the second row, the picker stays.
                key = p.ev("(function(){var t=document.activeElement||document.body;var e=new KeyboardEvent('keydown',{key:'2',code:'Digit2',metaKey:true,bubbles:true,cancelable:true});t.dispatchEvent(e);return e.defaultPrevented})()")
                s7 = st()
                assert key and s7 and [r[0] for r in s7['rows'] if r[1]] == ['GPT-X2'] and s7['rect'] == s0['rect'], (key, s7)
                # A click outside (on the conversation) closes it.
                mouse_click(p, 640, 160)
                assert st() is None and not p.ev("!!document.querySelector('#deck .dw-mp')")
                # The next prompt carries the speed (the app-server refuses it here: none runs),
                # once the model switches typed into the stand-in are done.
                p.wait("!window._wbDeck.switching()", 40)
                p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.focus();return 1})()")
                p.type('fast please'); p.enter(0.8)
                sent = p.ev("window._navLog.filter(function(x){return x.action==='deckAppServer'&&x.op==='prompt'}).map(function(x){return [x.text,x.speed||null]})")
                assert sent and sent[-1] == ['fast please', 'priority'], sent
                # Remembered for the tab: the picker shows Fast again; the button toggles it shut.
                mouse_click(p, *point_in(p, '#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)'))
                s8 = st()
                assert s8 and [x_[0] for x_ in s8['speeds'] if x_[2]] == ['priority'] and s8['rect'] == s0['rect'], s8
                mouse_click(p, *point_in(p, '#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)'))
                assert st() is None
                # The thread reports Fast: later prompts carry no speed.
                hosted['app_server']['service_tier'] = 'priority'
                hosted['running']['model'] = 'gpt-x2'
                p.ev("window._wbDeck.screen(%s)" % json.dumps(hosted)); time.sleep(0.3)
                p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');t.value='';t.focus();return 1})()")
                p.type('again'); p.enter(0.8)
                sent = p.ev("window._navLog.filter(function(x){return x.action==='deckAppServer'&&x.op==='prompt'}).map(function(x){return [x.text,x.speed||null]})")
                assert sent[-1] == ['again', None], sent
                assert '⚡' in p.deck()['model'], p.deck()['model']
                # A Codex not on the app-server: the speeds shown, disabled.
                del hosted['app_server']
                p.ev("window._wbDeck.screen(%s)" % json.dumps(hosted)); time.sleep(0.3)
                mouse_click(p, *point_in(p, '#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)'))
                s9 = st()
                assert s9['speedShown'] and all(x_[3] for x_ in s9['speeds']), s9['speeds']
                assert '⚡' not in p.deck()['model'] and [x_[0] for x_ in s9['speeds'] if x_[2]] == ['default'], s9['speeds']
                # Fast in its terminal (`/fast`): ⚡ here too.
                hosted['service_tier'] = 'priority'
                p.ev("window._wbDeck.screen(%s)" % json.dumps(hosted)); time.sleep(0.3)
                s10 = st()
                assert '⚡' in p.deck()['model'], p.deck()['model']
                assert [x_[0] for x_ in s10['speeds'] if x_[2]] == ['priority'] and all(x_[3] for x_ in s10['speeds']), s10['speeds']
                shots['unhosted'] = p.shot('web-picker-unhosted')
                # Esc closes it.
                p.ev("(function(){var t=document.activeElement||document.body;t.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',code:'Escape',bubbles:true,cancelable:true}));return 1})()")
                time.sleep(0.2)
                assert st() is None
                return {'open': s0, 'after_pick': {k: s2[k] for k in ('rect', 'scroll', 'head')}, 'switch_typed': typed, 'sent': sent, **shots}
            finally:
                p.ev("(function(){var t=document.querySelector('#deck .dw-comp textarea');if(t)t.value='';window._wbDeck.screen(null,true);return 1})()")
                p.ev("localStorage.removeItem('fugue.deck.favoriteModels.v1')")
                p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made['session_id']}))

        def agymodel():
            agy_catalog_stub(p)
            stub = p.state_dir / 'agy-stub.py'; stub.write_text(AGY_STUB)
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps(
                {'label': 'agy-model', 'cwd': str(p.state_dir), 'command': ['/usr/bin/python3', '-I', '-u', str(stub), str(p.cli_bin or ph.wp.cli_path())]})))
            block = made['windows'][0]['blocks'][0]['block_id']
            pane = page_id(block)
            p.ev("(function(){if(window._navLog)return 1;window._navLog=[];var f=window.fetch;window.fetch=function(u,o){try{if(o&&o.body&&/\\/nav$/.test(String(u)))window._navLog.push(JSON.parse(o.body));}catch(_e){}return f.apply(this,arguments);};return 1})()")
            st = lambda: p.ev(PICKER_STATE_JS)
            model_btn = '#deck .dw-bar .dw-ctl:not(.plus):not(.dw-perm):not(.plan)'
            settings = lambda: p.ev("window._navLog.filter(function(x){return x.action==='deckSettings'&&x.pane===%s}).map(function(x){return [x.model||null,x.effort||null]})" % json.dumps(pane))
            try:
                if not p.ev("!!(window._wbDeck&&window._wbDeck.state().on)"):
                    p.ev("(function(){document.querySelector('#mode-switch [data-mode=deck]').click();return 1})()")
                    p.wait("window._wbDeck&&window._wbDeck.state().on", 15)
                p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20)
                p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % pane)
                p.wait("window._wbDeck.state().pane===%s" % json.dumps(pane), 10)
                # What agy hands its status line, not the list's default (Low), nor the HUD's text.
                p.wait("/Gemini Stub/.test(window._wbDeck.state().model)&&/Extra High|超高/.test(window._wbDeck.state().model)", 20)
                shown = p.deck()['model']
                # Its context as agy counts it (42% of its ceiling), not tokens over a guessed window.
                p.wait("(function(){var c=document.querySelector('#deck .dw-ctx');return c&&!c.hidden&&/42%/.test(c.textContent)})()", 20)
                # The picker, its list read again (the stub's models): agy's row marked, its level too, nothing locked.
                mouse_click(p, *point_in(p, model_btn))
                p.wait("document.querySelector('#deck .dw-mp')", 5)
                p.ev("(function(){document.querySelector('#deck .dw-mp .ms .rf').click();return 1})()")
                p.wait("!document.querySelector('#deck .dw-mp .ms .rf.busy')&&Array.from(document.querySelectorAll('#deck .dw-mp .mr .n')).some(function(n){return n.textContent==='Gemini 9 Other'})", 60)
                time.sleep(0.3)
                s0 = st()
                assert [r[0] for r in s0['rows'] if r[1]] == ['Gemini Stub'], s0['rows']
                assert ['xhigh', True] in s0['efforts'], s0['efforts']
                assert not p.ev("!!document.querySelector('#deck .dw-mp .mr .dw-mrow.off')"), 'agy rows locked'
                tip = p.ev("document.querySelector(%s).getAttribute('data-tip')||document.querySelector(%s).title||''" % (json.dumps(model_btn), json.dumps(model_btn)))
                assert 'can’t switch' not in tip and '不能切换' not in tip, tip
                shot_open = p.shot('web-agy-picker')
                # A level: `/effort high` typed; the button follows the status line.
                mouse_click(p, *point_in(p, '#deck .dw-mp .er .dw-mrow[data-effort="high"]'))
                p.wait("!window._wbDeck.switching()", 30)
                assert settings() == [[None, 'high']], settings()
                deadline = time.monotonic() + 15
                while "agy got: '/effort high'" not in p.capture(block) and time.monotonic() < deadline: time.sleep(0.2)
                assert "agy got: '/effort high'" in p.capture(block), p.capture(block)[-400:]
                # Another model: `/model gemini-9-other` typed; agy gives it its own default level.
                mouse_click(p, *point_in(p, '#deck .dw-mp .mr .dw-mrow[data-k]', 'Gemini 9 Other'))
                p.wait("!window._wbDeck.switching()", 30)
                assert settings()[-1][0] == 'gemini-9-other', settings()
                deadline = time.monotonic() + 15
                while "agy got: '/model gemini-9-other'" not in p.capture(block) and time.monotonic() < deadline: time.sleep(0.2)
                screen = p.capture(block)
                assert "agy got: '/model gemini-9-other'" in screen, screen[-400:]
                # Esc closes it; the button follows the status line.
                p.ev("(function(){var t=document.activeElement||document.body;t.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',code:'Escape',bubbles:true,cancelable:true}));return 1})()")
                time.sleep(0.2)
                assert st() is None
                p.wait("/Gemini 9 Other/.test(window._wbDeck.state().model)&&/Low|低/.test(window._wbDeck.state().model)", 25)
                return {'shown': shown, 'after': p.deck()['model'], 'typed': settings(), 'open': shot_open}
            finally:
                p.ev("(function(){if(document.querySelector('#deck .dw-mp'))(document.activeElement||document.body).dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',code:'Escape',bubbles:true,cancelable:true}));return 1})()")
                p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made['session_id']}))

        def retry():
            # Claude Code's retry line on its screen while it works: the working strip says it in Deck's words.
            p.cli('api', 'call', 'block.write', json.dumps({'block_id': main_agent['block'], 'data': 'slow down\r'}))
            p.wait("(function(){var n=document.querySelector('#deck .dw-live.retry');return n&&/等待 API 响应/.test(n.textContent)})()", 15)
            text = p.ev("document.querySelector('#deck .dw-live').textContent")
            assert '3s 后重试 · 第 2/10 次 · 请检查网络' in text, text
            p.shot('web-deck-retry')
            p.wait("!document.querySelector('#deck .dw-live')", 20)
            return {'strip': text}

        def cursor_redraw():
            if not (p.deck() or {}).get('on'):
                p.ev("(function(){document.querySelector('#mode-switch [data-mode=deck]').click();return 1})()")
                p.wait("window._wbDeck&&window._wbDeck.state().on", 15)
            proj = (p.state_dir / 'proj-cursor').resolve()
            proj.mkdir(exist_ok=True)
            stub = p.state_dir / 'cursor-stub.js'
            stub.write_text(CURSOR_STUB)
            bindir = p.state_dir / 'cursor-bin'
            bindir.mkdir(exist_ok=True)
            node = subprocess.run(['/bin/sh', '-c', 'command -v node'], capture_output=True, text=True).stdout.strip()
            (bindir / 'cursor-agent').unlink(missing_ok=True)
            (bindir / 'cursor-agent').symlink_to(os.path.realpath(node))
            store = cursor_store(p.home)
            s = json.loads(p.cli('api', 'call', 'session.create', json.dumps(
                {'label': 'cursor-work', 'cwd': str(proj), 'command': [str(bindir / 'cursor-agent'), '--no-warnings', str(stub), str(store), '12']})))
            block = s['windows'][0]['blocks'][0]['block_id']
            pane = page_id(block)
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 30)
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % pane)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().source==='track_a_cursor'&&window._wbDeck.state().raw>=24" % json.dumps(pane), 30)
            time.sleep(1.5)
            p.ev(DECK_PROBE)
            p.cli('api', 'call', 'block.write', json.dumps({'block_id': block, 'data': 'Fix the flaky test\r'}))
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1]==='Done: **Fix the flaky test**'})", 30)
            p.wait("window._wbDeck.state().activity!=='working'", 15)
            time.sleep(1.5)
            got = p.ev('window.__dm')
            state = p.deck()
            p.shot('web-deck-cursor')
            draws = got['draws']
            worst = max((d['fresh'] for d in draws), default=0)
            whole = [d for d in draws if d['nodes'] > 4 and d['fresh'] >= d['nodes'] - 1]
            summary = {'draws': len(draws), 'fresh_per_draw': [d['fresh'] for d in draws], 'worst': worst, 'wholesale': len(whole),
                       'nodes_added': got['added'], 'imgs_added': got['imgs'], 'scroll_jumps': got['jumps'], 'sidebar_rebuilds': got['sideRebuilds'],
                       'turns': len(state['turns']), 'source': state['source'], 'stats': p.ev('window._wbDeckConv.stats')}
            assert state['source'] == 'track_a_cursor', state['source']
            assert len(draws) >= 5, summary
            # A step more in the working turn redraws that turn (and the working strip), never the
            # conversation; the view stays at its end.
            assert not whole and worst <= 3, summary
            assert got['jumps'] == 0, summary
            return summary
        def background():
            # Claude Code waits on two background subagents (one started by the other) and a shell:
            # the strip says so with the time waited, lists them nested, and each subagent opens
            # its whole conversation over the window, as in Fugue Agents.
            open_main = "(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % a
            p.ev(open_main)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
            p.cli('api', 'call', 'block.write', json.dumps({'block_id': main_agent['block'], 'data': 'bg wait\r'}))
            p.wait("(function(){var n=document.querySelector('#deck .dw-bg.waiting_for_agents .hd');return n&&document.querySelectorAll('#deck .dw-bgr').length===3})()", 20)
            time.sleep(2.2)
            strip = p.ev("""(function(){var b=document.querySelector('#deck .dw-bg');return {head:b.querySelector('.lb').textContent,time:(b.querySelector('.t')||{}).textContent,
              help:b.querySelector('.hd').title,live:!!document.querySelector('#deck .dw-live'),
              rows:Array.from(b.querySelectorAll('.dw-bgr')).map(function(r){return [r.querySelector('.nm').textContent,r.querySelector('.kd').textContent,!!r.querySelector('.br'),r.tagName==='BUTTON',parseFloat(r.style.paddingLeft)]})}})()""")
            assert strip['head'] == '等待 2 个后台 agent 完成（另有 1 个后台任务）', strip
            assert not strip['live'] and strip['time'] and strip['time'].endswith('s'), strip
            assert strip['help'] == 'Claude Code 自己这一步已完成，正在等后台 agent 跑完再继续', strip
            assert strip['rows'] == [['Survey the web page', 'subagent', False, True, 21], ['Read the server side', 'subagent', True, True, 21],
                                     ['sleep 90', 'shell', False, False, 21]], strip
            server = transcript(p, main_agent['block'])['background']
            found = {'strip': strip, 'server': server}
            for scheme_name in ('light', 'dark'):
                ph.scheme(p, scheme_name); time.sleep(0.5)
                p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()")
                time.sleep(0.2)
                found[f'web_{scheme_name}'] = p.shot(f'web-deck-background-{scheme_name}')
            ph.scheme(p, 'light')
            # The first subagent's whole conversation, over the window.
            p.ev("(function(){document.querySelector('#deck .dw-bgr').click();return 1})()")
            p.wait("(function(){var s=document.querySelector('#deck .dw-sheet');return s&&s.querySelector('.task')&&s.querySelectorAll('.dw-turn').length>0})()", 10)
            sheet = p.ev("""(function(){var s=document.querySelector('#deck .dw-sheet');return {title:s.querySelector('.tt b').textContent,sub:s.querySelector('.tt span').textContent,
              pill:s.querySelector('.pill').textContent,task:s.querySelector('.task p').textContent,body:s.querySelector('.sc').innerText}})()""")
            assert sheet['title'] == 'Survey the web page' and sheet['sub'] == 'Subagent · Explore · claude-haiku-4-5' and sheet['pill'] == '运行中', sheet
            assert sheet['task'].startswith('Survey the web page: list what you find') and 'Found 2 files so far.' in sheet['body'] and 'Grep' in sheet['body'], sheet
            for scheme_name in ('light', 'dark'):
                ph.scheme(p, scheme_name); time.sleep(0.5)
                found[f'sheet_{scheme_name}'] = p.shot(f'web-deck-subagent-{scheme_name}')
            ph.scheme(p, 'light')
            p.do(cmd='key', key='Escape', vk=27)
            p.wait("!document.querySelector('#deck .dw-sheet')", 5)
            # 查看完整过程 under an Agent call's steps opens it too.
            p.ev("(function(){var h=Array.from(document.querySelectorAll('#deck .dw-sh')).filter(function(h){var n=h.querySelector('.nm');return n&&n.textContent==='Agent'})[0];if(h&&!h.parentNode.querySelector('.dw-sub'))h.click();return 1})()")
            p.wait("(function(){var a=document.querySelector('#deck .dw-sub .hd a');return a&&a.textContent==='查看完整过程'})()", 10)
            p.ev("(function(){document.querySelector('#deck .dw-sub .hd a').click();return 1})()")
            p.wait("(function(){var s=document.querySelector('#deck .dw-sheet');return s&&s.querySelector('.pill')&&/已结束/.test(s.querySelector('.pill').textContent)&&s.querySelector('.task')})()", 10)
            whole = p.ev("document.querySelector('#deck .dw-sheet .task p').textContent")
            assert whole == 'Find where Deck mode draws tool rows.', whole
            p.ev("(function(){document.querySelector('#deck .dw-sheet .x').click();return 1})()")
            # The turn over, a shell still running: said so, with no 思考中.
            p.cli('api', 'call', 'block.write', json.dumps({'block_id': main_agent['block'], 'data': 'bg stop\r'}))
            p.wait("!document.querySelector('#deck .dw-bg')", 15)
            p.cli('api', 'call', 'block.write', json.dumps({'block_id': main_agent['block'], 'data': 'bg after\r'}))
            p.wait("(function(){var n=document.querySelector('#deck .dw-bg.turn_ended .lb');return n&&n.textContent==='Claude Code 本轮已结束，后台仍有 1 个 shell 在运行'})()", 20)
            after = p.ev("[!!document.querySelector('#deck .dw-live'),document.querySelector('#deck .dw-bg').innerText]")
            assert not after[0], after
            found['after_turn'] = after
            found['web_after'] = p.shot('web-deck-background-after')
            p.cli('api', 'call', 'block.write', json.dumps({'block_id': main_agent['block'], 'data': 'bg stop\r'}))
            p.wait("!document.querySelector('#deck .dw-bg')&&!document.querySelector('#deck .dw-live')", 15)
            if not args.no_swift:
                found['swift'] = run_swift_background(out, server, sheet)
            return found

        def images():
            # Images named by path in a prompt and in the answer: under the answer wherever they are,
            # under the prompt only one inside the conversation's folder (relative or absolute).
            shots = main_agent['proj'] / 'shots'
            shots.mkdir(exist_ok=True)
            (shots / 'screen.png').write_bytes(tiny_png())
            outside = p.state_dir / 'outside.png'
            outside.write_bytes(tiny_png())
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % a)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
            p.cli('api', 'call', 'block.write', json.dumps({'block_id': main_agent['block'], 'data': 'Look at `shots/screen.png` and %s\r' % outside}))
            want = 'Done: **Look at `shots/screen.png` and %s**' % outside
            p.wait("window._wbDeck.state().turns.some(function(t){return t[1]===%s})" % json.dumps(want), 25)
            p.wait("document.querySelectorAll('#deck .dw-istrip .dw-img img[src]').length>=3", 10)
            time.sleep(0.5)
            found = p.ev("""(function(){return Array.from(document.querySelectorAll('#deck .dw-istrip')).map(function(s){return {
              right:s.classList.contains('right'),n:s.querySelectorAll('.dw-img').length,
              shown:Array.from(s.querySelectorAll('.dw-img')).map(function(i){var g=i.querySelector('img');return [g.src.slice(0,5),g.naturalWidth,i.clientWidth,i.clientHeight]})}})})()""")
            assert len(found) == 2 and found[0]['right'] and not found[1]['right'], found
            assert [f['shown'] for f in found] == [[['blob:', 3, 3, 2]] * n for n in (1, 2)], found
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()")
            time.sleep(0.3)
            shot = p.shot('web-deck-path-images')
            p.wait("window._wbDeck.state().activity!=='working'", 15)
            return {'strips': found, 'shot': shot}

        def scroll():
            # Away from the end, the round button goes back to it; a thread left above its end is
            # shown at the same place when it is selected again (Deck's bookmarks).
            click = "(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()"
            p.ev(click % a)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
            time.sleep(0.4)
            # At its end first: a check before this one may have left it above.
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()")
            time.sleep(0.3)
            at_end = p.ev("document.querySelector('#deck .dw-jump').hidden")
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=-s.scrollHeight;s.scrollTop+=120;s.dispatchEvent(new Event('scroll'));return 1})()")
            time.sleep(0.3)
            shown = p.ev("!document.querySelector('#deck .dw-jump').hidden")
            # Where the reader is by now: not 120 px from the top when a row above took its real
            # height, which leaves the rows in view where they are.
            left = p.ev(turn_at(200))
            p.shot('web-deck-jump')
            p.ev(click % b)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(b), 10)
            time.sleep(0.4)
            p.ev(click % a)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
            time.sleep(0.5)
            back = p.ev(turn_at(200))
            p.ev("(function(){document.querySelector('#deck .dw-jump').click();return 1})()")
            time.sleep(0.3)
            end = p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');return [%s,document.querySelector('#deck .dw-jump').hidden]})()" % FROM_END)
            assert at_end and shown and end[0] <= 2 and end[1], (at_end, shown, end)
            assert left and back and back[0] == left[0] and abs(back[1] - left[1]) <= 2, (left, back)
            return {'hidden_at_end': at_end, 'shown_above': shown, 'left': left, 'back': back, 'after_click': end}

        def quotes():
            # A prompt Deck sent with quotes shows them as cards over the message; one sent with a
            # handoff shows the request alone (DeckSentPrompt, DeckHandoffPrompt). Both in the
            # English Deck writes since 2026-12-19 and in the Chinese of the logs before it.
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % a)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
            passage = '> The build passes on all three targets.\n> Next steps: tests.\n> Then the page.\n> And the phone.\n\n'
            quoted = ('> 引用 Claude Code 的回复：\n' + passage +
                      '> 引用我之前的消息中的一段（出自本会话切换 agent 之前与 Codex 的对话）：\n> keep it small\n\nPlease add the tests now.')
            handoff = '[上下文交接 · 来自 Codex · 会话 x]\n最近的对话：\n用户：hi\n\n[当前请求]\nContinue with the server part.'
            quoted_en = ("> Quoting Claude Code's reply:\n" + passage +
                         "> Quoting part of my earlier message (from this conversation with Codex, before the agent was switched):\n> keep it small\n\nPlease add the tests now.")
            handoff_en = ('[Context handoff from Codex: Server]\nPrevious agent: Codex · Conversation ID: x\n'
                          'Below is a summary of the last few turns. If you need more context, read the conversation identified above.\n'
                          'User: hi\n\n[Current request]\nNow the client part.')
            with open(main_agent['log'], 'a') as f:
                for i, text in enumerate((quoted, handoff, quoted_en, handoff_en)):
                    f.write(json.dumps({'type': 'user', 'uuid': f'quote-{i}', 'parentUuid': None, 'sessionId': 'web-deck', 'cwd': str(main_agent['proj']),
                                        'timestamp': '2026-12-15T11:00:00.000Z', 'message': {'role': 'user', 'content': text}}) + '\n')
            p.wait("document.querySelectorAll('#deck .dw-squote').length===4", 15)
            found = p.ev("""(function(){var bs=[];document.querySelectorAll('#deck .dw-squote').forEach(function(q){var b=q.closest('.dw-bubble');if(bs.indexOf(b)<0)bs.push(b);});
              var u=Array.from(document.querySelectorAll('#deck .dw-user .dw-bubble')).filter(function(n){return !n.querySelector('.dw-squote')}).map(function(n){return n.textContent});return {
              quoted:bs.map(function(b){return {heads:Array.from(b.querySelectorAll('.dw-squote b')).map(function(n){return n.textContent}),
                first:b.querySelector('.dw-squote p').textContent,more:(b.querySelector('.dw-squote button')||{}).textContent||null,text:b.lastChild.textContent};}),
              plain:u.slice(-2)}})()""")
            assert len(found['quoted']) == 2, found
            for one in found['quoted']:
                assert one['heads'] == ['引用 Claude Code 的消息', '引用 你 的片段 · 切换前与 Codex 的对话'], found
                assert one['first'] == 'The build passes on all three targets.\nNext steps: tests.\nThen the page.' and one['more'] == '展开全部', found
                assert one['text'] == 'Please add the tests now.', found
            # The handoffs, Chinese then English, each as its request alone.
            assert found['plain'] == ['Continue with the server part.', 'Now the client part.'], found
            p.ev("(function(){var n=document.querySelector('#deck .dw-squote');n.scrollIntoView({block:'center'});return 1})()")
            time.sleep(0.3)
            found['shot'] = p.shot('web-deck-sent-quotes')
            return found

        def preview():
            # An agent with no log the server reads (here Grok, by its status reports): Deck shows
            # its terminal's screen, live, until a conversation can be read.
            stub = p.state_dir / 'grok-stub.py'
            # Nothing on its screen yet (text there would be read as its answer, as Deck's fallback does).
            stub.write_text(ph.wp.RAW_INPUT_PY + "import sys,time\nsys.stdout.write('\\033]7501;state=done:app=grok\\007')\nsys.stdout.flush()\ntime.sleep(600)\n")
            proj = (p.state_dir / 'proj-o').resolve()
            proj.mkdir(exist_ok=True)
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps(
                {'label': 'open-work', 'cwd': str(proj), 'command': ['/usr/bin/python3', '-I', '-u', str(stub)]})))
            pane = page_id(made['windows'][0]['blocks'][0]['block_id'])
            p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20)
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % pane)
            p.wait("!!document.querySelector('#deck .dw-tprev pre')", 20)
            found = p.ev("[document.querySelector('#deck .dw-tprev>div').textContent,document.querySelector('#deck .dw-tprev pre').textContent]")
            assert found == ['当前会话尚未产生结构化对话，已实时接入终端缓冲', '等待输出…'], found
            shot = p.shot('web-deck-terminal-preview')
            p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made['session_id']}))
            return {'preview': found, 'shot': shot}

        def carried():
            # After a handoff on this page, the earlier agent's conversation stays above the new
            # agent's, closed by "A → B time" (DeckCarriedSegment). The handoff itself needs a real
            # second agent; here the page's own carry() records it, as sendHandoff does.
            p.ev("(function(){var s=window._wbDeck.state();return 1})()")
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % a)
            p.wait("window._wbDeck.state().pane===%s&&window._wbDeck.state().turns" % json.dumps(a), 10)
            turns = transcript(p, main_agent['block'])['turns'][:6]
            p.ev("(function(){window._wbDeckConv.carry(%s,%s,%s,'Claude Code','Codex');return 1})()" % (json.dumps(a), json.dumps(b), json.dumps(turns)))
            p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % b)
            p.wait("window._wbDeck.state().pane===%s&&!!document.querySelector('#deck .dw-carried')" % json.dumps(b), 10)
            found = p.ev("""(function(){var d=document.querySelector('#deck .dw-carried');var all=Array.from(document.querySelectorAll('#deck .dw-col>.dw-turn'));
              return {divider:d.querySelector('b').textContent,help:d.title,before:all.indexOf(d),bubbles:all.slice(0,all.indexOf(d)).filter(function(n){return n.classList.contains('dw-user')}).length,
                after:all.length-all.indexOf(d)-1,kept:!!localStorage.getItem('fugue.deck.carried')}})()""")
            assert found['divider'] == 'Claude Code → Codex' and found['before'] == 6 and found['after'] >= 1 and found['kept'], found
            assert found['help'] == '已在此 Tab 从 Claude Code 切换到 Codex，上方是切换前的对话记录', found
            p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()")
            time.sleep(0.3)
            found['shot'] = p.shot('web-deck-carried')
            p.ev("(function(){localStorage.removeItem('fugue.deck.carried');return 1})()")
            p.do(cmd='reload'); p.wait("window._wbDeck&&window._wbDeck.state().on", 20)
            return found

        def other_agent(kind, program, app, source, probe, env_name):
            # Another agent's conversation from where it keeps it (a fixture), held open by a process
            # named as the real CLI, as the server finds the real one: the server's reading equals
            # Fugue Agents' own (the Swift probe), the page draws it, and loads the earlier page.
            fx = load_fixture(kind)
            proj = (p.state_dir / f'proj-{kind}').resolve()
            proj.mkdir(exist_ok=True)
            log = fx.write(p.home, str(proj))
            held = fx.lock_path(p.home) if hasattr(fx, 'lock_path') else log
            agent_bin = named_program(p.state_dir, program)
            script = 'stty -icanon -echo; exec 3<"$1"; printf "\\033]7501;state=done:app=%s\\007"; exec "$2" 600' % app
            made = json.loads(p.cli('api', 'call', 'session.create', json.dumps(
                {'label': f'{kind}-work', 'cwd': str(proj), 'command': ['/bin/sh', '-c', script, 'sh', str(held), str(agent_bin)]})))
            block = made['windows'][0]['blocks'][0]['block_id']
            pane = page_id(block)
            try:
                # Agents mode on (it is when the checks before this one ran).
                if not p.ev("!!(window._wbDeck&&window._wbDeck.state().on)"):
                    p.ev("(function(){document.querySelector('#mode-switch [data-mode=deck]').click();return 1})()")
                    p.wait("window._wbDeck&&window._wbDeck.state().on", 15)
                p.wait("window._wbDeck.state().rows.some(function(r){return r[0]===%s})" % json.dumps(pane), 20)
                p.ev("(function(){document.querySelector('#deck .dw-row[data-pane=\"%s\"]').click();return 1})()" % pane)
                p.wait("(function(){var s=window._wbDeck.state();return s.pane===%s&&s.turns&&s.turns.length>0&&s.source===%s})()" % (json.dumps(pane), json.dumps(source)), 30)
                time.sleep(0.5)
                server = transcript(p, block)
                web = kinds_texts(p.deck()['turns'])
                assert web == kinds_texts(server['turns']), (web[-4:], kinds_texts(server['turns'])[-4:])
                found = {'turns': len(web), 'earlier_offset': server.get('earlier_offset')}
                if not args.no_swift:
                    env = {k: v for k, v in os.environ.items() if not k.startswith('FUGUE_')}
                    env[env_name] = str(log)
                    r = subprocess.run(['swift', 'test', '--filter', probe], cwd=ROOT / 'apps/macos', env=env, capture_output=True, text=True, timeout=3600)
                    assert r.returncode == 0, (r.stdout + r.stderr)[-800:]
                    deck = json.loads(Path(str(log) + '.deck.json').read_text())
                    mine, theirs = steps_of(server['turns']), steps_of(deck)
                    assert len(mine) == len(theirs), (len(mine), len(theirs))
                    for m, d in zip(mine, theirs):
                        assert m == d, {'server': m, 'deck': d}
                    found['steps_equal_deck'] = len(mine)
                tools = p.deck()['tools']
                found['tool_names'] = sorted({t['name'] for t in tools})
                assert any(t['changes'] for t in tools), tools
                p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()")
                if any(t.get('images') for t in server['turns']):
                    p.wait("(function(){var i=document.querySelector('#deck .dw-bubble .dw-img img');return i&&/^data:image/.test(i.src)})()", 10)
                    found['image'] = True
                for scheme_name in ('light', 'dark'):
                    ph.scheme(p, scheme_name); time.sleep(0.5)
                    p.ev("(function(){var s=document.querySelector('#deck .dw-scroll');s.scrollTop=s.scrollHeight;return 1})()")
                    time.sleep(0.3)
                    found[f'web_{scheme_name}'] = p.shot(f'web-deck-{kind}-{scheme_name}')
                ph.scheme(p, 'light')
                if server.get('earlier_offset') is not None:
                    before = len(web)
                    p.ev("(function(){document.querySelector('#deck .dw-earlier').click();return 1})()")
                    p.wait("(function(){var s=window._wbDeck.state();return s.turns.length>%d})()" % before, 15)
                    found['after_earlier'] = len(p.deck()['turns'])
                return found
            finally:
                p.cli('api', 'call', 'session.destroy', json.dumps({'session_id': made['session_id']}))

        def cursor():
            return other_agent('cursor', 'cursor-agent', 'cursor', 'track_a_cursor', 'DeckWebCursorProbeTests', 'FUGUE_DECK_PARITY_CURSOR_STORES')

        def agy():
            return other_agent('agy', 'agy', 'agy', 'track_a_antigravity', 'DeckWebAntigravityProbeTests', 'FUGUE_DECK_PARITY_AGY_LOGS')

        check('switch', switch)
        check('sidebar', sidebar)
        check('parity', parity)
        check('render', render)
        check('earlier', earlier)
        check('perf', perf)
        check('seen', seen)
        check('remote', remote)
        check('composer', composer)
        check('inputbox', inputbox)
        check('picker', picker)
        check('agymodel', agymodel)
        check('retry', retry)
        check('cursor-redraw', cursor_redraw)
        check('background', background)
        check('images', images)
        check('scroll', scroll)
        check('quotes', quotes)
        check('preview', preview)
        check('cursor', cursor)
        check('agy', agy)
        check('carried', carried)
    finally:
        p.down()
        (out / 'report.json').write_text(json.dumps(results, indent=2, ensure_ascii=False))
    print(f'Report: {out}')
    sys.exit(1 if failed else 0)


if __name__ == '__main__':
    main()
