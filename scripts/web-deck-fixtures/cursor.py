"""A realistic Cursor CLI chat for the Web Shell's Deck mode check (`scripts/web-deck.py`).

`write(home, cwd)` writes it where Cursor's agent keeps the chats of `cwd`:
`home/.cursor/chats/<md5 of cwd>/<chat id>/store.db` (with the chat's `meta.json`), and returns
the store's path. The chat is the server's test fixture (`fixture_messages` in
`server/crates/fugue-conversations/src/deck_log_cursor.rs`; keep the two the same): 40 short exchanges
(so the end shows 80 turns and has an earlier page), then a prompt with a pasted image answered
with each kind of Cursor tool (Glob, Read, StrReplace, Shell ok and failing, Grep, Write,
TodoWrite, a background Shell and AwaitShell, WebSearch, CreateGoal through CallDynamicTool, an
MCP tool, a failed Read, UpdateGoal) and their results, a finished background task's notification
(not a prompt), and a second prompt.

The store is laid out as Cursor's: `meta` row `0` is hex of JSON naming `latestRootBlobId`;
`blobs` holds the messages (JSON) named by their SHA-256, and the root, protobuf whose field 1
lists the messages' 32-byte ids in order.
"""

import base64
import hashlib
import json
import sqlite3
from pathlib import Path

CHAT_ID = '6f1c2a8e-3b4d-4e5f-9a10-0123456789ab'
CREATED_AT_MS = 1797213600000  # 2026-12-14 10:00 (UTC+8)

# A 48 x 32 PNG (a checkerboard).
PNG_48X32 = ('iVBORw0KGgoAAAANSUhEUgAAADAAAAAgCAIAAADbtmxLAAAARklEQVR42u3WsQkAIAwEwOzjpg7oICLYukAsxSIHXz7kqiTR+kgz107zuh9AQEDlQL8G3/pAQED1QDY1EBCQf8jpAAIqDjqHUDjEi1W0EQAAAABJRU5ErkJggg==')


def _prompt(text, time):
    return {'role': 'user', 'content': [{'type': 'text', 'text': f'<timestamp>Monday, Dec 14, 2026, {time} (UTC+8)</timestamp>\n<user_query>\n{text}\n</user_query>'}]}


def _call(id, name, args):
    return {'type': 'tool-call', 'toolCallId': id, 'toolName': name, 'args': args}


def _result(id, name, result):
    return {'type': 'tool-result', 'toolCallId': id, 'toolName': name, 'result': result}


def _assistant(parts):
    return {'role': 'assistant', 'content': parts}


def _tool(parts):
    return {'role': 'tool', 'content': parts}


