#!/usr/bin/env python3
"""Fills the Chinese table of the Web Shell's palette (clients/fugue-web/palette.js, between
/*ZH-BEGIN*/ and /*ZH-END*/) from the app's own table, Localization/zh-Hans.lproj/Localizable.strings.

Every single-quoted string literal in palette.js that the app's table translates gets its entry, so
the palette and the app say the same thing. WebPaletteParityTests checks the table against the app's.

  python3 scripts/web-palette-strings.py            # rewrite the table
  python3 scripts/web-palette-strings.py --check    # exit 1 when it is out of date
"""
import json, re, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PALETTE = ROOT / 'clients/fugue-web/palette.js'
STRINGS = ROOT / 'shared/resources/Localization/zh-Hans.lproj/Localizable.strings'
ENTRY = re.compile(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)";\s*$')


def unescape(text):
    return json.loads('"' + text + '"')


def table():
    out = {}
    for line in STRINGS.read_text(encoding='utf-8').splitlines():
        m = ENTRY.match(line.strip())
        if m: out[unescape(m.group(1))] = unescape(m.group(2))
    return out


def generated(source):
    zh = table()
    body = source.split('/*ZH-BEGIN*/', 1)[0] + source.split('/*ZH-END*/', 1)[1]
    # A literal's escaped apostrophe (`doesn\'t`) is the app's plain one.
    found = sorted({s.replace("\\'", "'") for s in re.findall(r"'((?:[^'\\\n]|\\.)*)'", body)} & zh.keys())
    lines = [json.dumps(k, ensure_ascii=False) + ':' + json.dumps(zh[k], ensure_ascii=False) for k in found]
    block = '/*ZH-BEGIN*/\n' + ',\n'.join(lines) + '\n/*ZH-END*/'
    head, rest = source.split('/*ZH-BEGIN*/', 1)
    return head + block + rest.split('/*ZH-END*/', 1)[1], len(found)


def main():
    source = PALETTE.read_text(encoding='utf-8')
    result, count = generated(source)
    if '--check' in sys.argv:
        if result != source:
            print('palette.js: its Chinese table is out of date; run python3 scripts/web-palette-strings.py', file=sys.stderr)
            sys.exit(1)
        print(f'palette.js: {count} Chinese strings, up to date')
        return
    PALETTE.write_text(result, encoding='utf-8')
    print(f'palette.js: wrote {count} Chinese strings')


if __name__ == '__main__':
    main()
