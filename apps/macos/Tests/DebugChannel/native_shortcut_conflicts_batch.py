"""One owned lease for conflict cancel/confirm and reset cancel/confirm with live dispatch."""
import hashlib,importlib.util,json,os,plistlib,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop(False,optimized=True)
assert not[str(q)for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file()and q.stat().st_mtime>d.APP.stat().st_mtime],'Stale Debug app'
for binary,source in [('settings-navigation-ui','SettingsNavigationNativeUI.swift'),('material-matrix-ui','MaterialMatrixNativeUI.swift')]:
 path=ROOT/'.cache/debug'/binary;src=ROOT/'apps/macos/Tests/DebugChannel'/source
 if not path.exists()or path.stat().st_mtime<src.stat().st_mtime:subprocess.run(['swiftc',str(src),'-o',str(path)],check=True)
s,p=d.launch(build=False,optimized=True);children=set();e=dict(session=str(s),pid=p.pid,binarySHA256=hashlib.sha256(d.APP.read_bytes()).hexdigest(),passed=False,startedAt=time.time(),cases=[])
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def active():
 w=state();panel=w.get('settingsWindow',{})
 assert d.foreground_ready(w)or(w.get('active')is True and panel.get('key')is True and panel.get('visible')is True),'Owned foreground lost; do not reacquire'
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 active();subprocess.run(['.cache/debug/material-matrix-ui',str(p.pid),str(wid),str(s/'position.json'),'place-main'],check=True,capture_output=True)
 active();raw('animation',window=wid,value='off');before=len(state()['tabs']);identities={v['id']:v['viewIdentity']for v in state()['panes']}
 def settings():
  active();raw('key',window=wid,keyCode=43,text=',',modifiers=['command']);wait(lambda w:w['settingsWindow'].get('key'),'Settings ready')
 def ui(mode):
  active();path=s/(mode+'.json')
  result=subprocess.run(['.cache/debug/settings-navigation-ui',str(p.pid),str(path),mode],capture_output=True,text=True,timeout=20)
  report=json.loads(path.read_text());e['cases'].append(report);assert result.returncode==0 and report['passed'],report
 settings();ui('shortcut-conflict-cancel')
 assert state()['shortcuts']['overrides']==[],'Cancelling conflict persisted an override'
 assert len(state()['tabs'])==before,'Conflict recording invoked an application action'
 ui('shortcut-conflict-confirm')
 w=wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Confirmation returned to terminal')
 assert any(r['action']=='newTab'and r['sequence'][0]['key']=='d'for r in w['shortcuts']['overrides'])
 active();raw('key',window=wid,keyCode=2,text='d',modifiers=['command']);w=wait(lambda w:len(w['tabs'])==before+1,'Confirmed conflict created a real tab')
 assert len(w['panes'])==before+1,'Confirmed new-tab binding also split a pane'
 settings();ui('shortcut-reset')
 w=wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Reset returned to terminal')
 assert w['shortcuts']['overrides']==[],'Reset did not clear the shared store'
 active();raw('key',window=wid,keyCode=17,text='t',modifiers=['command']);w=wait(lambda w:len(w['tabs'])==before+2,'Reset restored New Tab')
 beforePanes=len(w['panes'])
 active();raw('key',window=wid,keyCode=2,text='d',modifiers=['command']);w=wait(lambda w:len(w['panes'])==beforePanes+1,'Reset restored the split alias')
 assert len(w['tabs'])==before+2,'Reset left the recorded New Tab binding active'
 e['runtimePassed']=True;e['savedPreferences']=w['shortcuts']
 scope=raw('hello')['preferencesScope'];assert scope.rsplit('/',1)[-1].startswith('fugue-debug-')
 end=time.monotonic()+4;persisted=None
 while persisted is None and time.monotonic()<end:
  saved=subprocess.run(['defaults','export',scope,'-'],capture_output=True);values=plistlib.loads(saved.stdout)if saved.returncode==0 else{}
  if isinstance(values.get('shortcuts'),bytes):persisted=json.loads(values['shortcuts'])
  else:time.sleep(.05)
 assert persisted==w['shortcuts'];(s/'shortcuts.json').write_text(json.dumps(persisted,indent=2)+'\n');e['persistedShortcutsPassed']=True
 e['scenarioPassed']=True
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
 (s/'shortcut-conflicts-report.json').write_text(json.dumps(e,indent=2)+'\n')
 (ROOT/'.cache/shortcut-conflicts-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:(ROOT/'.cache/shortcut-conflicts-batch.json').write_text(json.dumps(e,indent=2)+'\n')
 print({k:v for k,v in e.items()if k not in ['failureState','traceback','recordingReport']})
assert e['passed'],e.get('error','Combined batch failed')
