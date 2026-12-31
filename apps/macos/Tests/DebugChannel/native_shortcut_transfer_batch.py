"""One lease: confirmed transfer, independent row reset, retained alias and global restore."""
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
 settings();ui('shortcut-conflict-confirm')
 w=wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Confirmed transfer returned to terminal')
 overrides={r['action']:r for r in w['shortcuts']['overrides']}
 assert overrides['newTab']['sequence'][0]['key']=='d'
 assert 'splitColumns'in overrides,'Transfer did not persist the original action removal'
 assert not any(stroke['key']=='d'for binding in [overrides['splitColumns']['sequence']]+overrides['splitColumns'].get('alternates',[])for stroke in binding)
 active();raw('key',window=wid,keyCode=2,text='d',modifiers=['command']);w=wait(lambda w:len(w['tabs'])==before+1,'Transferred key created a real tab')
 settings();ui('shortcut-row-reset')
 w=wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Recipient reset returned to terminal')
 assert [r['action']for r in w['shortcuts']['overrides']]==['splitColumns'],'Recipient reset also reset the original action'
 beforePanes=len(w['panes'])
 active();raw('key',window=wid,keyCode=2,text='d',modifiers=['command']);time.sleep(.15);active();w=state()
 assert len(w['tabs'])==before+1 and len(w['panes'])==beforePanes,'Recipient reset unexpectedly restored the taken key'
 active();raw('key',window=wid,keyCode=17,text='t',modifiers=['command']);w=wait(lambda w:len(w['tabs'])==before+2,'Recipient reset restored Cmd+T')
 active();raw('key',window=wid,keyCode=124,text='\uf703',modifiers=['command','shift']);w=wait(lambda w:len(w['panes'])==beforePanes+2,'Untaken original alias still splits')
 settings();ui('shortcut-transfer-reset-all')
 w=wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Global reset returned to terminal')
 assert w['shortcuts']['overrides']==[]
 beforePanes=len(w['panes'])
 active();raw('key',window=wid,keyCode=2,text='d',modifiers=['command']);w=wait(lambda w:len(w['panes'])==beforePanes+1,'Global reset restored the taken split key')
 assert len(w['tabs'])==before+2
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
 (s/'shortcut-transfer-report.json').write_text(json.dumps(e,indent=2)+'\n')
 (ROOT/'.cache/shortcut-transfer-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:(ROOT/'.cache/shortcut-transfer-batch.json').write_text(json.dumps(e,indent=2)+'\n')
 print({k:v for k,v in e.items()if k not in ['failureState','traceback','recordingReport']})
assert e['passed'],e.get('error','Combined batch failed')
