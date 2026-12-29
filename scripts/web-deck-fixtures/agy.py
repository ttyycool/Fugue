"""An Antigravity (`agy`) session for the Web Shell's Deck mode check (`scripts/web-deck.py`).

`write(home, cwd)` writes a realistic transcript where the server finds the conversation of an agy
running in `cwd` under the scratch HOME `home`, and returns the log's path:

    <home>/.gemini/antigravity-cli/brain/<SESSION>/.system_generated/logs/transcript.jsonl

with the image its first prompt carries in `brain/<SESSION>/.user_uploaded/shot.png`, the session's
presence lock `presence/<SESSION>.lock` (`lock_path(home)`) and a `history.jsonl` line for `cwd`.

The server picks it (fugue-pty `extract_agent_hint_from_paths`) for a pane whose program name
contains `agy` (or `antigravity`) when that process, or a member of its foreground process group,
holds `lock_path(home)` open: the data dir is the lock's path before `/presence/`, the session
id its file name.

The records are the ones of the server's own test (`deck_log_agy.rs`, `fixture_lines`): every record
type, an edit's diff, a new file, to-dos, a background build finished later, a retried error, an
image, MCP, a subagent, plan mode, the final result, an older record and a last error.

Run as a script (`python3 agy.py <home> <cwd>`), it writes the session and prints the log's path.
"""

import base64
import json
import sys
from pathlib import Path

SESSION = '5b0c2a3e-7d41-4c8e-9f6a-2e1d3c4b5a69'
# A 3x2 PNG (the same bytes as the server's test).
PNG_BASE64 = 'iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAEElEQVR42mP4b2AAQQxwFgBXMgg7FCB8iQAAAABJRU5ErkJggg=='


def data_dir(home):
    return Path(home) / '.gemini' / 'antigravity-cli'


def lock_path(home):
    """The presence lock an agy stub keeps open so the server finds this session."""
    return data_dir(home) / 'presence' / f'{SESSION}.lock'


