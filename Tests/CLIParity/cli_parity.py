#!/usr/bin/env python3
"""Parity matrix for the `fugue` CLI: the Swift CLI (`Sources/FugueCLI`) against the Rust one
(`server/crates/fugue-cli`).

Every case runs both binaries with the same arguments, environment and stdin and compares their
exit status, stdout, stderr and every request they sent:

- `stub` cases talk to stub sockets that record requests and answer with canned replies: an app
  control socket (line protocol), a fugue-server control socket that refuses app-only commands,
  fugue-server's framed RPC socket (remote host registry, peers) and Fugue Agents' `deck.sock`.
- `server` cases run one command sequence against two fresh scratch fugue-servers (one per CLI),
  with ids, pids and times normalised.

Each CLI runs as `Fugue.app/Contents/Resources/bin/fugue` of its own fake app bundle (Info.plist
version, packaged agent guide, a stub GUI binary that prints what it was asked to run), so bundle
lookup, `skill show`, `version` and GUI delegation are compared too.

Nothing here touches a real Fugue: every socket, state directory, HOME and remotes file is a scratch
path, `FUGUE_STATE_DIR` is always set (no discovery in /tmp/fugue-<uid>), `FUGUE_SERVER_SOCKET` and
`FUGUE_DECK_SOCKET` always name stubs, and `open` cases never let the default browser open.

    python3 Tests/CLIParity/cli_parity.py [--swift PATH] [--rust PATH] [--server PATH]
                                          [--filter SUBSTRING] [--keep] [-v]

Exit status 0 when every case matches. Known, intended differences are listed in
INTENTIONAL_DIFFERENCES and reported, not failed.
"""

import argparse
import json
import os
import re
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]

# Cases whose outputs may differ, with the reason. Matching is by case name.
INTENTIONAL_DIFFERENCES = {
    "host-unknown": "before failing, the Rust CLI also asks this machine's server for a connected peer of that name "
                    "(peer.list), which `--host mac` on a devbox needs; the output is the same",
    "host-json-first": "options before the command (`fugue --json ls`, `fugue -b B capture`), which the fugue-server "
                       "edition of the CLI accepted, still work; the Swift CLI refused them as an unknown command",
    "flags-before-command-json": "the same: options before the command work",
    "flags-before-command-block": "the same: options before the command work",
    "host-unreachable-json": "the reason a host cannot be reached is the transport's own text (URLSession's "
                             "localized description in Swift, the WebSocket library's in Rust)",
}

GUIDE = """# Fugue guide (parity stub)

{{SESSION_NAMING_GUIDANCE}}

Use `fugue ls`.
"""

INFO_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>CFBundleExecutable</key>
\t<string>Fugue</string>
\t<key>CFBundleShortVersionString</key>
\t<string>9.8.7</string>
\t<key>CFBundleVersion</key>
\t<string>654</string>
</dict>
</plist>
"""

GUI_STUB = """#!/bin/sh
printf 'GUI'
for a in "$@"; do printf ' [%s]' "$a"; done
printf '\\n'
if [ ! -t 0 ]; then printf 'STDIN:'; cat; printf '\\n'; fi
exit 7
"""

S1 = "session:11111111-1111-4111-8111-111111111111"
S2 = "session:22222222-2222-4222-8222-222222222222"
W1 = "window:33333333-3333-4333-8333-333333333333"
W2 = "window:44444444-4444-4444-8444-444444444444"
W3 = "window:55555555-5555-4555-8555-555555555555"
B1 = "block:66666666-6666-4666-8666-666666666666"
B2 = "block:77777777-7777-4777-8777-777777777777"
B3 = "block:88888888-8888-4888-8888-888888888888"
B4 = "block:99999999-9999-4999-8999-999999999999"
PANE_UUID = B1.split(":", 1)[1]

LISTING = {
    "sessions": [
        {
            "session_id": S1, "label": "work", "active_window_id": W1,
            "windows": [
                {"window_id": W1, "session_id": S1, "label": "editor", "title": "vim",
                 "blocks": [
                     {"block_id": B1, "session_id": S1, "window_id": W1, "label": None, "title": "zsh — ~/src", "cwd": "/tmp/a b", "size": {"cols": 80, "rows": 24}, "ratio": 0.5},
                     {"block_id": B2, "session_id": S1, "window_id": W1, "label": "logs", "title": "tail", "exited": 3},
                 ]},
                {"window_id": W2, "session_id": S1, "label": "", "title": "build",
                 "blocks": [{"block_id": B3, "session_id": S1, "window_id": W2, "title": "make/ninja", "unicode": "é😀\u2028"}]},
            ],
        },
        {
            "session_id": S2, "label": "play", "active_window_id": W3,
            "windows": [{"window_id": W3, "session_id": S2, "label": "music",
                         "blocks": [{"block_id": B4, "session_id": S2, "window_id": W3, "title": "cat", "big": 12345678901234567, "f": 0.1, "e": 1e-7}]}],
        },
    ]
}

VIEW = {
    "session_id": S1, "active_window_id": W1,
    "windows": [{"window_id": W1, "label": "editor", "layout": {"kind": "split", "ratio": 0.5}},
                {"window_id": W2, "label": "", "layout": {"kind": "leaf"}}],
    "blocks": [{"block_id": B1, "window_id": W1}, {"block_id": B2, "window_id": W1}, {"block_id": B3, "window_id": W2}],
}

FEISHU = {
    "status": {"enabled": True, "connection_state": "connected", "bot_name": "Bot", "target_id": "oc_1", "target_type": "chat",
               "bound_topics_count": 2, "current_pane_topic": {"root_message_id": "om_1", "layout": "topic", "chat_id": "oc_1"}},
    "chats": {"chats": [{"chat_id": "oc_1", "name": "Team"}, {"chat_id": "oc_2", "name": ""}]},
    "send": {"message_ids": ["om_a", "om_b"], "delivery": "topic", "receive_id": "oc_1"},
    "title": {"title": "New title", "root_message_id": "om_1"},
    "route": {"pane_id": "66666666-6666-4666-8666-666666666666", "block_id": B1, "state": "bound", "chat_id": "oc_team",
              "chat_name": "Team Room", "chat_mode": "topic", "layout": "topic", "routed_at": "2026-12-18T10:00:00Z",
              "root_message_id": "om_9", "topic": {"root_message_id": "om_9", "layout": "topic", "chat_id": "oc_team", "chat_type": "group"},
              "previous_chat_id": "oc_1", "previous_root_message_id": "om_1", "previous_chat_type": "p2p", "warning": "careful"},
    "schedule.list": {"tasks": [
        {"id": "abcdef0123456789", "state": "active", "name": "daily", "trigger": "cron 0 9 * * *", "time_zone": "Asia/Singapore",
         "calendar": "cn", "calendar_expired": True, "target": "direct", "silent": True, "last_run_outcome": "completed",
         "stats": {"dispatched": 3, "completed": 2, "failed": 1, "skipped": 0, "missed": 0, "consecutive_failures": 1}, "next_run_at": "2026-12-13T09:00:00+08:00"},
        {"id": "short", "state": "paused", "name": "x", "trigger": "every 5m"}]},
    "schedule.show": {"task": {"id": "abcdef0123456789", "name": "daily", "state": "active", "trigger": "0 9 * * *", "trigger_kind": "cron",
                               "time_zone": "UTC", "calendar": "cn", "calendar_day_type": "workday", "calendar_expired": True,
                               "delivery_mode": "launch", "agent": "claude", "agent_command": "claude-work --profile team",
                               "model": "opus", "effort": "", "working_directory": "/tmp",
                               "target": "inherit", "title_template": "", "silent": False, "tab_idle_close_hours": 2.5,
                               "precondition": {"enabled": False, "script": "exit 0"}, "last_run_at": "2026-12-12T09:00:00Z",
                               "last_run_outcome": "failed", "last_run_summary": "boom",
                               "stats": {"dispatched": 1, "completed": 0, "failed": 1, "skipped": 0, "missed": 2, "consecutive_failures": 1,
                                         "last_missed_at": "2026-12-11", "failure_alert_sent_at": "2026-12-12"},
                               "created_at": "2026-12-01", "updated_at": "2026-12-02", "prompt": "Say hi\nline2"},
                      "effective_time_zone": "Asia/Singapore", "time_zone_source": "default", "calendar_coverage_end": "2026-12-31",
                      "resolved_target": "direct", "effective_title_template": "{name}", "next_run_at": "2026-12-13T09:00:00Z",
                      "next_title_preview": "daily 12-13", "calendar_check": "workday"},
    "schedule.defaults": {"defaults": {"target": "oc_9", "title_template": "{name}", "effective_time_zone": "Asia/Shanghai",
                                       "tab_idle_close_hours": 0, "max_run_hours": 1.5, "failure_alert_threshold": 3,
                                       "dedicated_workspace": True, "workspace_name": "Jobs", "dedicated_workspace_id": S2,
                                       "dedicated_workspace_open": True}},
    "schedule.calendars": {"calendars": [{"id": "cn", "source": "builtin", "label": "China", "coverage_start": "2026-01-01", "coverage_end": "2026-12-31", "date": "2026-12-12", "status": "workday"},
                                         {"id": "x", "kind": "local", "error": "bad file"}],
                           "auto_update": {"enabled": False, "outcome": "ok", "last_checked_at": "2026-12-01", "coverage_end": "2027-12-31", "detail": "fine"}},
    "schedule.runs": {"runs": [{"started_at": "2026-12-12T09:00:00Z", "task_name": "daily", "outcome": "completed", "run_number": 4,
                                "scheduled_for": "2026-12-12T09:00:00Z", "completed_at": "2026-12-12T09:05:00Z", "detail": "ok"}]},
    "schedule.add": {"task": {"id": "abcdef0123456789", "state": "active", "name": "daily", "next_run_at": "2026-12-13T09:00:00Z"}},
    "schedule.update": {"task": {"id": "abcdef0123456789", "state": "active", "name": "daily"}},
    "schedule.pause": {"task": {"id": "abcdef0123456789", "state": "paused", "name": "daily"}},
    "schedule.resume": {"task": {"id": "abcdef0123456789", "state": "active", "name": "daily"}},
    "schedule.delete": {"task": {"id": "abcdef0123456789", "state": "deleted", "name": "daily"}},
    "schedule.run": {"run": {"outcome": "dispatched", "task_name": "daily", "run_number": 5, "detail": "tab opened"}},
}

FEISHU_AUTH = {
    "status": {"authorized": True, "account": {"user_name": "Ann", "open_id": "ou_1", "granted_scopes_count": 5, "expires_at": "2026-12-13", "refresh_expires_at": "2027-01-01"},
               "redirect_uri": "http://127.0.0.1/cb", "keepalive_enabled": True},
    "login": {"status": "pending", "auth_url": "https://open.feishu.cn/x?y=1", "redirect_uri": "http://127.0.0.1/cb"},
    "request": {"status": "reused", "account": {"user_name": "Ann"}},
    "refresh": {"account": {"expires_at": "2026-12-14"}},
    "revoke": {"revoked": False},
    "token": {"access_token": "u-token"},
    "callback": {"message": "Done."},
}


def call_result(method, args):
    if method == "session.list":
        return {"sessions": [{"session_id": S1, "label": "work"}, {"session_id": S2, "label": "play"}]}
    if method == "session.view":
        return VIEW
    if method == "session.describe_block":
        return {"block_id": args.get("block_id"), "window_id": W2, "session_id": S1}
    if method == "server.config_reload":
        return {"path": "/home/x/init.lua", "generation": 3, "diagnostics": [{"severity": "warning", "source": "init.lua:3", "message": "unused"}]}
    if method == "client.keymap":
        return {"bindings": [{"keys": ["cmd+k"], "action": "pane.zoom", "title": "Zoom"},
                             {"keys": ["ctrl+a", "c"], "action": "window.new", "title": "New window with a long key"},
                             {"keys": ["a-very-long-key-sequence-here"], "action": "x", "title": ""}],
                "diagnostics": [{"severity": "error", "source": "init.lua:9", "message": "bad key"}]}
    if method.endswith(".pwd"):
        return {"pwd": "/tmp/a b"}
    if method == "string.result":
        return "just a string/with slash"
    if method == "null.result":
        return None
    return {"method": method, "args": args, "n": [1, 2.5, 0.1, 3.0]}


class Stub:
    """A Unix socket server answering one JSON line per connection (or a stream)."""

    def __init__(self, path, handler):
        self.path = str(path)
        self.handler = handler
        self.requests = []
        self.overrides = {}
        self.lock = threading.Lock()
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        if os.path.exists(self.path):
            os.unlink(self.path)
        self.sock.bind(self.path)
        os.chmod(self.path, 0o600)
        self.sock.listen(64)
        threading.Thread(target=self.accept_loop, daemon=True).start()

    def accept_loop(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(conn,), daemon=True).start()

    def serve(self, conn):
        try:
            data = b""
            while b"\n" not in data:
                chunk = conn.recv(65536)
                if not chunk:
                    return
                data += chunk
            line = data.split(b"\n", 1)[0]
            try:
                req = json.loads(line)
            except ValueError:
                req = {"_raw": line.decode("utf-8", "replace")}
            with self.lock:
                self.requests.append(req)
            for item in self.handler(self, req):
                if isinstance(item, (int, float)):
                    time.sleep(item)
                    continue
                payload = item if isinstance(item, bytes) else json.dumps(item).encode()
                conn.sendall(payload + b"\n")
        except OSError:
            pass
        finally:
            conn.close()

    def reset(self, overrides=None):
        with self.lock:
            self.requests = []
        self.overrides = overrides or {}


def ok(fields):
    out = {"ok": True, "protocol": 1}
    out.update(fields)
    return out


def app_handler(stub, req):
    op = req.get("op")
    key = "op:" + str(op)
    if op == "call":
        key = "call:" + str(req.get("method"))
    elif op == "feishu":
        key = "feishu:" + str(req.get("action"))
    o = stub.overrides
    if key in o:
        reply = o[key]
        if isinstance(reply, list):
            return reply
        return [reply]
    if "error" in o:
        return [o["error"]]
    if op == "list":
        return [ok(LISTING)]
    if op == "inspect":
        return [ok(LISTING)]
    if op == "whoami":
        return [ok({"block_id": req.get("block") or B1, "session_id": S1, "window_id": W1, "window_label": "editor", "app_pid": 4242})]
    if op == "version":
        return [ok({"version": "1.2.3", "build": "42", "app_pid": 4242})]
    if op == "capture":
        return [ok({"block_id": B1, "text": "line1\nline2  \n\n  \n", "truncated": False})]
    if op == "actions":
        return [ok({"actions": [{"name": "pane.zoom", "origin": "builtin", "title": "Zoom", "shortcut": "cmd+k"},
                                {"name": "my.lua", "origin": "lua", "title": "Mine", "shortcut": ""}]})]
    if op == "web":
        return [ok({"enabled": True, "url": "https://relay/t/x/w?token=t", "relay_state": "connected", "active_sessions": 2, "qr": "##\n##"})]
    if op == "call":
        return [ok({"result": call_result(req.get("method"), req.get("args") or {})})]
    if op == "feishu":
        action = req.get("action")
        if action == "auth":
            return [ok(FEISHU_AUTH.get((req.get("args") or {}).get("auth_action"), {}))]
        return [ok(FEISHU.get(action, {"unknown": action}))]
    if op == "events":
        scope = req.get("scope")
        return [ok({"scope": scope}), 0.05] + [json.dumps(e).encode() for e in EVENTS]
    return [ok({"block_id": req.get("block") or B1, "echo": op})]


EVENTS = [
    {"type": "session_event", "payload": {"session_id": S1, "event": {"type": "block_event", "payload": {"block_id": B3, "creator_name": "com.superlogical.terminal", "name": "bell", "payload": {}}}}},
    {"type": "session_event", "payload": {"session_id": S1, "event": {"type": "window_changed", "payload": {"window_id": W1, "revision": 7}}}},
    {"type": "session_event", "payload": {"session_id": S1, "event": {"type": "layout_changed", "payload": {"window_id": W1}}}},
    {"type": "session_event", "payload": {"session_id": S1, "event": {"type": "title_changed", "payload": {"block_id": B1, "title": "a/b", "n": 1.5}}}},
    {"type": "session_event", "payload": {"session_id": S1, "event": {"type": "block_event", "payload": {"block_id": B1, "creator_name": "com.superlogical.terminal", "name": "child_exited", "payload": {"exit_code": 260}}}}},
    {"type": "session_event", "payload": {"session_id": S1, "event": {"type": "window_closed", "payload": {"window_id": W2}}}},
    {"type": "session_destroyed", "payload": {"session_id": S2}},
    {"type": "server_event", "payload": {"session": {"session_id": S1}, "x": [1, 2]}},
]


def server_refusing_handler(stub, req):
    op = req.get("op")
    if op in ("web", "actions", "do", "feishu") and "refuse" not in stub.overrides:
        return [{"ok": False, "protocol": 1, "error": "unsupported op on server: " + str(op)}]
    return app_handler(stub, req)


def deck_handler(stub, req):
    o = stub.overrides
    if "deck" in o:
        reply = o["deck"]
        return reply if isinstance(reply, list) else [reply]
    if req.get("op") == "open_url":
        return [{"ok": True, "shown": True}]
    action = req.get("action")
    replies = {
        "snapshot": {"ok": True, "snapshot": "[e1] button \"Go\""},
        "screenshot": {"ok": True, "path": "/tmp/shot.png", "width": 800, "height": 600},
        "eval": {"ok": True, "value": {"a": [1, "x/y"]}},
        "console": {"ok": True, "entries": [{"level": "warn", "message": "careful"}, {"message": "plain"}]},
        "network": {"ok": True, "entries": [{"method": "POST", "status": 500, "duration_ms": 12, "url": "https://x/api", "error": "boom"}, {"url": "https://x/"}]},
        "ls": {"ok": True, "pages": [{"id": "default", "url": "https://x/", "title": "X"}, {"id": "k", "url": "about:blank", "title": "", "ephemeral": True}]},
        "navigate": {"ok": True, "url": "https://example.com/"},
        "close": {"ok": True, "message": "closed"},
    }
    return [replies.get(action, {"ok": True})]


class FramedStub:
    """fugue-server's framed RPC socket: the remote host registry and peers."""

    def __init__(self, path):
        self.path = str(path)
        self.requests = []
        self.overrides = {}
        self.hosts = []
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        if os.path.exists(self.path):
            os.unlink(self.path)
        self.sock.bind(self.path)
        os.chmod(self.path, 0o600)
        self.sock.listen(16)
        threading.Thread(target=self.accept_loop, daemon=True).start()

    def reset(self, overrides=None, hosts=None):
        self.requests = []
        self.overrides = overrides or {}
        self.hosts = [dict(h) for h in (hosts if hosts is not None else DEFAULT_HOSTS)]

    def accept_loop(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(conn,), daemon=True).start()

    def recv_exact(self, conn, n):
        data = b""
        while len(data) < n:
            chunk = conn.recv(n - len(data))
            if not chunk:
                raise OSError("closed")
            data += chunk
        return data

    def send(self, conn, kind, obj):
        body = json.dumps(obj).encode()
        conn.sendall(bytes([1, kind, 0, 0, 0, 0, 0, 0]) + struct.pack("<I", len(body)) + body)

    def serve(self, conn):
        try:
            while True:
                header = self.recv_exact(conn, 12)
                length = struct.unpack("<I", header[8:12])[0]
                req = json.loads(self.recv_exact(conn, length))
                method, params = req.get("method"), req.get("params") or {}
                self.requests.append({"method": method, "params": params})
                self.send(conn, 0x02, {"event": "noise"})
                ok_, result, error = self.answer(method, params)
                self.send(conn, 0x81, {"id": req.get("id"), "ok": ok_, "result": result, "error": error})
        except (OSError, ValueError):
            pass
        finally:
            conn.close()

    def answer(self, method, params):
        if method in self.overrides:
            o = self.overrides[method]
            return (o.get("ok", True), o.get("result"), o.get("error"))
        if method == "remote_hosts.list":
            return True, {"hosts": self.hosts}, None
        if method == "remote_hosts.resolve":
            for h in self.hosts:
                if h["cli_name"] == params.get("name"):
                    return True, {"host": h}, None
            return False, None, "not_found: no saved remote host named " + str(params.get("name"))
        if method == "remote_hosts.add":
            name = params.get("name", "")
            h = {"id": "H-" + name, "cli_name": name.lower().replace(" ", "-"), "name": name, "address": params.get("address"),
                 "kind": "https" if str(params.get("address")).startswith("https") else "http", "token": params.get("token", ""),
                 "has_token": bool(params.get("token"))}
            self.hosts.append(h)
            return True, {"host": h}, None
        if method == "remote_hosts.remove":
            before = len(self.hosts)
            self.hosts = [h for h in self.hosts if h["id"] != params.get("id")]
            return True, {"removed": len(self.hosts) < before}, None
        if method == "peer.list":
            return True, {"peers": []}, None
        return False, None, "method_not_found: " + str(method)


