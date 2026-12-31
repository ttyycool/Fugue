"""Validate retiring native material lifetime in one explicitly leased foreground app."""
import argparse,hashlib,importlib.util,json,os,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT);spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
parser=argparse.ArgumentParser();parser.add_argument('appearance',choices=['light','dark']);parser.add_argument('--no-build',action='store_true');parser.add_argument('--placement',choices=['centered','main'],default='centered');parser.add_argument('--cursor',choices=['unchanged','inside'],default='unchanged');args=parser.parse_args()
d.require_interactive_desktop(not args.no_build,optimized=True);s,p=d.launch(build=False,optimized=True);owned=set();e={'session':str(s),'pid':p.pid,'appearance':args.appearance,'cursorScope':args.cursor,'windowPlacement':args.placement,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'cases':[],'passed':False,'startedAt':time.time()}
def raw(op,**kw):return d.exchange(s,{'op':op,**kw})
def state():return raw('state')['windows'][0]
def ready():
 w=state();assert d.foreground_ready(w),'Owned lifecycle foreground lost';return w
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],capture_output=True,check=True);wid=state()['id'];d.wait_for_foreground(s,wid);ready();owned=d.descendants(p.pid)
 if args.placement=='main':
  helper=ROOT/'.cache/debug/material-matrix-ui';source=ROOT/'apps/macos/Tests/DebugChannel/MaterialMatrixNativeUI.swift'
  if not helper.exists()or source.stat().st_mtime>helper.stat().st_mtime:subprocess.run(['swiftc',str(source),'-o',str(helper)],check=True)
  ready();subprocess.run([str(helper),str(p.pid),str(wid),str(s/'position.json'),'place-main'],capture_output=True,check=True);time.sleep(.2)
 raw('appearance',window=wid,value=args.appearance);raw('interface',window=wid,interface={'format':'fugue-interface-appearance-v1','style':'glass','tintWithTheme':True,'paneGlass':True});raw('split',window=wid,axis='columns');time.sleep(.3);raw('float',window=wid);time.sleep(.85);anchor=next(v['id']for v in state()['panes']if v['floating'])
 if args.cursor=='inside':
  helper=ROOT/'.cache/debug/material-matrix-ui';source=ROOT/'apps/macos/Tests/DebugChannel/MaterialMatrixNativeUI.swift'
  if not helper.exists()or source.stat().st_mtime>helper.stat().st_mtime:subprocess.run(['swiftc',str(source),'-o',str(helper)],check=True)
  ready();subprocess.run([str(helper),str(p.pid),str(wid),str(s/'cursor.json'),'park-cursor'],capture_output=True,check=True);time.sleep(.2)
 for label,style,glass in [('comfortableGlass','comfortable',True),('comfortablePlain','comfortable',False),('compactGlass','compact',True),('compactPlain','compact',False)]:
  ready();raw('interface',window=wid,interface={'format':'fugue-interface-appearance-v1','style':'glass','tintWithTheme':True,'paneGlass':glass});raw('paneStyle',window=wid,value=style);time.sleep(.4)
  for side in ['upper','lower']:
   ready();raw('split',window=wid,axis='rows',pane=anchor);time.sleep(.8);w=ready();owned.update(d.descendants(p.pid));floats=sorted([v for v in w['panes']if v['floating']],key=lambda v:v['actual']['y']);closing=floats[0 if side=='upper'else 1]['id'];survivor=floats[1 if side=='upper'else 0];identity=survivor['viewIdentity'];anchor=survivor['id']
   m=raw('sample',window=wid,action='closePane',pane=closing,duration=.85,interval=.016);e['cases'].append({'name':label+'-'+side,'closing':closing,'survivor':anchor,'survivorIdentity':identity,'sample':m});assert m['foregroundEligible'],'Foreground eligibility lost during close';owned.update(d.descendants(p.pid))
 e['scenarioPassed']=True
except Exception as ex:
 import traceback
 e.update(error=str(ex),traceback=traceback.format_exc())
 if isinstance(ex,subprocess.CalledProcessError):e['nativeHelperOutput']={'stdout':ex.stdout.decode()if isinstance(ex.stdout,bytes)else ex.stdout,'stderr':ex.stderr.decode()if isinstance(ex.stderr,bytes)else ex.stderr}
 try:e['failureState']=state()
 except Exception:pass
finally:
 if (s/'cursor.json').exists():subprocess.run(['.cache/debug/material-matrix-ui',str(p.pid),str(wid),str(s/'cursor.json'),'restore-cursor'],capture_output=True)
 owned.update(d.descendants(p.pid))
 try:raw('quit');p.wait(timeout=6)
 except Exception:
  if p.poll()is None:p.terminate();p.wait(timeout=3)
 end=time.monotonic()+3
 while owned&d.live_pids()and time.monotonic()<end:time.sleep(.05)
 e.update(exitCode=p.returncode,socketRemoved=not(s/'control.sock').exists(),remainingChildren=sorted(owned&d.live_pids()),finishedAt=time.time());e['capturePassed']=bool(e.get('scenarioPassed'))and e['exitCode']==0 and e['socketRemoved']and not e['remainingChildren']
 if e['capturePassed']:
  try:
   from check_floating_material_lifecycle import check
   e['comparison']=check(e);e['passed']=e['comparison']['passed']
  except Exception as ex:e['comparisonError']=str(ex)
 suffix=('-main'if args.placement=='main'else'')+('-cursor-inside'if args.cursor=='inside'else'')
 (s/'floating-lifecycle.json').write_text(json.dumps(e,indent=2)+'\n');Path('.cache/floating-material-lifecycle-'+args.appearance+suffix+'-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:Path('.cache/floating-material-lifecycle-'+args.appearance+suffix+'.json').write_text(json.dumps(e,indent=2)+'\n')
 print({k:v for k,v in e.items()if k not in ['cases','comparison','traceback','failureState']})
 if e.get('comparison'):print([(c['name'],c['passed'])for c in e['comparison']['cases']])
assert e['passed']
