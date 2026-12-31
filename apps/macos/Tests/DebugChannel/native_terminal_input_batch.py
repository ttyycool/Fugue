"""One owned native batch for Option mode and precise history scrolling."""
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
 w=state();pane=w['panes'][0];paneID=pane['id'];identity=pane['viewIdentity'];metrics=pane['cellSize'];before=w['themes']
 assert d.foreground_ready(state());raw('text',window=wid,text="for i in {1..120}; do printf 'input-history-%s\\n' \"$i\"; done\n")
 d.wait_for(s,lambda r:any('input-history-120' in v.get('capture','') for v in r['windows'][0]['panes']),'Real history ready')
 assert d.foreground_ready(state());raw('appearance',window=wid,value=args.appearance)
 assert d.foreground_ready(state());raw('key',window=wid,keyCode=43,text=',',modifiers=['command'])
 d.wait_for(s,lambda r:r['windows'][0]['settingsWindow'].get('key'),'Owned Settings ready')
 result=subprocess.run([str(helper),str(p.pid),str(s/'settings-ui.json'),'input'],capture_output=True,text=True,timeout=40)
 e['ui']={'exit':result.returncode,'stdout':result.stdout,'stderr':result.stderr}
 if (s/'settings-ui.json').exists():e['nativeReport']=json.loads((s/'settings-ui.json').read_text())
 assert result.returncode==0,e['ui'];assert e['nativeReport']['passed']
 w=d.wait_for(s,lambda r:d.foreground_ready(r['windows'][0])and not r['windows'][0]['settingsVisible'],'Editor returned to owned terminal')['windows'][0]
 assert not w['customThemes']and w['themes']==before,'Input options changed theme preferences'
 pane=next(v for v in w['panes'] if v['id']==paneID)
 assert pane['viewIdentity']==identity and pane['cellSize']==metrics
 expected={'format':'fugue-terminal-input-v1','optionKey':'sendsAlt','smoothScrolling':True}
 assert w['terminalInput']==expected and pane['inputPreferences']==expected
 assert d.foreground_ready(state())
 wheel=ROOT/'.cache/debug/terminal-input-ui';wheelSource=ROOT/'apps/macos/Tests/DebugChannel/TerminalInputNativeUI.swift'
 if not wheel.exists()or wheelSource.stat().st_mtime>wheel.stat().st_mtime:subprocess.run(['swiftc',str(wheelSource),'-o',str(wheel)],check=True)
 result=subprocess.run([str(wheel),str(p.pid),str(wid),str(s/'wheel-ui.json')],capture_output=True,text=True,timeout=8)
 e['wheelUI']={'exit':result.returncode,'stdout':result.stdout,'stderr':result.stderr};assert result.returncode==0,e['wheelUI']
 w=d.wait_for(s,lambda r:any(v['id']==paneID and 0<v.get('historyScrollFraction',0)<1 for v in r['windows'][0]['panes']),'Native pixel wheel produced a fractional history position')['windows'][0]
 pane=next(v for v in w['panes']if v['id']==paneID)
 assert pane['viewIdentity']==identity and pane['cellSize']==metrics
 e['historyScrollFraction']=pane['historyScrollFraction'];e['mountedInputPreferencesMatched']=True
 scope=raw('hello')['preferencesScope'];assert scope.rsplit('/',1)[-1].startswith('fugue-debug-')
 payload=None;end=time.monotonic()+4
 while payload is None and time.monotonic()<end:
  saved=subprocess.run(['defaults','export',scope,'-'],capture_output=True);values=plistlib.loads(saved.stdout)if saved.returncode==0 else{}
  if isinstance(values.get('terminalInput'),bytes):payload=json.loads(values['terminalInput'])
  else:time.sleep(.05)
 assert payload==expected
 path=s/'terminal-input.json';path.write_text(json.dumps(payload,indent=2)+'\n');e['persistedPayload']=str(path)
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
 output=ROOT/('.cache/terminal-input-batch-'+args.appearance);output.with_name(output.name+'-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:output.with_suffix('.json').write_text(json.dumps(e,indent=2)+'\n')
 (s/'settings-navigation.json').write_text(json.dumps(e,indent=2)+'\n');print({k:v for k,v in e.items()if k not in ['nativeReport','failureState','traceback']})
assert e['passed']