DEFAULT_HOSTS = [
    {"id": "H1", "cli_name": "devbox", "name": "Dev Box", "address": "http://127.0.0.1:9/", "kind": "http", "token": "T1", "has_token": True},
    {"id": "H2", "cli_name": "relay", "name": "relay", "address": "https://relay.example/t/abcdefgh12", "kind": "https", "token": "", "has_token": False},
    {"id": "H3", "cli_name": "ssh-box", "name": "ssh-box", "address": "ssh://me@box", "kind": "ssh", "token": "", "has_token": False},
]


# What the agents hand their hooks (`fugue __internal ask-hook`) and status line commands
# (`fugue __internal statusline`) on stdin.
ASK_CLAUDE_PRE = json.dumps({
    "hook_event_name": "PreToolUse", "tool_name": "AskUserQuestion", "tool_use_id": "toolu_01",
    "tool_input": {"questions": [
        {"header": "Database", "question": "Which database?", "multiSelect": False,
         "options": [{"label": "SQLite (Recommended)", "description": "Zero-config"}, {"label": "PostgreSQL", "description": "Scales/out"}]},
        {"header": "Features", "question": "Which features — 哪些功能?", "multiSelect": True,
         "options": [{"label": "Auth"}, {"label": "Search"}]},
    ]},
}).encode()
ASK_CLAUDE_POST = json.dumps({
    "hook_event_name": "PostToolUse", "tool_name": "AskUserQuestion", "tool_use_id": "toolu_01",
    "tool_response": {"answers": {"Which database?": "PostgreSQL", "Which features — 哪些功能?": "Auth, Search"}},
}).encode()
ASK_CLAUDE_POST_FAILED = json.dumps({
    "hook_event_name": "PostToolUseFailure", "tool_name": "AskUserQuestion", "tool_use_id": "toolu_01",
    "error": "User rejected the question",
}).encode()
ASK_AGY_PRE = json.dumps({
    "hookEventName": "PreToolUse",
    "toolCall": {"id": "call_7", "name": "ask_question", "args": {"questions": [
        {"question": "Deploy where?", "is_multi_select": False, "options": ["Staging", "Production"]},
    ]}},
}).encode()
ASK_AGY_POST = json.dumps({
    "hookEventName": "PostToolUse", "toolCall": {"id": "call_7", "name": "ask_question"},
}).encode()
STATUSLINE_CLAUDE = json.dumps({
    "session_id": "0f6f7a52-6a3c-4c59-9a33-3a1a4c3c2b11", "transcript_path": "/tmp/claude/projects/x/0f6f7a52.jsonl",
    "model": {"id": "claude-opus-4-8[1m]", "display_name": "Opus 4.8 (1M context)"},
    "context_window": {"context_window_size": 1000000, "used_percentage": 41.6, "total_input_tokens": 416000},
    "rate_limits": {"five_hour": {"used_percentage": 12.5, "resets_at": 4102444800},
                    "seven_day": {"used_percentage": 3, "resets_at": 4102876800}},
}).encode()
STATUSLINE_AGY = json.dumps({
    "session_id": "agy-session-1", "model": {"id": "gemini-3-pro", "display_name": "Gemini 3 Pro"},
    "context_window": {"context_window_size": 200000, "used_percentage": 7},
}).encode()


