"""One native lease for icon count/colors, grouped tabs, sidebar and cleanup."""
import argparse,hashlib,importlib.util,json,os,plistlib,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
parser=argparse.ArgumentParser();parser.add_argument('--no-build',action='store_true');args=parser.parse_args()
d.require_interactive_desktop(not args.no_build,optimized=True)
assert not [str(p)for p in (ROOT/'apps/macos/Sources').rglob('*')if p.is_file()and p.stat().st_mtime>d.APP.stat().st_mtime],'Stale Debug app'
for binary,source in [('settings-navigation-ui','SettingsNavigationNativeUI.swift'),('material-matrix-ui','MaterialMatrixNativeUI.swift')]:
 path=ROOT/'.cache/debug'/binary;src=ROOT/'apps/macos/Tests/DebugChannel'/source
 if not path.exists()or path.stat().st_mtime<src.stat().st_mtime:subprocess.run(['swiftc',str(src),'-o',str(path)],check=True)
s,p=d.launch(build=False,optimized=True);children=set();e=dict(session=str(s),pid=p.pid,binarySHA256=hashlib.sha256(d.APP.read_bytes()).hexdigest(),passed=False,startedAt=time.time())
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
def active():assert d.foreground_ready(state()),'Owned foreground lost; do not reactivate'
def selected(w):return next(t for t in w['tabs']if t['id']==w['selectedTab'])
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 active();subprocess.run(['.cache/debug/material-matrix-ui',str(p.pid),str(wid),str(s/'position.json'),'place-main'],check=True,capture_output=True)
 active();raw('animation',window=wid,value='off')
 initial=state()['panes'][0]['id'];anchors=[initial];names=[]
 # Controlled real programs avoid user profiles, command histories and external services.
 for i in range(5):
  if i:
   active();raw('focus',window=wid,pane=anchors[0]if i==3 else anchors[-1])
   raw('split',window=wid,axis='columns'if i in [1,4]else'rows')
   wait(lambda w:len(w['panes'])==i+1,'Split mounted')
  pane=next(v for v in state()['panes']if v['focused']);anchors.append(pane['id'])if pane['id']not in anchors else None
  active();raw('text',window=wid,text="exec /usr/bin/python3 -c 'import time;time.sleep(90)'\n")
  wait(lambda w:any(v['id']==pane['id']and v['programIcon']=='python'for v in w['panes']),'Owned Python running')
 children=d.descendants(p.pid);before=state();group=before['selectedTab'];identities={v['id']:v['viewIdentity']for v in before['panes']}
 assert len(selected(before)['iconPanes'])==3
 active();raw('key',window=wid,keyCode=43,text=',',modifiers=['command'])
 wait(lambda w:w['settingsWindow'].get('key'),'Owned Settings ready')
 result=subprocess.run(['.cache/debug/settings-navigation-ui',str(p.pid),str(s/'settings-ui.json'),'tab-icons'],capture_output=True,text=True,timeout=35)
 e['nativeReport']=json.loads((s/'settings-ui.json').read_text());assert result.returncode==0 and e['nativeReport']['passed'],e['nativeReport']
 w=wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Settings closed')
 expected={'format':'fugue-tab-icons-v1','maximumIcons':5,'colorMode':'activePanes'}
 assert w['tabIcons']==expected and len(selected(w)['iconPanes'])==5
 groupIcons=selected(w)['iconPanes']
 assert {v['id']:v['viewIdentity']for v in w['panes']}==identities
 active();e['aboveScreenshot']=raw('screenshot',window=wid)['path']
 active();raw('tabStyle',window=wid,value='left');w=wait(lambda w:w['tabStyle']=='left','Sidebar shown')
 assert len(selected(w)['iconPanes'])==5
 active();e['sidebarScreenshot']=raw('screenshot',window=wid)['path']
 active();raw('key',window=wid,keyCode=17,text='t',modifiers=['command']);w=wait(lambda w:len(w['tabs'])==2,'New tab selected')
 assert next(t for t in w['tabs']if t['id']==group)['iconPanes']==groupIcons
 active();e['inactiveGroupScreenshot']=raw('screenshot',window=wid)['path']
 scope=raw('hello')['preferencesScope'];assert scope.rsplit('/',1)[-1].startswith('fugue-debug-')
 payload=None;end=time.monotonic()+4
 while payload is None and time.monotonic()<end:
  data=subprocess.run(['defaults','export',scope,'-'],capture_output=True);values=plistlib.loads(data.stdout)if data.returncode==0 else{}
  if isinstance(values.get('tabIcons'),bytes):payload=json.loads(values['tabIcons'])
  else:time.sleep(.05)
 assert payload==expected
 (s/'tab-icons.json').write_text(json.dumps(payload,indent=2)+'\n')
 e.update(existingTerminalsPreserved=True,groupFiveAndSidebarPassed=True,persistedPreferencesPassed=True,scenarioPassed=True)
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
 (ROOT/'.cache/tab-icons-batch-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:(ROOT/'.cache/tab-icons-batch.json').write_text(json.dumps(e,indent=2)+'\n')
 print({k:v for k,v in e.items()if k not in ['nativeReport','failureState','traceback']})
assert e['passed'],e.get('error','Batch failed')
