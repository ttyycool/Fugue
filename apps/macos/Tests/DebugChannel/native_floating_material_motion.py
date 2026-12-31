import argparse,hashlib,importlib.util,json,os,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT);spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
parser=argparse.ArgumentParser();parser.add_argument('appearance',choices=['light','dark']);parser.add_argument('--no-build',action='store_true');parser.add_argument('--placement',choices=['centered','main'],default='centered');parser.add_argument('--cursor',choices=['unchanged','inside','outside'],default='unchanged');args=parser.parse_args()
d.require_interactive_desktop(not args.no_build,optimized=True)
inputs=[p for p in (ROOT/'apps/macos/Sources').rglob('*')if p.is_file()]+[ROOT/'apps/macos/Package.swift',ROOT/'scripts/build.sh']
stale=[str(p.relative_to(ROOT))for p in inputs if p.stat().st_mtime>d.APP.stat().st_mtime]
assert not stale,'Stale optimized Debug build: '+str(stale)
recorderSource=ROOT/'scripts/record-fugue-window.swift';recorderTool=ROOT/'.cache/debug/record-fugue-window'
if not recorderTool.exists()or recorderSource.stat().st_mtime>recorderTool.stat().st_mtime:
 subprocess.run(['swiftc',str(recorderSource),'-o',str(recorderTool)],check=True)
s,p=d.launch(build=False,optimized=True);owned=set();recorder=None;log=None;e={'session':str(s),'pid':p.pid,'appearance':args.appearance,'cursorScope':args.cursor,'windowPlacement':args.placement,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'scenes':[],'passed':False,'startedAt':time.time()}
def raw(op,**kw):return d.exchange(s,{'op':op,**kw})
def state():return raw('state')['windows'][0]
def ready():
 w=state();assert d.foreground_ready(w),'Owned foreground lost';return w
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid);ready();owned=d.descendants(p.pid)
 if args.placement=='main':
  helper=ROOT/'.cache/debug/material-matrix-ui';source=ROOT/'apps/macos/Tests/DebugChannel/MaterialMatrixNativeUI.swift'
  if not helper.exists()or source.stat().st_mtime>helper.stat().st_mtime:subprocess.run(['swiftc',str(source),'-o',str(helper)],check=True)
  ready();subprocess.run([str(helper),str(p.pid),str(wid),str(s/'position.json'),'place-main'],capture_output=True,check=True);time.sleep(.2)
 raw('appearance',window=wid,value=args.appearance);raw('interface',window=wid,interface={'format':'fugue-interface-appearance-v1','style':'glass','tintWithTheme':True,'paneGlass':True});raw('split',window=wid,axis='columns');time.sleep(.4);ready();raw('float',window=wid);time.sleep(.85);anchor=next(v['id']for v in state()['panes']if v['floating']);raw('focus',window=wid,pane=anchor)
 ready();raw('text',window=wid,text="printf '\\033]11;#31415e\\007\\033[2J\\033[HFLOAT_MOTION_READY\\n'\n")
 d.wait_for(s,lambda r:next(v for v in r['windows'][0]['panes']if v['id']==anchor).get('viewport','').startswith('FLOAT_MOTION_READY'),'Owned blue PTY cue')
 if args.cursor != 'unchanged':
  source=ROOT/'apps/macos/Tests/DebugChannel/MaterialMatrixNativeUI.swift';helper=ROOT/'.cache/debug/material-matrix-ui'
  if not helper.exists()or source.stat().st_mtime>helper.stat().st_mtime:subprocess.run(['swiftc',str(source),'-o',str(helper)],check=True)
  ready();subprocess.run([str(helper),str(p.pid),str(wid),str(s/'cursor.json'),'park-cursor'if args.cursor=='inside'else'park-cursor-outside'],check=True,capture_output=True);time.sleep(.2)
 log=open(s/'recorder.log','w');recorder=subprocess.Popen(['.cache/debug/record-fugue-window',str(s)],stdout=log,stderr=subprocess.STDOUT);deadline=time.monotonic()+15
 while not(s/'motion-ready.json').exists():
  ready();assert recorder.poll()is None,(s/'recorder.log').read_text();assert time.monotonic()<deadline;time.sleep(.03)
 e['recording']=json.loads((s/'motion-ready.json').read_text())
 for name,style,glass in [('comfortableGlass','comfortable',True),('comfortablePlain','comfortable',False),('compactGlass','compact',True),('compactPlain','compact',False)]:
  ready();raw('interface',window=wid,interface={'format':'fugue-interface-appearance-v1','style':'glass','tintWithTheme':True,'paneGlass':glass});raw('paneStyle',window=wid,value=style);time.sleep(.5);scene={'name':name,'anchor':anchor,'actions':[]};e['scenes'].append(scene)
  for label,op,kw in [('split','split',{'axis':'rows','pane':anchor}),('zoom','zoom',{'pane':anchor}),('restore','zoom',{'pane':anchor}),('close','closePane',{})]:
   ready()
   if label=='close':kw['pane']=next(v['id']for v in state()['panes']if v['floating']and v['id']!=anchor)
   sample=raw('sample',window=wid,action=op,duration=.85,interval=.016,**kw);scene['actions'].append({'name':label,'sample':sample});owned.update(d.descendants(p.pid));assert sample['foregroundEligible'],'Foreground eligibility lost during '+label
 e['scenarioPassed']=True