def case(name, args, **kw):
    kw["name"] = name
    kw["args"] = args
    kw.setdefault("backend", "stub")
    return kw


def build_cases():
    c = []
    add = c.append
    pane_env = {"FUGUE_PANE": PANE_UUID}
    # Help and usage.
    for n, a in [("help-empty", []), ("help-flag", ["--help"]), ("help-word", ["help"]), ("help-in-command", ["ls", "--help"]),
                 ("help-window", ["window", "--help"]), ("help-after-dashdash", ["--", "--help"]), ("skill-help", ["skill"]),
                 ("skill-help-flag", ["skill", "--help"]), ("hooks-help", ["hooks"]), ("hooks-help-flag", ["hooks", "--help"]),
                 ("hooks-bogus", ["hooks", "bogus"]), ("unknown-command", ["frobnicate"]), ("unknown-option", ["ls", "--bogus"]),
                 ("unknown-short-option", ["capture", "-x"]), ("missing-option-value", ["capture", "-b"])]:
        add(case(n, a))
    # Version.
    add(case("version", ["version"]))
    add(case("version-json", ["version", "--json"]))
    add(case("version-long-flag", ["--version"]))
    add(case("version-short-flag", ["-V", "--json"]))
    add(case("version-explicit-socket", ["version", "--socket", "{APP}"]))
    add(case("version-no-app", ["version", "--json"], env={"FUGUE_STATE_DIR": "{EMPTY}"}))
    add(case("version-explicit-missing-socket", ["version", "--socket", "{EMPTY}/nope.sock"]))
    add(case("version-json-missing-socket", ["version", "--json", "--socket", "{EMPTY}/nope.sock"]))
    # Listing.
    for n, a in [("ls", ["ls"]), ("ls-json", ["ls", "--json"]), ("list", ["list"]), ("ls-session", ["ls", "-s", PANE_UUID]),
                 ("session-ls", ["session", "ls"]), ("session-list-json", ["session", "list", "--json"]),
                 ("window-ls", ["window", "ls"]), ("window-ls-json", ["window", "ls", "--json"]), ("window-list-extra", ["window", "list", "x"]),
                 ("block-ls", ["block", "ls"]), ("block-ls-json", ["block", "ls", "--json"]), ("block-list", ["block", "list"]),
                 ("ls-positional", ["ls", "extra"]), ("ls-with-pane", ["ls"])]:
        add(case(n, a, env=pane_env if n == "ls-with-pane" else {}))
    add(case("ls-error-reply", ["ls"], stub={"op:list": {"ok": False, "protocol": 1, "error": "not_found: nothing", "code": 3, "detail": {"x": 1.0, "s": "a/b"}}}))
    add(case("ls-error-reply-json", ["ls", "--json"], stub={"op:list": {"ok": False, "protocol": 1, "error": "not_found: nothing", "code": 3, "detail": {"x": 1.5, "s": "a/b"}}}))
    add(case("ls-error-no-message", ["ls", "--json"], stub={"op:list": {"ok": False, "protocol": 1}}))
    add(case("ls-bad-protocol", ["ls"], stub={"op:list": {"ok": True, "protocol": 2}}))
    add(case("ls-garbage-reply", ["ls"], stub={"op:list": b"not json"}))
    add(case("ls-no-reply", ["ls"], stub={"op:list": []}))
    # whoami.
    add(case("whoami", ["whoami"], env=pane_env))
    add(case("whoami-json", ["whoami", "--json"], env=pane_env))
    add(case("whoami-block", ["whoami", "-b", B2]))
    add(case("whoami-window", ["whoami", "-w", W2], env=pane_env))
    add(case("whoami-session", ["whoami", "--session", S2], env=pane_env))
    # Sessions.
    add(case("session-inspect", ["session", "inspect", S1]))
    add(case("session-inspect-json", ["session", "inspect", S1, "--json"]))
    add(case("session-rename", ["session", "rename", "newname"], env=pane_env))
    add(case("session-rename-id", ["session", "rename", S2, "newname"]))
    add(case("session-rename-two-targets", ["session", "rename", S2, "x", "-s", S1]))
    add(case("session-bogus", ["session", "bogus"]))
    add(case("session-move-index", ["session", "move", "--index", "2"], env={"FUGUE_SESSION": PANE_UUID}))
    add(case("session-move-before", ["session", "move", S2, "--before", S1.split(":")[1]]))
    add(case("session-move-after", ["session", "move", S1, "--after", S2, "--json"]))
    add(case("session-move-after-missing", ["session", "move", S1, "--after", "session:zzz"]))
    add(case("session-move-none", ["session", "move"]))
    add(case("session-move-two", ["session", "move", "--index", "1", "--before", S1]))
    add(case("session-move-index-zero", ["session", "move", "--index", "0"]))
    add(case("session-move-index-nan", ["session", "move", "--index", "x"]))
    add(case("session-kill", ["session", "kill", S1, PANE_UUID]))
    add(case("session-destroy", ["session", "destroy", S2]))
    add(case("session-kill-none", ["session", "kill"]))
    # Windows.
    add(case("window-new", ["window", "new"], env=pane_env))
    add(case("window-new-label", ["window", "new", "tab one"]))
    add(case("window-new-label-twice", ["window", "new", "a", "--label", "b"]))
    add(case("window-new-command", ["window", "new", "lbl", "--", "/bin/echo", "hi", "--json"]))
    add(case("window-new-too-many", ["window", "new", "a", "b"]))
    # A new tab's Feishu route.
    add(case("window-new-feishu-chat", ["window", "new", "lbl", "--feishu-chat", "oc_team"], env=pane_env))
    add(case("window-new-feishu-chat-equals", ["window", "new", "--feishu-chat=oc_team", "--json"], env=pane_env))
    add(case("window-new-no-feishu-route", ["window", "new", "--no-feishu-route"], env=pane_env))
    add(case("window-new-feishu-both", ["window", "new", "--feishu-chat", "oc_team", "--no-feishu-route"]))
    add(case("window-new-feishu-chat-missing", ["window", "new", "--feishu-chat"]))
    add(case("window-new-feishu-chat-empty", ["window", "new", "--feishu-chat", ""]))
    add(case("window-new-feishu-chat-command", ["window", "new", "--feishu-chat", "oc_team", "--", "/bin/echo", "--no-feishu-route"]))
    add(case("new-feishu-chat", ["new", "--feishu-chat", "oc_team", "--label", "x"], env=pane_env))
    add(case("new-no-feishu-route", ["new", "--no-feishu-route"], env=pane_env))
    add(case("window-rename", ["window", "rename", "lbl"], env=pane_env))
    add(case("window-rename-id", ["window", "rename", W2, ""]))
    add(case("window-rename-two-targets", ["window", "rename", W2, "x", "-w", W1]))
    add(case("window-rename-none", ["window", "rename"]))
    add(case("window-close", ["window", "close"], env=pane_env))
    add(case("window-close-id", ["window", "close", W2, "--json"]))
    add(case("window-close-two", ["window", "close", W2, "-b", B1]))
    add(case("window-bogus", ["window", "bogus"]))
    add(case("window-none", ["window"]))
    add(case("window-inspect-pane", ["window", "inspect"], env=pane_env))
    add(case("window-inspect-active", ["window", "inspect"]))
    add(case("window-inspect-id", ["window", "inspect", W1.split(":")[1]]))
    add(case("window-inspect-missing", ["window", "inspect", "window:nope", "--json"]))
    add(case("window-inspect-too-many", ["window", "inspect", "a", "b"]))
    add(case("window-focus", ["window", "focus"], env=pane_env))
    add(case("window-focus-id", ["window", "focus", W2], env=pane_env))
    add(case("window-focus-flag", ["window", "focus", "-w", W2, "-s", S1]))
    add(case("window-focus-next", ["window", "focus", "next", "--wrap"], env=pane_env))
    add(case("window-focus-prev", ["window", "focus", "prev", "-b", B2]))
    add(case("window-focus-previous-json", ["window", "focus", "previous", "--json"]))
    add(case("window-focus-too-many", ["window", "focus", "a", "b"]))
    add(case("window-move-index", ["window", "move", "--index", "1"], env=pane_env))
    add(case("window-move-before", ["window", "move", W2, "--before", W1]))
    add(case("window-move-after", ["window", "move", W1, "--after", W2, "--json"]))
    add(case("window-move-after-missing", ["window", "move", W1, "--after", "window:nope"]))
    add(case("window-move-none", ["window", "move", W1]))
    add(case("window-move-session", ["window", "move", "-s", S1, "--index", "2"]))
    # Blocks.
    add(case("block-inspect", ["block", "inspect"], env=pane_env))
    add(case("block-inspect-id", ["block", "inspect", B2, "--json"]))
    add(case("block-inspect-two", ["block", "inspect", B2, "-b", B1]))
    add(case("block-close", ["block", "close"], env=pane_env))
    add(case("block-close-id", ["block", "close", B2]))
    add(case("block-kill", ["block", "kill", B3]))
    add(case("block-bogus", ["block", "bogus"]))
    add(case("block-none", ["block"]))
    add(case("block-focus", ["block", "focus"], env=pane_env))
    add(case("block-focus-id", ["block", "focus", PANE_UUID, "--json"]))
    add(case("block-focus-none", ["block", "focus"]))
    add(case("block-rename", ["block", "rename", "lbl"], env=pane_env))
    add(case("block-rename-id", ["block", "rename", B2, "lbl"]))
    add(case("block-rename-none", ["block", "rename", "lbl"]))
    add(case("block-call", ["block", "call", "pwd"], env=pane_env))
    add(case("block-call-json", ["block", "call", "format", '{"trim":true,"n":2.0}', "--json"], env=pane_env))
    add(case("block-call-dotted", ["block", "call", "string.result", "-b", B2]))
    add(case("block-call-null", ["block", "call", "null.result", "-b", B2]))
    add(case("block-call-no-target", ["block", "call", "pwd"]))
    add(case("block-call-bad-args", ["block", "call", "pwd", "[1]", "-b", B2]))
    add(case("block-types", ["block", "types"]))
    add(case("block-types-json", ["block", "types", "--json"]))
    add(case("block-stream", ["block", "stream"]))
    add(case("block-send", ["block", "send", "hi", "-b", B2]))
    add(case("block-send-key", ["block", "send-key", "enter"], env=pane_env))
    add(case("block-capture", ["block", "capture", "--trim"], env=pane_env))
    add(case("block-zoom", ["block", "zoom", B2, "--on"]))
    add(case("block-move", ["block", "move", B1, "below", B2]))
    add(case("block-swap", ["block", "swap", B1, B2]))
    # New, run, split.
    add(case("new", ["new"], env=pane_env))
    add(case("new-cwd", ["new", "--cwd", "{SCRATCH}", "--label", "x", "--no-focus"]))
    add(case("new-cwd-relative", ["new", "-c", "relative/dir"]))
    add(case("new-cwd-missing", ["new", "-c", "/no/such/dir"]))
    add(case("new-focus-false", ["new", "--focus=false", "-s", S2]))
    add(case("new-focus-one", ["new", "--focus=1"]))
    add(case("new-focus-bad", ["new", "--focus=maybe"]))
    add(case("new-command", ["new", "--", "/bin/echo", "a b", "--flag"]))
    add(case("new-json", ["new", "--json"]))
    add(case("run", ["run", "--", "/bin/echo", "hi"]))
    add(case("run-none", ["run"]))
    add(case("run-empty-command", ["run", "--"]))
    add(case("split", ["split"], env=pane_env))
    add(case("split-left", ["split", "left", "-b", B2]))
    add(case("split-flag", ["split", "--split", "up", "--ratio", "30"], env=pane_env))
    add(case("split-twice", ["split", "left", "--split", "up"]))
    add(case("split-ratio-zero", ["split", "--ratio", "0"]))
    add(case("split-ratio-word", ["split", "--ratio", "abc"]))
    add(case("split-bad-direction", ["split", "sideways"]))
    add(case("split-command", ["split", "down", "--cwd", "{SCRATCH}", "--", "/bin/cat"], env=pane_env))
    add(case("move-pane", ["move", "left", B2], env=pane_env))
    add(case("move-full", ["move", B1, "above", B2, "--ratio", "40", "--no-focus"]))
    add(case("move-short", ["move", B1, "left"]))
    add(case("move-block-flag", ["move", "-b", B1, "left", B2]))
    add(case("swap", ["swap", B1, B2]))
    add(case("swap-one", ["swap", B1]))
    add(case("resize-dir", ["resize", "left"], env=pane_env))
    add(case("resize-dir-amount", ["resize", "left", "10"], env=pane_env))
    add(case("resize-block-dir", ["resize", B2, "up"]))
    add(case("resize-block-dir-amount", ["resize", B2, "up", "12.5"]))
    add(case("resize-bad-amount", ["resize", B2, "up", "x"]))
    add(case("resize-zero", ["resize", "left", "0"]))
    add(case("resize-none", ["resize"]))
    add(case("resize-two-blocks", ["resize", B2, "up", "-b", B1]))
    # capture / send / send-key.
    add(case("capture", ["capture"], env=pane_env))
    add(case("capture-trim", ["capture", "--trim", "-b", B2]))
    add(case("capture-json", ["capture", "--json"], env=pane_env))
    add(case("capture-trim-on-ls", ["ls", "--trim"]))
    add(case("send", ["send", "hi there"], env=pane_env))
    add(case("send-enter", ["send", "--enter", "ls", "-b", B2]))
    add(case("send-stdin", ["send", "-b", B2], stdin=b"from stdin\n"))
    add(case("send-stdin-enter", ["send", "--enter"], env=pane_env, stdin="ünï\n".encode()))
    add(case("send-two", ["send", "a", "b"], env=pane_env))
    add(case("send-enter-on-capture", ["capture", "--enter"]))
    add(case("send-key", ["send-key", "enter"], env=pane_env))
    add(case("send-key-many", ["send-key", "-b", B2, "ctrl+c", "up", "enter"]))
    add(case("send-key-many-pane", ["send-key", "tab", "enter"], env=pane_env))
    add(case("send-key-many-window", ["send-key", "-w", W1, "tab", "enter"], env=pane_env))
    add(case("send-key-none", ["send-key"], env=pane_env))
    # focus / zoom / kill.
    add(case("focus", ["focus"], env=pane_env))
    add(case("focus-index", ["focus", "3"], env=pane_env))
    add(case("focus-last", ["focus", "-1"], env=pane_env))
    add(case("focus-window", ["focus", W2]))
    add(case("focus-block", ["focus", B2]))
    add(case("focus-raw", ["focus", "abc"]))
    add(case("focus-big", ["focus", "1000"]))
    add(case("focus-two", ["focus", B2, "-w", W1]))
    add(case("zoom", ["zoom"], env=pane_env))
    add(case("zoom-on", ["zoom", "--on", "-b", B2]))
    add(case("zoom-off", ["zoom", "--off"], env=pane_env))
    add(case("zoom-both", ["zoom", "--on", "--off"]))
    add(case("kill", ["kill"], env=pane_env))
    add(case("kill-sessions", ["kill", S1, PANE_UUID]))
    add(case("kill-sessions-error", ["kill", S1], stub={"call:session.destroy": {"ok": False, "protocol": 1, "error": "session_not_found: gone"}}))
    # actions / do.
    add(case("actions", ["actions"]))
    add(case("actions-json", ["actions", "--json"]))
    add(case("actions-not-list", ["actions"], stub={"op:actions": ok({"actions": "nope"})}))
    add(case("do-action", ["do", "pane.zoom"], env=pane_env))
    add(case("do-assignments", ["do", "act", "k=v", "n=2", "f=1.5", "b=true", "nul=null", "j={\"a\":1.0}", "z=007", "neg=-0", "e=1e3", "s=\"q\"", "arr=[1,2]", "bad={x"]))
    add(case("do-args", ["do", "act", "--args", '{"x":1,"y":[1.5,"a/b"]}', "x=2"]))
    add(case("do-args-file", ["do", "act", "--args", "@{SCRATCH}/args.json"]))
    add(case("do-args-missing-file", ["do", "act", "--args", "@{SCRATCH}/nope.json"]))
    add(case("do-args-stdin", ["do", "act", "--args", "-"], stdin=b'{"from":"stdin"}'))
    add(case("do-args-bad", ["do", "act", "--args", "[1]"]))
    add(case("do-args-empty", ["do", "act", "--args", "{}"]))
    add(case("do-bad-pair", ["do", "act", "nopair"]))
    add(case("do-none", ["do"]))
    add(case("do-script", ["do", "script.lua", "a=1"]))
    add(case("do-script-path", ["do", "./x/run"]))
    add(case("do-eval", ["do", "-e", "return 40 + 2", "--json"]))
    add(case("do-eval-equals", ["do", "--eval=return 1"]))
    add(case("do-stdin", ["do", "-"], stdin=b"return 'x'\n"))
    add(case("do-eval-args-stdin", ["do", "-e", "return fugue.args.a", "--args", "-"], stdin=b'{"a":99}'))
    add(case("do-help", ["do", "-e", "x", "--help"]))
    add(case("check-config", ["--check-config", "{SCRATCH}/init.lua"]))
    add(case("config-check", ["config", "check", "{SCRATCH}/init.lua"]))
    add(case("config-check-state-dir", ["--state-dir", "{EMPTY}", "config", "check"]))
    add(case("config-reload", ["config", "reload"]))
    add(case("config-reload-json", ["config", "reload", "--json"]))
    add(case("config-reload-ok", ["config", "reload"], stub={"call:server.config_reload": ok({"result": {"path": "/x", "generation": 4.5, "diagnostics": []}})}))
    add(case("config-reload-error", ["config", "reload"], stub={"call:server.config_reload": ok({"result": {"path": "/x", "error": "syntax"}})}))
    add(case("config-reload-extra", ["config", "reload", "x"]))
    add(case("config-bogus", ["config", "bogus"]))
    add(case("config-none", ["config"]))
    add(case("keymap", ["keymap"]))
    add(case("keymap-json", ["keymap", "--json"]))
    add(case("keymap-extra", ["keymap", "x"]))
    add(case("skill-setup", ["skill", "setup", "--agent", "claude", "--json"]))
    add(case("skill-status", ["skill", "status"]))
    add(case("hooks-setup", ["hooks", "setup", "--agent", "codex"]))
    add(case("skill-show", ["skill", "show"]))
    add(case("skill-show-naming", ["skill", "show", "--session-naming"]))
    add(case("skill-show-naming-false", ["skill", "show", "--session-naming=false"]))
    add(case("skill-show-bad", ["skill", "show", "--bogus"]))
    add(case("skill-show-extra", ["skill", "show", "a", "b"]))
    add(case("internal-skill", ["__internal", "skill", "--feature-session-naming=true"]))
    add(case("internal-skill-bad", ["__internal", "skill", "--session-naming"]))
    add(case("session-start-outside-cursor", ["__internal", "session-start", "--agent", "cursor"]))
    add(case("session-start-outside-claude", ["__internal", "session-start", "--agent", "claude"]))
    add(case("session-start-outside-agy", ["__internal", "session-start", "--agent", "antigravity"]))
    add(case("session-start-inside-cursor", ["__internal", "session-start", "--agent", "cursor", "--feature-session-naming=true"],
             env={"FUGUE_SOCKET": "{APP}", "FUGUE_PANE": PANE_UUID}))
    add(case("session-start-inside-agy", ["__internal", "session-start", "--agent", "agy"], env={"FUGUE_SOCKET": "{APP}", "FUGUE_PANE": PANE_UUID}))
    add(case("session-start-inside-claude", ["__internal", "session-start", "--agent", "claude-code", "--feature-session-naming=false"],
             env={"FUGUE_SOCKET": "{APP}", "FUGUE_PANE": PANE_UUID}))
    add(case("session-start-inside-none", ["__internal", "session-start"], env={"FUGUE_SOCKET": "{APP}", "FUGUE_PANE": PANE_UUID}))
    add(case("session-start-dead-socket", ["__internal", "session-start", "--agent", "cursor"], env={"FUGUE_SOCKET": "{EMPTY}/x.sock", "FUGUE_PANE": PANE_UUID}))
    add(case("session-start-bad-agent", ["__internal", "session-start", "--agent", "bogus"]))
    add(case("session-start-bad-flag", ["__internal", "session-start", "--feature-session-naming=maybe"]))
    # The agents' hooks. Both are quiet whatever happens: a hook that fails or prints breaks the agent.
    inside = {"FUGUE_SOCKET": "{APP}", "FUGUE_PANE": PANE_UUID}
    add(case("ask-hook-claude-pre", ["__internal", "ask-hook", "--agent", "claude", "--phase", "pre"], env=inside, stdin=ASK_CLAUDE_PRE))
    add(case("ask-hook-claude-post", ["__internal", "ask-hook", "--agent", "claude", "--phase", "post"], env=inside, stdin=ASK_CLAUDE_POST))
    add(case("ask-hook-claude-post-failed", ["__internal", "ask-hook", "--agent", "claude"], env=inside, stdin=ASK_CLAUDE_POST_FAILED))
    add(case("ask-hook-claude-phase-from-payload", ["__internal", "ask-hook", "--agent", "claude"], env=inside, stdin=ASK_CLAUDE_PRE))
    add(case("ask-hook-claude-other-tool", ["__internal", "ask-hook", "--agent", "claude", "--phase", "pre"], env=inside,
             stdin=json.dumps({"hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": "ls"}}).encode()))
    add(case("ask-hook-agy-pre", ["__internal", "ask-hook", "--agent", "agy", "--phase", "pre"], env=inside, stdin=ASK_AGY_PRE))
    add(case("ask-hook-agy-post", ["__internal", "ask-hook", "--agent", "antigravity", "--phase", "post"], env=inside, stdin=ASK_AGY_POST))
    add(case("ask-hook-no-agent", ["__internal", "ask-hook"], env=inside, stdin=ASK_CLAUDE_PRE))
    add(case("ask-hook-outside", ["__internal", "ask-hook", "--agent", "claude", "--phase", "pre"], stdin=ASK_CLAUDE_PRE))
    add(case("ask-hook-junk", ["__internal", "ask-hook", "--agent", "claude", "--phase", "pre"], env=inside, stdin=b"not json"))
    add(case("ask-hook-empty", ["__internal", "ask-hook", "--agent", "claude"], env=inside))
    add(case("ask-hook-refused", ["__internal", "ask-hook", "--agent", "claude", "--phase", "pre"], env=inside, stdin=ASK_CLAUDE_PRE,
             stub={"op:ask_open": {"ok": False, "protocol": 1, "error": "unsupported op on server: ask_open"}}))
    add(case("ask-hook-dead-socket", ["__internal", "ask-hook", "--agent", "claude", "--phase", "pre"],
             env={"FUGUE_SOCKET": "{EMPTY}/x.sock", "FUGUE_PANE": PANE_UUID}, stdin=ASK_CLAUDE_PRE))
    add(case("ask-hook-bad-flag", ["__internal", "ask-hook", "--bogus", "--phase", "sideways"], env=inside, stdin=ASK_CLAUDE_PRE))
    # The status line command: the report is kept per terminal, under the state directory or --dir.
    report = "{STATE}/statusline/" + PANE_UUID.lower() + "/latest.json"
    add(case("statusline-claude", ["__internal", "statusline", "--agent", "claude"], env=pane_env, stdin=STATUSLINE_CLAUDE, check_file=report))
    add(case("statusline-agy", ["__internal", "statusline", "--agent", "agy"], env=pane_env, stdin=STATUSLINE_AGY, check_file=report))
    add(case("statusline-no-agent", ["__internal", "statusline"], env=pane_env, stdin=STATUSLINE_CLAUDE, check_file=report))
    add(case("statusline-dir", ["__internal", "statusline", "--agent", "claude", "--dir", "{SCRATCH}/statusline-dir"], env=pane_env,
             stdin=STATUSLINE_CLAUDE, check_file="{SCRATCH}/statusline-dir/" + PANE_UUID.lower() + "/latest.json"))
    add(case("statusline-chain", ["__internal", "statusline", "--agent", "claude", "--chain", "cat; printf ' <- chained'; exit 5"],
             env=pane_env, stdin=STATUSLINE_CLAUDE, check_file=report))
    add(case("statusline-chain-b64", ["__internal", "statusline", "--agent", "claude", "--chain-b64", "cHJpbnRmICdtb2RlbCB8IGN0eCc="],
             env=pane_env, stdin=STATUSLINE_CLAUDE, check_file=report))
    add(case("statusline-outside", ["__internal", "statusline", "--agent", "claude", "--chain", "printf outside"], stdin=STATUSLINE_CLAUDE,
             check_file=report))
    add(case("statusline-junk", ["__internal", "statusline", "--agent", "claude"], env=pane_env, stdin=b"not json", check_file=report))
    add(case("statusline-empty", ["__internal", "statusline", "--agent", "claude"], env=pane_env, check_file=report))
    add(case("statusline-bad-flag", ["__internal", "statusline", "--bogus"], env=pane_env, stdin=STATUSLINE_CLAUDE, check_file=report))
    add(case("internal-unknown", ["__internal", "bogus"]))
    # events / wait.
    add(case("events-json", ["events", "--json"]))
    add(case("events-human", ["events"]))
    add(case("events-session", ["events", "-s", PANE_UUID, "--json"]))
    add(case("events-all", ["events", "--all", "--json"]))
    add(case("events-all-short", ["events", "-A"]))
    add(case("events-both", ["events", "-s", S1, "--all"]))
    add(case("events-extra", ["events", "x"]))
    add(case("events-refused", ["events", "--json"], stub={"op:events": {"ok": False, "protocol": 1, "error": "permission_denied: no"}}))
    add(case("wait-exited", ["wait", B2]))
    add(case("wait-exited-json", ["wait", "logs", "--json"], stub={}))
    add(case("wait-block", ["wait", PANE_UUID[-6:], "--json"]))
    add(case("wait-window", ["wait", W2]))
    add(case("wait-window-label", ["wait", "EDITOR"], stub={"op:events": [ok({"scope": "all"}), 0.05, json.dumps(
        {"type": "session_event", "payload": {"event": {"type": "window_closed", "payload": {"window_id": W1}}}}).encode()]}))
    add(case("wait-window-index", ["wait", "2", "-s", S1, "--json"]))
    add(case("wait-session", ["wait", S2, "--json"]))
    add(case("wait-missing", ["wait", "nothing"]))
    add(case("wait-ambiguous", ["wait", "work"], stub={"op:list": ok({"sessions": [{"session_id": S1, "label": "work"}, {"session_id": S2, "label": "WORK"}]})}))
    add(case("wait-timeout", ["wait", W1, "--for", "300ms"]))
    add(case("wait-timeout-equals", ["wait", W1, "--for=0.2"]))
    add(case("wait-bad-duration", ["wait", W1, "--for", "5x"]))
    add(case("wait-none", ["wait"]))
    add(case("wait-stream-ends", ["wait", W1], stub={"op:events": [ok({"scope": "all"})]}))
    # api.
    add(case("api-list", ["api", "list"]))
    add(case("api-list-quiet", ["api", "list", "-q"]))
    add(case("api-list-json", ["api", "list", "--json"]))
    add(case("api-describe", ["api", "describe", "session.view"]))
    add(case("api-describe-block", ["api", "describe", "com.superlogical.terminal.write", "--json"]))
    add(case("api-describe-noargs", ["api", "describe", "session.list"]))
    add(case("api-describe-missing", ["api", "describe", "nope"]))
    add(case("api-describe-missing-json", ["api", "describe", "nope", "--json"]))
    add(case("api-describe-none", ["api", "describe"]))
    add(case("api-call", ["api", "call", "session.list"]))
    add(case("api-call-args", ["api", "call", "session.view", '{"session_id":"x","n":1.0}', "--json"]))
    add(case("api-call-session", ["api", "call", "x.y", "-s", S1]))
    add(case("api-call-session-kept", ["api", "call", "x.y", '{"session_id":"mine"}', "-s", S1]))
    add(case("api-call-error", ["api", "call", "x.y", "--json"], stub={"call:x.y": {"ok": False, "protocol": 1, "error": "method_not_found: x.y"}}))
    add(case("api-call-none", ["api", "call"]))
    add(case("api-bogus", ["api", "bogus"]))
    add(case("api-none", ["api"]))
    # web.
    for n, a in [("web", ["web"]), ("web-url", ["web", "url"]), ("web-qr", ["web", "qr"]), ("web-status", ["web", "status"]),
                 ("web-on", ["web", "on"]), ("web-off-json", ["web", "OFF", "--json"]), ("web-rotate", ["web", "rotate"]),
                 ("web-bogus", ["web", "bogus"]), ("web-two", ["web", "url", "qr"]), ("web-block", ["web", "status", "-b", B2])]:
        add(case(n, a, env=pane_env))
    add(case("web-qr-no-qr", ["web", "qr"], stub={"op:web": ok({"url": "https://u"})}))
    add(case("web-status-disabled", ["web", "status"], stub={"op:web": ok({"enabled": False})}))
    add(case("web-fallback-to-app", ["web", "status", "--json"], env={"FUGUE_SOCKET": "{SRVSTUB}"}))
    add(case("web-explicit-server-socket", ["web", "status", "--socket", "{SRVSTUB}"], env={"FUGUE_SOCKET": "{SRVSTUB}"}))
    add(case("web-fallback-no-app", ["web"], env={"FUGUE_SOCKET": "{SRVSTUB}", "FUGUE_STATE_DIR": "{EMPTY}"}))
    add(case("actions-fallback-to-app", ["actions"], env={"FUGUE_SOCKET": "{SRVSTUB}"}))
    # feishu.
    fe = [("feishu", ["feishu"]), ("feishu-status", ["feishu", "status", "--json"]), ("feishu-chats", ["feishu", "chats"]),
          ("feishu-send", ["feishu", "send", "hello", "world"]),
          ("feishu-send-all", ["feishu", "send", "x", "--title", "T", "--card", "--chat", "oc_1", "--open-id", "ou_1", "--reply-to", "om_1",
                               "--top-level", "--no-quote", "--mention", "ou_2", "--mention=ou_3", "--image", "pic.png", "--file=~/f.txt", "-b", B2]),
          ("feishu-send-text-mode", ["feishu", "send", "x", "--text", "--title="]),
          ("feishu-send-content-file", ["feishu", "send", "--content-file", "{SCRATCH}/msg.txt"]),
          ("feishu-send-content-file-and-text", ["feishu", "send", "x", "--content-file", "{SCRATCH}/msg.txt"]),
          ("feishu-send-content-file-twice", ["feishu", "send", "--content-file", "a", "--content-file", "b"]),
          ("feishu-send-content-file-missing", ["feishu", "send", "--content-file", "{SCRATCH}/none.txt"]),
          ("feishu-send-content-file-dir", ["feishu", "send", "--content-file", "{SCRATCH}"]),
          ("feishu-send-content-file-empty", ["feishu", "send", "--content-file", "{SCRATCH}/empty.txt"]),
          ("feishu-send-dash", ["feishu", "send", "-"]),
          ("feishu-send-none", ["feishu", "send"]),
          ("feishu-send-json-value", ["feishu", "send", "x", "--json=1"]),
          ("feishu-title", ["feishu", "title", " New", "title "]),
          ("feishu-title-none", ["feishu", "title"]),
          ("feishu-title-chat", ["feishu", "title", "x", "--chat", "oc_1"]),
          ("feishu-status-chat", ["feishu", "status", "--chat", "oc_1"]),
          ("feishu-status-extra", ["feishu", "status", "x"]),
          ("feishu-bogus", ["feishu", "bogus"]),
          ("feishu-route", ["feishu", "route"]), ("feishu-route-json", ["feishu", "route", "--json"]),
          ("feishu-route-chat", ["feishu", "route", "--chat", "oc_team"]),
          ("feishu-route-chat-equals", ["feishu", "route", "--chat=oc_team", "-b", B2]),
          ("feishu-route-clear", ["feishu", "route", "--clear"]),
          ("feishu-route-clear-and-chat", ["feishu", "route", "--clear", "--chat", "oc_team"]),
          ("feishu-route-chat-missing", ["feishu", "route", "--chat"]),
          ("feishu-route-extra", ["feishu", "route", "x"]),
          ("feishu-route-bad-option", ["feishu", "route", "--open-id", "ou_1"]),
          ("feishu-status-clear", ["feishu", "status", "--clear"]),
          ("feishu-bad-option", ["feishu", "send", "x", "--bogus"]),
          ("feishu-auth", ["feishu", "auth"]), ("feishu-auth-status", ["feishu", "auth", "status", "--json"]),
          ("feishu-auth-login", ["feishu", "auth", "login", "im:message", "--scope", "docs:read"]),
          ("feishu-auth-request", ["feishu", "auth", "request", "--open-id", "ou_1", "--force"]),
          ("feishu-auth-refresh", ["feishu", "auth", "refresh"]), ("feishu-auth-revoke", ["feishu", "auth", "revoke"]),
          ("feishu-auth-token", ["feishu", "auth", "token"]), ("feishu-auth-callback", ["feishu", "auth", "callback", "http://x/cb?code=1"]),
          ("feishu-auth-callback-none", ["feishu", "auth", "callback"]), ("feishu-auth-bogus", ["feishu", "auth", "bogus"]),
          ("feishu-auth-extra", ["feishu", "auth", "token", "x"]), ("feishu-auth-bad-option", ["feishu", "auth", "--bogus"]),
          ("feishu-auth-dashdash", ["feishu", "auth", "--", "status"]),
          ]
    for n, a in fe:
        add(case(n, a, env=pane_env, cwd="{SCRATCH}"))
    add(case("feishu-send-stdin", ["feishu", "send"], env=pane_env, stdin=b"piped body\n"))
    add(case("feishu-send-dash-stdin", ["feishu", "send", "-", "--card"], env=pane_env, stdin=b"dash body"))
    add(case("feishu-error", ["feishu", "send", "x", "--json"], stub={"feishu:send": {"ok": False, "protocol": 1, "error": "bad_request: no chat", "hint": "bind"}}))
    sched = [
        ("ls", ["feishu", "schedule"]), ("ls-json", ["feishu", "schedules", "ls", "--json"]), ("list-extra", ["feishu", "schedule", "list", "x"]),
        ("add", ["feishu", "schedule", "add", "--cron", "0 9 * * *", "--prompt", "hi", "--tz", "Asia/Singapore", "--name", "n", "--cal", "cn",
                 "--day", "workday", "--agent", "codex", "--model", "m", "--effort", "high", "--cwd", "/tmp", "--mode", "LaunchAgent",
                 "--target", "dm", "--title", "{name}", "--precondition", "exit 0", "--precondition-enabled", "TRUE", "--silent",
                 "--missed-alert", "false", "--tab-idle-close-hours", "1.5"]),
        ("add-agent-command", ["feishu", "schedule", "add", "--every", "15", "--agent", "claude", "--agent-command", "claude-work --profile team", "--model", "m", "p"]),
        ("add-agent-command-inline", ["feishu", "schedule", "add", "--every", "15", "--agent-command=claude-work", "p"]),
        ("add-agent-command-missing", ["feishu", "schedule", "add", "--every", "15", "--agent-command"]),
        ("update-agent-command-clear", ["feishu", "schedule", "update", "daily", "--agent-command", ""]),
        ("show-agent-command", ["feishu", "schedule", "show", "daily", "--agent-command", "x"]),
        ("add-every", ["feishu", "schedule", "add", "--every", "15", "say", "hello", "--notify", "--target", "oc_abc"]),
        ("add-at", ["feishu", "schedule", "create", "--at=2026-12-13T09:00:00", "--prompt-file", "{SCRATCH}/msg.txt", "--no-silent", "--tab-idle-close-hours", "default"]),
        ("add-two-triggers", ["feishu", "schedule", "add", "--cron", "x", "--every", "5"]),
        ("add-tz-at", ["feishu", "schedule", "add", "--at", "x", "--tz", "UTC"]),
        ("add-bad-tz", ["feishu", "schedule", "add", "--cron", "x", "--tz", "GMT+8"]),
        ("add-bad-every", ["feishu", "schedule", "add", "--every", "0"]),
        ("add-prompt-twice", ["feishu", "schedule", "add", "--prompt", "a", "--prompt-file", "b"]),
        ("add-prompt-and-positional", ["feishu", "schedule", "add", "--prompt", "a", "b"]),
        ("add-mode-notify", ["feishu", "schedule", "add", "--mode", "launch", "--notify"]),
        ("add-notify-mode", ["feishu", "schedule", "add", "--notify", "--mode", "notify"]),
        ("add-bad-mode", ["feishu", "schedule", "add", "--mode", "x"]),
        ("add-chat-target", ["feishu", "schedule", "add", "--chat", "oc_1", "--target", "dm"]),
        ("add-bad-target", ["feishu", "schedule", "add", "--target", "oc_"]),
        ("add-inherit", ["feishu", "schedule", "add", "--target", "INHERIT", "p"]),
        ("add-pre-enabled-only", ["feishu", "schedule", "add", "--precondition-enabled", "true"]),
        ("add-no-pre", ["feishu", "schedule", "add", "--no-precondition"]),
        ("add-silent-both", ["feishu", "schedule", "add", "--silent", "--no-silent"]),
        ("add-silent-value", ["feishu", "schedule", "add", "--silent=1"]),
        ("add-bad-bool", ["feishu", "schedule", "add", "--missed-alert", "yes"]),
        ("add-date", ["feishu", "schedule", "add", "--date", "2026-12-12"]),
        ("add-max-run", ["feishu", "schedule", "add", "--max-run-hours", "2"]),
        ("add-bad-hours", ["feishu", "schedule", "add", "--tab-idle-close-hours", "-1"]),
        ("add-pre-file", ["feishu", "schedule", "add", "--precondition-file", "{SCRATCH}/pre.sh", "--precondition-enabled", "false", "p"]),
        ("add-pre-both", ["feishu", "schedule", "add", "--precondition", "a", "--precondition-file", "b"]),
        ("update", ["feishu", "schedule", "update", "daily", "--name", "n2", "--model", "", "--cal", "none", "--no-precondition", "--tab-idle-close-hours", "default"]),
        ("update-none", ["feishu", "schedule", "update", "daily"]),
        ("update-no-id", ["feishu", "schedule", "edit", "--name", "x"]),
        ("update-two-ids", ["feishu", "schedule", "update", "a", "b", "--name", "x"]),
        ("update-chat", ["feishu", "schedule", "update", "a", "--chat", "oc_1"]),
        ("update-no-pre-combined", ["feishu", "schedule", "update", "a", "--precondition", "x", "--no-precondition"]),
        ("update-pre-enabled-after-no-pre", ["feishu", "schedule", "update", "a", "--no-precondition", "--precondition-enabled", "true"]),
        ("show", ["feishu", "schedule", "show", "daily"]), ("show-json", ["feishu", "schedule", "get", "daily", "--json"]),
        ("show-flag", ["feishu", "schedule", "show", "daily", "--name", "x"]), ("show-none", ["feishu", "schedule", "inspect"]),
        ("defaults", ["feishu", "schedule", "defaults"]),
        ("defaults-set", ["feishu", "schedule", "defaults", "--target", "direct", "--title", "{name} run", "--time-zone", "system",
                          "--tab-idle-close-hours", "0", "--max-run-hours", "2.5", "--failure-alert-threshold", "3",
                          "--dedicated-workspace", "ON", "--workspace-name", "  My Jobs  "]),
        ("defaults-inherit", ["feishu", "schedule", "defaults", "--target", "inherit"]),
        ("defaults-empty-title", ["feishu", "schedule", "defaults", "--title", "  "]),
        ("defaults-default-hours", ["feishu", "schedule", "defaults", "--tab-idle-close-hours", "default"]),
        ("defaults-bad-threshold", ["feishu", "schedule", "defaults", "--failure-alert-threshold", "0"]),
        ("defaults-bad-onoff", ["feishu", "schedule", "defaults", "--dedicated-workspace", "maybe"]),
        ("defaults-long-name", ["feishu", "schedule", "defaults", "--workspace-name", "x" * 61]),
        ("defaults-control-name", ["feishu", "schedule", "defaults", "--workspace-name", "a\u0007b"]),
        ("defaults-blank-name", ["feishu", "schedule", "defaults", "--workspace-name", "   "]),
        ("defaults-positional", ["feishu", "schedule", "defaults", "x"]),
        ("defaults-agent", ["feishu", "schedule", "defaults", "--agent", "codex"]),
        ("defaults-max-run-bad", ["feishu", "schedule", "defaults", "--max-run-hours", "0"]),
        ("max-run-on-add", ["feishu", "schedule", "update", "a", "--dedicated-workspace", "on"]),
        ("run", ["feishu", "schedule", "run", "daily", "--skip-precondition"]),
        ("run-none", ["feishu", "schedule", "trigger"]),
        ("run-flag", ["feishu", "schedule", "run", "daily", "--name", "x"]),
        ("skip-pre-on-show", ["feishu", "schedule", "show", "x", "--skip-precondition"]),
        ("pause", ["feishu", "schedule", "pause", "daily"]), ("pause-none", ["feishu", "schedule", "disable"]),
        ("resume", ["feishu", "schedule", "enable", "daily"]), ("resume-none", ["feishu", "schedule", "resume"]),
        ("delete", ["feishu", "schedule", "rm", "daily", "--json"]), ("delete-none", ["feishu", "schedule", "delete"]),
        ("runs", ["feishu", "schedule", "runs"]), ("runs-id", ["feishu", "schedule", "history", "daily", "--limit", "5"]),
        ("runs-bad-limit", ["feishu", "schedule", "runs", "--limit", "0"]),
        ("calendars", ["feishu", "schedule", "calendars"]), ("calendars-date", ["feishu", "schedule", "cal", "2026-12-12", "--refresh"]),
        ("calendars-flag", ["feishu", "schedule", "calendars", "--date", "2026-01-01", "x"]),
        ("calendars-bad", ["feishu", "schedule", "calendars", "--name", "x"]),
        ("refresh-on-ls", ["feishu", "schedule", "runs", "--refresh"]),
        ("missed-on-run", ["feishu", "schedule", "run", "x", "--missed-alert", "true"]),
        ("bogus", ["feishu", "schedule", "bogus"]),
        ("unknown-option", ["feishu", "schedule", "ls", "--bogus"]),
        ("missing-value", ["feishu", "schedule", "add", "--cron"]),
        ("json-value", ["feishu", "schedule", "ls", "--json=x"]),
        ("dashdash", ["feishu", "schedule", "add", "--", "--literal", "prompt"]),
    ]
    for n, a in sched:
        add(case("feishu-schedule-" + n, a, cwd="{SCRATCH}"))
    add(case("feishu-schedule-empty-list", ["feishu", "schedule", "ls"], stub={"feishu:schedule.list": ok({"tasks": []})}))
    add(case("feishu-schedule-runs-empty", ["feishu", "schedule", "runs"], stub={"feishu:schedule.runs": ok({})}))
    add(case("feishu-chats-empty", ["feishu", "chats"], stub={"feishu:chats": ok({"chats": []})}))
    add(case("feishu-send-one", ["feishu", "send", "x"], stub={"feishu:send": ok({"message_id": "om_z"})}))
    add(case("feishu-status-disabled", ["feishu", "status"], stub={"feishu:status": ok({"enabled": False})}))
    add(case("feishu-fallback-to-app", ["feishu", "status"], env={"FUGUE_SOCKET": "{SRVSTUB}"}))
    # open.
    add(case("open-help", ["open", "--help"]))
    add(case("open", ["open", "https://example.com/a b?x=1"], env=pane_env))
    add(case("open-json", ["open", "http://localhost:3000/", "--id", "preview", "--json"], env={"FUGUE_PANE": B2, "FUGUE_SESSION": S1}))
    add(case("open-hidden", ["open", "https://x/"], deck={"deck": {"ok": True, "shown": False}}))
    add(case("open-file", ["open", "{SCRATCH}"]))
    add(case("open-file-path", ["open", "/tmp/some file.html", "--json"]))
    add(case("open-refused-no-fallback", ["open", "https://x/", "--no-fallback"], deck={"deck": {"ok": False, "error": "busy"}}))
    add(case("open-refused-json", ["open", "https://x/", "--no-fallback", "--json"], deck={"deck": {"ok": False}}))
    add(case("open-no-deck", ["open", "https://x/", "--no-fallback"], env={"FUGUE_DECK_SOCKET": "{EMPTY}/deck.sock"}))
    add(case("open-garbage", ["open", "https://x/", "--no-fallback"], deck={"deck": b"garbage"}))
    add(case("open-none", ["open"]))
    add(case("open-ftp", ["open", "ftp://x/"]))
    add(case("open-two", ["open", "https://a/", "https://b/"]))
    add(case("open-bad-flag", ["open", "--bogus"]))
    add(case("open-id-missing", ["open", "https://a/", "--id"]))
    # browser.
    br = [("browser", ["browser"]), ("browser-help", ["browser", "--help"]), ("browser-help-word", ["browser", "help"]),
          ("browser-navigate", ["browser", "navigate", "https://example.com", "--id", "k", "--wait-ms", "500", "--ephemeral"]),
          ("browser-open-json", ["browser", "open", "https://example.com", "--json"]),
          ("browser-navigate-none", ["browser", "navigate"]), ("browser-navigate-bad", ["browser", "navigate", "ftp://x"]),
          ("browser-snapshot", ["browser", "snapshot", "--interactive-only", "--max-elements", "50"]),
          ("browser-click", ["browser", "click", "e1", "--js"]), ("browser-click-none", ["browser", "click"]),
          ("browser-hover", ["browser", "hover", "#menu"]), ("browser-fill", ["browser", "fill", "e2", "hello world"]),
          ("browser-fill-one", ["browser", "fill", "e2"]), ("browser-select", ["browser", "select", "e3", "b"]),
          ("browser-press", ["browser", "press", "Enter", "--ref", "e4"]), ("browser-press-none", ["browser", "press"]),
          ("browser-scroll", ["browser", "scroll"]), ("browser-scroll-top", ["browser", "scroll", "TOP", "--px", "100"]),
          ("browser-scroll-bad", ["browser", "scroll", "sideways"]), ("browser-scroll-two", ["browser", "scroll", "up", "down"]),
          ("browser-back", ["browser", "back"]), ("browser-forward", ["browser", "forward"]), ("browser-reload", ["browser", "reload"]),
          ("browser-back-extra", ["browser", "back", "x"]),
          ("browser-wait", ["browser", "wait", "--text", "Done", "--selector", "#x", "--network-idle", "--ms", "10", "--timeout-ms", "20000"]),
          ("browser-screenshot", ["browser", "screenshot", "--out", "/tmp/s.png", "--full-page"]),
          ("browser-eval", ["browser", "eval", "1", "+", "1"]), ("browser-eval-none", ["browser", "eval"]),
          ("browser-console", ["browser", "console", "--clear"]), ("browser-network", ["browser", "network", "--errors-only"]),
          ("browser-ls", ["browser", "ls"]), ("browser-close", ["browser", "close", "--id", "k"]),
          ("browser-bogus", ["browser", "bogus"]), ("browser-bad-flag", ["browser", "ls", "--bogus"]),
          ("browser-id-missing", ["browser", "ls", "--id"]), ("browser-value-missing", ["browser", "wait", "--text"])]
    for n, a in br:
        add(case(n, a, env={"FUGUE_PANE": PANE_UUID, "FUGUE_SESSION": S1}))
    add(case("browser-eval-string", ["browser", "eval", "x"], deck={"deck": {"ok": True, "value": "a string"}}))
    add(case("browser-eval-number", ["browser", "eval", "x"], deck={"deck": {"ok": True, "value": 42}}))
    add(case("browser-eval-null", ["browser", "eval", "x"], deck={"deck": {"ok": True, "value": None}}))
    add(case("browser-console-empty", ["browser", "console"], deck={"deck": {"ok": True, "entries": []}}))
    add(case("browser-ls-empty", ["browser", "ls"], deck={"deck": {"ok": True}}))
    add(case("browser-failed", ["browser", "click", "e9"], deck={"deck": {"ok": False, "error": "no such ref"}}))
    add(case("browser-failed-json", ["browser", "click", "e9", "--json"], deck={"deck": {"ok": False, "error": "no such ref"}}))
    add(case("browser-snapshot-missing", ["browser", "snapshot"], deck={"deck": {"ok": True, "other": 1}}))
    add(case("browser-default-url", ["browser", "back"], deck={"deck": {"ok": True, "url": "https://x/"}}))
    add(case("browser-no-deck", ["browser", "ls"], env={"FUGUE_DECK_SOCKET": "{EMPTY}/deck.sock"}))
    add(case("browser-no-deck-json", ["browser", "ls", "--json"], env={"FUGUE_DECK_SOCKET": "{EMPTY}/deck.sock"}))
    add(case("browser-garbage", ["browser", "ls"], deck={"deck": b"garbage"}))
    # remote.
    add(case("remote", ["remote"]))
    add(case("remote-help", ["remote", "--help"]))
    add(case("remote-add", ["remote", "add", "box2", "https://box2.example:8765/?token=abc&x=1"]))
    add(case("remote-add-json", ["remote", "add", "box3", "box3:8765", "--token", "T", "--json"]))
    add(case("remote-add-bad-name", ["remote", "add", "Box", "http://x"]))
    add(case("remote-add-bad-url", ["remote", "add", "box", "ftp://x"]))
    add(case("remote-add-missing", ["remote", "add", "box"]))
    add(case("remote-add-token-missing", ["remote", "add", "box", "http://x", "--token"]))
    add(case("remote-ls", ["remote", "ls"]))
    add(case("remote-ls-json", ["remote", "list", "--json"]))
    add(case("remote-ls-extra", ["remote", "ls", "x"]))
    add(case("remote-rm", ["remote", "rm", "devbox", "--json"]))
    add(case("remote-rm-missing", ["remote", "remove", "nope"]))
    add(case("remote-rm-none", ["remote", "rm"]))
    add(case("remote-bogus", ["remote", "bogus"]))
    file_env = {"FUGUE_SERVER_SOCKET": "none"}
    add(case("remote-file-add", ["remote", "add", "filebox", "http://filebox:1/?token=tok"], env=file_env, check_file="{HOME}/remotes.json"))
    add(case("remote-file-ls", ["remote", "ls"], env=file_env, remotes_file={"hosts": [{"name": "b", "url": "http://b/", "token": ""},
                                                                                          {"name": "a", "url": "http://a/", "token": "t", "source": "deck"}]}))
    add(case("remote-file-ls-json", ["remote", "ls", "--json"], env=file_env, remotes_file={"hosts": [{"name": "a", "url": "http://a/", "token": "t", "source": "deck"}]}))
    add(case("remote-file-rm", ["remote", "rm", "a"], env=file_env, remotes_file={"hosts": [{"name": "a", "url": "http://a/", "token": "t"}]}, check_file="{HOME}/remotes.json"))
    add(case("remote-file-rm-missing", ["remote", "rm", "zz"], env=file_env))
    add(case("remote-file-corrupt", ["remote", "ls"], env=file_env, remotes_raw=b"{nope"))
    add(case("host-missing-name", ["--host"]))
    add(case("host-empty-name", ["--host=", "ls"]))
    add(case("host-help", ["--host", "devbox", "--help"]))
    add(case("host-help-empty", ["--host", "devbox"]))
    add(case("host-unknown", ["--host", "nope", "ls"]))
    add(case("host-unknown-file", ["--host", "nope", "ls"], env=file_env))
    add(case("host-ssh", ["--host", "ssh-box", "ls"]))
    add(case("host-events", ["--host", "devbox", "events"], stub={}))
    add(case("host-local-only", ["--host", "devbox", "web", "--json"]))
    add(case("host-send-needs-block", ["--host", "devbox", "send", "hi"], env=pane_env))
    add(case("host-json-first", ["--host", "devbox", "--json", "ls"]))
    add(case("host-unreachable-json", ["--host", "devbox", "ls", "--json"]))
    # --state-dir / --socket.
    add(case("state-dir-flag", ["ls", "--state-dir", "{STATE}"], env={"FUGUE_STATE_DIR": "{EMPTY}"}))
    add(case("state-dir-equals", ["--state-dir={STATE}", "whoami", "--json"], env={"FUGUE_STATE_DIR": "{EMPTY}"}))
    add(case("state-dir-empty", ["ls", "--state-dir="]))
    add(case("state-dir-missing", ["ls", "--state-dir"]))
    add(case("state-dir-new", ["ls", "--state-dir", "{SCRATCH}/newstate"]))
    add(case("socket-unix-url", ["ls", "--socket", "unix://{APP}"]))
    add(case("socket-unix-single-slash", ["ls", "--socket", "unix:{APP}"]))
    add(case("socket-relative", ["ls", "--socket", "rel.sock"]))
    add(case("socket-host-url", ["ls", "--socket", "unix://host/x.sock"]))
    add(case("socket-query", ["ls", "--socket", "unix:///x.sock?y"]))
    add(case("socket-missing", ["ls", "--socket", "{EMPTY}/none.sock"]))
    add(case("socket-public-dir", ["ls", "--socket", "{PUBLIC}/control.sock"]))
    add(case("socket-not-socket", ["ls", "--socket", "{SCRATCH}/args.json"]))
    add(case("socket-pane-not-inherited", ["capture", "--socket", "{APP}"], env=pane_env))
    add(case("socket-pane-inherited", ["capture", "--socket", "{APP}"], env={"FUGUE_PANE": PANE_UUID, "FUGUE_SOCKET": "{APP}"}))
    add(case("socket-after-dashdash", ["run", "--", "/bin/echo", "--socket", "x"]))
    add(case("flags-before-command-json", ["--json", "ls"]))
    add(case("flags-before-command-block", ["-b", B2, "block", "capture", "--trim"]))
    add(case("flags-before-unknown", ["--trim"]))
    add(case("no-socket-anywhere", ["ls"], env={"FUGUE_STATE_DIR": "{EMPTY}"}))
    add(case("no-socket-anywhere-json", ["ls", "--json"], env={"FUGUE_STATE_DIR": "{EMPTY}"}))
    return c


