"""One lease: actual shortcut recording/routing plus the pending public sidebar scroll."""
import hashlib,importlib.util,json,os,plistlib,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop(False,optimized=True)
assert not[str(q)for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file()and q.stat().st_mtime>d.APP.stat().st_mtime],'Stale Debug app'
for binary,source in [('settings-navigation-ui','SettingsNavigationNativeUI.swift'),('gesture-ui','GestureNativeUI.swift'),('material-matrix-ui','MaterialMatrixNativeUI.swift')]:
 path=ROOT/'.cache/debug'/binary;src=ROOT/'apps/macos/Tests/DebugChannel'/source
 if not path.exists()or path.stat().st_mtime<src.stat().st_mtime:subprocess.run(['swiftc',str(src),'-o',str(path)],check=True)
s,p=d.launch(build=False,optimized=True);children=set();e=dict(session=str(s),pid=p.pid,binarySHA256=hashlib.sha256(d.APP.read_bytes()).hexdigest(),passed=False,startedAt=time.time(),cases=[])
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def active():assert d.foreground_ready(state()),'Owned foreground lost; do not reacquire'
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 active();subprocess.run(['.cache/debug/material-matrix-ui',str(p.pid),str(wid),str(s/'position.json'),'place-main'],check=True,capture_output=True)
 active();raw('animation',window=wid,value='off');before=len(state()['tabs']);identities={v['id']:v['viewIdentity']for v in state()['panes']}
 active();raw('key',window=wid,keyCode=43,text=',',modifiers=['command']);wait(lambda w:w['settingsWindow'].get('key'),'Settings ready')
 result=subprocess.run(['.cache/debug/settings-navigation-ui',str(p.pid),str(s/'recording-ui.json'),'shortcuts'],capture_output=True,text=True,timeout=35)
 e['recordingReport']=json.loads((s/'recording-ui.json').read_text());assert result.returncode==0 and e['recordingReport']['passed'],e['recordingReport']
 w=wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Recorder returned to terminal')
 assert len(w['tabs'])==before,'Recording invoked an application shortcut'
 assert all(next(v for v in w['panes']if v['id']==id)['viewIdentity']==identity for id,identity in identities.items())
 originalChildren=d.descendants(p.pid)
 assert any(r['action']=='newTab'and r['sequence'][0]['key']=='y'for r in w['shortcuts']['overrides'])
 active();raw('key',window=wid,keyCode=16,text='y',modifiers=['command']);w=wait(lambda w:len(w['tabs'])==before+1,'Recorded shortcut created a real tab')
 active();raw('key',window=wid,keyCode=17,text='t',modifiers=['command']);time.sleep(.12);active();w=state();assert len(w['tabs'])==before+1,'Old default still created a tab'
 assert all(next(v for v in w['panes']if v['id']==id)['acceptsInput']for id in identities)
 assert originalChildren <= d.live_pids()
 e['shortcutsScenarioPassed']=True;e['savedPreferences']=w['shortcuts']
 scope=raw('hello')['preferencesScope'];assert scope.rsplit('/',1)[-1].startswith('fugue-debug-')
 end=time.monotonic()+4;persisted=None
 while persisted is None and time.monotonic()<end:
  saved=subprocess.run(['defaults','export',scope,'-'],capture_output=True);values=plistlib.loads(saved.stdout)if saved.returncode==0 else{}
  if isinstance(values.get('shortcuts'),bytes):persisted=json.loads(values['shortcuts'])
  else:time.sleep(.05)
 assert persisted==w['shortcuts'];(s/'shortcuts.json').write_text(json.dumps(persisted,indent=2)+'\n');e['persistedShortcutsPassed']=True
 paneID=next(v['id']for v in w['panes']if v['focused'])
 for style,hide,reveal in [('left',-30,30),('right',30,-30)]:
  active();raw('tabStyle',window=wid,value=style);wait(lambda w:w['tabStyle']==style and w['sidebarVisible'],'Sidebar ready')
  for label,delta,visible in [('hide',hide,False),('reveal',reveal,True)]:
   active();w=state();pane=next(v for v in w['panes']if v['id']==paneID);r=pane['actual']
   geometry=json.loads(subprocess.check_output(['.cache/debug/gesture-ui','--geometry',str(p.pid),str(wid)],text=True))
   x=geometry['X']+r['x']+r['width']*.4;y=geometry['Y']+r['y']+r['height']*.4
   beforeReceipt=pane.get('scrollReceipts',0);beforeWidth=r['width']
   report=s/(style+'-'+label+'.json')
   result=subprocess.run(['.cache/debug/gesture-ui',str(p.pid),str(wid),str(x),str(y),'sidebar',str(delta),str(report)],capture_output=True,text=True,timeout=8)
   assert result.returncode==0,result.stdout+result.stderr
   e['cases'].append(dict(style=style,label=label,packets=str(report)))
   w=wait(lambda w:w['sidebarVisible']==visible,'System sidebar '+label)
   after=next(v for v in w['panes']if v['id']==paneID);assert after.get('scrollReceipts',0)>beforeReceipt
   e['cases'][-1]['scrollReceipt']=after.get('lastScrollReceipt')
 e['sidebarScenarioPassed']=True;e['scenarioPassed']=True
except Exception as error:
 import traceback
 e.update(error=str(error),traceback=traceback.format_exc())
 try:e['failureState']=raw('state')
 except Exception:pass
finally:
 children.update(d.descendants(p.pid))
 try:raw('quit');p.wait(timeout=6)
 except Exception as error:
  e['cleanupError']=str(error)
  if p.poll()is None:p.terminate();p.wait(timeout=3)
 end=time.monotonic()+3
 while children&d.live_pids()and time.monotonic()<end:time.sleep(.05)
 e.update(exitCode=p.returncode,socketRemoved=not(s/'control.sock').exists(),remainingChildren=sorted(children&d.live_pids()),finishedAt=time.time())
 e['passed']=bool(e.get('scenarioPassed'))and p.returncode==0 and e['socketRemoved']and not e['remainingChildren']
 (s/'shortcuts-sidebar-report.json').write_text(json.dumps(e,indent=2)+'\n')
 (ROOT/'.cache/shortcuts-sidebar-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:(ROOT/'.cache/shortcuts-sidebar-batch.json').write_text(json.dumps(e,indent=2)+'\n')
 print({k:v for k,v in e.items()if k not in ['failureState','traceback','recordingReport']})
assert e['passed'],e.get('error','Combined batch failed')