def messages(cwd):
    """The chat's messages, in order (the root lists them all)."""
    png = base64.b64decode(PNG_48X32)
    m = [
        {'role': 'system', 'content': 'You are an AI coding assistant, powered by GPT-5. You operate in Cursor.'},
        {'role': 'user', 'content': f'<user_info>\nOS Version: darwin 25.5.0\nShell: zsh\nWorkspace Path: {cwd}\n</user_info>'},
    ]
    for i in range(1, 41):
        m.append(_prompt(f'Step {i}: check module {i}', f'9:{i:02d} AM'))
        m.append(_assistant([{'type': 'text', 'text': f'Module {i} looks fine.'}]))
    long = '\n'.join(f"{i}. alignmentGuide(_:computeValue:) adjusts a view's guide; result line {i} with more words to fill it" for i in range(1, 61))
    source = '\n'.join(f'{i:>6}|        Button("Item {i}") {{ }}.padding(.leading, 8)' for i in range(10, 50))
    gpt = {'cursor': {'modelName': 'gpt-5'}}
    m += [
        {'role': 'user', 'content': [
            {'type': 'image', 'image': {'__type': 'Uint8Array', 'hex': png.hex()}, 'mimeType': 'image/png'},
            {'type': 'text', 'text': '<timestamp>Monday, Dec 14, 2026, 10:00 AM (UTC+8)</timestamp>\n<user_query>\n[Image #1] 这个按钮的对齐不对，帮我修一下\n</user_query>'},
        ], 'providerOptions': {'cursor': {'requestId': '9a2cef40-0928-4a25-83b5-9fe536d0ec62'}}},
        _assistant([
            {'type': 'reasoning', 'text': '', 'signature': 'sig-hidden'},
            {'type': 'reasoning', 'text': "**Inspecting the toolbar layout**\n\nI'm looking for the view that lays out the toolbar buttons.", 'providerOptions': gpt},
            _call('c-glob', 'Glob', {'glob_pattern': '**/*Toolbar*.swift', 'target_directory': f'{cwd}/Sources'}),
            _call('c-read', 'Read', {'path': f'{cwd}/Sources/Toolbar.swift', 'offset': 10, 'limit': 40}),
        ]),
        _tool([
            _result('c-glob', 'Glob', "Result of search in 'Sources' (total 1 file):\n- Sources/Toolbar.swift"),
            _result('c-read', 'Read', source),
        ]),
        _assistant([
            {'type': 'reasoning', 'text': 'The first button uses a leading padding of 12 while the others use 8.', 'providerOptions': gpt},
            {'type': 'text', 'text': '第一个按钮的左边距写成了 12，其他按钮是 8。我来改成一致。'},
            _call('c-edit', 'StrReplace', {'path': f'{cwd}/Sources/Toolbar.swift', 'old_string': 'Button("Back") { }\n    .padding(.leading, 12)',
                                           'new_string': 'Button("Back") { }\n    .padding(.leading, 8)'}),
        ]),
        _tool([_result('c-edit', 'StrReplace', f'The file {cwd}/Sources/Toolbar.swift has been updated.')]),
        _assistant([
            {'type': 'reasoning', 'text': 'Building the package to check the change compiles.', 'providerOptions': {'cursor': {'modelName': 'gemini-3-pro'}}},
            _call('c-build', 'Shell', {'command': 'swift build', 'description': 'Build the package', 'working_directory': cwd}),
        ]),
        _tool([_result('c-build', 'Shell', 'Exit code: 0\n\nCommand output:\n\n```\nBuilding for debugging...\n[3/3] Linking App\nBuild complete! (3.21s)\n```\n\n'
                                            'Command completed in 3412 ms.\n\nShell state (cwd, env vars) persists for subsequent calls.')]),
        _assistant([_call('c-test', 'Shell', {'command': 'swift test --filter ToolbarTests'})]),
        _tool([_result('c-test', 'Shell', "Exit code: 1\n\nCommand output:\n\n```\nTest Case 'ToolbarTests.testInsets' failed (0.012 seconds).\n"
                                           'Executed 3 tests, with 1 failure\n```\n\nCommand completed in 721 ms.')]),
        _assistant([
            _call('c-grep', 'Grep', {'pattern': 'padding\\(.leading', 'path': f'{cwd}/Tests'}),
            _call('c-write', 'Write', {'path': f'{cwd}/Tests/ToolbarInsetTests.swift',
                                       'contents': 'import XCTest\n@testable import App\n\nfinal class ToolbarInsetTests: XCTestCase {\n'
                                                   '    func testEveryButtonHasTheSameInset() {\n        XCTAssertEqual(Toolbar.insets, [8, 8, 8])\n    }\n}\n'}),
        ]),
        _tool([
            _result('c-grep', 'Grep', 'Tests/ToolbarTests.swift:12:        XCTAssertEqual(button.padding(.leading), 12)'),
            _result('c-write', 'Write', f'Wrote contents to {cwd}/Tests/ToolbarInsetTests.swift'),
        ]),
        _assistant([_call('c-todo', 'TodoWrite', {'merge': False, 'todos': [
            {'id': '1', 'content': "Fix the Back button's inset", 'status': 'completed'},
            {'id': '2', 'content': 'Add a test for the insets', 'status': 'in_progress'},
            {'id': '3', 'content': 'Update the old expectation', 'status': 'pending'},
        ]})]),
        _tool([_result('c-todo', 'TodoWrite', 'Successfully updated the todo list. Here are the latest contents of your todo list: …')]),
        _assistant([
            _call('c-bg', 'Shell', {'command': 'sleep 20 && make lint', 'is_background': True}),
            _call('c-await', 'AwaitShell', {'shell_id': '624610', 'block_until_ms': 30000}),
        ]),
        _tool([
            _result('c-bg', 'Shell', 'Command started in background with id 624610.'),
            _result('c-await', 'AwaitShell', 'Shell 624610 finished.\nlint: 0 warnings'),
        ]),
        _assistant([{'type': 'text', 'text': '按钮已经对齐：Back 的左边距改成了 8，构建通过。\n\n旧测试还期待 12，我加了 `ToolbarInsetTests`，下一步更新旧断言。'}]),
        {'role': 'user', 'content': [{'type': 'text', 'text': (
            '<timestamp>Monday, Dec 14, 2026, 10:06 AM (UTC+8)</timestamp>\n<system_notification>\n'
            'The following task has finished. If you were already aware, ignore this notification and do not restate prior responses.\n\n'
            '<task>\nkind: shell\nstatus: success\ntask_id: 624610\ntitle: make lint\n</task>\n</system_notification>\n'
            '<user_query>Briefly inform the user about the task result and perform any follow-up actions (if needed).</user_query>')}]},
        _assistant([{'type': 'text', 'text': '后台的 lint 也跑完了，没有警告。'}]),
        _prompt('查一下 SwiftUI alignmentGuide 的用法，再定个目标：工具栏按钮的边距统一', '10:08 AM'),
        _assistant([
            _call('c-web', 'WebSearch', {'search_term': 'SwiftUI alignmentGuide leading inset'}),
            _call('c-goal', 'CallDynamicTool', {'toolName': 'CreateGoal', 'namespace': 'cursor',
                                                'arguments': {'objective': 'Every toolbar button has the same leading inset'}}),
        ]),
        _tool([
            _result('c-web', 'WebSearch', long),
            _result('c-goal', 'CallDynamicTool', 'Goal created.'),
        ]),
        _assistant([
            _call('c-docs', 'CallDynamicTool', {'toolName': 'get-library-docs', 'namespace': 'context7', 'arguments': {'query': 'alignmentGuide'}}),
            _call('c-missing', 'Read', {'path': f'{cwd}/Sources/Legacy/OldToolbar.swift'}),
        ]),
        _tool([
            _result('c-docs', 'CallDynamicTool', {'results': [{'title': 'alignmentGuide(_:computeValue:)',
                                                               'url': 'https://developer.apple.com/documentation/swiftui/view/alignmentguide(_:computevalue:)'}]}),
            _result('c-missing', 'Read', 'Error: File not found: Sources/Legacy/OldToolbar.swift'),
        ]),
        _assistant([
            {'type': 'reasoning', 'text': '**Wrapping up**\n\nThe insets match now; marking the goal done.', 'providerOptions': gpt},
            _call('c-done', 'UpdateGoal', {'status': 'complete'}),
        ]),
        _tool([_result('c-done', 'UpdateGoal', 'Goal marked complete.')]),
        _assistant([{'type': 'text', 'text': '`alignmentGuide` 适合按对齐线微调，这里统一 `padding(.leading, 8)` 更简单。目标已完成：所有按钮左边距都是 8。'}]),
    ]
    return m