def server_steps():
    """One command sequence; `{S0}`, `{W0}`, `{B0}`... name the server's ids in listing order."""
    return [
        ["ls"], ["ls", "--json"], ["session", "ls", "--json"],
        ["new", "--label", "alpha", "--", "/bin/sh", "-c", "printf 'hello\\n'; exec cat"],
        ["new", "--", "/bin/cat"],
        ["block", "ls"], ["window", "ls", "--json"], ["whoami", "-b", "{B0}", "--json"],
        ["capture", "-b", "{B0}"], ["capture", "-b", "{B0}", "--trim", "--json"],
        ["send", "-b", "{B1}", "abc", "--enter"], ["send-key", "-b", "{B1}", "enter"], ["send-key", "-b", "{B1}", "x", "y"],
        ["split", "-b", "{B0}", "--", "/bin/cat"], ["split", "left", "-b", "{B0}", "--ratio", "30", "--", "/bin/cat"],
        ["window", "rename", "{W0}", "renamed"], ["session", "rename", "{S0}", "sess"], ["block", "rename", "{B0}", "lbl"],
        ["focus", "{B0}"], ["focus", "{W0}"], ["window", "focus", "{W0}"], ["block", "focus", "{B0}"],
        ["window", "focus", "next", "-s", "{S0}"],
        ["zoom", "-b", "{B0}", "--on"], ["zoom", "-b", "{B0}", "--json"], ["swap", "{B0}", "{B1}"],
        ["move", "{B0}", "left", "{B1}"], ["resize", "{B0}", "left", "10"],
        ["api", "call", "session.list"], ["api", "call", "session.view", '{"session_id":"{S0}"}', "--json"],
        ["window", "inspect", "{W0}"], ["block", "inspect", "{B0}", "--json"], ["session", "inspect", "{S0}"],
        ["session", "move", "{S0}", "--index", "1"], ["window", "move", "{W0}", "--index", "1"],
        ["web", "status"], ["feishu", "status", "--json"], ["actions"], ["do", "x"], ["keymap"],
        ["block", "call", "pwd", "-b", "{B0}"], ["block", "call", "title", "-b", "{B0}", "--json"],
        ["kill", "-b", "{B2}"], ["wait", "{W0}", "--for", "0.5"], ["window", "close", "{W1}"], ["kill", "{S0}"], ["ls"],
        ["new", "--cwd", "{SRVDIR}", "--", "/bin/sh", "-c", "sleep 1; exit 3"], ["wait", "{BLAST}", "--for", "10", "--json"],
        ["run", "--", "/bin/sh", "-c", "sleep 1"], ["wait", "{WLAST}", "--for", "10"],
    ]


