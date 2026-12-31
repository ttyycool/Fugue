"""One owned native batch for tab fill, program chrome and recent-path settings."""
import argparse,hashlib,importlib.util,json,os,subprocess,time,plistlib
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
parser=argparse.ArgumentParser();parser.add_argument('appearance',choices=['light','dark']);parser.add_argument('--no-build',action='store_true');args=parser.parse_args()
d.require_interactive_desktop(not args.no_build,optimized=True)
inputs=[p for p in (ROOT/'apps/macos/Sources').rglob('*')if p.is_file()]+[ROOT/'apps/macos/Package.swift',ROOT/'scripts/build.sh']
assert not [str(p)for p in inputs if p.stat().st_mtime>d.APP.stat().st_mtime],'Stale Debug app'
helper=ROOT/'.cache/debug/settings-navigation-ui';source=ROOT/'apps/macos/Tests/DebugChannel/SettingsNavigationNativeUI.swift'
if not helper.exists()or source.stat().st_mtime>helper.stat().st_mtime:subprocess.run(['swiftc',str(source),'-o',str(helper)],check=True)
s,p=d.launch(build=False,optimized=True);children=set();e=dict(session=str(s),pid=p.pid,appearance=args.appearance,binarySHA256=hashlib.sha256(d.APP.read_bytes()).hexdigest(),passed=False,startedAt=time.time())
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid);children=d.descendants(p.pid)
 position=ROOT/'.cache/debug/material-matrix-ui';positionSource=ROOT/'apps/macos/Tests/DebugChannel/MaterialMatrixNativeUI.swift'
 if not position.exists()or positionSource.stat().st_mtime>position.stat().st_mtime:subprocess.run(['swiftc',str(positionSource),'-o',str(position)],check=True)
 assert d.foreground_ready(state());subprocess.run([str(position),str(p.pid),str(wid),str(s/'position.json'),'place-main'],check=True,capture_output=True)
 assert d.foreground_ready(state());raw('newTab',window=wid)
 w=d.wait_for(s,lambda r:len(r['windows'][0]['panes'])==2 and any(v.get('mounted') and v.get('cellSize') for v in r['windows'][0]['panes']),'Two live tabs')['windows'][0]
 pane=next(v for v in w['panes'] if v.get('mounted'));paneID=pane['id'];identity=pane['viewIdentity'];metrics=pane['cellSize'];before=w['themes']
 def tabstrip(w):return next(c for c in w['controls'] if c['kind']=='NativeTabStripView' and not c.get('vertical') and not c.get('hidden'))
 initialWidths=[v['rect']['width'] for v in tabstrip(w)['tabs']]
 assert d.foreground_ready(state());raw('text',window=wid,text="printf '\\033[48;2;18;52;86m\\033[2J\\033[H'\n")
 d.wait_for(s,lambda r:any(v['id']==paneID and v.get('programBackground')==0x123456 for v in r['windows'][0]['panes']),'Real program background reached chrome')
 assert d.foreground_ready(state());raw('appearance',window=wid,value=args.appearance)
 assert d.foreground_ready(state());raw('key',window=wid,keyCode=43,text=',',modifiers=['command'])
 d.wait_for(s,lambda r:r['windows'][0]['settingsWindow'].get('key'),'Owned Settings ready')
 result=subprocess.run([str(helper),str(p.pid),str(s/'settings-ui.json'),'local'],capture_output=True,text=True,timeout=40)
 e['ui']={'exit':result.returncode,'stdout':result.stdout,'stderr':result.stderr}
 if (s/'settings-ui.json').exists():e['nativeReport']=json.loads((s/'settings-ui.json').read_text())
 assert result.returncode==0,e['ui'];assert e['nativeReport']['passed']
 w=d.wait_for(s,lambda r:d.foreground_ready(r['windows'][0])and not r['windows'][0]['settingsVisible'],'Editor returned to owned terminal')['windows'][0]
 assert not w['customThemes']and w['themes']==before,'Local options changed theme preferences'
 pane=next(v for v in w['panes'] if v['id']==paneID)
 assert pane['viewIdentity']==identity and pane['cellSize']==metrics
 expected={'format':'fugue-workspace-local-v1','fillAvailableTabSpace':True,'matchProgramBackgrounds':False,'showRecentPaths':False,'usesTrackpadGestures':True}
 assert w['localPreferences']==expected
 assert pane['programBackground']==0x123456 and pane['chromeProgramBackground'] is None
 strip=tabstrip(w);widths=[v['rect']['width'] for v in strip['tabs']]
 assert len(widths)==2 and min(widths)>max(initialWidths)+1,(initialWidths,widths)
 assert abs(sum(widths)-1+6-strip['clip']['width'])<2,(widths,strip['clip'])
 e['tabWidthsBefore']=initialWidths;e['tabWidthsAfter']=widths;e['programBackgroundPreserved']=True
 scope=raw('hello')['preferencesScope'];assert scope.rsplit('/',1)[-1].startswith('fugue-debug-')
 payload=None;end=time.monotonic()+4
 while payload is None and time.monotonic()<end:
  saved=subprocess.run(['defaults','export',scope,'-'],capture_output=True);values=plistlib.loads(saved.stdout)if saved.returncode==0 else{}
  if isinstance(values.get('workspaceLocalPreferences'),bytes):payload=json.loads(values['workspaceLocalPreferences'])
  else:time.sleep(.05)
 assert payload==expected
 path=s/'local-preferences.json';path.write_text(json.dumps(payload,indent=2)+'\n');e['persistedPayload']=str(path)
 e['liveBindingsPassed']=True;e['themeUnchanged']=True;e['scenarioPassed']=True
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
 deadline=time.monotonic()+3
 while children&d.live_pids()and time.monotonic()<deadline:time.sleep(.05)
 e.update(exitCode=p.returncode,socketRemoved=not(s/'control.sock').exists(),remainingChildren=sorted(children&d.live_pids()),finishedAt=time.time())
 e['passed']=bool(e.get('scenarioPassed'))and p.returncode==0 and e['socketRemoved']and not e['remainingChildren']
 output=ROOT/('.cache/local-options-batch-'+args.appearance);output.with_name(output.name+'-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:output.with_suffix('.json').write_text(json.dumps(e,indent=2)+'\n')
 (s/'settings-navigation.json').write_text(json.dumps(e,indent=2)+'\n');print({k:v for k,v in e.items()if k not in ['nativeReport','failureState','traceback']})
assert e['passed']
