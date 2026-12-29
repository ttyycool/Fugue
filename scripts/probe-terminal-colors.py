#!/usr/bin/env python3
"""Read terminal OSC color replies in an owned interactive test terminal."""

import argparse
import json
import os
from pathlib import Path
import re
import select
import signal
import sys
import termios
import time
import tty


REPLY = re.compile(
    rb"(?:\x1b\]|\x9d)(4;\d{1,3}|10|11|12);rgb:"
    rb"([0-9a-fA-F]{1,4})/([0-9a-fA-F]{1,4})/([0-9a-fA-F]{1,4})"
    rb"(?:\x07|\x1b\\|\x9c)"
)


def color(components):
    values = []
    for component in components:
        maximum = 16 ** len(component) - 1
        values.append((int(component, 16) * 255 + maximum // 2) // maximum)
    return "#" + "".join(f"{value:02x}" for value in values)


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.output.exists():
        parser.error("output already exists; choose a new owned capture path")
    fd = sys.stdin.fileno()
    if not os.isatty(fd) or not sys.stdout.isatty():
        parser.error("run this only in an owned interactive test terminal")
    original = termios.tcgetattr(fd)
    signal.signal(signal.SIGTERM, interrupted)
    palette = {}
    defaults = {}
    buffer = bytearray()
    try:
        tty.setraw(fd)
        queries = "".join(f"\033]4;{index};?\007" for index in range(256))
        queries += "".join(f"\033]{index};?\007" for index in (10, 11, 12))
        sys.stdout.buffer.write(queries.encode("ascii"))
        sys.stdout.buffer.flush()
        deadline = time.monotonic() + 8
        while len(palette) < 256 or len(defaults) < 3:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([fd], [], [], remaining)[0]:
                break
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buffer.extend(chunk)
            if len(buffer) > 1024 * 1024:
                raise RuntimeError("unexpectedly large terminal response")
            consumed = 0
            for reply in REPLY.finditer(buffer):
                key = reply[1].decode("ascii")
                value = color(reply.groups()[1:])
                if key.startswith("4;"):
                    index = int(key[2:])
                    if 0 <= index < 256:
                        palette[index] = value
                else:
                    defaults[key] = value
                consumed = reply.end()
            if consumed:
                del buffer[:consumed]
    finally:
        termios.tcsetattr(fd, termios.TCSANOW, original)
    if len(palette) != 256:
        raise RuntimeError(f"incomplete palette response: {len(palette)}/256")
    sample = {
        "format": "fugue-terminal-color-probe-v1",
        "palette": [palette[index] for index in range(256)],
        "foreground": defaults.get("10"),
        "background": defaults.get("11"),
        "cursor": defaults.get("12"),
    }
    with args.output.open("x", encoding="utf-8") as output:
        json.dump(sample, output, indent=2)
        output.write("\n")
    print("\nFUGUE_COLOR_PROBE_COMPLETE 256", flush=True)


if __name__ == "__main__":
    main()