def records(brain, cwd):
    image = brain / '.user_uploaded' / 'shot.png'
    src = f'{cwd}/src/login.ts'
    enc = json.dumps
    return [
        {'step_index': 0, 'source': 'USER_EXPLICIT', 'type': 'USER_INPUT', 'status': 'DONE',
         'content': '<USER_REQUEST>\n修复登录测试，看看截图\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-12-15T10:00:00+08:00.\n</ADDITIONAL_METADATA>',
         'media': [{'uri': f'file://{image}', 'mime_type': 'image/png'},
                   {'uri': f'file://{brain / "notes.pdf"}', 'mime_type': 'application/pdf'},
                   {'uri': 'relative.png'}]},
        {'step_index': 1, 'type': 'ERROR_MESSAGE', 'status': 'DONE', 'error': 'API error (attempt 1): HTTP 503 Service Unavailable'},
        {'step_index': 2, 'source': 'MODEL', 'type': 'PLANNER_RESPONSE', 'status': 'DONE', 'model': 'gemini-3-pro',
         'thinking': "**Inspecting the failing test**\n\nI'm reading the login test and its source before changing anything.",
         'tool_calls': [
             {'name': 'view_file', 'args': {'AbsolutePath': enc(src)}},
             {'name': 'edit_file', 'args': {'Path': enc(src), 'Target': enc('if (user.name == input) {\n  return true\n}'),
                                            'Replacement': enc('if (user.email === input) {\n  return true\n}')}},
             {'name': 'run_command', 'args': {'CommandLine': enc('pnpm test login'), 'toolSummary': enc('Run the login test')}},
             {'name': 'run_command', 'args': {'CommandLine': enc('pnpm build')}},
             {'name': 'update_steps', 'args': {'steps': '[{"status":"done","title":"读测试"},{"status":"in_progress","title":"修复断言"},{"title":"跑构建"}]'}},
         ]},
        {'step_index': 3, 'type': 'GENERIC', 'status': 'DONE',
         'content': 'Created At: 2026-12-15T02:00:01Z\nCompleted At: 2026-12-15T02:00:01Z\nexport function login(user, input) {\n  return user.name == input\n}'},
        {'step_index': 4, 'type': 'GENERIC', 'status': 'DONE', 'content': 'Created At: x\nCompleted At: y\nThe following changes were made to the file.'},
        {'step_index': 5, 'type': 'GENERIC', 'status': 'DONE',
         'content': 'Created At: x\nCompleted At: y\nCommand exited with code 1.\n\nCommand output:\nFAIL src/login.test.ts\n  ✕ logs in by email (4 ms)\n1 failing'},
        {'step_index': 6, 'type': 'GENERIC', 'status': 'RUNNING',
         'content': 'Created At: x\nTool is running as a background task with task id: 9f2c/task-7\nTask Description: pnpm build'},
        {'step_index': 7, 'type': 'GENERIC', 'status': 'DONE', 'content': 'Created At: x\nCompleted At: y\nUpdated.'},
        {'step_index': 8, 'type': 'SYSTEM_MESSAGE', 'content': '<SYSTEM_MESSAGE>\nReminder: work efficiently.\n</SYSTEM_MESSAGE>'},
        {'step_index': 9, 'source': 'MODEL', 'type': 'PLANNER_RESPONSE', 'status': 'DONE',
         'thinking': 'The assertion compares the name, not the email.', 'content': '先补一个测试文件，再改断言。',
         'tool_calls': [
             {'name': 'write_to_file', 'args': {'TargetFile': enc(f'{cwd}/src/login.email.test.ts'),
                                                'CodeContent': enc("import { login } from './login'\n\ntest('email', () => {\n  expect(login({ email: 'a@b.c' }, 'a@b.c')).toBe(true)\n})\n")}},
             {'id': 'call-replace-1', 'name': 'replace_file_content',
              'args': {'TargetFile': enc(f'{cwd}/src/login.test.ts'), 'Edits': '[{"TargetContent":"by name","ReplacementContent":"by email"}]'}},
         ]},
        {'step_index': 10, 'type': 'GENERIC', 'status': 'DONE', 'content': 'Created At: x\nCompleted At: y\nCreated file.'},
        {'step_index': 11, 'type': 'GENERIC', 'status': 'ERROR', 'error': 'target content not found in the file',
         'content': 'Created At: x\nEncountered error in step execution: target content not found in the file'},
        {'step_index': 12, 'type': 'SYSTEM_MESSAGE',
         'content': '<SYSTEM_MESSAGE>\n[Message] timestamp=t sender=9f2c/task-7 priority=MESSAGE_PRIORITY_LOW content=Task id "9f2c/task-7" finished with result:\nCreated At: x\nCommand exited with code 0.\n\nCommand output:\nbuilt in 2.1s\n</SYSTEM_MESSAGE>'},
        {'step_index': 13, 'type': 'CHECKPOINT', 'content': 'summary of the work so far'},
        {'step_index': 14, 'source': 'MODEL', 'type': 'PLANNER_RESPONSE', 'status': 'DONE', 'content': '登录测试已修复：断言改为比较邮箱，构建通过。'},
        'not json',
        {'step_index': 16, 'source': 'USER_EXPLICIT', 'type': 'USER_INPUT', 'status': 'DONE',
         'content': '<USER_REQUEST>\n用 MCP 查一下文档，再派个子代理复查\n</USER_REQUEST>'},
        {'step_index': 17, 'source': 'MODEL', 'type': 'PLANNER_RESPONSE', 'status': 'DONE', 'model': 'gemini-3-pro',
         'thinking': "I'm thinking through how to approach this.",
         'tool_calls': [
             {'name': 'call_mcp_tool', 'args': {'ServerName': enc('docs'), 'ToolName': enc('search'), 'Arguments': '{"query":"login email"}'}},
             {'name': 'invoke_subagent', 'args': {'Role': enc('reviewer'), 'TypeName': enc('code-review'), 'Prompt': enc('复查 src/login.ts 的改动')}},
             {'name': 'send_message', 'args': {'Recipient': enc('9f2c4e7a-1111-2222'), 'Message': enc('请先看测试')}},
             {'name': 'manage_task', 'args': {'Action': enc('kill'), 'TaskId': enc('9f2c/task-7')}},
             {'name': 'schedule', 'args': {'DurationSeconds': '30', 'Prompt': enc('再检查一次 CI')}},
             {'name': 'generate_image', 'args': {'ImageName': enc('login-flow'), 'Prompt': enc('登录流程示意图')}},
             {'name': 'enter_plan_mode', 'args': {'reason': enc('需要先规划')}},
             {'name': 'exit_plan_mode', 'args': {'plan': enc('1. 改断言\n2. 跑测试')}},
             {'name': 'list_dir', 'args': {'DirectoryPath': enc(f'{cwd}/src'), 'toolSummary': enc('List src')}},
             {'name': 'grep_search', 'args': {'Query': enc('email'), 'SearchPath': enc(cwd)}},
         ]},
        {'step_index': 18, 'type': 'GENERIC', 'status': 'DONE', 'content': 'Created At: x\nCompleted At: y\n3 results:\n- docs/login.md'},
        {'step_index': 19, 'type': 'GENERIC', 'status': 'DONE', 'content': 'Command exited with code 2.'},
        {'step_index': 20, 'type': 'GENERIC', 'status': 'INVALID', 'content': 'Created At: x\nrecipient not found'},
        {'step_index': 21, 'type': 'GENERIC', 'status': 'DONE', 'content': 'Task killed.'},
        {'step_index': 22, 'type': 'GENERIC', 'status': 'RUNNING', 'content': 'Scheduled.'},
        {'step_index': 23, 'source': 'MODEL', 'type': 'PLANNER_RESPONSE', 'status': 'DONE', 'thinking': 'Wrapping up.',
         'tool_calls': [{'name': 'finish', 'args': {'result': '全部完成'}}]},
        {'thought': '旧版记录的思考', 'tool_name': 'grep', 'summary': 'grep -n email src', 'response': '旧版回答'},
        {'step_index': 25, 'type': 'ERROR_MESSAGE', 'status': 'DONE', 'error': 'quota exceeded: try again later'},
    ]


