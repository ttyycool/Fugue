#!/usr/bin/env python3
"""The Web Shell's activity sounds: the app's seven (shared/resources/ActivitySounds/*.caf, AAC at
32 kHz) in one asset a browser can play, shared/resources/WebTerminalAssets/fugue-sounds.bin.gz.

The AAC inside each CAF is copied, not encoded again, into an MP4 (m4a) file with ffmpeg, so the
browser plays the app's bytes. The asset is `FGSN`, a 4-byte little-endian header length, a JSON
header `{name: [offset, length]}` (offsets from the end of the header), then the m4a files. The
page fetches it with its SRI and decodes each file with Web Audio (fugue-palette.js). gzip -n
leaves out names and times, so the same sources give the same bytes.

  python3 scripts/web-sounds.py           # rebuild the asset (needs ffmpeg)
  python3 scripts/web-sounds.py --list    # print what the asset holds
"""
import gzip, io, json, struct, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / 'shared/resources/ActivitySounds'
ASSET = ROOT / 'shared/resources/WebTerminalAssets/fugue-sounds.bin.gz'
# ProgramActivitySound, in the app's order.
NAMES = ['attention', 'warning', 'error', 'success', 'ready', 'loading', 'tap']


def remux(caf, out):
    subprocess.run(['ffmpeg', '-loglevel', 'error', '-y', '-i', str(caf), '-c:a', 'copy', '-map_metadata', '-1',
                    '-fflags', '+bitexact', '-flags:a', '+bitexact', '-movflags', '+faststart', str(out)], check=True)
    return out.read_bytes()


def build():
    header, data = {}, b''
    with tempfile.TemporaryDirectory() as tmp:
        for name in NAMES:
            blob = remux(SOURCES / f'{name}.caf', Path(tmp) / f'{name}.m4a')
            header[name] = [len(data), len(blob)]
            data += blob
    head = json.dumps(header, separators=(',', ':')).encode()
    plain = b'FGSN' + struct.pack('<I', len(head)) + head + data
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode='wb', compresslevel=9, mtime=0, filename='') as gz:
        gz.write(plain)
    ASSET.write_bytes(buf.getvalue())
    print(f'Wrote {ASSET.name} ({ASSET.stat().st_size} bytes; {len(plain)} uncompressed) with {len(NAMES)} sounds')


def listing():
    plain = gzip.decompress(ASSET.read_bytes())
    assert plain[:4] == b'FGSN'
    (n,) = struct.unpack('<I', plain[4:8])
    for name, (off, length) in json.loads(plain[8:8 + n]).items():
        print(f'{name:10} {length:6} bytes at {off}')


if __name__ == '__main__':
    listing() if '--list' in sys.argv else build()
