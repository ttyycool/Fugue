#!/usr/bin/env python3
"""Unit and integration tests for relay/fugue_relay.py."""

from __future__ import annotations

import ast
import asyncio
import base64
import hashlib
import json
import os
import secrets
import struct
import sys
import time
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fugue_relay  # noqa: E402


async def _ws_client_connect(
    host: str,
    port: int,
    path: str,
    extra_headers: list = None,
):
    reader, writer = await asyncio.open_connection(host, port)
    key = base64.b64encode(secrets.token_bytes(16)).decode("ascii")
    lines = [
        f"GET {path} HTTP/1.1",
        f"Host: {host}:{port}",
        "Upgrade: websocket",
        "Connection: Upgrade",
        f"Sec-WebSocket-Key: {key}",
        "Sec-WebSocket-Version: 13",
    ]
    if extra_headers:
        lines.extend(extra_headers)
    lines.extend(["", ""])
    writer.write("\r\n".join(lines).encode("ascii"))
    await writer.drain()
    head, _ = await fugue_relay._read_http_headers(reader, timeout=5.0)
    assert b"101 Switching Protocols" in head, head
    expected = base64.b64encode(
        hashlib.sha1((key + fugue_relay.WS_GUID).encode("ascii")).digest()
    ).decode("ascii")
    assert expected.encode("ascii") in head
    return reader, writer


async def _ws_client_send(writer: asyncio.StreamWriter, opcode: int, payload: bytes):
    mask = secrets.token_bytes(4)
    length = len(payload)
    header = bytearray([0x80 | (opcode & 0x0F)])
    if length < 126:
        header.append(0x80 | length)
    elif length <= 0xFFFF:
        header.append(0x80 | 126)
        header.extend(struct.pack("!H", length))
    else:
        header.append(0x80 | 127)
        header.extend(struct.pack("!Q", length))
    header.extend(mask)
    masked = fugue_relay._unmask_payload(payload, mask)
    writer.write(bytes(header) + masked)
    await writer.drain()


async def _ws_client_recv(reader: asyncio.StreamReader, timeout: float = 5.0):
    head = await asyncio.wait_for(reader.readexactly(2), timeout=timeout)
    opcode = head[0] & 0x0F
    length = head[1] & 0x7F
    if length == 126:
        length = struct.unpack("!H", await reader.readexactly(2))[0]
    elif length == 127:
        length = struct.unpack("!Q", await reader.readexactly(8))[0]
    payload = await reader.readexactly(length) if length > 0 else b""
    return opcode, payload


async def _http_request(host: str, port: int, raw: bytes) -> bytes:
    reader, writer = await asyncio.open_connection(host, port)
    try:
        writer.write(raw)
        await writer.drain()
        if writer.can_write_eof():
            writer.write_eof()
        return await asyncio.wait_for(reader.read(), timeout=5.0)
    finally:
        writer.close()
        await writer.wait_closed()


class FugueRelayTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        # Protocol tests run against an explicitly open relay; the auth tests build their own.
        self.relay = fugue_relay.FugueRelayServer(
            host="127.0.0.1", port=0, allow_unauthenticated=True
        )
        self.port = await self.relay.start()

    async def asyncTearDown(self):
        await self.relay.stop()

    async def test_healthz_and_offline_tunnel_502(self):
        resp = await _http_request(
            "127.0.0.1",
            self.port,
            f"GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode(),
        )
        self.assertIn(b"HTTP/1.1 200 OK", resp)
        body = json.loads(resp.split(b"\r\n\r\n", 1)[1].decode())
        self.assertTrue(body["ok"])
        self.assertEqual(body["tunnels"], 0)

        offline = await _http_request(
            "127.0.0.1",
            self.port,
            f"GET /t/abcdef0123456789/s/11111111-1111-1111-1111-111111111111 HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode(),
        )
        self.assertIn(b"HTTP/1.1 502 Bad Gateway", offline)

    async def test_tunnel_secret_prevents_hijack_and_allows_reconnect(self):
        tid = "tunnel_0123456789abcd"
        secret_a = secrets.token_hex(32)
        secret_b = secrets.token_hex(32)

        r1, w1 = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
        await _ws_client_send(
            w1,
            0x1,
            json.dumps({"type": "register", "version": 1, "tunnelId": tid, "secret": secret_a}).encode(),
        )
        op, data = await _ws_client_recv(r1)
        self.assertEqual(op, 0x1)
        self.assertEqual(json.loads(data)["type"], "registered")

        # Attacker with different secret is rejected
        r_bad, w_bad = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
        await _ws_client_send(
            w_bad,
            0x1,
            json.dumps({"type": "register", "version": 1, "tunnelId": tid, "secret": secret_b}).encode(),
        )
        op_bad, data_bad = await _ws_client_recv(r_bad)
        self.assertEqual(op_bad, 0x1)
        self.assertEqual(json.loads(data_bad)["code"], "forbidden")
        w_bad.close()
        await w_bad.wait_closed()

        # Legitimate reconnect with same secret succeeds and supersedes old connection
        r2, w2 = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
        await _ws_client_send(
            w2,
            0x1,
            json.dumps({"type": "register", "version": 1, "tunnelId": tid, "secret": secret_a}).encode(),
        )
        op2, data2 = await _ws_client_recv(r2)
        self.assertEqual(op2, 0x1)
        self.assertEqual(json.loads(data2)["type"], "registered")

        w1.close()
        w2.close()
        await w1.wait_closed()
        await w2.wait_closed()

    async def test_http_chunked_post_and_websocket_forwarding(self):
        # Start a tiny local backend server speaking HTTP and WebSocket echo
        async def backend_handler(reader: asyncio.StreamReader, writer: asyncio.StreamWriter):
            try:
                head, trailing = await fugue_relay._read_http_headers(reader, timeout=5.0)
                parsed = fugue_relay._parse_http_head(head)
                method, target, _, headers, _ = parsed
                if headers.get("upgrade", "").lower() == "websocket":
                    key = headers["sec-websocket-key"]
                    accept = base64.b64encode(
                        hashlib.sha1((key + fugue_relay.WS_GUID).encode()).digest()
                    ).decode()
                    writer.write(
                        (
                            "HTTP/1.1 101 Switching Protocols\r\n"
                            "Upgrade: websocket\r\n"
                            "Connection: Upgrade\r\n"
                            f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
                        ).encode()
                    )
                    await writer.drain()
                    ws = fugue_relay.ServerWebSocket(reader, writer)
                    msg = await ws.recv_message(timeout=5.0)
                    if msg is not None:
                        await ws.send_text("echo:" + msg[1].decode("utf-8"))
                    await ws.close(1000)
                    return

                length = int(headers.get("content-length", "0"))
                body = bytearray(trailing)
                while len(body) < length:
                    chunk = await reader.read(length - len(body))
                    if not chunk:
                        break
                    body.extend(chunk)
                reply = json.dumps(
                    {
                        "method": method,
                        "target": target,
                        "host": headers.get("host"),
                        "body": body.decode("utf-8"),
                    }
                ).encode()
                await fugue_relay._send_http_response(
                    writer, 200, "OK", "application/json", reply
                )
            finally:
                writer.close()
                await writer.wait_closed()

        backend = await asyncio.start_server(backend_handler, "127.0.0.1", 0)
        backend_port = backend.sockets[0].getsockname()[1]

        # Run a mini tunnel client forwarding mux streams to backend_port
        tid = "tunnel_forward_test01"
        secret = secrets.token_hex(32)
        tr, tw = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
        await _ws_client_send(
            tw,
            0x1,
            json.dumps({"type": "register", "version": 1, "tunnelId": tid, "secret": secret}).encode(),
        )
        _, reg_resp = await _ws_client_recv(tr)
        self.assertEqual(json.loads(reg_resp)["type"], "registered")

        local_streams = {}

        async def tunnel_client_loop():
            while True:
                try:
                    op, payload = await _ws_client_recv(tr, timeout=10.0)
                except Exception:
                    break
                if op == 0x2 and len(payload) >= 5:
                    ftype, sid = struct.unpack("!BI", payload[:5])
                    data = payload[5:]
                    if ftype == fugue_relay.FRAME_OPEN:
                        lr, lw = await asyncio.open_connection("127.0.0.1", backend_port)

                        async def pump_back(s_id, r):
                            try:
                                while True:
                                    chunk = await r.read(16384)
                                    if not chunk:
                                        await _ws_client_send(
                                            tw, 0x2, struct.pack("!BI", fugue_relay.FRAME_EOF, s_id)
                                        )
                                        break
                                    await _ws_client_send(
                                        tw,
                                        0x2,
                                        struct.pack("!BI", fugue_relay.FRAME_DATA, s_id) + chunk,
                                    )
                            except Exception:
                                pass

                        local_streams[sid] = (lw, asyncio.create_task(pump_back(sid, lr)))
                    elif ftype == fugue_relay.FRAME_DATA and sid in local_streams:
                        lw, _ = local_streams[sid]
                        lw.write(data)
                        await lw.drain()
                    elif ftype == fugue_relay.FRAME_EOF and sid in local_streams:
                        lw, _ = local_streams[sid]
                        if lw.can_write_eof():
                            lw.write_eof()
                    elif ftype == fugue_relay.FRAME_CLOSE and sid in local_streams:
                        lw, task = local_streams.pop(sid)
                        task.cancel()
                        lw.close()

        client_task = asyncio.create_task(tunnel_client_loop())
        try:
            # 1. Chunked POST forwarded with Content-Length restored
            chunked_req = (
                f"POST /t/{tid}/s/demo/nav HTTP/1.1\r\n"
                f"Host: 127.0.0.1:{self.port}\r\n"
                f"Transfer-Encoding: chunked\r\n"
                f"\r\n"
                f"5\r\nhello\r\n"
                f"6\r\n world\r\n"
                f"0\r\n\r\n"
            ).encode()
            resp = await _http_request("127.0.0.1", self.port, chunked_req)
            self.assertIn(b"HTTP/1.1 200 OK", resp)
            parsed = json.loads(resp.split(b"\r\n\r\n", 1)[1].decode())
            self.assertEqual(parsed["method"], "POST")
            self.assertEqual(parsed["target"], f"/t/{tid}/s/demo/nav")
            self.assertEqual(parsed["host"], f"127.0.0.1:{self.port}")
            self.assertEqual(parsed["body"], "hello world")

            # 2. WebSocket echo through relay
            wsr, wsw = await _ws_client_connect(
                "127.0.0.1", self.port, f"/t/{tid}/s/demo/?token=abc"
            )
            await _ws_client_send(wsw, 0x1, b"ping-terminal")
            op, echoed = await _ws_client_recv(wsr)
            self.assertEqual(op, 0x1)
            self.assertEqual(echoed, b"echo:ping-terminal")
            wsw.close()
            await wsw.wait_closed()
        finally:
            client_task.cancel()
            try:
                await client_task
            except asyncio.CancelledError:
                pass
            for lw, task in list(local_streams.values()):
                task.cancel()
                lw.close()
                try:
                    await lw.wait_closed()
                except OSError:
                    pass
            local_streams.clear()
            tw.close()
            await tw.wait_closed()
            backend.close()
            await backend.wait_closed()

    async def _flood_a_client_that_waits(self, tid: str, head: str, answer: bytes) -> bytes:
        """Sends `answer` through the tunnel while its client reads nothing, then what it got."""
        tr, tw = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
        reg = {"type": "register", "version": 1, "tunnelId": tid, "secret": secrets.token_hex(32)}
        await _ws_client_send(tw, 0x1, json.dumps(reg).encode())
        await _ws_client_recv(tr)
        reader, writer = await asyncio.open_connection("127.0.0.1", self.port)
        try:
            writer.write(f"GET /t/{tid}/s/big HTTP/1.1\r\nHost: x\r\n{head}\r\n".encode())
            writer.transport.pause_reading()
            _, payload = await _ws_client_recv(tr)
            kind, sid = struct.unpack("!BI", payload[:5])
            self.assertEqual(kind, fugue_relay.FRAME_OPEN)
            size = fugue_relay.STREAM_CHUNK_BYTES
            for at in range(0, len(answer), size):
                data = struct.pack("!BI", fugue_relay.FRAME_DATA, sid) + answer[at : at + size]
                await _ws_client_send(tw, 0x2, data)
            for kind in (fugue_relay.FRAME_EOF, fugue_relay.FRAME_CLOSE):
                await _ws_client_send(tw, 0x2, struct.pack("!BI", kind, sid))
            # The relay has taken all of it in before the client reads its first byte.
            for _ in range(200):
                if not self.relay.tunnels[tid].streams:
                    break
                await asyncio.sleep(0.02)
            self.assertEqual(self.relay.tunnels[tid].streams, {})
            writer.transport.resume_reading()
            got = bytearray()
            try:
                while True:
                    data = await asyncio.wait_for(reader.read(1 << 20), timeout=5.0)
                    if not data:
                        break
                    got += data
            except ConnectionError:
                pass
            for _ in range(50):
                if self.relay.buffered.used == 0:
                    break
                await asyncio.sleep(0.02)
            self.assertEqual(self.relay.buffered.used, 0)
            return bytes(got)
        finally:
            writer.close()
            tw.close()

    async def test_a_large_answer_waits_for_a_slow_client(self):
        # Seen: a conversation of 2.5 MB was cut off on a phone, which said it could not read it.
        body = os.urandom(1 << 20) * 20
        answer = b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n" % len(body) + body
        got = await self._flood_a_client_that_waits("tunnel_large_answer1", "", answer)
        self.assertEqual(len(got), len(answer))
        self.assertTrue(got == answer)

    async def _answer_a_slow_client(self, tid: str, flow: bool, size: int):
        """A tunnel sends `size` bytes to a client that starts to read late, and waits when it
        is asked to: how much of it the client got, and what the relay asked for."""
        tr, tw = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
        reg = {"type": "register", "version": 1, "tunnelId": tid, "secret": secrets.token_hex(32)}
        if flow:
            reg["flow"] = True
        await _ws_client_send(tw, 0x1, json.dumps(reg).encode())
        await _ws_client_recv(tr)
        reader, writer = await asyncio.open_connection("127.0.0.1", self.port)
        writer.write(f"GET /t/{tid}/s/big HTTP/1.1\r\nHost: x\r\n\r\n".encode())
        writer.transport.pause_reading()
        _, payload = await _ws_client_recv(tr)
        _, sid = struct.unpack("!BI", payload[:5])
        asked, closed, go = [], asyncio.Event(), asyncio.Event()
        go.set()

        async def listen():
            while True:
                _, frame = await _ws_client_recv(tr, timeout=30.0)
                kind, of = struct.unpack("!BI", frame[:5])
                self.assertEqual(of, sid)
                if kind == fugue_relay.FRAME_PAUSE:
                    asked.append("pause")
                    go.clear()
                    # The client was only slow: from here on it reads.
                    writer.transport.resume_reading()
                elif kind == fugue_relay.FRAME_RESUME:
                    asked.append("resume")
                    go.set()
                elif kind == fugue_relay.FRAME_CLOSE:
                    closed.set()
                    go.set()

        async def send():
            chunk = struct.pack("!BI", fugue_relay.FRAME_DATA, sid) + bytes(fugue_relay.STREAM_CHUNK_BYTES)
            for _ in range(size // fugue_relay.STREAM_CHUNK_BYTES):
                await go.wait()
                if closed.is_set():
                    return
                await _ws_client_send(tw, 0x2, chunk)
            for kind in (fugue_relay.FRAME_EOF, fugue_relay.FRAME_CLOSE):
                await _ws_client_send(tw, 0x2, struct.pack("!BI", kind, sid))

        async def receive():
            got = 0
            try:
                while True:
                    data = await reader.read(1 << 20)
                    if not data:
                        return got
                    got += len(data)
            except ConnectionError:
                return got

        listening, receiving = asyncio.ensure_future(listen()), asyncio.ensure_future(receive())
        try:
            await asyncio.wait_for(send(), timeout=30.0)
            writer.transport.resume_reading()
            return await asyncio.wait_for(receiving, timeout=30.0), asked
        finally:
            receiving.cancel()
            listening.cancel()
            writer.close()
            tw.close()

    async def test_a_tunnel_that_can_wait_is_held_back_for_a_slow_client(self):
        # Seen: a page's 70 MB model, opened on a phone, was cut off after a few MB.
        size = 2 * fugue_relay.HTTP_MAX_BUFFER_BYTES
        got, asked = await self._answer_a_slow_client("tunnel_with_flow_01", True, size)
        self.assertEqual(got, size)
        self.assertEqual(asked[:2], ["pause", "resume"])

    async def test_an_older_tunnel_is_never_asked_to_wait(self):
        size = 2 * fugue_relay.HTTP_MAX_BUFFER_BYTES
        got, asked = await self._answer_a_slow_client("tunnel_without_flow", False, size)
        self.assertLess(got, size)
        self.assertEqual(asked, [])

    async def test_a_terminal_that_falls_behind_is_still_dropped(self):
        head = "Connection: Upgrade\r\nUpgrade: websocket\r\n"
        answer = b"x" * (20 << 20)
        got = await self._flood_a_client_that_waits("tunnel_slow_terminal", head, answer)
        self.assertLess(len(got), len(answer))

    async def test_large_answers_share_one_total(self):
        class Writer:
            transport = None

            def close(self):
                pass

        total = fugue_relay._BufferTotal()
        chunk = b"x" * (1 << 20)

        def stream():
            state = fugue_relay._StreamState(Writer(), total)
            state.max_buffer = fugue_relay.HTTP_MAX_BUFFER_BYTES
            return state

        first = stream()
        for _ in range(32):
            self.assertTrue(first.append_data(chunk))
        self.assertFalse(first.append_data(b"x"))
        total.used += fugue_relay.TOTAL_MAX_BUFFER_BYTES - total.used
        # The total is spent: another stream still gets what every stream always had.
        second = stream()
        self.assertTrue(second.append_data(chunk))
        self.assertTrue(second.append_data(chunk))
        self.assertFalse(second.append_data(b"x"))
        before = total.used
        first.abort()
        self.assertEqual(total.used, before - (32 << 20))
        while second.take_chunk():
            pass
        self.assertEqual(total.used, before - (34 << 20))

    async def test_slow_browser_stream_does_not_block_sibling_and_reclaims_resources(self):
        # Use tight stream limit so any leaked stream slot would immediately fail new streams.
        await self.relay.stop()
        self.relay = fugue_relay.FugueRelayServer(
            host="127.0.0.1",
            port=0,
            max_streams_per_tunnel=2,
            allow_unauthenticated=True,
        )
        self.port = await self.relay.start()

        tid = "tunnel_slow_stream01"
        secret = secrets.token_hex(32)
        tr, tw = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
        await _ws_client_send(
            tw,
            0x1,
            json.dumps(
                {"type": "register", "version": 1, "tunnelId": tid, "secret": secret}
            ).encode(),
        )
        _, reg_resp = await _ws_client_recv(tr)
        self.assertEqual(json.loads(reg_resp)["type"], "registered")

        opened_ids = []
        closed_ids = []
        open_events = [asyncio.Event(), asyncio.Event()]
        slow_close_event = asyncio.Event()

        async def tunnel_reader():
            while True:
                try:
                    op, payload = await _ws_client_recv(tr, timeout=10.0)
                except Exception:
                    break
                if op == 0x2 and len(payload) >= 5:
                    ftype, sid = struct.unpack("!BI", payload[:5])
                    if ftype == fugue_relay.FRAME_OPEN:
                        opened_ids.append(sid)
                        idx = len(opened_ids) - 1
                        if idx < len(open_events):
                            open_events[idx].set()
                    elif ftype == fugue_relay.FRAME_CLOSE:
                        closed_ids.append(sid)
                        if opened_ids and sid == opened_ids[0]:
                            slow_close_event.set()

        reader_task = asyncio.create_task(tunnel_reader())
        try:
            # Open Stream 1 (stalled client: sends request, pauses reading so TCP window fills)
            slow_r, slow_w = await asyncio.open_connection("127.0.0.1", self.port)
            slow_w.write(
                f"GET /t/{tid}/s/slow HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode()
            )
            await slow_w.drain()
            slow_w.transport.pause_reading()
            await asyncio.wait_for(open_events[0].wait(), timeout=3.0)
            slow_sid = opened_ids[0]

            # Shrink relay-side send buffer for Stream 1 so kernel buffer fills quickly on loopback
            tunnel = self.relay.tunnels[tid]
            slow_stream = tunnel.streams[slow_sid]
            srv_sock = slow_stream.writer.get_extra_info("socket")
            if srv_sock is not None:
                import socket as _socket

                try:
                    srv_sock.setsockopt(_socket.SOL_SOCKET, _socket.SO_SNDBUF, 8192)
                except OSError:
                    pass
            cli_sock = slow_w.get_extra_info("socket")
            if cli_sock is not None:
                import socket as _socket

                try:
                    cli_sock.setsockopt(_socket.SOL_SOCKET, _socket.SO_RCVBUF, 8192)
                except OSError:
                    pass

            # Open Stream 2 (healthy sibling client on the same tunnel)
            fast_r, fast_w = await asyncio.open_connection("127.0.0.1", self.port)
            fast_w.write(
                f"GET /t/{tid}/s/fast HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode()
            )
            await fast_w.drain()
            await asyncio.wait_for(open_events[1].wait(), timeout=3.0)
            fast_sid = opened_ids[1]

            # Flood Stream 1 past kernel TCP buffers + its buffer, then immediately reply to Stream 2
            slow_stream.max_buffer = fugue_relay.STREAM_MAX_BUFFER_BYTES
            t0 = time.monotonic()
            chunk = b"X" * fugue_relay.STREAM_CHUNK_BYTES
            for _ in range(fugue_relay.STREAM_QUEUE_MAXSIZE + 200):
                if slow_close_event.is_set():
                    break
                await _ws_client_send(
                    tw,
                    0x2,
                    struct.pack("!BI", fugue_relay.FRAME_DATA, slow_sid) + chunk,
                )
            fast_http = (
                b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
            )
            await _ws_client_send(
                tw,
                0x2,
                struct.pack("!BI", fugue_relay.FRAME_DATA, fast_sid) + fast_http,
            )
            await _ws_client_send(
                tw, 0x2, struct.pack("!BI", fugue_relay.FRAME_EOF, fast_sid)
            )

            fast_resp = await asyncio.wait_for(fast_r.read(), timeout=3.0)
            elapsed = time.monotonic() - t0
            self.assertIn(b"HTTP/1.1 200 OK", fast_resp)
            self.assertTrue(fast_resp.endswith(b"\r\n\r\nOK"))
            # Must never hit the old 10s tunnel-wide HoL stall
            self.assertLess(elapsed, 4.0)

            # Slow stream must trigger FRAME_CLOSE back to tunnel and close its client socket
            await asyncio.wait_for(slow_close_event.wait(), timeout=3.0)
            self.assertIn(slow_sid, closed_ids)

            # Resume reading on slow_w: transport.abort() must have closed the connection (EOF or reset)
            slow_w.transport.resume_reading()

            async def drain_to_eof():
                try:
                    while True:
                        data = await slow_r.read(65536)
                        if not data:
                            return True
                except OSError:
                    return True

            self.assertTrue(await asyncio.wait_for(drain_to_eof(), timeout=3.0))

            # Stream slots and tasks must be completely reclaimed
            for _ in range(50):
                if len(tunnel.streams) == 0 and all(t.done() for t in slow_stream.tasks):
                    break
                await asyncio.sleep(0.02)
            self.assertEqual(len(tunnel.streams), 0)
            self.assertTrue(all(t.done() for t in slow_stream.tasks))
            self.assertEqual(self.relay.buffered.used, 0)

            fast_w.close()
            slow_w.close()
            try:
                await fast_w.wait_closed()
            except OSError:
                pass
            try:
                await slow_w.wait_closed()
            except OSError:
                pass
        finally:
            reader_task.cancel()
            try:
                await reader_task
            except asyncio.CancelledError:
                pass
            tw.close()
            try:
                await tw.wait_closed()
            except OSError:
                pass

    async def test_close_all_actively_aborts_stalled_streams(self):
        tid = "tunnel_close_all_001"
        secret = secrets.token_hex(32)
        tr, tw = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
        await _ws_client_send(
            tw,
            0x1,
            json.dumps(
                {"type": "register", "version": 1, "tunnelId": tid, "secret": secret}
            ).encode(),
        )
        _, reg_resp = await _ws_client_recv(tr)
        self.assertEqual(json.loads(reg_resp)["type"], "registered")

        cli_r, cli_w = await asyncio.open_connection("127.0.0.1", self.port)
        cli_w.write(
            f"GET /t/{tid}/s/hang HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode()
        )
        await cli_w.drain()

        # Wait for stream registration and pump task startup
        tunnel = self.relay.tunnels[tid]
        for _ in range(50):
            if tunnel.streams and all(s.tasks for s in tunnel.streams.values()):
                break
            await asyncio.sleep(0.02)
        self.assertEqual(len(tunnel.streams), 1)
        stream = next(iter(tunnel.streams.values()))

        t0 = time.monotonic()
        await tunnel.close_all(1001)
        self.assertLess(time.monotonic() - t0, 2.0)
        self.assertEqual(len(tunnel.streams), 0)

        for _ in range(50):
            if all(t.done() for t in stream.tasks):
                break
            await asyncio.sleep(0.02)
        self.assertTrue(all(t.done() for t in stream.tasks))

        # Client socket must see EOF/reset promptly
        try:
            eof_bytes = await asyncio.wait_for(cli_r.read(1024), timeout=2.0)
            self.assertEqual(eof_bytes, b"")
        except OSError:
            pass

        cli_w.close()
        tw.close()
        for w in (cli_w, tw):
            try:
                await w.wait_closed()
            except OSError:
                pass

    async def test_server_websocket_close_does_not_hang_on_stalled_drain(self):
        class FakeTransport:
            def __init__(self):
                self.aborted = False

            def abort(self):
                self.aborted = True

        class StalledWriter:
            def __init__(self):
                self.transport = FakeTransport()
                self.closed = False
                self._stuck = asyncio.Event()
                self.drain_entered = asyncio.Event()

            def write(self, data: bytes):
                pass

            async def drain(self):
                self.drain_entered.set()
                await self._stuck.wait()

            def close(self):
                self.closed = True

            async def wait_closed(self):
                await self._stuck.wait()

        reader = asyncio.StreamReader()
        writer = StalledWriter()
        ws = fugue_relay.ServerWebSocket(reader, writer)  # type: ignore[arg-type]

        # Hold _write_lock inside a stalled send_text
        blocked_send = asyncio.create_task(ws.send_text("hello"))
        await asyncio.wait_for(writer.drain_entered.wait(), timeout=1.0)

        t0 = time.monotonic()
        await ws.close(1001, timeout=0.15)
        elapsed = time.monotonic() - t0

        self.assertTrue(ws.closed)
        self.assertLess(elapsed, 1.0)
        self.assertTrue(writer.transport.aborted)
        self.assertTrue(writer.closed)

        blocked_send.cancel()
        try:
            await blocked_send
        except (asyncio.CancelledError, OSError):
            pass

        # CancelledError during close() must also immediately abort without awaiting wait_closed()
        writer2 = StalledWriter()
        ws2 = fugue_relay.ServerWebSocket(asyncio.StreamReader(), writer2)  # type: ignore[arg-type]
        blocked_send2 = asyncio.create_task(ws2.send_text("stuck"))
        await asyncio.wait_for(writer2.drain_entered.wait(), timeout=1.0)
        close_task = asyncio.create_task(ws2.close(1001, timeout=5.0))
        await asyncio.sleep(0.02)
        t1 = time.monotonic()
        close_task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await close_task
        self.assertLess(time.monotonic() - t1, 1.0)
        self.assertTrue(ws2.closed)
        self.assertTrue(writer2.transport.aborted)
        blocked_send2.cancel()
        try:
            await blocked_send2
        except (asyncio.CancelledError, OSError):
            pass

    async def test_frame_data_followed_by_immediate_frame_close_delivers_response(self):
        tid = "tunnel_close_drain01"
        secret = secrets.token_hex(32)
        tr, tw = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
        await _ws_client_send(
            tw,
            0x1,
            json.dumps(
                {"type": "register", "version": 1, "tunnelId": tid, "secret": secret}
            ).encode(),
        )
        _, reg_resp = await _ws_client_recv(tr)
        self.assertEqual(json.loads(reg_resp)["type"], "registered")

        opened = []
        echoed_closes = []
        open_event = asyncio.Event()

        async def tunnel_reader():
            while True:
                try:
                    op, payload = await _ws_client_recv(tr, timeout=10.0)
                except Exception:
                    break
                if op == 0x2 and len(payload) >= 5:
                    ftype, sid = struct.unpack("!BI", payload[:5])
                    if ftype == fugue_relay.FRAME_OPEN:
                        opened.append(sid)
                        open_event.set()
                    elif ftype == fugue_relay.FRAME_CLOSE:
                        echoed_closes.append(sid)

        reader_task = asyncio.create_task(tunnel_reader())
        try:
            cli_r, cli_w = await asyncio.open_connection("127.0.0.1", self.port)
            cli_w.write(
                f"GET /t/{tid}/s/busy HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode()
            )
            await cli_w.drain()
            await asyncio.wait_for(open_event.wait(), timeout=3.0)
            sid = opened[0]

            # Deliver FRAME_DATA and FRAME_CLOSE back-to-back (mimicking loopback RST after 503/410)
            error_resp = (
                b"HTTP/1.1 503 Service Unavailable\r\n"
                b"Content-Length: 11\r\n"
                b"Connection: close\r\n\r\n"
                b"server busy"
            )
            frame1 = struct.pack("!BI", fugue_relay.FRAME_DATA, sid) + error_resp
            frame2 = struct.pack("!BI", fugue_relay.FRAME_CLOSE, sid)
            await _ws_client_send(tw, 0x2, frame1)
            await _ws_client_send(tw, 0x2, frame2)

            received = await asyncio.wait_for(cli_r.read(), timeout=3.0)
            self.assertEqual(received, error_resp)

            # Give relay a moment to settle; it must NOT echo FRAME_CLOSE back to the tunnel
            await asyncio.sleep(0.05)
            self.assertEqual(echoed_closes, [])

            cli_w.close()
            try:
                await cli_w.wait_closed()
            except OSError:
                pass
        finally:
            reader_task.cancel()
            try:
                await reader_task
            except asyncio.CancelledError:
                pass
            tw.close()
            try:
                await tw.wait_closed()
            except OSError:
                pass

    async def test_small_frame_burst_over_64_frames_and_eof_does_not_abort(self):
        tid = "tunnel_small_burst01"
        secret = secrets.token_hex(32)
        tr, tw = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
        await _ws_client_send(
            tw,
            0x1,
            json.dumps(
                {"type": "register", "version": 1, "tunnelId": tid, "secret": secret}
            ).encode(),
        )
        _, reg_resp = await _ws_client_recv(tr)
        self.assertEqual(json.loads(reg_resp)["type"], "registered")

        opened = []
        open_event = asyncio.Event()

        async def tunnel_reader():
            while True:
                try:
                    op, payload = await _ws_client_recv(tr, timeout=10.0)
                except Exception:
                    break
                if op == 0x2 and len(payload) >= 5:
                    ftype, sid = struct.unpack("!BI", payload[:5])
                    if ftype == fugue_relay.FRAME_OPEN:
                        opened.append(sid)
                        open_event.set()

        reader_task = asyncio.create_task(tunnel_reader())
        try:
            cli_r, cli_w = await asyncio.open_connection("127.0.0.1", self.port)
            cli_w.write(
                f"GET /t/{tid}/s/burst HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode()
            )
            await cli_w.drain()
            # Pause reading briefly (simulating 50ms WAN RTT pause while >64 small frames arrive)
            cli_w.transport.pause_reading()
            await asyncio.wait_for(open_event.wait(), timeout=3.0)
            sid = opened[0]

            frame_count = 120
            unit = b"A" * 256
            header = (
                f"HTTP/1.1 200 OK\r\nContent-Length: {frame_count * len(unit)}\r\nConnection: close\r\n\r\n"
            ).encode()
            await _ws_client_send(
                tw, 0x2, struct.pack("!BI", fugue_relay.FRAME_DATA, sid) + header
            )
            for _ in range(frame_count):
                await _ws_client_send(
                    tw, 0x2, struct.pack("!BI", fugue_relay.FRAME_DATA, sid) + unit
                )
            await _ws_client_send(
                tw, 0x2, struct.pack("!BI", fugue_relay.FRAME_EOF, sid)
            )

            await asyncio.sleep(0.05)
            cli_w.transport.resume_reading()
            received = await asyncio.wait_for(cli_r.read(), timeout=3.0)
            self.assertEqual(received, header + (unit * frame_count))

            cli_w.close()
            try:
                await cli_w.wait_closed()
            except OSError:
                pass
        finally:
            reader_task.cancel()
            try:
                await reader_task
            except asyncio.CancelledError:
                pass
            tw.close()
            try:
                await tw.wait_closed()
            except OSError:
                pass

    async def test_read_chunked_body_caps_malformed_lines_and_handles_split_delimiters(self):
        # 1. Valid chunked body with split CRLF and trailer headers
        reader = asyncio.StreamReader()
        reader.feed_data(b"5\r")
        reader.feed_data(b"\nhello\r\n6\r\n world\r\n0\r\nX-Trailer: ok\r\n\r")
        reader.feed_data(b"\n")
        reader.feed_eof()
        decoded = await fugue_relay._read_chunked_body(reader, b"")
        self.assertEqual(decoded, b"hello world")

        # 2. Malformed chunk line without CRLF is rejected at MAX_CHUNK_LINE_BYTES
        bad_line_reader = asyncio.StreamReader()
        bad_line_reader.feed_data(b"A" * (fugue_relay.MAX_CHUNK_LINE_BYTES * 4))
        bad_line_reader.feed_eof()
        self.assertIsNone(await fugue_relay._read_chunked_body(bad_line_reader, b""))

        # 3. Oversized trailer after 0\r\n without CRLFCRLF is rejected at MAX_HEADER_BYTES
        bad_trailer_reader = asyncio.StreamReader()
        bad_trailer_reader.feed_data(b"0\r\n" + b"X" * (fugue_relay.MAX_HEADER_BYTES + 4096))
        bad_trailer_reader.feed_eof()
        self.assertIsNone(await fugue_relay._read_chunked_body(bad_trailer_reader, b""))

    async def test_auth_token_protects_tunnel_endpoint(self):
        await self.relay.stop()
        token = "relay_secret_token_987654"
        self.relay = fugue_relay.FugueRelayServer(
            host="127.0.0.1", port=0, auth_token=token
        )
        self.port = await self.relay.start()

        key = base64.b64encode(secrets.token_bytes(16)).decode("ascii")
        # 1. Plain HTTP request without a token -> 401 Unauthorized
        no_auth = await _http_request(
            "127.0.0.1",
            self.port,
            f"GET /_fugue/tunnel HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode(
                "ascii"
            ),
        )
        self.assertIn(b"HTTP/1.1 401 Unauthorized", no_auth)

        # 2. WebSocket clients with a missing or wrong token get an `unauthorized` error frame
        #    they can show to the user, then a close; they never reach registration.
        for extra in ([], ["Authorization: Bearer wrong_token"]):
            r_bad, w_bad = await _ws_client_connect(
                "127.0.0.1", self.port, "/_fugue/tunnel", extra_headers=extra
            )
            await _ws_client_send(
                w_bad,
                0x1,
                json.dumps(
                    {
                        "type": "register",
                        "version": 1,
                        "tunnelId": "tunnel_unauthed_001",
                        "secret": secrets.token_hex(32),
                    }
                ).encode(),
            )
            op_bad, data_bad = await _ws_client_recv(r_bad)
            self.assertEqual(op_bad, 0x1)
            rejected = json.loads(data_bad)
            self.assertEqual(rejected["type"], "error")
            self.assertEqual(rejected["code"], "unauthorized")
            op_close, close_payload = await _ws_client_recv(r_bad)
            self.assertEqual(op_close, 0x8)
            self.assertEqual(struct.unpack("!H", close_payload[:2])[0], 1008)
            w_bad.close()
            await w_bad.wait_closed()
        self.assertEqual(self.relay.tunnels, {})
        self.assertNotIn("tunnel_unauthed_001", self.relay.tunnel_secrets)

        # 2b. Non-ASCII Bearer token is rejected cleanly (no hmac.compare_digest TypeError or writer leak)
        non_ascii_auth = await _http_request(
            "127.0.0.1",
            self.port,
            b"GET /_fugue/tunnel HTTP/1.1\r\n"
            + f"Host: 127.0.0.1:{self.port}\r\n".encode("ascii")
            + b"Upgrade: websocket\r\n"
            + b"Connection: Upgrade\r\n"
            + b"Authorization: Bearer \xff\xfe\r\n"
            + f"Sec-WebSocket-Key: {key}\r\n".encode("ascii")
            + b"Sec-WebSocket-Version: 13\r\n\r\n",
        )
        self.assertIn(b"HTTP/1.1 101 Switching Protocols", non_ascii_auth)
        self.assertIn(b'"code": "unauthorized"', non_ascii_auth)
        for _ in range(30):
            if self.relay._active_connections == 0:
                break
            await asyncio.sleep(0.01)
        self.assertEqual(self.relay._active_connections, 0)

        # 3. Valid Bearer token succeeds and registers tunnel
        r1, w1 = await _ws_client_connect(
            "127.0.0.1",
            self.port,
            "/_fugue/tunnel",
            extra_headers=[f"Authorization: Bearer {token}"],
        )
        await _ws_client_send(
            w1,
            0x1,
            json.dumps(
                {
                    "type": "register",
                    "version": 1,
                    "tunnelId": "tunnel_authed_0001",
                    "secret": secrets.token_hex(32),
                }
            ).encode(),
        )
        op, data = await _ws_client_recv(r1)
        self.assertEqual(op, 0x1)
        self.assertEqual(json.loads(data)["type"], "registered")

        # 4. Non-ASCII registration secret against existing tunnel returns clean forbidden (no TypeError)
        r_uni, w_uni = await _ws_client_connect(
            "127.0.0.1",
            self.port,
            "/_fugue/tunnel",
            extra_headers=[f"Authorization: Bearer {token}"],
        )
        await _ws_client_send(
            w_uni,
            0x1,
            json.dumps(
                {
                    "type": "register",
                    "version": 1,
                    "tunnelId": "tunnel_authed_0001",
                    "secret": "非ASCII密钥_" + "x" * 24,
                }
            ).encode("utf-8"),
        )
        op_uni, data_uni = await _ws_client_recv(r_uni)
        self.assertEqual(op_uni, 0x1)
        self.assertEqual(json.loads(data_uni)["code"], "forbidden")
        w_uni.close()
        await w_uni.wait_closed()
        w1.close()
        await w1.wait_closed()

    async def test_relay_refuses_to_run_without_auth_token_unless_opted_out(self):
        import contextlib
        import io
        import tempfile

        with self.assertRaises(ValueError):
            fugue_relay.FugueRelayServer(host="127.0.0.1", port=0)
        with self.assertRaises(ValueError):
            fugue_relay.FugueRelayServer(host="127.0.0.1", port=0, auth_token="")

        def run_main(argv, env_token=None):
            saved = {
                name: os.environ.pop(name, None)
                for name in ("FUGUE_RELAY_AUTH_TOKEN", "FUGUE_RELAY_AUTH_TOKEN_FILE")
            }
            if env_token is not None:
                os.environ["FUGUE_RELAY_AUTH_TOKEN"] = env_token
            stderr = io.StringIO()
            try:
                with contextlib.redirect_stderr(stderr):
                    with self.assertRaises(SystemExit) as raised:
                        fugue_relay.main(argv)
                return raised.exception.code, stderr.getvalue()
            finally:
                os.environ.pop("FUGUE_RELAY_AUTH_TOKEN", None)
                for name, value in saved.items():
                    if value is not None:
                        os.environ[name] = value

        # argparse exits with 2 before any socket is opened.
        code, err = run_main(["--host", "127.0.0.1", "--port", "0"])
        self.assertEqual(code, 2)
        self.assertIn("auth token is required", err)
        self.assertIn("--allow-unauthenticated", err)

        code, err = run_main(["--host", "127.0.0.1", "--port", "0"], env_token="   ")
        self.assertEqual(code, 2)

        with tempfile.TemporaryDirectory() as tmpdir:
            empty = os.path.join(tmpdir, "empty.token")
            open(empty, "w", encoding="utf-8").close()
            code, err = run_main(["--port", "0", "--auth-token-file", empty])
            self.assertEqual(code, 2)
            self.assertIn("is empty", err)
            code, err = run_main(
                ["--port", "0", "--auth-token-file", os.path.join(tmpdir, "missing")]
            )
            self.assertEqual(code, 2)
            self.assertIn("cannot read", err)

    def test_relay_process_reads_token_from_file_and_starts_open_only_with_opt_out(self):
        import subprocess
        import tempfile

        relay_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fugue_relay.py")
        env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("FUGUE_RELAY_AUTH_TOKEN", "FUGUE_RELAY_AUTH_TOKEN_FILE")
        }

        refused = subprocess.run(
            [sys.executable, relay_path, "--host", "127.0.0.1", "--port", "0"],
            capture_output=True,
            text=True,
            env=env,
            timeout=20,
        )
        self.assertEqual(refused.returncode, 2)
        self.assertIn("auth token is required", refused.stderr)

        def first_line(extra_args):
            proc = subprocess.Popen(
                [sys.executable, "-u", relay_path, "--host", "127.0.0.1", "--port", "0"]
                + extra_args,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                env=env,
            )
            try:
                return proc.stdout.readline()
            finally:
                proc.terminate()
                proc.communicate(timeout=10)

        with tempfile.TemporaryDirectory() as tmpdir:
            token_file = os.path.join(tmpdir, "relay.token")
            with open(token_file, "w", encoding="utf-8") as fh:
                fh.write("file_token_0123456789abcdef\n")
            self.assertIn("listening on http://127.0.0.1:", first_line(["--auth-token-file", token_file]))
        self.assertIn("listening on http://127.0.0.1:", first_line(["--allow-unauthenticated"]))

    async def _register(self, tunnel_id, secret, port=None):
        """Registers a tunnel and returns (reply, reader, writer)."""
        reader, writer = await _ws_client_connect(
            "127.0.0.1", port or self.port, "/_fugue/tunnel"
        )
        await _ws_client_send(
            writer,
            0x1,
            json.dumps(
                {"type": "register", "version": 1, "tunnelId": tunnel_id, "secret": secret}
            ).encode(),
        )
        _, resp = await _ws_client_recv(reader)
        return json.loads(resp), reader, writer

    async def _disconnect(self, writer, relay=None):
        relay = relay or self.relay
        writer.close()
        try:
            await writer.wait_closed()
        except OSError:
            pass
        for _ in range(100):
            if not relay.tunnels:
                return
            await asyncio.sleep(0.01)

    async def test_tunnel_owner_cannot_be_displaced_by_other_registrations(self):
        await self.relay.stop()
        # A tiny table: under the old eviction policy three newer registrations would have
        # pushed an offline owner out and let anyone claim its ID.
        self.relay = fugue_relay.FugueRelayServer(
            host="127.0.0.1",
            port=0,
            max_tunnels=8,
            max_stored_secrets=3,
            allow_unauthenticated=True,
        )
        self.port = await self.relay.start()

        victim_id, victim_secret = "tunnel_victim_0001", secrets.token_hex(32)
        reply, _, w_victim = await self._register(victim_id, victim_secret)
        self.assertEqual(reply["type"], "registered")
        # The victim's Mac goes to sleep.
        await self._disconnect(w_victim)
        self.assertIn(victim_id, self.relay.tunnel_secrets)

        # An attacker floods registrations for fresh IDs. Two fit; the rest are refused
        # instead of evicting anybody.
        outcomes = []
        for i in range(8):
            reply, _, w = await self._register(f"tunnel_flood_{i:04d}", secrets.token_hex(32))
            outcomes.append(reply.get("type") if reply.get("type") == "registered" else reply.get("code"))
            await self._disconnect(w)
        self.assertEqual(outcomes, ["registered", "registered"] + ["busy"] * 6)
        self.assertEqual(len(self.relay.tunnel_secrets), 3)
        self.assertIn(victim_id, self.relay.tunnel_secrets)

        # The attacker still cannot claim the victim's ID ...
        reply, _, w_bad = await self._register(victim_id, secrets.token_hex(32))
        self.assertEqual(reply["code"], "forbidden")
        await self._disconnect(w_bad)

        # ... and the victim reconnects with its own secret even though the table is full.
        reply, _, w_victim = await self._register(victim_id, victim_secret)
        self.assertEqual(reply["type"], "registered")
        await self._disconnect(w_victim)

        # Only a hash of each secret is held.
        self.assertEqual(
            self.relay.tunnel_secrets[victim_id].sha256,
            hashlib.sha256(victim_secret.encode()).hexdigest(),
        )
        self.assertNotIn(victim_secret, repr(vars(self.relay)))

    async def test_tunnel_owner_survives_relay_restart_via_state_file(self):
        import stat
        import tempfile

        await self.relay.stop()
        with tempfile.TemporaryDirectory() as tmpdir:
            state_file = os.path.join(tmpdir, "tunnels.json")
            victim_id, victim_secret = "tunnel_restart_0001", secrets.token_hex(32)

            self.relay = fugue_relay.FugueRelayServer(
                host="127.0.0.1", port=0, allow_unauthenticated=True, state_file=state_file
            )
            self.port = await self.relay.start()
            reply, _, w_victim = await self._register(victim_id, victim_secret)
            self.assertEqual(reply["type"], "registered")

            # The owner is on disk as soon as it registers (a crash must not lose it), in a
            # 0600 file that holds the hash and never the secret.
            self.assertEqual(stat.S_IMODE(os.stat(state_file).st_mode), 0o600)
            with open(state_file, encoding="utf-8") as fh:
                raw = fh.read()
            self.assertNotIn(victim_secret, raw)
            stored = json.loads(raw)
            self.assertEqual(
                stored["tunnels"][victim_id]["secret_sha256"],
                hashlib.sha256(victim_secret.encode()).hexdigest(),
            )
            await self._disconnect(w_victim)
            await self.relay.stop()

            # After a restart the first registrant no longer wins: the ID still has an owner.
            self.relay = fugue_relay.FugueRelayServer(
                host="127.0.0.1", port=0, allow_unauthenticated=True, state_file=state_file
            )
            self.port = await self.relay.start()
            reply, _, w_bad = await self._register(victim_id, secrets.token_hex(32))
            self.assertEqual(reply["code"], "forbidden")
            await self._disconnect(w_bad)
            reply, _, w_victim = await self._register(victim_id, victim_secret)
            self.assertEqual(reply["type"], "registered")
            await self._disconnect(w_victim)
            await self.relay.stop()

            # A corrupt or malformed state file stops the relay instead of resetting ownership.
            for bad in ("{not json", '{"version": 1}', '{"tunnels": {"tunnel_restart_0001": {}}}'):
                with open(state_file, "w", encoding="utf-8") as fh:
                    fh.write(bad)
                with self.assertRaises(fugue_relay.RelayConfigError):
                    fugue_relay.FugueRelayServer(
                        host="127.0.0.1", port=0, allow_unauthenticated=True, state_file=state_file
                    )
            # So does a state file that cannot be written.
            with self.assertRaises(fugue_relay.RelayConfigError):
                fugue_relay.FugueRelayServer(
                    host="127.0.0.1",
                    port=0,
                    allow_unauthenticated=True,
                    state_file=os.path.join(tmpdir, "missing-dir", "tunnels.json"),
                )

            self.relay = fugue_relay.FugueRelayServer(
                host="127.0.0.1", port=0, allow_unauthenticated=True
            )
            self.port = await self.relay.start()

    async def test_tunnel_owner_expires_only_after_long_disuse_and_never_while_connected(self):
        import tempfile

        await self.relay.stop()
        with tempfile.TemporaryDirectory() as tmpdir:
            state_file = os.path.join(tmpdir, "tunnels.json")
            self.relay = fugue_relay.FugueRelayServer(
                host="127.0.0.1",
                port=0,
                allow_unauthenticated=True,
                state_file=state_file,
                tunnel_owner_ttl=0.25,
            )
            self.port = await self.relay.start()

            idle_id, live_id = "tunnel_idle_00001", "tunnel_live_00001"
            reply, _, w_idle = await self._register(idle_id, secrets.token_hex(32))
            self.assertEqual(reply["type"], "registered")
            reply, _, w_live = await self._register(live_id, secrets.token_hex(32))
            self.assertEqual(reply["type"], "registered")
            writer_live = w_live
            w_idle.close()
            await w_idle.wait_closed()
            await asyncio.sleep(0.4)

            # The connected tunnel keeps its owner however long it has been up.
            reply, _, w_bad = await self._register(live_id, secrets.token_hex(32))
            self.assertEqual(reply["code"], "forbidden")
            w_bad.close()
            await w_bad.wait_closed()

            # The ID nobody used for longer than the TTL can be claimed again.
            new_secret = secrets.token_hex(32)
            reply, _, w_new = await self._register(idle_id, new_secret)
            self.assertEqual(reply["type"], "registered")
            self.assertEqual(
                self.relay.tunnel_secrets[idle_id].sha256,
                hashlib.sha256(new_secret.encode()).hexdigest(),
            )
            for w in (w_new, writer_live):
                w.close()
                await w.wait_closed()
            await self.relay.stop()
            self.relay = fugue_relay.FugueRelayServer(
                host="127.0.0.1", port=0, allow_unauthenticated=True
            )
            self.port = await self.relay.start()

    async def test_global_connection_cap_and_rfc6455_control_frame_validation(self):
        await self.relay.stop()
        self.relay = fugue_relay.FugueRelayServer(
            host="127.0.0.1", port=0, max_connections=2, allow_unauthenticated=True
        )
        self.port = await self.relay.start()

        # Hold 2 idle connections; 3rd must get 503 Service Unavailable
        r1, w1 = await asyncio.open_connection("127.0.0.1", self.port)
        r2, w2 = await asyncio.open_connection("127.0.0.1", self.port)
        try:
            for _ in range(30):
                if self.relay._active_connections == 2:
                    break
                await asyncio.sleep(0.01)
            self.assertEqual(self.relay._active_connections, 2)

            overflow = await _http_request(
                "127.0.0.1",
                self.port,
                f"GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode(),
            )
            self.assertIn(b"HTTP/1.1 503 Service Unavailable", overflow)
        finally:
            w1.close()
            w2.close()
            await w1.wait_closed()
            await w2.wait_closed()

        for _ in range(30):
            if self.relay._active_connections == 0:
                break
            await asyncio.sleep(0.01)
        self.assertEqual(self.relay._active_connections, 0)

        # RFC 6455 control frames: fragmented ping and >125B ping both close with 1002
        for raw_frame in (
            bytes([0x09, 0x80, 0x11, 0x22, 0x33, 0x44]),  # fragmented ping
            bytes([0x89, 0x80 | 126, 0x00, 126, 0x11, 0x22, 0x33, 0x44]) + b"A" * 126,  # oversized ping
        ):
            r, w = await _ws_client_connect("127.0.0.1", self.port, "/_fugue/tunnel")
            w.write(raw_frame)
            await w.drain()
            op, payload = await _ws_client_recv(r)
            self.assertEqual(op, 0x8)
            self.assertGreaterEqual(len(payload), 2)
            self.assertEqual(struct.unpack("!H", payload[:2])[0], 1002)
            w.close()
            await w.wait_closed()

        # Mismatched SSL cert/key raises ValueError
        with self.assertRaises(ValueError):
            fugue_relay.FugueRelayServer(
                ssl_cert="/tmp/only-cert.pem", allow_unauthenticated=True
            )

    async def test_tls_relay_serves_https_and_marks_forwarded_requests_as_https(self):
        import shutil
        import ssl
        import subprocess
        import tempfile

        openssl = shutil.which("openssl")
        if openssl is None:
            self.skipTest("openssl is needed to make a throwaway certificate")

        await self.relay.stop()
        with tempfile.TemporaryDirectory() as tmpdir:
            cert, key = os.path.join(tmpdir, "cert.pem"), os.path.join(tmpdir, "key.pem")
            made = subprocess.run(
                [
                    openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                    "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=localhost",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(made.returncode, 0, made.stderr)

            self.relay = fugue_relay.FugueRelayServer(
                host="127.0.0.1",
                port=0,
                allow_unauthenticated=True,
                ssl_cert=cert,
                ssl_key=key,
                preview_port=0,
            )
            self.port = await self.relay.start()
            client_ctx = ssl.create_default_context(cafile=cert)
            client_ctx.check_hostname = False

            async def tls_request(raw, port=None):
                reader, writer = await asyncio.open_connection(
                    "127.0.0.1", port or self.port, ssl=client_ctx
                )
                try:
                    writer.write(raw)
                    await writer.drain()
                    return await asyncio.wait_for(reader.read(), timeout=5.0)
                finally:
                    writer.close()
                    try:
                        await writer.wait_closed()
                    except (OSError, ssl.SSLError):
                        pass

            health = await tls_request(
                f"GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode()
            )
            self.assertIn(b"HTTP/1.1 200 OK", health)

            # A tunnel client (over WSS) sees browser requests tagged as HTTPS, whatever the
            # browser itself claimed, so Fugue marks its session cookies `Secure`.
            tid = "tunnel_tls_00000001"
            t_reader, t_writer = await asyncio.open_connection(
                "127.0.0.1", self.port, ssl=client_ctx
            )
            ws_key = base64.b64encode(secrets.token_bytes(16)).decode("ascii")
            t_writer.write(
                (
                    "GET /_fugue/tunnel HTTP/1.1\r\n"
                    f"Host: 127.0.0.1:{self.port}\r\n"
                    "Upgrade: websocket\r\nConnection: Upgrade\r\n"
                    f"Sec-WebSocket-Key: {ws_key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
                ).encode("ascii")
            )
            await t_writer.drain()
            head, _ = await fugue_relay._read_http_headers(t_reader, timeout=5.0)
            self.assertIn(b"101 Switching Protocols", head)
            await _ws_client_send(
                t_writer,
                0x1,
                json.dumps(
                    {"type": "register", "version": 1, "tunnelId": tid, "secret": secrets.token_hex(32), "preview": True}
                ).encode(),
            )
            _, resp = await _ws_client_recv(t_reader)
            self.assertEqual(json.loads(resp)["type"], "registered")
            # The preview port shares the certificate and says so.
            self.assertEqual(json.loads(resp)["preview"], {"port": self.relay.bound_preview_port, "scheme": "https"})

            async def serve_one(response_body):
                """Plays Fugue: collects one forwarded request head and answers it."""
                received = b""
                stream_id = None
                while b"\r\n\r\n" not in received:
                    op, payload = await _ws_client_recv(t_reader)
                    if op != 0x2:
                        continue
                    frame_type, sid = struct.unpack("!BI", payload[:5])
                    if frame_type == fugue_relay.FRAME_OPEN:
                        stream_id = sid
                    elif frame_type == fugue_relay.FRAME_DATA and sid == stream_id:
                        received += payload[5:]
                reply = (
                    "HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n"
                    % len(response_body)
                ).encode() + response_body
                await _ws_client_send(
                    t_writer, 0x2, struct.pack("!BI", fugue_relay.FRAME_DATA, stream_id) + reply
                )
                await _ws_client_send(
                    t_writer, 0x2, struct.pack("!BI", fugue_relay.FRAME_EOF, stream_id)
                )
                return received

            for request, port in (
                (
                    (
                        f"GET /t/{tid}/s/pane HTTP/1.1\r\nHost: relay.test\r\n"
                        "X-Forwarded-Proto: http\r\nCookie: a=b\r\n\r\n"
                    ).encode(),
                    self.port,
                ),
                (
                    (
                        f"POST /t/{tid}/s/pane/nav HTTP/1.1\r\nHost: relay.test\r\n"
                        "x-forwarded-proto: http\r\nTransfer-Encoding: chunked\r\n\r\n"
                        "2\r\n{}\r\n0\r\n\r\n"
                    ).encode(),
                    self.port,
                ),
                (
                    (
                        f"GET /t/{tid}/_fugue_preview/enter?ticket=t HTTP/1.1\r\nHost: relay.test\r\n"
                        "X-Forwarded-Proto: http\r\n\r\n"
                    ).encode(),
                    self.relay.bound_preview_port,
                ),
            ):
                backend = asyncio.ensure_future(serve_one(b"ok"))
                browser = await tls_request(request, port)
                forwarded = (await backend).decode("latin-1")
                self.assertIn(b"HTTP/1.1 200 OK", browser)
                self.assertTrue(browser.endswith(b"ok"), browser)
                self.assertIn("\r\nX-Forwarded-Proto: https\r\n", forwarded)
                self.assertEqual(forwarded.lower().count("x-forwarded-proto"), 1, forwarded)
                self.assertIn("Host: relay.test", forwarded)
            t_writer.close()
            try:
                await t_writer.wait_closed()
            except (OSError, ssl.SSLError):
                pass
            await self.relay.stop()
            self.relay = fugue_relay.FugueRelayServer(
                host="127.0.0.1", port=0, allow_unauthenticated=True
            )
            self.port = await self.relay.start()

    async def test_cleartext_relay_forwards_request_head_untouched(self):
        # Behind a TLS reverse proxy the relay itself is cleartext and must pass the proxy's
        # X-Forwarded-Proto through byte for byte.
        tid = "tunnel_plain_0000001"
        reply, t_reader, t_writer = await self._register(tid, secrets.token_hex(32))
        self.assertEqual(reply["type"], "registered")
        raw = (
            f"GET /t/{tid}/s/pane HTTP/1.1\r\nHost: relay.test\r\n"
            "X-Forwarded-Proto: https\r\n\r\n"
        ).encode()
        b_reader, b_writer = await asyncio.open_connection("127.0.0.1", self.port)
        b_writer.write(raw)
        await b_writer.drain()
        received = b""
        while b"\r\n\r\n" not in received:
            op, payload = await _ws_client_recv(t_reader)
            if op == 0x2 and payload[0] == fugue_relay.FRAME_DATA:
                received += payload[5:]
        self.assertEqual(received, raw)
        b_writer.close()
        await b_writer.wait_closed()
        await self._disconnect(t_writer)

    def test_tls_option_names_and_aliases(self):
        import contextlib
        import io

        # --tls-cert without --tls-key (and the older --ssl-* spelling) is refused up front.
        for flag in ("--tls-cert", "--ssl-cert", "--tls-key", "--ssl-key"):
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                with self.assertRaises(SystemExit) as raised:
                    fugue_relay.main(["--allow-unauthenticated", "--port", "0", flag, "/tmp/x.pem"])
            self.assertEqual(raised.exception.code, 2)
            self.assertIn("--tls-cert and --tls-key must be provided together", stderr.getvalue())

    async def test_proxied_tunnel_paths_ending_with_control_suffixes_are_not_hijacked(self):
        # Paths under /t/<id>/... ending with /healthz or /_fugue/tunnel MUST route to the
        # tunnel (returning 502 when offline) instead of being hijacked by relay control handlers.
        for path in (
            "/t/abcdef0123456789/healthz",
            "/t/abcdef0123456789/s/demo/healthz",
            "/t/abcdef0123456789/_fugue/tunnel",
            "/fugue/t/abcdef0123456789/healthz",
            "/fugue/t/abcdef0123456789/_fugue/tunnel",
        ):
            resp = await _http_request(
                "127.0.0.1",
                self.port,
                f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode(),
            )
            self.assertIn(b"HTTP/1.1 502 Bad Gateway", resp, f"Path {path} was hijacked: {resp[:160]!r}")

        # Exact and reverse-proxy-prefixed control paths outside /t/ continue to work.
        for health_path in ("/healthz", "/fugue/healthz"):
            resp = await _http_request(
                "127.0.0.1",
                self.port,
                f"GET {health_path} HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n\r\n".encode(),
            )
            self.assertIn(b"HTTP/1.1 200 OK", resp)
            body = json.loads(resp.split(b"\r\n\r\n", 1)[1].decode())
            self.assertTrue(body["ok"])

        r, w = await _ws_client_connect("127.0.0.1", self.port, "/fugue/_fugue/tunnel")
        await _ws_client_send(
            w,
            0x1,
            json.dumps(
                {
                    "type": "register",
                    "version": 1,
                    "tunnelId": "tunnel_prefix_001",
                    "secret": secrets.token_hex(32),
                }
            ).encode(),
        )
        op, data = await _ws_client_recv(r)
        self.assertEqual(op, 0x1)
        self.assertEqual(json.loads(data)["type"], "registered")
        w.close()
        await w.wait_closed()

    def test_deploy_script_arg_validation_and_safe_pid_check(self):
        import subprocess
        import tempfile

        deploy_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "deploy.sh")
        # Missing value for flag must exit 2 with clean error instead of unbound-variable crash.
        res = subprocess.run(
            ["bash", deploy_path, "--port"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 2)
        self.assertIn("requires a value", res.stderr)
        self.assertNotIn("unbound variable", res.stderr)

        # Stale PID belonging to another process (this python unittest process) must NOT be killed.
        with tempfile.TemporaryDirectory() as tmpdir:
            pid_file = os.path.join(tmpdir, "relay.pid")
            with open(pid_file, "w", encoding="utf-8") as fh:
                fh.write(str(os.getpid()))
            stop_res = subprocess.run(
                ["bash", deploy_path, "stop", "--dir", tmpdir],
                capture_output=True,
                text=True,
            )
            self.assertEqual(stop_res.returncode, 0, stop_res.stderr)
            self.assertIn("ignoring stale PID", stop_res.stderr)
            self.assertFalse(os.path.exists(pid_file))

        # systemd_quote_arg must escape \, ", %, and $ so systemd ExecStart never expands env vars or specifiers.
        quote_cmd = (
            f"eval \"$(sed -n '/^systemd_quote_arg()/,/^}}/p' '{deploy_path}')\"; "
            "systemd_quote_arg '/opt/my$dir/%h/\"q\"\\x'"
        )
        quote_res = subprocess.run(["bash", "-c", quote_cmd], capture_output=True, text=True, check=True)
        self.assertEqual(quote_res.stdout, '"/opt/my$$dir/%%h/\\"q\\"\\\\x"')

    async def test_deploy_generates_keeps_and_never_exposes_auth_token(self):
        import socket
        import stat
        import subprocess
        import tempfile

        deploy_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "deploy.sh")
        env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith("FUGUE_RELAY_")
        }
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = probe.getsockname()[1]

        loop = asyncio.get_running_loop()

        async def run(cmd):
            # Off the event loop: deploy.sh takes seconds and the relay it starts is probed here.
            return await loop.run_in_executor(
                None,
                lambda: subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=60),
            )

        def token_line(output):
            lines = [ln for ln in output.splitlines() if ln.strip().startswith("Auth token")]
            self.assertEqual(len(lines), 1, output)
            return lines[0]

        with tempfile.TemporaryDirectory() as tmpdir:
            base = [
                "bash", deploy_path, "--no-systemd", "--dir", tmpdir,
                "--host", "127.0.0.1", "--port", str(port),
            ]
            try:
                # 1. No token supplied: a random one is generated, stored 0600 and printed.
                first = await run(base)
                self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
                token_file = os.path.join(tmpdir, "relay.token")
                with open(token_file, encoding="utf-8") as fh:
                    token = fh.read().strip()
                self.assertGreaterEqual(len(token), 32)
                self.assertEqual(stat.S_IMODE(os.stat(token_file).st_mode), 0o600)
                self.assertIn("newly generated", token_line(first.stdout))
                self.assertIn(token, token_line(first.stdout))
                self.assertIn("Relay auth token", first.stdout)

                # Tunnel ownership is persisted in a private directory the relay can write to.
                state_dir = os.path.join(tmpdir, "state")
                self.assertEqual(stat.S_IMODE(os.stat(state_dir).st_mode), 0o700)
                state_file = os.path.join(state_dir, "tunnels.json")
                self.assertEqual(stat.S_IMODE(os.stat(state_file).st_mode), 0o600)

                # The running relay must not carry the token in its arguments.
                with open(os.path.join(tmpdir, "relay.pid"), encoding="utf-8") as fh:
                    pid = fh.read().strip()
                args = subprocess.run(
                    ["ps", "-p", pid, "-o", "args="], capture_output=True, text=True
                ).stdout
                self.assertIn("--auth-token-file", args)
                self.assertIn("--state-file " + state_file, args)
                self.assertNotIn(token, args)

                # The deployed relay enforces the token.
                self.assertEqual(await self._rejected_tunnel_attempt(port), "unauthorized")

                # 2. Redeploying without a token keeps the installed one.
                second = await run(base)
                self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
                self.assertIn("kept from the previous deploy", token_line(second.stdout))
                self.assertIn(token, token_line(second.stdout))

                # 3. A token supplied through a file replaces it.
                supplied = os.path.join(tmpdir, "supplied.token")
                with open(supplied, "w", encoding="utf-8") as fh:
                    fh.write("supplied_token_0123456789abcdef\n")
                third = await run(base + ["--auth-token-file", supplied])
                self.assertEqual(third.returncode, 0, third.stdout + third.stderr)
                with open(token_file, encoding="utf-8") as fh:
                    self.assertEqual(fh.read().strip(), "supplied_token_0123456789abcdef")

                # 4. Tokens that cannot travel in an Authorization header are refused.
                bad = await run(base + ["--auth-token", "has space"])
                self.assertEqual(bad.returncode, 2)
                self.assertIn("printable ASCII", bad.stderr)
            finally:
                await run(["bash", deploy_path, "stop", "--dir", tmpdir])

    @staticmethod
    async def _rejected_tunnel_attempt(port):
        reader, writer = await _ws_client_connect("127.0.0.1", port, "/_fugue/tunnel")
        try:
            _, data = await _ws_client_recv(reader)
            return json.loads(data)["code"]
        finally:
            writer.close()
            await writer.wait_closed()

    def test_deploy_remote_ships_auth_token_on_stdin_not_in_arguments(self):
        import subprocess
        import tarfile
        import tempfile

        deploy_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "deploy.sh")
        token = "remote_token_0123456789abcdef"
        with tempfile.TemporaryDirectory() as tmpdir:
            # A stand-in `ssh` records its arguments and saves the stream it is given.
            fake_ssh = os.path.join(tmpdir, "ssh")
            with open(fake_ssh, "w", encoding="utf-8") as fh:
                fh.write(
                    "#!/bin/sh\n"
                    'printf \'%s\\n\' "$@" > "$FAKE_SSH_DIR/args"\n'
                    'cat > "$FAKE_SSH_DIR/stream.tar"\n'
                )
            os.chmod(fake_ssh, 0o755)
            env = {
                k: v
                for k, v in os.environ.items()
                if not k.startswith("FUGUE_RELAY_")
            }
            env["PATH"] = tmpdir + os.pathsep + env.get("PATH", "")
            env["FAKE_SSH_DIR"] = tmpdir
            env["FUGUE_RELAY_AUTH_TOKEN"] = token
            res = subprocess.run(
                ["bash", deploy_path, "--remote", "user@relay.invalid", "--port", "8765"],
                capture_output=True, text=True, env=env, timeout=60,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            with open(os.path.join(tmpdir, "args"), encoding="utf-8") as fh:
                ssh_args = fh.read()
            self.assertIn("user@relay.invalid", ssh_args)
            self.assertNotIn(token, ssh_args)
            self.assertNotIn("--auth-token ", ssh_args)
            self.assertIn('--auth-token-file "$tmp/relay-auth-token"', ssh_args)
            def shipped(tar):
                # macOS tar adds AppleDouble `._name` companions for extended attributes.
                return sorted(n for n in tar.getnames() if not n.startswith("._"))

            with tarfile.open(os.path.join(tmpdir, "stream.tar")) as tar:
                self.assertEqual(
                    shipped(tar), ["deploy.sh", "fugue_relay.py", "relay-auth-token"]
                )
                member = tar.getmember("relay-auth-token")
                self.assertEqual(member.mode & 0o077, 0)
                self.assertEqual(tar.extractfile(member).read().decode().strip(), token)

            # Without a supplied token nothing is shipped; the server generates or keeps its own.
            env.pop("FUGUE_RELAY_AUTH_TOKEN")
            res = subprocess.run(
                ["bash", deploy_path, "--remote", "user@relay.invalid", "--port", "8765"],
                capture_output=True, text=True, env=env, timeout=60,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            with open(os.path.join(tmpdir, "args"), encoding="utf-8") as fh:
                self.assertNotIn("--auth-token", fh.read())
            with tarfile.open(os.path.join(tmpdir, "stream.tar")) as tar:
                self.assertEqual(shipped(tar), ["deploy.sh", "fugue_relay.py"])

    def test_deploy_remote_installs_into_the_requested_dir_on_the_server(self):
        import shlex
        import subprocess
        import tempfile

        deploy_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "deploy.sh")
        with tempfile.TemporaryDirectory() as tmpdir:
            local_home = os.path.join(tmpdir, "local-home")
            server_home = os.path.join(tmpdir, "server-home")
            os.makedirs(local_home)
            os.makedirs(server_home)
            # A stand-in `ssh` runs the remote command in a shell whose home is the server's.
            fake_ssh = os.path.join(tmpdir, "ssh")
            with open(fake_ssh, "w", encoding="utf-8") as fh:
                fh.write(
                    "#!/bin/sh\n"
                    'for arg; do cmd="$arg"; done\n'
                    'printf \'%s\\n\' "$cmd" > "$FAKE_SSH_DIR/command"\n'
                    'cd "$FAKE_SERVER_HOME" && HOME="$FAKE_SERVER_HOME" exec /bin/sh -c "$cmd"\n'
                )
            os.chmod(fake_ssh, 0o755)
            env = {
                k: v
                for k, v in os.environ.items()
                if not k.startswith("FUGUE_RELAY_")
            }
            env["PATH"] = tmpdir + os.pathsep + env.get("PATH", "")
            env["HOME"] = local_home
            env["FAKE_SSH_DIR"] = tmpdir
            env["FAKE_SERVER_HOME"] = server_home

            def remote_logs(*extra):
                # `logs` names the log file it looks for, which shows the install dir the server used.
                res = subprocess.run(
                    ["bash", deploy_path, "logs", "--remote", "user@relay.invalid", *extra],
                    capture_output=True, text=True, env=env, timeout=60,
                )
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                with open(os.path.join(tmpdir, "command"), encoding="utf-8") as fh:
                    return res.stdout, fh.read()

            # A quoted ~ means the server's home.
            out, _ = remote_logs("--dir", "~/.fugue-relay-tls")
            self.assertIn(f"No log file found at {server_home}/.fugue-relay-tls/relay.log", out)

            # An unquoted ~ that the local shell expanded is sent as the server's ~, and so are
            # the TLS paths, which are on the server too.
            out, command = remote_logs(
                "--dir", f"{local_home}/.fugue-relay-tls",
                "--tls-cert", f"{local_home}/.fugue-relay/tls/fullchain.pem",
                "--tls-key", "~/.fugue-relay/tls/key.pem",
            )
            self.assertIn(f"No log file found at {server_home}/.fugue-relay-tls/relay.log", out)
            self.assertIn("Note: --dir", out)
            self.assertIn("Note: --tls-cert", out)
            self.assertNotIn("Note: --tls-key", out)
            self.assertNotIn(local_home, command)
            forwarded = shlex.split(command)
            def value_of(option):
                return forwarded[forwarded.index(option) + 1]
            self.assertEqual(value_of("--tls-cert"), "~/.fugue-relay/tls/fullchain.pem")
            self.assertEqual(value_of("--tls-key"), "~/.fugue-relay/tls/key.pem")

            # Any other path is used as given.
            out, _ = remote_logs("--dir", "/srv/fugue relay")
            self.assertIn("No log file found at /srv/fugue relay/relay.log", out)

            # Without --dir the server keeps its own default, not this machine's.
            out, command = remote_logs()
            self.assertNotIn("--dir", command)
            self.assertIn(f"No log file found at {server_home}/.fugue-relay/relay.log", out)

    async def test_nodes_directory_needs_the_token_and_lists_sanitized_metadata(self):
        await self.relay.stop()
        token = "relay_nodes_token_123456"
        self.relay = fugue_relay.FugueRelayServer(
            host="127.0.0.1", port=0, auth_token=token
        )
        self.port = await self.relay.start()
        tid = "win_node_123456"
        secret = secrets.token_hex(24)
        auth = [f"Authorization: Bearer {token}"]

        tr, tw = await _ws_client_connect(
            "127.0.0.1", self.port, "/_fugue/tunnel", extra_headers=auth
        )
        await _ws_client_send(
            tw,
            0x1,
            json.dumps(
                {
                    "type": "register",
                    "tunnelId": tid,
                    "secret": secret,
                    "version": 1,
                    "meta": {
                        "name": "Office-Win11",
                        "os": "windows",
                        "arch": "x86_64",
                        "serverVersion": "0.1.0",
                        "directUrls": [
                            "http://100.101.1.5:17777",
                            "javascript:alert(1)",
                        ],
                        "authRequired": True,
                        "capabilities": ["server", "web_terminal"],
                    },
                }
            ).encode("utf-8"),
        )
        op, payload = await _ws_client_recv(tr)
        self.assertEqual(op, 0x1)
        self.assertEqual(json.loads(payload.decode())["type"], "registered")

        async def nodes(extra: str = "") -> bytes:
            return await _http_request(
                "127.0.0.1",
                self.port,
                f"GET /_fugue/nodes HTTP/1.1\r\nHost: 127.0.0.1:{self.port}\r\n{extra}\r\n".encode(),
            )

        try:
            # 1. Without the relay's token the directory stays closed: it names every tunnel.
            self.assertIn(b"HTTP/1.1 401 Unauthorized", await nodes())
            self.assertIn(
                b"HTTP/1.1 401 Unauthorized",
                await nodes("Authorization: Bearer wrong\r\n"),
            )

            # 2. With it, the node and its sanitized metadata.
            resp = await nodes(f"X-Fugue-Relay-Token: {token}\r\n")
            self.assertIn(b"HTTP/1.1 200 OK", resp)
            data = json.loads(resp.split(b"\r\n\r\n", 1)[1].decode())
            self.assertTrue(data["ok"])
            self.assertEqual(len(data["nodes"]), 1)
            node = data["nodes"][0]
            self.assertEqual(node["tunnelId"], tid)
            self.assertEqual(node["name"], "Office-Win11")
            self.assertEqual(node["os"], "windows")
            self.assertEqual(node["relayPath"], f"/t/{tid}")
            self.assertEqual(node["directUrls"], ["http://100.101.1.5:17777"])
            self.assertTrue(node["authRequired"])

            # 3. A tunnel can update what it says about itself.
            await _ws_client_send(
                tw,
                0x1,
                json.dumps({"type": "update_meta", "meta": {"name": "Renamed"}}).encode(),
            )
            for _ in range(50):
                resp = await nodes(f"Authorization: Bearer {token}\r\n")
                data = json.loads(resp.split(b"\r\n\r\n", 1)[1].decode())
                if data["nodes"][0]["name"] == "Renamed":
                    break
                await asyncio.sleep(0.02)
            self.assertEqual(data["nodes"][0]["name"], "Renamed")
        finally:
            tw.close()
            try:
                await tw.wait_closed()
            except OSError:
                pass

    async def _register_tunnel(self, port: int, tid: str, preview: bool):
        """A tunnel client: its reader, writer and the relay's registration reply."""
        tr, tw = await _ws_client_connect("127.0.0.1", port, "/_fugue/tunnel")
        reg = {"type": "register", "version": 1, "tunnelId": tid, "secret": secrets.token_hex(32)}
        if preview:
            reg["preview"] = True
        await _ws_client_send(tw, 0x1, json.dumps(reg).encode())
        _, reply = await _ws_client_recv(tr)
        return tr, tw, json.loads(reply)

    async def _serve_one_stream(self, tr, tw, answer: bytes):
        """Takes the next stream the relay opens: its FRAME_OPEN payload and the request head;
        answers it with `answer`."""
        while True:
            # The end of the stream before (the browser's EOF, the relay's CLOSE) comes first.
            op, frame = await _ws_client_recv(tr)
            self.assertEqual(op, 0x2)
            kind, sid = struct.unpack("!BI", frame[:5])
            if kind == fugue_relay.FRAME_OPEN:
                break
            self.assertIn(kind, (fugue_relay.FRAME_EOF, fugue_relay.FRAME_CLOSE))
        open_payload = frame[5:]
        request = b""
        while b"\r\n\r\n" not in request:
            op, frame = await _ws_client_recv(tr)
            kind, got_sid = struct.unpack("!BI", frame[:5])
            if kind == fugue_relay.FRAME_DATA and got_sid == sid:
                request += frame[5:]
        await _ws_client_send(tw, 0x2, struct.pack("!BI", fugue_relay.FRAME_DATA, sid) + answer)
        await _ws_client_send(tw, 0x2, struct.pack("!BI", fugue_relay.FRAME_EOF, sid))
        await _ws_client_send(tw, 0x2, struct.pack("!BI", fugue_relay.FRAME_CLOSE, sid))
        return open_payload, request

    async def test_preview_port_routes_by_path_and_cookie_on_marked_streams(self):
        relay = fugue_relay.FugueRelayServer(host="127.0.0.1", port=0, allow_unauthenticated=True, preview_port=0)
        port = await relay.start()
        try:
            pv_port = relay.bound_preview_port
            self.assertTrue(pv_port and pv_port != port)
            tid = "mac-preview0123"
            tr, tw, reply = await self._register_tunnel(port, tid, preview=True)
            self.assertEqual(reply["preview"], {"port": pv_port, "scheme": "http"})
            answer = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"

            # The preview's entry, by its path: a preview stream, the request head untouched.
            entry = f"GET /t/{tid}/_fugue_preview/enter?ticket=abc HTTP/1.1\r\nHost: 127.0.0.1:{pv_port}\r\n\r\n".encode()
            pending = asyncio.ensure_future(_http_request("127.0.0.1", pv_port, entry))
            open_payload, request = await self._serve_one_stream(tr, tw, answer)
            self.assertEqual(open_payload, fugue_relay.OPEN_PREVIEW)
            self.assertTrue(request.startswith(f"GET /t/{tid}/_fugue_preview/enter?ticket=abc ".encode()), request)
            self.assertIn(b"200 OK", await pending)

            # A proxied page's own path, by the routing cookie.
            page = f"GET /src/main.js HTTP/1.1\r\nHost: 127.0.0.1:{pv_port}\r\nCookie: a=1; fugue_pv_tunnel={tid}; fugue_pv=cap\r\n\r\n".encode()
            pending = asyncio.ensure_future(_http_request("127.0.0.1", pv_port, page))
            open_payload, request = await self._serve_one_stream(tr, tw, answer)
            self.assertEqual(open_payload, fugue_relay.OPEN_PREVIEW)
            self.assertTrue(request.startswith(b"GET /src/main.js "), request)
            self.assertIn(b"fugue_pv=cap", request)
            self.assertIn(b"200 OK", await pending)

            # The main port's streams stay unmarked, even for a preview path.
            main = f"GET /t/{tid}/_fugue_preview/enter HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode()
            pending = asyncio.ensure_future(_http_request("127.0.0.1", port, main))
            open_payload, _ = await self._serve_one_stream(tr, tw, answer)
            self.assertEqual(open_payload, b"")
            await pending

            # Nothing to route by: refused at the relay.
            lost = await _http_request("127.0.0.1", pv_port, f"GET /src/main.js HTTP/1.1\r\nHost: 127.0.0.1:{pv_port}\r\n\r\n".encode())
            self.assertIn(b"404 Not Found", lost)
            unknown = await _http_request("127.0.0.1", pv_port, b"GET /x HTTP/1.1\r\nCookie: fugue_pv_tunnel=nobody-here-1234\r\n\r\n")
            self.assertIn(b"502 Bad Gateway", unknown)
            # The control paths are not on the preview port.
            health = await _http_request("127.0.0.1", pv_port, b"GET /healthz HTTP/1.1\r\n\r\n")
            self.assertIn(b"404 Not Found", health)
            tw.close()
        finally:
            await relay.stop()

    async def test_old_tunnels_and_relays_without_a_preview_port_get_no_preview_streams(self):
        relay = fugue_relay.FugueRelayServer(host="127.0.0.1", port=0, allow_unauthenticated=True, preview_port=0)
        port = await relay.start()
        try:
            pv_port = relay.bound_preview_port
            tid = "win-oldclient01"
            tr, tw, reply = await self._register_tunnel(port, tid, preview=False)
            self.assertNotIn("preview", reply, "an old client is not told of a preview port")
            for raw in (
                f"GET /t/{tid}/_fugue_preview/enter?ticket=abc HTTP/1.1\r\n\r\n".encode(),
                f"GET / HTTP/1.1\r\nCookie: fugue_pv_tunnel={tid}\r\n\r\n".encode(),
            ):
                resp = await _http_request("127.0.0.1", pv_port, raw)
                self.assertIn(b"502 Bad Gateway", resp)
            with self.assertRaises(asyncio.TimeoutError):
                await _ws_client_recv(tr, timeout=0.5)
            tw.close()
        finally:
            await relay.stop()

        # A relay without a preview port tells no tunnel of one.
        self.assertIsNone(self.relay.preview_descriptor())
        tr, tw, reply = await self._register_tunnel(self.port, "mac-askspreview1", preview=True)
        self.assertEqual(reply["type"], "registered")
        self.assertNotIn("preview", reply)
        tw.close()

    def test_preview_routing_reads_the_path_then_the_cookie(self):
        self.assertEqual(fugue_relay._preview_tunnel("/t/abcdefgh12/_fugue_preview/f/x/a.css", {}), "abcdefgh12")
        self.assertEqual(fugue_relay._preview_tunnel("/t/abcdefgh12/other", {"cookie": "fugue_pv_tunnel=zyxwvuts98"}), "zyxwvuts98")
        self.assertIsNone(fugue_relay._preview_tunnel("/x", {"cookie": "fugue_pv_tunnel=bad"}))

    def test_fugue_relay_remains_python37_compatible(self):
        relay_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fugue_relay.py")
        with open(relay_path, "r", encoding="utf-8") as fh:
            source = fh.read()
        # Ensures no Python 3.8+ syntax (walrus operator, positional-only params, match/case, etc.)
        tree = ast.parse(source, filename=relay_path, feature_version=(3, 7))
        self.assertIsNotNone(tree)


if __name__ == "__main__":
    unittest.main()
