#!/usr/bin/env python3
"""Shrinks fugue-server's program icon glyphs: re-encodes each PNG in
server/crates/fugue-web/assets/program-icons.pack as lossless WebP (about half the size).

The pack comes from the app's own drawing: run
  (cd apps/macos && FUGUE_WRITE_SERVER_WEB_ASSETS=1 swift test --filter WebShellServerAssetsTests)
then this script (needs Pillow). WebShellServerAssetsTests checks the pack's glyph list and sizes,
whatever the encoding; fugue-server serves each glyph inside the tile it draws (web_terminal_icons.rs).
"""
import io, struct, sys
from pathlib import Path
from PIL import Image

PACK = Path(__file__).resolve().parent.parent / 'server/crates/fugue-web/assets/program-icons.pack'


def read(data):
    assert data[:4] == b'FGPI', 'not a program icon pack'
    count, at, entries = struct.unpack('<H', data[4:6])[0], 6, []
    for _ in range(count):
        length = struct.unpack('<H', data[at:at + 2])[0]; at += 2
        name = data[at:at + length].decode(); at += length
        offset, size = struct.unpack('<II', data[at:at + 8]); at += 8
        entries.append((name, data[offset:offset + size]))
    return entries


def write(entries):
    head = b'FGPI' + struct.pack('<H', len(entries))
    offset = len(head) + sum(2 + len(n.encode()) + 8 for n, _ in entries)
    index = body = b''
    for name, blob in entries:
        index += struct.pack('<H', len(name.encode())) + name.encode() + struct.pack('<II', offset, len(blob))
        body += blob; offset += len(blob)
    return head + index + body


def main():
    before = PACK.read_bytes()
    out = []
    for name, blob in read(before):
        if blob[:4] == b'RIFF': out.append((name, blob)); continue
        buffer = io.BytesIO()
        Image.open(io.BytesIO(blob)).convert('RGBA').save(buffer, 'WEBP', lossless=True, quality=100, method=6, exact=False)
        out.append((name, buffer.getvalue()))
    after = write(out)
    PACK.write_bytes(after)
    print(f'{PACK.name}: {len(before)} -> {len(after)} bytes, {len(out)} glyphs')
    return 0


if __name__ == '__main__':
    sys.exit(main())