def write(home: Path, cwd: str) -> Path:
    """Writes the session under `home` for an agy in `cwd`; returns the transcript's path."""
    root = data_dir(home)
    brain = root / 'brain' / SESSION
    (brain / '.user_uploaded').mkdir(parents=True, exist_ok=True)
    (brain / '.user_uploaded' / 'shot.png').write_bytes(base64.b64decode(PNG_BASE64))
    log = brain / '.system_generated' / 'logs' / 'transcript.jsonl'
    log.parent.mkdir(parents=True, exist_ok=True)
    lines = [r if isinstance(r, str) else json.dumps(r, ensure_ascii=False) for r in records(brain, cwd)]
    text = '\n'.join(lines) + '\n'
    # Unchanged content is not written again: a reading of it kept beside it stays valid.
    if not log.exists() or log.read_text(encoding='utf-8') != text:
        log.write_text(text, encoding='utf-8')
    lock = lock_path(home)
    lock.parent.mkdir(parents=True, exist_ok=True)
    lock.touch()
    history = root / 'history.jsonl'
    entry = json.dumps({'display': '修复登录测试，看看截图', 'workspace': cwd, 'conversationId': SESSION, 'timestamp': 1797300000000})
    if not history.exists() or entry not in history.read_text(encoding='utf-8'):
        with history.open('a', encoding='utf-8') as f:
            f.write(entry + '\n')
    return log


if __name__ == '__main__':
    if len(sys.argv) != 3:
        sys.exit('usage: agy.py <home> <cwd>')
    print(write(Path(sys.argv[1]), sys.argv[2]))
