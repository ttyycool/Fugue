"""Owned raw PTY fixture for floating material surfaces and three color stripes."""
import os, select, sys, time, tty
from pathlib import Path
control = Path(sys.argv[1]).resolve()
assert control.parent.name.startswith(('fugue-dbg-', 'reference-theme-ref-')) and control.parent.stat().st_uid == os.getuid()
tty.setraw(0)
last = None

def paint():
    os.write(1, b'\x1b[?25l\x1b[2J\x1b[HFUGUE_FLOAT_MATERIAL_READY\x1b]4;42;#f7f4fb\x07')
    for row, style in [(2,b'\x1b[48;2;80;20;120m'), (4,b'\x1b[7m'), (6,b'\x1b[48;5;42m')]:
        os.write(1, f'\x1b[{row};1H'.encode()+style+b' '*20+b'\x1b[0m')
    os.write(1,b'\x1b[8;1H')

paint()
Path(str(control)+'.ready').write_text('ready')
end = time.monotonic()+120
while time.monotonic()<end:
    phase = control.read_text() if control.exists() else None
    if phase is not None and phase != last:
        os.write(1,b'\x1b]111\x07')
        paint()
        Path(str(control)+'.ack').write_text(phase)
        last=phase
    if select.select([0],[],[],.1)[0]: os.read(0,4096)