UUID_RE = re.compile(r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}")
TIME_RE = re.compile(r"\b\d\d:\d\d:\d\d\b")


class Normalizer:
    def __init__(self, replacements=()):
        self.ids = {}
        self.replacements = list(replacements)

    def __call__(self, text, server=False):
        for a, b in self.replacements:
            if a:
                text = text.replace(a, b).replace(a.replace("/", "\\/"), b)
        text = TIME_RE.sub("<TIME>", text)
        if server:
            def sub(m):
                key = m.group(0).lower()
                if key not in self.ids:
                    self.ids[key] = "<ID%d>" % (len(self.ids) + 1)
                return self.ids[key]
            text = UUID_RE.sub(sub, text)
            text = re.sub(r'("(?:app_pid|server_pid|pid|child_pid|foreground_pid|foreground_group|pgid)" ?: ?)\d+', r"\1<PID>", text)
            text = re.sub(r'("[a-z_]*(?:_at|_ms|time|revision|generation|seq|started|uptime[a-z_]*)" ?: ?)[0-9.e+-]+', r"\1<N>", text)
            text = re.sub(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:?\d\d)?", "<ISO>", text)
        return text


def normalize_request(obj):
    """A request as compared: numbers as floats (Swift writes doubles), keys sorted. The ask hook's
    `questions_json` is JSON inside a string, whose key order the Swift CLI does not fix: it is
    compared decoded."""
    if isinstance(obj, dict):
        out = {}
        for k, v in sorted(obj.items()):
            if k == "questions_json" and isinstance(v, str):
                try:
                    v = {"decoded": json.loads(v)}
                except ValueError:
                    pass
            out[k] = normalize_request(v)
        return out
    if isinstance(obj, list):
        return [normalize_request(v) for v in obj]
    if isinstance(obj, bool) or obj is None or isinstance(obj, str):
        return obj
    if isinstance(obj, (int, float)):
        return float(obj)
    return obj