except Exception as ex:
 import traceback
 e.update(error=str(ex),traceback=traceback.format_exc())
 try:e['failureState']=state()
 except Exception:pass
finally:
 if recorder:
  (s/'motion-stop').touch()
  try:recorder.wait(timeout=8)
  except subprocess.TimeoutExpired:recorder.terminate();recorder.wait(timeout=3)
  e['recorderExit']=recorder.returncode
  if 'recording'in e:
   report=Path(e['recording']['directory'])/'report.json'
   if report.exists():e['recordingReport']=json.loads(report.read_text())
 if log:log.close()
 if (s/'cursor.json').exists():subprocess.run(['.cache/debug/material-matrix-ui',str(p.pid),str(wid),str(s/'cursor.json'),'restore-cursor'],capture_output=True)
 owned.update(d.descendants(p.pid))
 try:raw('quit');p.wait(timeout=6)
 except Exception:
  if p.poll()is None:p.terminate();p.wait(timeout=3)
 end=time.monotonic()+3
 while owned&d.live_pids()and time.monotonic()<end:time.sleep(.05)
 e.update(exitCode=p.returncode,socketRemoved=not(s/'control.sock').exists(),remainingChildren=sorted(owned&d.live_pids()),finishedAt=time.time());e['capturePassed']=bool(e.get('scenarioPassed'))and e.get('recorderExit')==0 and e.get('recordingReport',{}).get('foregroundQualified')is True and e['exitCode']==0 and e['socketRemoved']and not e['remainingChildren']
 if args.cursor != 'unchanged':
  observation=e.get('recordingReport',{}).get('pointerObservation',{});parked=json.loads((s/'cursor.json').read_text())if(s/'cursor.json').exists()else{}
  distance=((observation.get('initialX',float('inf'))-parked.get('targetX',0))**2+(observation.get('initialY',float('inf'))-parked.get('targetY',0))**2)**.5
  e['pointerQualified']=observation.get('available')is True and distance<2 and observation.get('maxDisplacement',float('inf'))<2 and observation.get('buttonObserved')is False
  e['capturePassed'] &= e['pointerQualified']
 if e['capturePassed']:
  try:
   from floating_material_sync_analysis import analyze
   e['comparison']=analyze(e);e['geometryPassed']=e['comparison']['geometryPassed'];e['opticalBoundaryPassed']=e['comparison']['opticalDiagnosticWithinBudget'];e['passed']=e['comparison']['passed']
  except Exception as ex:e['comparisonError']=str(ex)
 suffix=('-main'if args.placement=='main'else'')+('-cursor-'+args.cursor if args.cursor != 'unchanged'else'')
 (s/'floating-motion.json').write_text(json.dumps(e,indent=2)+'\n');Path('.cache/floating-material-motion-'+args.appearance+suffix+'-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:Path('.cache/floating-material-motion-'+args.appearance+suffix+'.json').write_text(json.dumps(e,indent=2)+'\n')
 print({k:v for k,v in e.items()if k not in ['scenes','recordingReport','comparison','failureState','traceback']})
 if e.get('comparison'):print({'maxGeometryDelta':e['comparison']['maxGeometryDelta'],'opticalDiagnosticWithinBudget':e['comparison'].get('opticalDiagnosticWithinBudget')})
assert e['passed']
