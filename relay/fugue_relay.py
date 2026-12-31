#!/usr/bin/env python3
"""Self-contained zero-dependency HTTP + WebSocket relay server for Fugue Web Terminal.

Fugue desktop connects outbound to `/_fugue/tunnel` over WebSocket, registers a
random tunnel ID (owned by whoever first presented its per-tunnel secret; the
relay keeps a SHA-256 of that secret, on disk when `--state-file` is given), and
multiplexes incoming browser HTTP and WebSocket connections addressed to
`/t/<tunnelId>/...` back to the local fugue-server.

With `--preview-port`, a second port (same TLS certificate) carries the Web Shell
side panel's previews of local pages and files: a request there is routed to a
tunnel by `/t/<tunnelId>/_fugue_preview/...` (the preview's entry and files) or
by the `fugue_pv_tunnel` cookie the entry sets (a proxied page's own paths), and
its stream opens with the payload `preview` so Fugue connects it to its preview
listener, never to the web terminal. Only tunnels that registered with
`"preview": true` get such streams; the registration reply tells them the
preview port (`"preview": {"port", "scheme"}`).

An HTTP answer that comes faster than its browser reads it is held back at its
source: a tunnel that registered with `"flow": true` stops reading that stream
at `FRAME_PAUSE` and goes on at `FRAME_RESUME`. For any other tunnel the relay
keeps what it can and ends the stream past that.

Requires only Python 3.7+ standard library.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import hashlib
import hmac
import html
import json
import logging
import os
import re
import signal
import socket
import ssl
import struct
import sys
import time
from typing import Dict, List, Optional, Tuple

PROTOCOL_VERSION = 1
WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

FRAME_OPEN = 0x01
FRAME_DATA = 0x02
FRAME_EOF = 0x03
FRAME_CLOSE = 0x04
# Relay to tunnel, for one HTTP stream: send no more of it for now, and go on.
FRAME_PAUSE = 0x05
FRAME_RESUME = 0x06
# The FRAME_OPEN payload of a stream from the preview port.
OPEN_PREVIEW = b"preview"
PREVIEW_TUNNEL_COOKIE = "fugue_pv_tunnel"

MAX_HEADER_BYTES = 32 * 1024
MAX_WS_PAYLOAD_BYTES = 1024 * 1024
MAX_CHUNKED_BODY_BYTES = 64 * 1024
MAX_CHUNK_LINE_BYTES = 4096
STREAM_CHUNK_BYTES = 32 * 1024
STREAM_QUEUE_MAXSIZE = 64
# What the relay keeps for a client that reads slower than the tunnel delivers. A WebSocket
# (a terminal) stays at this size: with more, a slow phone would show output minutes old.
STREAM_MAX_BUFFER_BYTES = STREAM_QUEUE_MAXSIZE * STREAM_CHUNK_BYTES
# An HTTP answer arrives as fast as the tunnel carries it, so all of it may wait here: an image,
# a long conversation, a page's bundle.
HTTP_MAX_BUFFER_BYTES = 32 * 1024 * 1024
# Past the first a tunnel that can wait is asked to, and below the second to go on. What is under
# way when it is asked still arrives, which is what the rest of the buffer is for.
HTTP_PAUSE_BYTES = 4 * 1024 * 1024
HTTP_RESUME_BYTES = 1024 * 1024
# All streams together; past it a stream only gets STREAM_MAX_BUFFER_BYTES.
TOTAL_MAX_BUFFER_BYTES = 256 * 1024 * 1024
STREAM_DRAIN_TIMEOUT = 15.0
WS_CLOSE_TIMEOUT = 1.5
MAX_STORED_SECRETS = 1024
# A tunnel ID nobody has connected with for this long may be claimed again.
TUNNEL_OWNER_TTL_SECONDS = 90 * 24 * 3600
# How stale an owner's persisted "last used" time may get before it is rewritten.
TUNNEL_OWNER_TOUCH_SECONDS = 3600
STATE_FILE_VERSION = 1
DEFAULT_MAX_CONNECTIONS = 256

TUNNEL_ID_RE = re.compile(r"^[A-Za-z0-9_-]{8,64}$")
TUNNEL_PATH_RE = re.compile(r"^(?:.*/)?t/([A-Za-z0-9_-]{8,64})(?:/.*)?$")
PREVIEW_PATH_RE = re.compile(r"^/t/([A-Za-z0-9_-]{8,64})/_fugue_preview(?:/.*)?$")

LOG = logging.getLogger("fugue_relay")


class RelayConfigError(ValueError):
    """The relay cannot start with the given configuration."""


def _hash_secret(secret: str) -> str:
    return hashlib.sha256(secret.encode("utf-8")).hexdigest()


class _TunnelOwner:
    """Who owns a tunnel ID: the SHA-256 of the owner's secret and when it was last used."""

    __slots__ = ("sha256", "last_used", "saved_last_used")

    def __init__(self, sha256: str, last_used: float):
        self.sha256 = sha256
        self.last_used = last_used
        # The value in the state file, which is rewritten only when it has gone stale.
        self.saved_last_used = last_used


def _set_tcp_nodelay(writer: asyncio.StreamWriter) -> None:
    sock = writer.get_extra_info("socket")
    if sock is not None:
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        except OSError:
            pass


def _abort_writer(writer: asyncio.StreamWriter) -> None:
    transport = getattr(writer, "transport", None)
    if transport is not None:
        try:
            transport.abort()
        except OSError:
            pass
    try:
        writer.close()
    except OSError:
        pass


def _unmask_payload(payload: bytes, mask_key: bytes) -> bytes:
    """Fast RFC 6455 XOR unmasking using big-int arithmetic."""
    n = len(payload)
    if n == 0:
        return b""
    repeats = (n + 3) // 4
    full_mask = (mask_key * repeats)[:n]
    unmasked = int.from_bytes(payload, "big") ^ int.from_bytes(full_mask, "big")
    return unmasked.to_bytes(n, "big")


def _render_html_page(status: int, title: str, detail: str) -> bytes:
    safe_title = html.escape(title)
    safe_detail = html.escape(detail)
    doc = f"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{safe_title}</title>