def write_store(store: Path, chat):
    """A store at `store` whose root lists `chat`'s messages, as Cursor writes one."""
    store.parent.mkdir(parents=True, exist_ok=True)
    for suffix in ('', '-wal', '-shm'):
        Path(str(store) + suffix).unlink(missing_ok=True)
    db = sqlite3.connect(store)
    try:
        db.executescript('CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB); CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);')
        root = bytearray()
        for message in chat:
            data = json.dumps(message, ensure_ascii=False, separators=(',', ':')).encode()
            digest = hashlib.sha256(data).digest()
            root += b'\x0a\x20' + digest
            db.execute('INSERT OR IGNORE INTO blobs VALUES (?, ?)', (digest.hex(), data))
        root += b'\x50\x01'  # another field, skipped
        root_id = hashlib.sha256(root).hexdigest()
        db.execute('INSERT INTO blobs VALUES (?, ?)', (root_id, bytes(root)))
        meta = {'agentId': CHAT_ID, 'latestRootBlobId': root_id, 'name': 'Toolbar alignment', 'mode': 'default', 'createdAt': CREATED_AT_MS}
        db.execute("INSERT INTO meta VALUES ('0', ?)", (json.dumps(meta, separators=(',', ':')).encode().hex(),))
        db.commit()
    finally:
        db.close()


def write(home: Path, cwd: str) -> Path:
    """Writes the chat for `cwd` under `home/.cursor/chats/` and returns its `store.db`."""
    chat_dir = Path(home) / '.cursor' / 'chats' / hashlib.md5(cwd.encode()).hexdigest() / CHAT_ID
    store = chat_dir / 'store.db'
    write_store(store, messages(cwd))
    (chat_dir / 'meta.json').write_text(json.dumps({'createdAtMs': CREATED_AT_MS, 'name': 'Toolbar alignment'}))
    return store


if __name__ == '__main__':
    import sys
    if len(sys.argv) != 3:
        sys.exit('usage: cursor.py HOME CWD')
    print(write(Path(sys.argv[1]), sys.argv[2]))