class Harness:
    def __init__(self, opts):
        self.opts = opts
        base = opts.scratch or tempfile.mkdtemp(prefix="fcp-", dir="/tmp")
        self.scratch = Path(base)
        self.scratch.mkdir(parents=True, exist_ok=True)
        os.chmod(self.scratch, 0o700)
        self.dirs = {}
        for name in ["st", "sv", "fs", "dk", "empty", "home", "public"]:
            d = self.scratch / name
            d.mkdir(exist_ok=True)
            os.chmod(d, 0o755 if name == "public" else 0o700)
            self.dirs[name] = d
        self.app = Stub(self.dirs["st"] / "control.sock", app_handler)
        self.srvstub = Stub(self.dirs["sv"] / "control.sock", server_refusing_handler)
        self.deck = Stub(self.dirs["dk"] / "deck.sock", deck_handler)
        self.framed = FramedStub(self.dirs["fs"] / "server.sock")
        public = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        public.bind(str(self.dirs["public"] / "control.sock"))
        public.listen(1)
        self.public = public
        (self.scratch / "args.json").write_text('{"from":"file","n":3}')
        (self.scratch / "msg.txt").write_text("message body\nline 2\n")
        (self.scratch / "empty.txt").write_text("  \n")
        (self.scratch / "pre.sh").write_text("exit 0\n")
        (self.scratch / "init.lua").write_text("fugue.bind('cmd+k', 'pane.zoom')\n")
        self.bundles = {"swift": self.make_bundle("swift", opts.swift), "rust": self.make_bundle("rust", opts.rust)}
        self.servers = []

    def make_bundle(self, kind, binary):
        app = self.scratch / ("b-" + kind) / "Fugue.app" / "Contents"
        (app / "MacOS").mkdir(parents=True, exist_ok=True)
        (app / "Resources" / "bin").mkdir(parents=True, exist_ok=True)
        (app / "Resources" / "Fugue_Fugue.bundle" / "AgentIntegration").mkdir(parents=True, exist_ok=True)
        (app / "Info.plist").write_text(INFO_PLIST)
        gui = app / "MacOS" / "Fugue"
        gui.write_text(GUI_STUB)
        gui.chmod(0o755)
        (app / "Resources" / "Fugue_Fugue.bundle" / "AgentIntegration" / "guide.md").write_text(GUIDE)
        cli = app / "Resources" / "bin" / "fugue"
        shutil.copy2(binary, cli)
        return cli

    def subst(self, text, extra=None):
        values = {
            "SCRATCH": str(self.scratch), "STATE": str(self.dirs["st"]), "APP": str(self.dirs["st"] / "control.sock"),
            "SRVSTUB": str(self.dirs["sv"] / "control.sock"), "EMPTY": str(self.dirs["empty"]), "HOME": str(self.dirs["home"]),
            "PUBLIC": str(self.dirs["public"]),
        }
        values.update(extra or {})
        for k, v in values.items():
            text = text.replace("{" + k + "}", v)
        return text

    def base_env(self):
        return {
            "PATH": "/usr/bin:/bin", "HOME": str(self.dirs["home"]), "LANG": "en_US.UTF-8", "TZ": "UTC",
            "FUGUE_STATE_DIR": str(self.dirs["st"]),
            "FUGUE_SERVER_SOCKET": str(self.dirs["fs"] / "server.sock"),
            "FUGUE_DECK_SOCKET": str(self.dirs["dk"] / "deck.sock"),
            "FUGUE_REMOTES_FILE": str(self.dirs["home"] / "remotes.json"),
        }

    def run_cli(self, kind, args, env, stdin, cwd, timeout=20):
        try:
            p = subprocess.run([str(self.bundles[kind])] + args, input=stdin if stdin is not None else b"",
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, cwd=cwd, timeout=timeout)
            return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")
        except subprocess.TimeoutExpired as e:
            return "timeout", (e.stdout or b"").decode("utf-8", "replace"), (e.stderr or b"").decode("utf-8", "replace")

    def run_stub_case(self, c):
        results = {}
        for kind in ("swift", "rust"):
            self.app.reset(c.get("stub"))
            self.srvstub.reset(c.get("stub"))
            self.deck.reset(c.get("deck"))
            self.framed.reset(c.get("framed"))
            remotes = self.dirs["home"] / "remotes.json"
            if remotes.exists():
                remotes.unlink()
            if "remotes_file" in c:
                remotes.write_text(json.dumps(c["remotes_file"]))
            if "remotes_raw" in c:
                remotes.write_bytes(c["remotes_raw"])
            for leftover in ("newstate", "statusline-dir"):
                shutil.rmtree(self.scratch / leftover, ignore_errors=True)
            # A status line report one CLI wrote must not be the other's (a repeated report is not rewritten).
            shutil.rmtree(self.dirs["st"] / "statusline", ignore_errors=True)
            env = self.base_env()
            for k, v in (c.get("env") or {}).items():
                env[k] = self.subst(v)
            args = [self.subst(a) for a in c["args"]]
            cwd = self.subst(c.get("cwd", str(self.scratch)))
            code, out, err = self.run_cli(kind, args, env, c.get("stdin"), cwd)
            norm = Normalizer([(str(self.bundles[kind].parents[3]), "<BUNDLE>")])
            record = {
                "exit": code,
                "stdout": norm(out),
                "stderr": norm(err),
                "app": [normalize_request(r) for r in self.app.requests],
                "server_control": [normalize_request(r) for r in self.srvstub.requests],
                "deck": [normalize_request(r) for r in self.deck.requests],
                "server_rpc": [normalize_request(r) for r in self.framed.requests],
            }
            if "check_file" in c:
                path = Path(self.subst(c["check_file"]))
                mode = oct(path.stat().st_mode & 0o777) if path.exists() else None
                text = path.read_text() if path.exists() else None
                if text is not None:
                    # When a status line report was written.
                    text = re.sub(r'("timestampMs" ?: ?)\d+', r"\1<N>", text)
                record["file"] = (text, mode)
            results[kind] = record
        return results

    # Real servers.
    def start_server(self, tag):
        d = self.scratch / ("srv-" + tag)
        shutil.rmtree(d, ignore_errors=True)
        d.mkdir()
        os.chmod(d, 0o700)
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.dirs["home"]), "SHELL": "/bin/sh", "TZ": "UTC", "LANG": "en_US.UTF-8"}
        log = open(d / "server.log", "w")
        p = subprocess.Popen([self.opts.server, "--state-dir", str(d), "--http-bind", "none"], env=env, stdout=log, stderr=log)
        self.servers.append(p)
        sock = d / "control.sock"
        for _ in range(200):
            if sock.exists():
                break
            time.sleep(0.05)
        if not sock.exists():
            raise RuntimeError("fugue-server did not start: " + (d / "server.log").read_text())
        return d

    def control(self, sock, req):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(str(sock))
        s.sendall(json.dumps(req).encode() + b"\n")
        data = b""
        while b"\n" not in data:
            chunk = s.recv(65536)
            if not chunk:
                break
            data += chunk
        s.close()
        return json.loads(data.split(b"\n")[0])

    def ids(self, srv):
        listing = self.control(srv / "control.sock", {"op": "list"})
        out = {"SRVDIR": str(srv)}
        si = wi = bi = 0
        for s in listing.get("sessions", []):
            out["S%d" % si] = s["session_id"]
            si += 1
            for w in s.get("windows", []):
                out["W%d" % wi] = w["window_id"]
                wi += 1
                for b in w.get("blocks", []):
                    out["B%d" % bi] = b["block_id"]
                    out["BLAST"] = b["block_id"]
                    bi += 1
                out["WLAST"] = w["window_id"]
        return out

    def run_server_sequence(self):
        results = []
        srv = {"swift": self.start_server("swift"), "rust": self.start_server("rust")}
        norms = {k: Normalizer([(str(srv[k]), "<SRV>"), (str(srv[k]).replace("/private", ""), "<SRV>")]) for k in srv}
        for i, step in enumerate(server_steps()):
            name = "server-%02d-%s" % (i, "-".join(a for a in step if not a.startswith("{"))[:40])
            if self.opts.filter and self.opts.filter not in name:
                continue
            pair = {}

            def one(kind):
                ids = self.ids(srv[kind])
                args = [self.subst(a, ids) for a in step]
                env = {"PATH": "/usr/bin:/bin", "HOME": str(self.dirs["home"]), "TZ": "UTC", "LANG": "en_US.UTF-8",
                       "FUGUE_SOCKET": str(srv[kind] / "control.sock"), "FUGUE_STATE_DIR": str(self.dirs["empty"]),
                       "FUGUE_SERVER_SOCKET": str(srv[kind] / "server.sock"), "FUGUE_DECK_SOCKET": str(self.dirs["empty"] / "deck.sock"),
                       "FUGUE_REMOTES_FILE": str(self.dirs["home"] / "remotes.json")}
                code, out, err = self.run_cli(kind, args, env, None, str(self.scratch))
                pair[kind] = (code, out, err)

            # Both at once, so a step that waits sees each server in the same state.
            threads = [threading.Thread(target=one, args=(k,)) for k in ("swift", "rust")]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            for kind in ("swift", "rust"):
                code, out, err = pair[kind]
                pair[kind] = {"exit": code, "stdout": norms[kind](out, server=True), "stderr": norms[kind](err, server=True)}
            time.sleep(0.3)
            if step[0] in ("new", "split", "run"):
                # A new terminal's title moves on as its program starts (/bin/sh shows "sh", then
                # "bash", then what it execs): wait until both servers' titles stop changing, so the
                # next listing compares the same moment instead of two different ones.
                for kind in ("swift", "rust"):
                    self.settle_titles(srv[kind])
            results.append((name, pair))
        return results

    def server_titles(self, srv_dir):
        """Every block's (id, title, program) on one scratch server, or None when it does not answer."""
        try:
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.settimeout(2)
            sock.connect(str(srv_dir / "control.sock"))
            sock.sendall(b'{"op":"call","method":"server.state","args":{}}\n')
            data = b""
            while not data.endswith(b"\n"):
                chunk = sock.recv(65536)
                if not chunk:
                    break
                data += chunk
            sock.close()
            state = json.loads(data.decode() or "{}").get("result") or {}
        except (OSError, ValueError):
            return None
        return sorted(
            (b.get("block_id"), b.get("title"), b.get("program_name"))
            for s in state.get("sessions", []) for w in s.get("windows", []) for b in w.get("blocks", [])
        )

    def settle_titles(self, srv_dir, limit=5.0):
        """Waits (up to `limit` s) until two reads 0.3 s apart give the same titles."""
        deadline = time.monotonic() + limit
        last = self.server_titles(srv_dir)
        while time.monotonic() < deadline:
            time.sleep(0.3)
            now = self.server_titles(srv_dir)
            if now is not None and now == last:
                return
            last = now

    def close(self):
        for p in self.servers:
            p.terminate()
            try:
                p.wait(5)
            except subprocess.TimeoutExpired:
                p.kill()
        if not self.opts.keep:
            shutil.rmtree(self.scratch, ignore_errors=True)