<style>
html,body{{height:100%;margin:0;background:#1a1b26;color:#c0caf5;font:14px/1.6 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}}
body{{display:grid;place-items:center;padding:24px;box-sizing:border-box}}
.card{{max-width:440px;padding:20px 22px;border-radius:12px;background:#24283b;border:1px solid rgba(122,162,247,0.3);text-align:center}}
h1{{margin:0 0 8px;font-size:16px;color:#7aa2f7}}
p{{margin:0;color:#a9b1d6;font-size:13px}}
.code{{display:inline-block;margin-bottom:8px;padding:2px 8px;border-radius:4px;background:rgba(122,162,247,0.14);color:#7aa2f7;font:12px monospace}}
</style>
</head>
<body>
<div class="card">
  <div class="code">HTTP {status}</div>
  <h1>{safe_title}</h1>
  <p>{safe_detail}</p>
</div>
</body>
</html>
"""
    return doc.encode("utf-8")


async def _send_http_response(
    writer: asyncio.StreamWriter,
    status: int,
    reason: str,
    content_type: str,
    body: bytes,
    head_only: bool = False,
    extra_headers: Optional[List[str]] = None,
) -> None:
    lines = [
        f"HTTP/1.1 {status} {reason}",
        f"Content-Type: {content_type}",
        f"Content-Length: {len(body)}",
        "Cache-Control: no-store",
        "X-Content-Type-Options: nosniff",
        "X-Frame-Options: DENY",
    ]
    if extra_headers:
        lines.extend(extra_headers)
    lines.append("Connection: close")
    lines.append("")
    lines.append("")
    headers = "\r\n".join(lines).encode("ascii")
    try:
        writer.write(headers if head_only else headers + body)
        await writer.drain()
    except OSError:
        pass


async def _read_http_headers(
    reader: asyncio.StreamReader, timeout: float = 15.0
) -> Optional[Tuple[bytes, bytes]]:
    buf = bytearray()
    deadline = time.monotonic() + timeout
    while len(buf) < MAX_HEADER_BYTES:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None
        try:
            chunk = await asyncio.wait_for(reader.read(4096), timeout=remaining)
        except (asyncio.TimeoutError, OSError):
            return None
        if not chunk:
            return None
        buf.extend(chunk)
        sep_idx = buf.find(b"\r\n\r\n")
        if sep_idx != -1:
            end = sep_idx + 4
            if end > MAX_HEADER_BYTES:
                return None
            return bytes(buf[:end]), bytes(buf[end:])
    return None


def _parse_http_head(
    header_bytes: bytes,
) -> Optional[Tuple[str, str, str, Dict[str, str], List[Tuple[str, str]]]]:
    try:
        text = header_bytes.decode("latin-1")
    except UnicodeDecodeError:
        return None
    lines = text.split("\r\n")
    if not lines:
        return None
    parts = lines[0].split(" ")
    if len(parts) != 3:
        return None
    method, target, version = parts[0].upper(), parts[1], parts[2]
    headers: Dict[str, str] = {}
    ordered_headers: List[Tuple[str, str]] = []
    for line in lines[1:]:
        if not line:
            continue
        if ":" not in line:
            continue
        name, value = line.split(":", 1)
        clean_name = name.strip()
        clean_value = value.strip()
        lower_name = clean_name.lower()
        if lower_name == "cookie" and lower_name in headers and headers[lower_name]:
            headers[lower_name] = headers[lower_name] + "; " + clean_value
        else:
            headers[lower_name] = clean_value
        ordered_headers.append((clean_name, clean_value))
    return method, target, version, headers, ordered_headers


async def _read_chunked_body(
    reader: asyncio.StreamReader,
    initial: bytes,
    max_bytes: int = MAX_CHUNKED_BODY_BYTES,
    timeout: float = 15.0,
) -> Optional[bytes]:
    max_total_buf = max_bytes + MAX_HEADER_BYTES
    if len(initial) > max_total_buf:
        return None
    buf = bytearray(initial)
    out = bytearray()
    deadline = time.monotonic() + timeout

    async def read_more(max_buf: int) -> bool:
        if len(buf) >= max_buf:
            return False
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        to_read = min(4096, max_buf - len(buf))
        try:
            chunk = await asyncio.wait_for(reader.read(to_read), timeout=remaining)
        except (asyncio.TimeoutError, OSError):
            return False
        if not chunk:
            return False
        buf.extend(chunk)
        return True

    async def find_delimiter(delim: bytes, max_line_bytes: int) -> Optional[int]:
        search_from = 0
        dlen = len(delim)
        while True:
            idx = buf.find(delim, search_from)
            if idx != -1:
                if idx > max_line_bytes:
                    return None
                return idx
            if len(buf) >= max_line_bytes:
                return None
            search_from = max(0, len(buf) - (dlen - 1))
            if not await read_more(min(max_line_bytes, max_total_buf)):
                return None

    async def fill_bytes(needed: int) -> bool:
        while len(buf) < needed:
            if not await read_more(max_total_buf):
                return False
        return True

    while True:
        nl = await find_delimiter(b"\r\n", MAX_CHUNK_LINE_BYTES)
        if nl is None:
            return None
        size_line = bytes(buf[:nl]).split(b";", 1)[0].strip()
        del buf[: nl + 2]
        try:
            chunk_size = int(size_line, 16)
        except ValueError:
            return None
        if chunk_size < 0 or len(out) + chunk_size > max_bytes:
            return None
        if chunk_size == 0:
            # Consume trailing CRLF (or trailer headers ending with CRLFCRLF)
            if not await fill_bytes(2):
                return bytes(out)
            if buf.startswith(b"\r\n"):
                return bytes(out)
            trailer_end = await find_delimiter(b"\r\n\r\n", MAX_HEADER_BYTES)
            if trailer_end is None:
                return None
            return bytes(out)
        if not await fill_bytes(chunk_size + 2):
            return None
        out.extend(buf[:chunk_size])
        if buf[chunk_size : chunk_size + 2] != b"\r\n":
            return None
        del buf[: chunk_size + 2]


class ServerWebSocket:
    """Minimal RFC 6455 server-side WebSocket transport over asyncio streams."""

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
        self.reader = reader
        self.writer = writer
        self._write_lock = asyncio.Lock()
        self.closed = False
        self.last_rx = time.monotonic()

    @staticmethod
    def _encode_frame(opcode: int, payload: bytes) -> bytes:
        length = len(payload)
        header = bytearray([0x80 | (opcode & 0x0F)])
        if length < 126:
            header.append(length)
        elif length <= 0xFFFF:
            header.append(126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(127)
            header.extend(struct.pack("!Q", length))
        return bytes(header) + payload

    async def send_frame(self, opcode: int, payload: bytes = b"") -> None:
        if self.closed:
            raise ConnectionResetError("WebSocket is closed")
        frame = self._encode_frame(opcode, payload)
        async with self._write_lock:
            if self.closed:
                raise ConnectionResetError("WebSocket is closed")
            self.writer.write(frame)
            await self.writer.drain()

    async def send_text(self, text: str) -> None:
        await self.send_frame(0x1, text.encode("utf-8"))

    async def send_binary(self, data: bytes) -> None:
        await self.send_frame(0x2, data)

    async def send_ping(self, payload: bytes = b"") -> None:
        await self.send_frame(0x9, payload[:125])

    async def send_pong(self, payload: bytes = b"") -> None:
        await self.send_frame(0xA, payload[:125])

    async def close(self, code: int = 1000, timeout: float = WS_CLOSE_TIMEOUT) -> None:
        if self.closed:
            return
        self.closed = True
        close_frame = self._encode_frame(0x8, struct.pack("!H", code))

        async def _send_close() -> None:
            async with self._write_lock:
                self.writer.write(close_frame)
                await self.writer.drain()

        send_ok = False
        try:
            await asyncio.wait_for(_send_close(), timeout=timeout)
            send_ok = True
        except (asyncio.TimeoutError, OSError):
            pass
        finally:
            if not send_ok:
                _abort_writer(self.writer)
            else:
                try:
                    self.writer.close()
                    await asyncio.wait_for(self.writer.wait_closed(), timeout=timeout)
                except (asyncio.TimeoutError, OSError):
                    _abort_writer(self.writer)

    async def recv_message(
        self, timeout: Optional[float] = None
    ) -> Optional[Tuple[int, bytes]]:
        """Reads one complete text (0x1) or binary (0x2) WebSocket message.

        Handles control frames (ping/pong/close) and fragmented messages.
        Returns None on clean close or EOF.
        """
        frag_opcode: Optional[int] = None
        frag_chunks = bytearray()

        while True:
            try:
                head_coro = self.reader.readexactly(2)
                head = (
                    await asyncio.wait_for(head_coro, timeout=timeout)
                    if timeout is not None
                    else await head_coro
                )
            except (asyncio.IncompleteReadError, asyncio.TimeoutError, OSError):
                return None

            b0, b1 = head[0], head[1]
            fin = bool(b0 & 0x80)
            rsv = b0 & 0x70
            opcode = b0 & 0x0F
            masked = bool(b1 & 0x80)
            payload_len = b1 & 0x7F

            if not masked or rsv != 0:
                await self.close(1002)
                return None

            is_control = bool(opcode & 0x08)
            if is_control:
                # RFC 6455 §5.5: Control frames MUST NOT be fragmented and MUST have payload <= 125 bytes.
                if (
                    not fin
                    or payload_len > 125
                    or opcode not in (0x8, 0x9, 0xA)
                ):
                    await self.close(1002)
                    return None
            elif opcode not in (0x0, 0x1, 0x2):
                await self.close(1002)
                return None

            try:
                if payload_len == 126:
                    ext = await self.reader.readexactly(2)
                    payload_len = struct.unpack("!H", ext)[0]
                elif payload_len == 127:
                    ext = await self.reader.readexactly(8)
                    payload_len = struct.unpack("!Q", ext)[0]

                if payload_len > MAX_WS_PAYLOAD_BYTES:
                    await self.close(1009)
                    return None

                mask_key = await self.reader.readexactly(4)
                raw_payload = (
                    await self.reader.readexactly(payload_len)
                    if payload_len > 0
                    else b""
                )
            except (asyncio.IncompleteReadError, OSError):
                return None

            payload = _unmask_payload(raw_payload, mask_key)
            self.last_rx = time.monotonic()

            if opcode == 0x8:  # Close
                await self.close(1000)
                return None
            if opcode == 0x9:  # Ping
                try:
                    await self.send_pong(payload)
                except OSError:
                    return None
                continue
            if opcode == 0xA:  # Pong
                continue
            if opcode in (0x1, 0x2):
                if fin:
                    if frag_opcode is not None:
                        await self.close(1002)
                        return None
                    return opcode, payload
                if frag_opcode is not None:
                    await self.close(1002)
                    return None
                frag_opcode = opcode
                frag_chunks = bytearray(payload)
            elif opcode == 0x0:  # Continuation
                if frag_opcode is None:
                    await self.close(1002)
                    return None
                if len(frag_chunks) + len(payload) > MAX_WS_PAYLOAD_BYTES:
                    await self.close(1009)
                    return None
                frag_chunks.extend(payload)
                if fin:
                    done_op = frag_opcode
                    done_data = bytes(frag_chunks)
                    frag_opcode = None
                    frag_chunks.clear()
                    return done_op, done_data
            else:
                await self.close(1002)
                return None


class _BufferTotal:
    """The bytes all streams of a relay hold for their clients."""

    __slots__ = ("used",)

    def __init__(self) -> None:
        self.used = 0


class _StreamState:
    """Per-browser-stream byte-bounded buffer, client writer, and pump tasks."""

    __slots__ = (
        "writer",
        "tasks",
        "buf",
        "total",
        "max_buffer",
        "paused",
        "ready",
        "eof",
        "remote_closed",
        "close_frame_sent",
        "aborted",
        "closed",
    )

    def __init__(self, writer: asyncio.StreamWriter, total: Optional[_BufferTotal] = None):
        self.writer = writer
        self.tasks: List[asyncio.Task] = []
        self.buf = bytearray()
        self.total = total if total is not None else _BufferTotal()
        self.max_buffer = STREAM_MAX_BUFFER_BYTES
        self.paused = False
        self.ready = asyncio.Event()
        self.eof = False
        self.remote_closed = False
        self.close_frame_sent = False
        self.aborted = False
        self.closed = False

    def append_data(self, payload: bytes) -> bool:
        """Appends payload in O(1); returns False if the stream may not hold that much."""
        if self.closed or self.aborted or self.remote_closed or self.eof:
            return True
        size = len(self.buf) + len(payload)
        if size > STREAM_MAX_BUFFER_BYTES and (
            size > self.max_buffer
            or self.total.used + len(payload) > TOTAL_MAX_BUFFER_BYTES
        ):
            return False
        if payload:
            self.buf.extend(payload)
            self.total.used += len(payload)
            self.ready.set()
        return True

    def mark_eof(self) -> None:
        if not self.aborted:
            self.eof = True
            self.ready.set()

    def mark_remote_closed(self) -> None:
        """Remote closed the stream: allow already-buffered response bytes to drain cleanly."""
        self.remote_closed = True
        self.ready.set()

    def take_chunk(self) -> bytes:
        if not self.buf:
            return b""
        if len(self.buf) <= STREAM_CHUNK_BYTES:
            data = bytes(self.buf)
            self.buf.clear()
        else:
            data = bytes(self.buf[:STREAM_CHUNK_BYTES])
            del self.buf[:STREAM_CHUNK_BYTES]
        self.total.used -= len(data)
        if not self.buf and not self.eof and not self.remote_closed and not self.aborted:
            self.ready.clear()
        return data

    def drop_buffer(self) -> None:
        self.total.used -= len(self.buf)
        self.buf.clear()

    def register_tasks(self, tasks: List[asyncio.Task]) -> None:
        self.tasks = tasks
        if self.aborted:
            for task in tasks:
                if not task.done():
                    task.cancel()

    def abort(self) -> None:
        if self.aborted:
            return
        self.aborted = True
        self.closed = True
        self.drop_buffer()
        self.ready.set()
        for task in self.tasks:
            if not task.done():
                task.cancel()
        _abort_writer(self.writer)


def _sanitize_node_meta(tunnel_id: str, raw: object) -> Dict[str, object]:
    """What a tunnel says about itself, as `/_fugue/nodes` lists it: bounded, plain values."""
    meta = raw if isinstance(raw, dict) else {}

    def _clean_str(val: object, max_len: int, default: str = "") -> str:
        if not isinstance(val, str):
            return default
        cleaned = val.strip()
        return cleaned[:max_len] if cleaned else default

    direct_urls: List[str] = []
    raw_urls = meta.get("directUrls")
    if isinstance(raw_urls, list):
        for item in raw_urls[:8]:
            if isinstance(item, str):
                u = item.strip()
                if (u.startswith("http://") or u.startswith("https://")) and len(u) <= 256:
                    if u not in direct_urls:
                        direct_urls.append(u)

    capabilities: List[str] = []
    raw_caps = meta.get("capabilities")
    if isinstance(raw_caps, list):
        for item in raw_caps[:8]:
            if isinstance(item, str):
                c = item.strip()[:32]
                if c and c not in capabilities:
                    capabilities.append(c)

    return {
        "name": _clean_str(meta.get("name"), 128, tunnel_id),
        "os": _clean_str(meta.get("os"), 32, "unknown"),
        "arch": _clean_str(meta.get("arch"), 32, ""),
        "serverVersion": _clean_str(meta.get("serverVersion"), 32, ""),
        "directUrls": direct_urls,
        "authRequired": bool(meta.get("authRequired", False)),
        "capabilities": capabilities,
    }


class TunnelSession:
    """One connected Fugue server or desktop client multiplexing HTTP/WS streams."""

    def __init__(
        self,
        tunnel_id: str,
        ws: ServerWebSocket,
        max_streams: int,
        meta: Optional[Dict[str, object]] = None,
        buffered: Optional[_BufferTotal] = None,
    ):
        self.buffered = buffered if buffered is not None else _BufferTotal()
        self.tunnel_id = tunnel_id
        self.ws = ws
        self.max_streams = max_streams
        self.meta: Dict[str, object] = _sanitize_node_meta(tunnel_id, meta)
        self.connected_at: int = int(time.time())
        self.streams: Dict[int, _StreamState] = {}
        self._next_stream_id = 1
        self.closed = False
        self.last_activity = time.monotonic()
        # Registered with `"preview": true`: it takes streams from the preview port.
        self.preview = False
        # Registered with `"flow": true`: it holds a stream back when asked to.
        self.flow = False

    def node_descriptor(self) -> Dict[str, object]:
        return {
            "tunnelId": self.tunnel_id,
            "name": self.meta["name"],
            "os": self.meta["os"],
            "arch": self.meta["arch"],
            "serverVersion": self.meta["serverVersion"],
            "relayPath": f"/t/{self.tunnel_id}",
            "directUrls": self.meta["directUrls"],
            "authRequired": self.meta["authRequired"],
            "capabilities": self.meta["capabilities"],
            "connectedAt": self.connected_at,
        }

    def allocate_stream(
        self, writer: asyncio.StreamWriter
    ) -> Optional[Tuple[int, _StreamState]]:
        if self.closed or len(self.streams) >= self.max_streams:
            return None
        for _ in range(self.max_streams + 4):
            stream_id = self._next_stream_id
            self._next_stream_id = (self._next_stream_id % 0x7FFFFFFF) + 1
            if stream_id not in self.streams:
                state = _StreamState(writer, self.buffered)
                self.streams[stream_id] = state
                return stream_id, state
        return None

    def release_stream(
        self, stream_id: int, expected: Optional[_StreamState] = None
    ) -> None:
        if expected is None:
            self.streams.pop(stream_id, None)
            return
        if self.streams.get(stream_id) is expected:
            self.streams.pop(stream_id, None)

    async def send_mux(self, frame_type: int, stream_id: int, payload: bytes = b"") -> None:
        header = struct.pack("!BI", frame_type, stream_id)
        await self.ws.send_binary(header + payload)

    async def _send_mux_close_bounded(self, stream_id: int) -> None:
        if self.closed or self.ws.closed:
            return
        try:
            await asyncio.wait_for(
                self.send_mux(FRAME_CLOSE, stream_id), timeout=WS_CLOSE_TIMEOUT
            )
        except (asyncio.TimeoutError, OSError):
            pass

    async def deliver_from_client_frame(
        self, frame_type: int, stream_id: int, payload: bytes
    ) -> None:
        stream = self.streams.get(stream_id)
        if stream is None or stream.aborted or stream.remote_closed:
            return
        if frame_type == FRAME_DATA:
            if stream.append_data(payload):
                await self._pause_if_behind(stream_id, stream)
                return
            # Allow one event-loop turn for healthy consumers to drain a multi-MB burst
            # read in one TCP cycle, without blocking sibling streams.
            await asyncio.sleep(0)
            if stream.aborted or stream.remote_closed or self.streams.get(stream_id) is not stream:
                return
            if stream.append_data(payload):
                await self._pause_if_behind(stream_id, stream)
                return
            # Slow consumer exceeded its buffer; tear down only this stream immediately.
            self.release_stream(stream_id, stream)
            stream.close_frame_sent = True
            stream.abort()
            await self._send_mux_close_bounded(stream_id)
        elif frame_type == FRAME_EOF:
            stream.mark_eof()
        elif frame_type == FRAME_CLOSE:
            self.release_stream(stream_id, stream)
            stream.mark_remote_closed()

    async def _pause_if_behind(self, stream_id: int, stream: _StreamState) -> None:
        if (
            self.flow
            and not stream.paused
            and stream.max_buffer > STREAM_MAX_BUFFER_BYTES
            and len(stream.buf) > HTTP_PAUSE_BYTES
        ):
            stream.paused = True
            await self._ask(FRAME_PAUSE, stream_id)

    async def resume_if_drained(self, stream_id: int, stream: _StreamState) -> None:
        if stream.paused and len(stream.buf) < HTTP_RESUME_BYTES:
            stream.paused = False
            if self.streams.get(stream_id) is stream:
                await self._ask(FRAME_RESUME, stream_id)

    async def _ask(self, frame_type: int, stream_id: int) -> None:
        try:
            await self.send_mux(frame_type, stream_id)
        except OSError:
            pass  # The tunnel is gone; its reader ends every stream.

    async def close_all(self, code: int = 1000) -> None:
        if self.closed:
            return
        self.closed = True
        for stream in list(self.streams.values()):
            stream.abort()
        self.streams.clear()
        await self.ws.close(code)


class FugueRelayServer:
    def __init__(
        self,
        host: str = "0.0.0.0",
        port: int = 8765,
        max_tunnels: int = 32,
        max_streams_per_tunnel: int = 32,
        max_connections: int = DEFAULT_MAX_CONNECTIONS,
        auth_token: Optional[str] = None,
        ssl_cert: Optional[str] = None,
        ssl_key: Optional[str] = None,
        max_stored_secrets: int = MAX_STORED_SECRETS,
        allow_unauthenticated: bool = False,
        state_file: Optional[str] = None,
        tunnel_owner_ttl: float = TUNNEL_OWNER_TTL_SECONDS,
        preview_port: Optional[int] = None,
    ):
        if bool(ssl_cert) != bool(ssl_key):
            raise ValueError("Both ssl_cert and ssl_key must be provided together")
        # Whoever can register a tunnel serves arbitrary content on this relay's origin, so an
        # open relay is never the default: running without a token is an explicit opt-out.
        if not auth_token and not allow_unauthenticated:
            raise ValueError(
                "An auth token is required (pass allow_unauthenticated=True to run an open relay)"
            )
        self.host = host
        self.port = port
        self.max_tunnels = max_tunnels
        self.max_streams_per_tunnel = max_streams_per_tunnel
        self.max_connections = max(1, max_connections)
        self.auth_token = auth_token if (auth_token is not None and auth_token != "") else None
        self.ssl_cert = ssl_cert
        self.ssl_key = ssl_key
        self.max_stored_secrets = max(1, max_stored_secrets)
        self.tunnels: Dict[str, TunnelSession] = {}
        self.buffered = _BufferTotal()
        # Who owns each tunnel ID. An entry is never dropped to make room for another
        # registration, only after `tunnel_owner_ttl` without use, so registering other IDs
        # cannot displace an owner. Only a hash of each secret is kept.
        self.tunnel_secrets: Dict[str, _TunnelOwner] = {}
        self.tunnel_owner_ttl = tunnel_owner_ttl
        self.state_file = state_file or None
        if self.state_file is not None:
            self._load_state()
            # Fail at startup, not at the first registration, when the file cannot be written.
            self._save_state(strict=True)
        self._active_connections = 0
        self._server: Optional[asyncio.AbstractServer] = None
        self.bound_port: int = port
        # The preview port (None: no preview port; 0: an ephemeral one).
        self.preview_port = preview_port
        self._preview_server: Optional[asyncio.AbstractServer] = None
        self.bound_preview_port: Optional[int] = None

    async def start(self) -> int:
        ssl_ctx: Optional[ssl.SSLContext] = None
        if self.ssl_cert and self.ssl_key:
            ssl_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            if hasattr(ssl, "TLSVersion"):
                ssl_ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            ssl_ctx.load_cert_chain(certfile=self.ssl_cert, keyfile=self.ssl_key)
        self._server = await asyncio.start_server(
            self._handle_connection,
            host=self.host,
            port=self.port,
            reuse_address=True,
            ssl=ssl_ctx,
        )
        sockets = self._server.sockets or []
        if sockets:
            self.bound_port = sockets[0].getsockname()[1]
        if self.preview_port is not None:
            self._preview_server = await asyncio.start_server(
                self._handle_preview_connection,
                host=self.host,
                port=self.preview_port,
                reuse_address=True,
                ssl=ssl_ctx,
            )
            preview_sockets = self._preview_server.sockets or []
            if preview_sockets:
                self.bound_preview_port = preview_sockets[0].getsockname()[1]
        return self.bound_port

    def preview_descriptor(self) -> Optional[Dict[str, object]]:
        """What a tunnel that asked for previews is told of the preview port."""
        if self._preview_server is None or not self.bound_preview_port:
            return None
        return {
            "port": self.bound_preview_port,
            "scheme": "https" if (self.ssl_cert and self.ssl_key) else "http",
        }

    async def stop(self) -> None:
        for tunnel in list(self.tunnels.values()):
            await tunnel.close_all(1001)
        self.tunnels.clear()
        self._save_state()
        if self._preview_server is not None:
            self._preview_server.close()
            close_preview_clients = getattr(self._preview_server, "close_clients", None)
            if callable(close_preview_clients):
                close_preview_clients()
            try:
                await asyncio.wait_for(self._preview_server.wait_closed(), timeout=2.0)
            except asyncio.TimeoutError:
                abort_preview_clients = getattr(self._preview_server, "abort_clients", None)
                if callable(abort_preview_clients):
                    abort_preview_clients()
            self._preview_server = None
        if self._server is not None:
            self._server.close()
            close_clients = getattr(self._server, "close_clients", None)
            if callable(close_clients):
                close_clients()
            try:
                await asyncio.wait_for(self._server.wait_closed(), timeout=2.0)
            except asyncio.TimeoutError:
                abort_clients = getattr(self._server, "abort_clients", None)
                if callable(abort_clients):
                    abort_clients()
            self._server = None

    async def serve_forever(self) -> None:
        if self._server is None:
            await self.start()
        if self._server is None:
            raise RuntimeError("Relay server failed to initialize")
        async with self._server:
            await self._server.serve_forever()

    def _load_state(self) -> None:
        assert self.state_file is not None
        try:
            with open(self.state_file, "r", encoding="utf-8") as fh:
                data = json.load(fh)
        except FileNotFoundError:
            return
        except (OSError, ValueError) as exc:
            # Starting empty would hand every tunnel ID to whoever registers first.
            raise RelayConfigError(
                f"cannot read tunnel ownership from {self.state_file}: {exc}"
            )
        tunnels = data.get("tunnels") if isinstance(data, dict) else None
        if not isinstance(tunnels, dict):
            raise RelayConfigError(
                f"{self.state_file} is not a Fugue relay state file"
            )
        now = time.time()
        for tunnel_id, record in tunnels.items():
            digest = record.get("secret_sha256") if isinstance(record, dict) else None
            last_used = record.get("last_used") if isinstance(record, dict) else None
            if (
                not TUNNEL_ID_RE.match(tunnel_id)
                or not isinstance(digest, str)
                or not re.match(r"^[0-9a-f]{64}$", digest)
                or isinstance(last_used, bool)
                or not isinstance(last_used, (int, float))
            ):
                raise RelayConfigError(
                    f"{self.state_file} has a malformed entry for tunnel {tunnel_id!r}"
                )
            if now - last_used > self.tunnel_owner_ttl:
                continue
            self.tunnel_secrets[tunnel_id] = _TunnelOwner(digest, float(last_used))

    def _save_state(self, strict: bool = False) -> None:
        if self.state_file is None:
            return
        payload = {
            "version": STATE_FILE_VERSION,
            "tunnels": {
                tunnel_id: {
                    "secret_sha256": owner.sha256,
                    "last_used": int(owner.last_used),
                }
                for tunnel_id, owner in self.tunnel_secrets.items()
            },
        }
        tmp_path = f"{self.state_file}.tmp.{os.getpid()}"
        try:
            fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                os.fchmod(fh.fileno(), 0o600)
                json.dump(payload, fh)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp_path, self.state_file)
            for owner in self.tunnel_secrets.values():
                owner.saved_last_used = owner.last_used
        except OSError as exc:
            if strict:
                raise RelayConfigError(
                    f"cannot write tunnel ownership to {self.state_file}: {exc}"
                )
            LOG.error("could not persist tunnel ownership to %s: %s", self.state_file, exc)

    def _expire_owners(self, now: float) -> None:
        expired = [
            tunnel_id
            for tunnel_id, owner in self.tunnel_secrets.items()
            if tunnel_id not in self.tunnels
            and now - owner.last_used > self.tunnel_owner_ttl
        ]
        for tunnel_id in expired:
            del self.tunnel_secrets[tunnel_id]

    def _touch_owner(self, tunnel_id: str) -> None:
        owner = self.tunnel_secrets.get(tunnel_id)
        if owner is None:
            return
        owner.last_used = time.time()
        # Rewriting the file on every reconnect and keepalive would be wasteful; an hour of
        # slack in a 90-day expiry does not matter.
        if owner.last_used - owner.saved_last_used >= TUNNEL_OWNER_TOUCH_SECONDS:
            self._save_state()

    @staticmethod
    def _constant_time_equal(lhs: str, rhs: str) -> bool:
        return hmac.compare_digest(lhs.encode("utf-8"), rhs.encode("utf-8"))

    def _is_tunnel_authorized(self, headers: Dict[str, str]) -> bool:
        if self.auth_token is None:
            # Only reachable with allow_unauthenticated=True (enforced in __init__).
            return True
        auth_header = headers.get("authorization", "").strip()
        if auth_header:
            parts = auth_header.split(None, 1)
            if len(parts) == 2 and parts[0].lower() == "bearer":
                if self._constant_time_equal(parts[1].strip(), self.auth_token):
                    return True
        custom_header = headers.get("x-fugue-relay-token", "").strip()
        if custom_header and self._constant_time_equal(custom_header, self.auth_token):
            return True
        return False

    async def _handle_connection(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        _set_tcp_nodelay(writer)
        if self._active_connections >= self.max_connections:
            try:
                await _send_http_response(
                    writer,
                    503,
                    "Service Unavailable",
                    "text/plain; charset=utf-8",
                    b"Relay connection capacity reached\n",
                )
            finally:
                try:
                    writer.close()
                    await asyncio.wait_for(
                        writer.wait_closed(), timeout=WS_CLOSE_TIMEOUT
                    )
                except (asyncio.TimeoutError, OSError):
                    _abort_writer(writer)
            return

        self._active_connections += 1
        should_close = True
        try:
            head_pair = await _read_http_headers(reader, timeout=15.0)
            if head_pair is None:
                return
            header_bytes, trailing_bytes = head_pair
            parsed = _parse_http_head(header_bytes)
            if parsed is None:
                await _send_http_response(
                    writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Bad Request\n",
                )
                return

            method, target, version, headers, ordered_headers = parsed
            path_only = target.split("?", 1)[0]

            async def send_healthz() -> None:
                payload = json.dumps(
                    {
                        "ok": True,
                        "version": PROTOCOL_VERSION,
                        "tunnels": len(self.tunnels),
                    }
                ).encode("utf-8")
                await _send_http_response(
                    writer,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    payload,
                    head_only=(method == "HEAD"),
                )

            # Match exact root control paths first, then proxied `/t/<id>/...` paths BEFORE
            # reverse-proxy-prefixed `.endswith(...)` control paths so proxied paths like
            # `/t/<id>/.../healthz` or `/t/<id>/_fugue/tunnel` are never hijacked.
            if path_only == "/healthz":
                await send_healthz()
                return

            if path_only == "/_fugue/tunnel":
                should_close = False
                await self._handle_tunnel_ws(reader, writer, headers)
                return

            if path_only == "/_fugue/nodes":
                await self._send_nodes(writer, method, headers)
                return

            match = TUNNEL_PATH_RE.match(path_only)
            if match is not None:
                tunnel_id = match.group(1)
                await self._handle_proxied_client(
                    tunnel_id=tunnel_id,
                    method=method,
                    target=target,
                    version=version,
                    headers=headers,
                    ordered_headers=ordered_headers,
                    raw_header_bytes=header_bytes,
                    trailing_bytes=trailing_bytes,
                    reader=reader,
                    writer=writer,
                )
                return

            has_tunnel_prefix = path_only.startswith("/t/") or "/t/" in path_only
            if not has_tunnel_prefix and path_only.endswith("/healthz"):
                await send_healthz()
                return

            if not has_tunnel_prefix and path_only.endswith("/_fugue/tunnel"):
                should_close = False
                await self._handle_tunnel_ws(reader, writer, headers)
                return

            if not has_tunnel_prefix and path_only.endswith("/_fugue/nodes"):
                await self._send_nodes(writer, method, headers)
                return

            if path_only == "/" or path_only == "":
                body = _render_html_page(
                    200,
                    "Fugue 网页终端转发服务运行中",
                    "请在 Fugue 设置中填写此服务器地址和端口以启用网页终端转发。",
                )
                await _send_http_response(
                    writer,
                    200,
                    "OK",
                    "text/html; charset=utf-8",
                    body,
                    head_only=(method == "HEAD"),
                )
                return

            body = _render_html_page(
                404,
                "未找到转发目标",
                "请从飞书会话卡片重新点击「网页终端」打开链接。",
            )
            await _send_http_response(
                writer,
                404,
                "Not Found",
                "text/html; charset=utf-8",
                body,
                head_only=(method == "HEAD"),
            )
        except (asyncio.CancelledError, OSError) as exc:
            LOG.debug("connection closed: %s", exc)
        except Exception:
            LOG.exception("unexpected error handling relay connection")
        finally:
            self._active_connections = max(0, self._active_connections - 1)
            if should_close:
                try:
                    writer.close()
                    await asyncio.wait_for(
                        writer.wait_closed(), timeout=WS_CLOSE_TIMEOUT
                    )
                except (asyncio.TimeoutError, OSError):
                    _abort_writer(writer)

    @staticmethod
    async def _send_ws_error(
        ws: ServerWebSocket, code: str, message: str, close_code: int
    ) -> None:
        await ws.send_text(
            json.dumps(
                {
                    "type": "error",
                    "code": code,
                    "message": message,
                }
            )
        )
        await ws.close(close_code)

    async def _send_nodes(
        self, writer: asyncio.StreamWriter, method: str, headers: Dict[str, str]
    ) -> None:
        """`/_fugue/nodes`: the servers tunnelled through this relay, for a client to pick one.
        It names every tunnel, so it takes the same token as registering one."""
        if not self._is_tunnel_authorized(headers):
            await _send_http_response(
                writer,
                401,
                "Unauthorized",
                "text/plain; charset=utf-8",
                b"Unauthorized\n",
                extra_headers=['WWW-Authenticate: Bearer realm="fugue-relay"'],
                head_only=(method == "HEAD"),
            )
            return
        nodes = [t.node_descriptor() for t in self.tunnels.values() if not t.closed]
        nodes.sort(key=lambda item: int(item.get("connectedAt", 0)), reverse=True)
        payload = json.dumps(
            {"ok": True, "version": PROTOCOL_VERSION, "nodes": nodes}
        ).encode("utf-8")
        await _send_http_response(
            writer,
            200,
            "OK",
            "application/json; charset=utf-8",
            payload,
            head_only=(method == "HEAD"),
        )

    async def _handle_tunnel_ws(
        self,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        headers: Dict[str, str],
    ) -> None:
        ws: Optional[ServerWebSocket] = None
        tunnel: Optional[TunnelSession] = None
        ping_task: Optional[asyncio.Task] = None

        try:
            authorized = self._is_tunnel_authorized(headers)
            ws_key = headers.get("sec-websocket-key", "").strip()
            is_ws_upgrade = (
                headers.get("upgrade", "").lower() == "websocket" and bool(ws_key)
            )
            if not authorized and not is_ws_upgrade:
                await _send_http_response(
                    writer,
                    401,
                    "Unauthorized",
                    "text/plain; charset=utf-8",
                    b"Unauthorized\n",
                    extra_headers=['WWW-Authenticate: Bearer realm="fugue-relay"'],
                )
                return

            if not is_ws_upgrade:
                await _send_http_response(
                    writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"WebSocket upgrade required\n",
                )
                return

            accept = base64.b64encode(
                hashlib.sha1((ws_key + WS_GUID).encode("ascii")).digest()
            ).decode("ascii")
            handshake = (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n"
                "\r\n"
            ).encode("ascii")
            writer.write(handshake)
            await writer.drain()

            ws = ServerWebSocket(reader, writer)
            if not authorized:
                # A WebSocket client cannot read an HTTP 401, so the handshake is completed only
                # to deliver a reason Fugue can show. Fugue sends its registration frame at once;
                # take it off the socket first (bounded, never parsed), because closing with
                # unread data resets the connection and can drop the reason before it is read.
                try:
                    await asyncio.wait_for(reader.read(4096), timeout=2.0)
                except (asyncio.TimeoutError, OSError):
                    pass
                await self._send_ws_error(
                    ws,
                    "unauthorized",
                    "Relay auth token is missing or incorrect",
                    1008,
                )
                return
            reg_msg = await ws.recv_message(timeout=10.0)
            if reg_msg is None or reg_msg[0] != 0x1:
                await ws.close(1002)
                return
            try:
                reg = json.loads(reg_msg[1].decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                await self._send_ws_error(
                    ws, "bad_request", "Invalid JSON registration frame", 1002
                )
                return

            if not isinstance(reg, dict) or reg.get("type") != "register":
                await self._send_ws_error(
                    ws, "bad_request", "Expected register message", 1002
                )
                return

            tunnel_id = reg.get("tunnelId")
            secret = reg.get("secret")
            if (
                not isinstance(tunnel_id, str)
                or not TUNNEL_ID_RE.match(tunnel_id)
                or not isinstance(secret, str)
                or not (16 <= len(secret) <= 256)
            ):
                await self._send_ws_error(
                    ws, "bad_request", "Invalid tunnelId or secret", 1008
                )
                return

            now = time.time()
            self._expire_owners(now)
            secret_hash = _hash_secret(secret)
            owner = self.tunnel_secrets.get(tunnel_id)

            if owner is not None:
                if not self._constant_time_equal(owner.sha256, secret_hash):
                    await self._send_ws_error(
                        ws,
                        "forbidden",
                        "Tunnel ID is already owned by another client",
                        1008,
                    )
                    return
                self._touch_owner(tunnel_id)
            else:
                if (
                    tunnel_id not in self.tunnels
                    and len(self.tunnels) >= self.max_tunnels
                ):
                    await self._send_ws_error(
                        ws, "busy", "Relay tunnel capacity reached", 1013
                    )
                    return
                if len(self.tunnel_secrets) >= self.max_stored_secrets:
                    # Refuse the newcomer rather than forget an owner: an evicted ID could
                    # be claimed by anyone while its owner is offline.
                    await self._send_ws_error(
                        ws, "busy", "Relay tunnel ID table is full", 1013
                    )
                    return
                self.tunnel_secrets[tunnel_id] = _TunnelOwner(secret_hash, now)
                self._save_state()

            previous = self.tunnels.get(tunnel_id)
            tunnel = TunnelSession(
                tunnel_id=tunnel_id,
                ws=ws,
                max_streams=self.max_streams_per_tunnel,
                meta=reg.get("meta"),
                buffered=self.buffered,
            )
            preview = self.preview_descriptor() if reg.get("preview") is True else None
            tunnel.preview = preview is not None
            tunnel.flow = reg.get("flow") is True
            self.tunnels[tunnel_id] = tunnel
            if previous is not None:
                await previous.close_all(1000)

            registered: Dict[str, object] = {
                "type": "registered",
                "tunnelId": tunnel_id,
                "version": PROTOCOL_VERSION,
            }
            if preview is not None:
                registered["preview"] = preview
            await ws.send_text(json.dumps(registered))
            LOG.info(
                "tunnel registered: %s (active=%d)", tunnel_id, len(self.tunnels)
            )

            async def keepalive() -> None:
                while not tunnel.closed:
                    await asyncio.sleep(25.0)
                    if tunnel.closed:
                        break
                    if time.monotonic() - ws.last_rx > 90.0:
                        LOG.info("tunnel timed out: %s", tunnel_id)
                        await tunnel.close_all(1001)
                        break
                    try:
                        await asyncio.wait_for(ws.send_ping(b"fugue"), timeout=5.0)
                    except (asyncio.TimeoutError, OSError):
                        await tunnel.close_all(1001)
                        break
                    self._touch_owner(tunnel_id)

            ping_task = asyncio.create_task(keepalive())

            while not tunnel.closed:
                msg = await ws.recv_message()
                if msg is None:
                    break
                tunnel.last_activity = time.monotonic()
                opcode, payload = msg
                if opcode == 0x1:
                    try:
                        ctrl = json.loads(payload.decode("utf-8"))
                    except (UnicodeDecodeError, json.JSONDecodeError):
                        continue
                    if isinstance(ctrl, dict) and ctrl.get("type") == "ping":
                        try:
                            await ws.send_text('{"type":"pong"}')
                        except OSError:
                            break
                    elif isinstance(ctrl, dict) and ctrl.get("type") == "update_meta":
                        tunnel.meta = _sanitize_node_meta(tunnel.tunnel_id, ctrl.get("meta"))
                elif opcode == 0x2:
                    if len(payload) < 5:
                        continue
                    frame_type, stream_id = struct.unpack("!BI", payload[:5])
                    body = payload[5:]
                    await tunnel.deliver_from_client_frame(frame_type, stream_id, body)
        finally:
            if ping_task is not None:
                ping_task.cancel()
            if tunnel is not None:
                if self.tunnels.get(tunnel.tunnel_id) is tunnel:
                    self.tunnels.pop(tunnel.tunnel_id, None)
                self._touch_owner(tunnel.tunnel_id)
                await tunnel.close_all(1000)
                LOG.info(
                    "tunnel disconnected: %s (active=%d)",
                    tunnel.tunnel_id,
                    len(self.tunnels),
                )
            elif ws is not None:
                await ws.close(1000)
            else:
                try:
                    writer.close()
                    await asyncio.wait_for(
                        writer.wait_closed(), timeout=WS_CLOSE_TIMEOUT
                    )
                except (asyncio.TimeoutError, OSError):
                    _abort_writer(writer)

    async def _handle_preview_connection(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        """The preview port: every request goes to a tunnel's preview listener, or nowhere."""
        _set_tcp_nodelay(writer)
        if self._active_connections >= self.max_connections:
            try:
                await _send_http_response(
                    writer,
                    503,
                    "Service Unavailable",
                    "text/plain; charset=utf-8",
                    b"Relay connection capacity reached\n",
                )
            finally:
                _abort_writer(writer)
            return
        self._active_connections += 1
        try:
            head_pair = await _read_http_headers(reader, timeout=15.0)
            if head_pair is None:
                return
            header_bytes, trailing_bytes = head_pair
            parsed = _parse_http_head(header_bytes)
            if parsed is None:
                await _send_http_response(
                    writer, 400, "Bad Request", "text/plain; charset=utf-8", b"Bad Request\n"
                )
                return
            method, target, version, headers, ordered_headers = parsed
            tunnel_id = _preview_tunnel(target.split("?", 1)[0], headers)
            tunnel = self.tunnels.get(tunnel_id) if tunnel_id else None
            if tunnel is not None and not tunnel.closed and not tunnel.preview:
                body = _render_html_page(
                    502,
                    "此 Fugue 不支持经转发预览",
                    "请把 Fugue 更新到支持预览端口的版本，或直接在本机打开此页面。",
                )
                await _send_http_response(
                    writer, 502, "Bad Gateway", "text/html; charset=utf-8", body,
                    head_only=(method == "HEAD"),
                )
                return
            if tunnel_id is None:
                body = _render_html_page(
                    404,
                    "未找到预览",
                    "请在 Fugue Web Shell 的侧栏中重新打开预览。",
                )
                await _send_http_response(
                    writer, 404, "Not Found", "text/html; charset=utf-8", body,
                    head_only=(method == "HEAD"),
                )
                return
            await self._handle_proxied_client(
                tunnel_id=tunnel_id,
                method=method,
                target=target,
                version=version,
                headers=headers,
                ordered_headers=ordered_headers,
                raw_header_bytes=header_bytes,
                trailing_bytes=trailing_bytes,
                reader=reader,
                writer=writer,
                preview=True,
            )
        except (asyncio.CancelledError, OSError) as exc:
            LOG.debug("preview connection closed: %s", exc)
        except Exception:
            LOG.exception("unexpected error handling preview connection")
        finally:
            self._active_connections = max(0, self._active_connections - 1)
            try:
                writer.close()
                await asyncio.wait_for(writer.wait_closed(), timeout=WS_CLOSE_TIMEOUT)
            except (asyncio.TimeoutError, OSError):
                _abort_writer(writer)

    async def _handle_proxied_client(
        self,
        tunnel_id: str,
        method: str,
        target: str,
        version: str,
        headers: Dict[str, str],
        ordered_headers: List[Tuple[str, str]],
        raw_header_bytes: bytes,
        trailing_bytes: bytes,
        reader: asyncio.StreamReader,
        writer: asyncio.StreamWriter,
        preview: bool = False,
    ) -> None:
        tunnel = self.tunnels.get(tunnel_id)
        if tunnel is None or tunnel.closed:
            body = _render_html_page(
                502,
                "Fugue 桌面端未连接转发服务",
                "当前转发通道未在线，请确认 Mac 上的 Fugue 正在运行且飞书网页终端转发已连接。",
            )
            await _send_http_response(
                writer,
                502,
                "Bad Gateway",
                "text/html; charset=utf-8",
                body,
                head_only=(method == "HEAD"),
            )
            return

        allocated = tunnel.allocate_stream(writer)
        if allocated is None:
            body = _render_html_page(
                503,
                "网页终端转发通道繁忙",
                "同时打开的网页终端连接过多，请关闭部分页面后重试。",
            )
            await _send_http_response(
                writer,
                503,
                "Service Unavailable",
                "text/html; charset=utf-8",
                body,
                head_only=(method == "HEAD"),
            )
            return

        stream_id, stream = allocated
        is_ws_upgrade = headers.get("upgrade", "").lower() == "websocket"
        if not is_ws_upgrade:
            stream.max_buffer = HTTP_MAX_BUFFER_BYTES
        already_complete_request = False

        try:
            # When the relay terminates TLS itself, Fugue only sees a loopback connection from
            # its tunnel client. Tell it the browser's side is HTTPS (so session cookies are
            # marked `Secure`), replacing whatever the browser claimed.
            forwarded_proto: List[str] = []
            drop_headers: Tuple[str, ...] = ()
            if self.ssl_cert:
                forwarded_proto = ["X-Forwarded-Proto: https"]
                drop_headers = ("x-forwarded-proto",)

            if (
                not is_ws_upgrade
                and "chunked" in headers.get("transfer-encoding", "").lower()
            ):
                decoded = await _read_chunked_body(reader, trailing_bytes)
                if decoded is None:
                    await _send_http_response(
                        writer,
                        400,
                        "Bad Request",
                        "text/plain; charset=utf-8",
                        b"Invalid or oversized chunked body\n",
                    )
                    return
                rebuilt = [f"{method} {target} {version}"]
                for name, value in ordered_headers:
                    if name.lower() in ("transfer-encoding", "content-length") + drop_headers:
                        continue
                    rebuilt.append(f"{name}: {value}")
                rebuilt.extend(forwarded_proto)
                rebuilt.append(f"Content-Length: {len(decoded)}")
                initial_bytes = (
                    "\r\n".join(rebuilt) + "\r\n\r\n"
                ).encode("latin-1") + decoded
                already_complete_request = True
            elif forwarded_proto:
                rebuilt = [f"{method} {target} {version}"]
                for name, value in ordered_headers:
                    if name.lower() in drop_headers:
                        continue
                    rebuilt.append(f"{name}: {value}")
                rebuilt.extend(forwarded_proto)
                initial_bytes = (
                    "\r\n".join(rebuilt) + "\r\n\r\n"
                ).encode("latin-1") + trailing_bytes
            else:
                initial_bytes = raw_header_bytes + trailing_bytes

            if stream.aborted:
                return
            await tunnel.send_mux(FRAME_OPEN, stream_id, OPEN_PREVIEW if preview else b"")
            for offset in range(0, len(initial_bytes), STREAM_CHUNK_BYTES):
                if stream.aborted:
                    return
                await tunnel.send_mux(
                    FRAME_DATA,
                    stream_id,
                    initial_bytes[offset : offset + STREAM_CHUNK_BYTES],
                )
            if already_complete_request and not stream.aborted:
                await tunnel.send_mux(FRAME_EOF, stream_id)
            if stream.aborted:
                return

            async def pump_tunnel_to_client() -> None:
                while not stream.aborted:
                    if not stream.buf:
                        if stream.eof:
                            try:
                                if writer.can_write_eof():
                                    writer.write_eof()
                            except OSError:
                                pass
                            break
                        if stream.remote_closed:
                            break
                        stream.ready.clear()
                        await stream.ready.wait()
                        continue
                    chunk = stream.take_chunk()
                    if not chunk:
                        continue
                    writer.write(chunk)
                    try:
                        await asyncio.wait_for(
                            writer.drain(), timeout=STREAM_DRAIN_TIMEOUT
                        )
                    except asyncio.TimeoutError:
                        stream.abort()
                        break
                    await tunnel.resume_if_drained(stream_id, stream)

            async def pump_client_to_tunnel() -> None:
                if already_complete_request:
                    return
                while not stream.aborted and not stream.remote_closed:
                    data = await reader.read(STREAM_CHUNK_BYTES)
                    if not data:
                        if not stream.aborted and not stream.remote_closed:
                            try:
                                await tunnel.send_mux(FRAME_EOF, stream_id)
                            except OSError:
                                pass
                        return
                    if stream.aborted or stream.remote_closed:
                        return
                    await tunnel.send_mux(FRAME_DATA, stream_id, data)

            t2c = asyncio.create_task(pump_tunnel_to_client())
            c2t = asyncio.create_task(pump_client_to_tunnel())
            stream.register_tasks([t2c, c2t])
            try:
                # Wait for backend->client to finish. Client->backend may legitimately
                # finish earlier (e.g. HTTP client sends request then half-closes write
                # side) and must NOT cancel reading the response from the backend.
                done, pending = await asyncio.wait(
                    {t2c, c2t}, return_when=asyncio.FIRST_COMPLETED
                )
                if c2t in done and t2c in pending:
                    exc = None if c2t.cancelled() else c2t.exception()
                    if c2t.cancelled() or exc is not None:
                        t2c.cancel()
                        try:
                            await t2c
                        except (asyncio.CancelledError, OSError):
                            pass
                    else:
                        try:
                            await t2c
                        except (asyncio.CancelledError, OSError):
                            pass
                elif t2c in done and c2t in pending:
                    c2t.cancel()
                    try:
                        await c2t
                    except (asyncio.CancelledError, OSError):
                        pass
                # Surface unexpected programming errors while ignoring expected network resets.
                for task in (t2c, c2t):
                    if task.done() and not task.cancelled():
                        exc = task.exception()
                        if exc is not None and not isinstance(exc, OSError):
                            LOG.warning(
                                "unexpected stream task error on tunnel %s stream %d: %r",
                                tunnel_id,
                                stream_id,
                                exc,
                            )
            finally:
                for task in (t2c, c2t):
                    if not task.done():
                        task.cancel()
                for task in (t2c, c2t):
                    try:
                        await task
                    except (asyncio.CancelledError, OSError):
                        pass
                    except Exception:
                        LOG.warning(
                            "unexpected error awaiting stream task on tunnel %s stream %d",
                            tunnel_id,
                            stream_id,
                            exc_info=True,
                        )
        except (asyncio.CancelledError, OSError):
            pass
        except Exception:
            LOG.exception(
                "unexpected error proxying client on tunnel %s stream %d",
                tunnel_id,
                stream_id,
            )
        finally:
            tunnel.release_stream(stream_id, stream)
            stream.drop_buffer()
            stream.closed = True
            if not stream.remote_closed and not stream.close_frame_sent and not tunnel.closed:
                stream.close_frame_sent = True
                await tunnel._send_mux_close_bounded(stream_id)


def _preview_tunnel(path: str, headers: Dict[str, str]) -> Optional[str]:
    """The tunnel a request on the preview port goes to: by its path for the preview's own
    `/t/<id>/_fugue_preview/...`, else by the `fugue_pv_tunnel` cookie."""
    match = PREVIEW_PATH_RE.match(path)
    if match is not None:
        return match.group(1)
    for pair in headers.get("cookie", "").split(";"):
        name, _, value = pair.strip().partition("=")
        if name.strip() == PREVIEW_TUNNEL_COOKIE and TUNNEL_ID_RE.match(value.strip()):
            return value.strip()
    return None


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Fugue Feishu Web Terminal HTTP/WebSocket relay server"
    )
    parser.add_argument(
        "--host",
        default=os.environ.get("FUGUE_RELAY_HOST", "0.0.0.0"),
        help="Bind address (default: 0.0.0.0 or $FUGUE_RELAY_HOST)",
    )
    parser.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("FUGUE_RELAY_PORT", "8765")),
        help="Listen port (default: 8765 or $FUGUE_RELAY_PORT; 0 for ephemeral)",
    )
    parser.add_argument(
        "--preview-port",
        type=int,
        default=(
            int(os.environ["FUGUE_RELAY_PREVIEW_PORT"])
            if os.environ.get("FUGUE_RELAY_PREVIEW_PORT")
            else None
        ),
        help="Also listen on this port for the Web Shell side panel's previews of local pages "
        "and files (same TLS certificate; or $FUGUE_RELAY_PREVIEW_PORT; default: off). Open it "
        "in the firewall too",
    )
    parser.add_argument(
        "--max-tunnels",
        type=int,
        default=int(os.environ.get("FUGUE_RELAY_MAX_TUNNELS", "32")),
        help="Maximum concurrent Fugue desktop tunnels (default: 32)",
    )
    parser.add_argument(
        "--max-streams",
        type=int,
        default=int(os.environ.get("FUGUE_RELAY_MAX_STREAMS", "32")),
        help="Maximum concurrent browser streams per tunnel (default: 32)",
    )
    parser.add_argument(
        "--max-connections",
        type=int,
        default=int(
            os.environ.get("FUGUE_RELAY_MAX_CONNECTIONS", str(DEFAULT_MAX_CONNECTIONS))
        ),
        help="Maximum total concurrent TCP connections (default: 256)",
    )
    parser.add_argument(
        "--auth-token",
        default=os.environ.get("FUGUE_RELAY_AUTH_TOKEN", ""),
        help="Shared bearer token required on /_fugue/tunnel (or $FUGUE_RELAY_AUTH_TOKEN). "
        "Visible in the process list; prefer --auth-token-file or the environment variable",
    )
    parser.add_argument(
        "--auth-token-file",
        default=os.environ.get("FUGUE_RELAY_AUTH_TOKEN_FILE") or None,
        help="Read the bearer token from this file (or $FUGUE_RELAY_AUTH_TOKEN_FILE)",
    )
    parser.add_argument(
        "--allow-unauthenticated",
        action="store_true",
        help="DANGEROUS: run without an auth token, so anyone who can reach this port can "
        "register tunnels and serve content from this relay's address",
    )
    parser.add_argument(
        "--state-file",
        default=os.environ.get("FUGUE_RELAY_STATE_FILE") or None,
        help="File (created 0600) that remembers which secret owns each tunnel ID, so a "
        "restart does not let another client claim an existing ID (or $FUGUE_RELAY_STATE_FILE)",
    )
    parser.add_argument(
        "--tls-cert",
        "--ssl-cert",
        dest="ssl_cert",
        default=os.environ.get("FUGUE_RELAY_TLS_CERT")
        or os.environ.get("FUGUE_RELAY_SSL_CERT")
        or None,
        help="Serve HTTPS/WSS with this certificate chain PEM file (requires --tls-key; or "
        "$FUGUE_RELAY_TLS_CERT). Without TLS here or in a reverse proxy, everything the "
        "relay carries is readable on the network",
    )
    parser.add_argument(
        "--tls-key",
        "--ssl-key",
        dest="ssl_key",
        default=os.environ.get("FUGUE_RELAY_TLS_KEY")
        or os.environ.get("FUGUE_RELAY_SSL_KEY")
        or None,
        help="TLS private key PEM file (requires --tls-cert; or $FUGUE_RELAY_TLS_KEY)",
    )
    parser.add_argument(
        "--log-level",
        default=os.environ.get("FUGUE_RELAY_LOG_LEVEL", "info"),
        choices=["debug", "info", "warning", "error"],
        help="Logging verbosity (default: info)",
    )
    args = parser.parse_args(argv)
    if bool(args.ssl_cert) != bool(args.ssl_key):
        parser.error("--tls-cert and --tls-key must be provided together")

    auth_token = (args.auth_token or "").strip()
    if args.auth_token_file:
        try:
            with open(args.auth_token_file, "r", encoding="utf-8") as fh:
                auth_token = fh.read().strip()
        except (OSError, UnicodeDecodeError) as exc:
            parser.error(f"cannot read --auth-token-file {args.auth_token_file}: {exc}")
        if not auth_token:
            parser.error(f"--auth-token-file {args.auth_token_file} is empty")
    if not auth_token and not args.allow_unauthenticated:
        parser.error(
            "an auth token is required: pass --auth-token-file <FILE>, set "
            "$FUGUE_RELAY_AUTH_TOKEN, or pass --allow-unauthenticated to run an open relay "
            "that anyone who can reach this port can register tunnels on"
        )

    logging.basicConfig(
        level=getattr(logging, args.log_level.upper(), logging.INFO),
        format="%(asctime)s [%(levelname)s] %(message)s",
    )
    if not auth_token:
        LOG.warning(
            "running WITHOUT an auth token (--allow-unauthenticated): anyone who can reach "
            "this port can register tunnels"
        )
    elif len(auth_token) < 16:
        LOG.warning("the auth token is shorter than 16 characters; use a long random token")
    if not args.ssl_cert:
        LOG.warning(
            "serving cleartext HTTP: unless a TLS reverse proxy sits in front, access links, "
            "session tokens and keystrokes are readable on the network (see --tls-cert)"
        )
    if not args.state_file:
        LOG.warning(
            "no --state-file: tunnel ownership is kept in memory only, so after a restart "
            "each tunnel ID belongs to whoever registers it first"
        )

    async def run() -> None:
        server = FugueRelayServer(
            host=args.host,
            port=args.port,
            max_tunnels=args.max_tunnels,
            max_streams_per_tunnel=args.max_streams,
            max_connections=args.max_connections,
            auth_token=auth_token or None,
            ssl_cert=args.ssl_cert,
            ssl_key=args.ssl_key,
            allow_unauthenticated=args.allow_unauthenticated,
            state_file=args.state_file,
            preview_port=args.preview_port,
        )
        actual_port = await server.start()
        scheme = "https" if (args.ssl_cert and args.ssl_key) else "http"
        print(
            f"Fugue Web Terminal Relay listening on {scheme}://{args.host}:{actual_port}",
            flush=True,
        )
        if server.bound_preview_port:
            print(
                f"Fugue Web Terminal Relay preview port on {scheme}://{args.host}:{server.bound_preview_port}",
                flush=True,
            )

        stop_event = asyncio.Event()
        loop = asyncio.get_running_loop()
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                loop.add_signal_handler(sig, stop_event.set)
            except NotImplementedError:
                pass

        await stop_event.wait()
        await server.stop()

    try:
        asyncio.run(run())
    except KeyboardInterrupt:
        pass
    except RelayConfigError as exc:
        print(f"Error: {exc}", file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
