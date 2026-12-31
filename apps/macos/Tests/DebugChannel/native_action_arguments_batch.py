"""One owned app: actual warning UI, invalid/valid invocation, native tab and cleanup."""
import hashlib,importlib.util,json,os,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop(False,optimized=True)
assert all(q.stat().st_mtime<=d.APP.stat().st_mtime for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file()),'Stale candidate'
helper=ROOT/'.cache/debug/settings-navigation-ui';source=ROOT/'apps/macos/Tests/DebugChannel/SettingsNavigationNativeUI.swift'
assert helper.stat().st_mtime>=source.stat().st_mtime,'Compile helper before foreground'
s,p=d.launch(build=False,optimized=True,config_text=(ROOT/'docs/examples/action-arguments.lua').read_text());children=set();report={'session':str(s),'pid':p.pid,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'passed':False,'startedAt':time.time()}
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
def active():
 w=state();panel=w.get('settingsWindow',{})
 assert d.foreground_ready(w)or(w.get('active')and panel.get('key')and panel.get('visible')),'Owned foreground lost; do not reacquire'
def key(code,text):active();raw('key',window=wid,keyCode=code,text=text,modifiers=['command'])
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 w=wait(lambda w:w['configuration']['loaded']and not w['configuration']['loading'],'Private schema configuration loaded')
 warnings=w['configuration']['diagnostics'];assert len(warnings)==1 and warnings[0]['severity']=='warning'and warnings[0]['key']=='cmd+y'and warnings[0]['action']=='work_tab',warnings
 before=len(w['tabs']);key(43,',');wait(lambda w:w['settingsWindow'].get('key'),'Settings ready')
 output=s/'action-argument-native.json';r=subprocess.run([str(helper),str(p.pid),str(output),'action-arguments'],capture_output=True,text=True,timeout=25)
 report['native']={**json.loads(output.read_text()),'helperExit':r.returncode,'stdout':r.stdout,'stderr':r.stderr};assert r.returncode==0 and report['native']['passed'],report['native']
 wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Settings returned to terminal')
 key(16,'y');wait(lambda w:len(w['tabs'])==before+1,'Warning-only bad arguments still invoke the local Lua action')
 key(32,'u');wait(lambda w:len(w['tabs'])==before+2,'Valid arguments invoke the same action')
 key(17,'t');w=wait(lambda w:len(w['tabs'])==before+3,'Native tab/PTY path remains live with static schema runtime')
 assert not w['configuration']['error']and len(w['panes'])>=1
 report.update(runtimePassed=True,scenarioPassed=True)
except Exception as error:
 import traceback
 report.update(error=str(error),traceback=traceback.format_exc())
 try:report['failureState']=raw('state')
 except Exception:pass
finally:
 children.update(d.descendants(p.pid))
 try:raw('quit');p.wait(timeout=6)
 except Exception as error:
  report['cleanupError']=str(error)
  if p.poll()is None:p.terminate();p.wait(timeout=3)
 end=time.monotonic()+3
 while children&d.live_pids()and time.monotonic()<end:time.sleep(.05)
 report.update(exitCode=p.returncode,socketRemoved=not(s/'control.sock').exists(),remainingChildren=sorted(children&d.live_pids()),finishedAt=time.time())
 report['passed']=bool(report.get('scenarioPassed'))and p.returncode==0 and report['socketRemoved']and not report['remainingChildren']
 (s/'action-arguments-report.json').write_text(json.dumps(report,indent=2)+'\n');(ROOT/'.cache/action-arguments-current-attempt.json').write_text(json.dumps(report,indent=2)+'\n')
 if report['passed']:(ROOT/'.cache/action-arguments-batch.json').write_text(json.dumps(report,indent=2)+'\n')
 print({k:v for k,v in report.items()if k not in ['failureState','traceback','native']})
assert report['passed'],report.get('error','Action argument batch failed')
