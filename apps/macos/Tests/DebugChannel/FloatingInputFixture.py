"""Raw byte receiver owned by one private Fugue debug session; no input echo."""
import os
from pathlib import Path
import select
import sys
import time
import tty

output = Path(sys.argv[1]).resolve()
assert output.parent.name.startswith('fugue-dbg-')
assert output.parent.stat().st_uid == os.getuid()
assert output.parent.stat().st_mode & 0o077 == 0
descriptor = os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
tty.setraw(0)
os.write(1, b'\x1b[?25l\x1b[2J\x1b[HFUGUE_FLOAT_INPUT_READY\n')
deadline = time.monotonic() + 90
try:
    while time.monotonic() < deadline:
        if select.select([0], [], [], .1)[0]:
            data = os.read(0, 4096)
            if not data:
                break
            os.write(descriptor, data)
finally:
    os.close(descriptor)
