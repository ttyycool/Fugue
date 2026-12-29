"""Owned raw PTY target. Validates actual inherited CLI context, then echoes bytes."""
import json,os,subprocess,sys,time,tty,select
from pathlib import Path
tty.setraw(0)
context=json.loads(subprocess.check_output([os.environ['FUGUE_CLI'],'whoami','--json'],text=True,timeout=5))
assert context['block_id']=='block:'+os.environ['FUGUE_PANE']
assert context['session_id']==os.environ['FUGUE_SESSION']
Path(sys.argv[1]).write_text(json.dumps({'context':context,'socket':os.environ['FUGUE_SOCKET'],'cli':os.environ['FUGUE_CLI'],'argument':sys.argv[2]},indent=2)+'\n')
os.write(1,b'\x1b[?1hCONTEXT_OK\r\n')
received=bytearray();end=time.monotonic()+90
while time.monotonic()<end:
 if select.select([0],[],[],.1)[0]:
  chunk=os.read(0,4096)
  if not chunk:break
  received.extend(chunk)
  os.write(1,b'RXHEX='+received.hex().encode()+b'\r\n')