def diff(a, b):
    lines = []
    for key in a:
        if a[key] != b.get(key):
            lines.append("  %s:\n    swift: %r\n    rust:  %r" % (key, a[key], b.get(key)))
    return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--swift", default=str(REPO / ".build/debug/FugueCLI"))
    ap.add_argument("--rust", default=str(REPO / "server/target/debug/fugue"))
    ap.add_argument("--server", default=str(REPO / "server/target/debug/fugue-server"))
    ap.add_argument("--filter", default="")
    ap.add_argument("--scratch", default="")
    ap.add_argument("--no-server", action="store_true", help="skip the real fugue-server sequence")
    ap.add_argument("--keep", action="store_true")
    ap.add_argument("--json-report", default="")
    ap.add_argument("-v", "--verbose", action="store_true")
    opts = ap.parse_args()
    for p in (opts.swift, opts.rust) + (() if opts.no_server else (opts.server,)):
        if not os.path.exists(p):
            sys.exit("missing binary: %s" % p)
    h = Harness(opts)
    passed, failed, intended = [], [], []
    report = []
    try:
        cases = [c for c in build_cases() if opts.filter in c["name"]]
        names = [c["name"] for c in build_cases()]
        dupes = {n for n in names if names.count(n) > 1}
        if dupes:
            sys.exit("duplicate case names: %s" % sorted(dupes))
        for c in cases:
            r = h.run_stub_case(c)
            same = r["swift"] == r["rust"]
            report.append({"name": c["name"], "args": c["args"], "match": same, "swift": r["swift"], "rust": r["rust"]})
            if same:
                passed.append(c["name"])
                if opts.verbose:
                    print("ok    " + c["name"])
            elif c["name"] in INTENTIONAL_DIFFERENCES:
                intended.append(c["name"])
                print("diff  %s (intended: %s)" % (c["name"], INTENTIONAL_DIFFERENCES[c["name"]]))
            else:
                failed.append(c["name"])
                print("FAIL  %s %s\n%s" % (c["name"], c["args"], diff(r["swift"], r["rust"])))
        if not opts.no_server:
            for name, pair in h.run_server_sequence():
                same = pair["swift"] == pair["rust"]
                report.append({"name": name, "match": same, "swift": pair["swift"], "rust": pair["rust"]})
                if same:
                    passed.append(name)
                    if opts.verbose:
                        print("ok    " + name)
                elif name in INTENTIONAL_DIFFERENCES:
                    intended.append(name)
                    print("diff  %s (intended: %s)" % (name, INTENTIONAL_DIFFERENCES[name]))
                else:
                    failed.append(name)
                    print("FAIL  %s\n%s" % (name, diff(pair["swift"], pair["rust"])))
    finally:
        h.close()
    if opts.json_report:
        Path(opts.json_report).write_text(json.dumps(report, indent=1, ensure_ascii=False))
    print("\n%d cases: %d match, %d intended differences, %d differ" % (len(passed) + len(failed) + len(intended), len(passed), len(intended), len(failed)))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
