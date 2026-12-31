# Owned raw-PTY paint fixture for native_glass_cell_source.py.
import os,sys,time,tty,select
from pathlib import Path
control=Path(sys.argv[1]).resolve();last=None
assert control.parent.name.startswith('fugue-dbg-') and control.parent.stat().st_uid==os.getuid()
tty.setraw(0)

def paint():
 os.write(1,b'\x1b[?25l\x1b[2J\x1b[HFUGUE_CELL_COLOR_SOURCE_READY\x1b]4;42;#f7f4fb\x07')
 for row,label,style in [(3,'DEFAULT',b''),(5,'RGB_SAME',b'\x1b[48;2;247;244;251m'),(7,'PALETTE_SAME',b'\x1b[48;5;42m'),(9,'INVERSE',b'\x1b[7m'),(11,'RGB_OTHER',b'\x1b[48;2;80;20;120m')]:
  os.write(1,f'\x1b[{row};1H{label:<18}'.encode()+style+b' '*100+b'\x1b[0m')
 os.write(1,b'\x1b[14;1H')
paint();Path(str(control)+'.ready').write_text('ready')
end=time.monotonic()+60
while time.monotonic()<end:
 phase=control.read_text()if control.exists()else None
 if phase!=last and phase is not None:
  os.write(1,b'\x1b]11;#f7f4fb\x07'if phase=='oscSame'else b'\x1b]111\x07');paint();Path(str(control)+'.ack').write_text(phase);last=phase
 if select.select([0],[],[],.1)[0]:os.read(0,4096)
