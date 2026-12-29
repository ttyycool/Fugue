import importlib.util,json,time,subprocess,os,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop('--no-build'not in sys.argv,optimized=True);s,p=d.launch(build=False,optimized=True);children=set();recorder=None;logfile=None;e={'session':str(s),'pid':p.pid,'scenes':[]}
def raw(op,**kw):return d.exchange(s,{'op':op,**kw})
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],capture_output=True,check=True)
 w=raw('state')['windows'][0];wid=w['id'];d.wait_for_foreground(s,wid);original=w['panes'][0]['id'];children=d.descendants(p.pid)
 raw('appearance',window=wid,value='light')
 assert d.foreground_ready(raw('state')['windows'][0])
 raw('text',window=wid,text="printf '\\033]11;#31415e\\007\\033[2J\\033[HTIMELINE_READY\\n'\n")
 d.wait_for(s,lambda r:r['windows'][0]['panes'][0].get('viewport','').startswith('TIMELINE_READY'),'Blue PTY fixture')
 time.sleep(.3)
 logfile=open(s/'recorder.log','w');recorder=subprocess.Popen(['.cache/debug/record-fugue-window',str(s)],stdout=logfile,stderr=subprocess.STDOUT)
 deadline=time.monotonic()+15
 while not(s/'motion-ready.json').exists():
  assert recorder.poll()is None,(s/'recorder.log').read_text()
  assert time.monotonic()<deadline
  time.sleep(.03)
 e['recording']=json.loads((s/'motion-ready.json').read_text())
 for name,style,panes in [('classic','classic',False),('glass-default','glass',False),('glass-panes','glass',True)]:
  assert d.foreground_ready(raw('state')['windows'][0])
  raw('interface',window=wid,interface={'format':'fugue-interface-appearance-v1','style':style,'tintWithTheme':True,'paneGlass':panes});time.sleep(.4)
  scene={'name':name,'actions':[]}
  m=raw('sample',window=wid,action='split',axis='columns',duration=.85,interval=.02)
  added=next(v['id']for v in m['frames'][-1]['state']['panes']if v['id']!=original);scene['actions'].append({'name':'split','sample':m})
  for action,pane in [('zoom',original),('zoom',original),('closePane',added)]:
   assert d.foreground_ready(raw('state')['windows'][0])
   scene['actions'].append({'name':action,'sample':raw('sample',window=wid,action=action,pane=pane,duration=.85,interval=.02)})
  e['scenes'].append(scene)
 e['scenarioPassed']=True
except Exception as error:
 import traceback
 e.update(error=str(error),traceback=traceback.format_exc())
 try:e['failureState']=raw('state');e['failureHello']=raw('hello')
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
 if logfile:logfile.close()
 children.update(d.descendants(p.pid))
 try:
  raw('quit');p.wait(timeout=5)
 except Exception as error:
  e['cleanupError']=str(error)
  if p.poll()is None:p.terminate();p.wait(timeout=3)
 deadline=time.monotonic()+3
 while children&d.live_pids()and time.monotonic()<deadline:time.sleep(.05)
 e.update(exit=p.returncode,children=sorted(children&d.live_pids()),socketRemoved=not(s/'control.sock').exists())
 e['passed']=bool(e.get('scenarioPassed'))and e.get('recorderExit')==0 and e.get('recordingReport',{}).get('foregroundQualified')is True and e['exit']==0 and not e['children']and e['socketRemoved']
 (s/'glass-motion.json').write_text(json.dumps(e,indent=2)+'\n')
 Path('.cache/glass-recorded-timeline-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:Path('.cache/glass-recorded-timeline.json').write_text(json.dumps(e,indent=2)+'\n')
 print({k:e[k]for k in ['session','exit','recorderExit','children','socketRemoved']if k in e})
 if e.get('recordingReport'):print(e['recordingReport']['video'])

if e['passed']:
 from glass_motion_analysis import analyze
 report=analyze(e);Path('.cache/glass-optical-cadence.json').write_text(json.dumps(report,indent=2)+'\n')
 print('Optical cadence within diagnostic budget:',report['opticalMotionWithinBudget'])
 assert report['opticalMotionWithinBudget']
else:raise SystemExit(1)
