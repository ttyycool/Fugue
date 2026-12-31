"""One owned batch: startup command, generated-title switch, argv/cwd, tab/split and cleanup."""
import argparse, hashlib, importlib.util, json, os, plistlib, shlex, subprocess, time
from pathlib import Path
ROOT = Path(__file__).resolve().parents[4]
os.chdir(ROOT)
spec = importlib.util.spec_from_file_location('d', ROOT/'scripts/fugue-debug.py')
d = importlib.util.module_from_spec(spec); spec.loader.exec_module(d)
parser = argparse.ArgumentParser(); parser.add_argument('--no-build', action='store_true'); args = parser.parse_args()
d.require_interactive_desktop(not args.no_build, optimized=True)
inputs = [p for p in (ROOT/'apps/macos/Sources').rglob('*') if p.is_file()] + [ROOT/'apps/macos/Package.swift', ROOT/'scripts/build.sh']
assert not [str(p) for p in inputs if p.stat().st_mtime > d.APP.stat().st_mtime], 'Stale Debug app'
helpers = [('settings-navigation-ui','SettingsNavigationNativeUI.swift'), ('material-matrix-ui','MaterialMatrixNativeUI.swift')]
for binary, source in helpers:
 helper, source = ROOT/'.cache/debug'/binary, ROOT/'apps/macos/Tests/DebugChannel'/source
 if not helper.exists() or helper.stat().st_mtime < source.stat().st_mtime:
  subprocess.run(['swiftc', str(source), '-o', str(helper)], check=True)
s, p = d.launch(build=False, optimized=True); children = set()
e = dict(session=str(s), pid=p.pid, binarySHA256=hashlib.sha256(d.APP.read_bytes()).hexdigest(), passed=False, startedAt=time.time())
def raw(op, **fields): return d.exchange(s, {'op':op, **fields})
def state(): return raw('state')['windows'][0]
def active(): assert d.foreground_ready(state()), 'Owned foreground lost; do not reactivate'
try:
 probe = s/'argv probe.py'
 probe.write_text("import json,os,sys,time\njson.dump({'argv':sys.argv[1:],'cwd':os.getcwd()},open(" + repr(str(s)) + "+'/'+os.environ['FUGUE_PANE']+'.json','w'))\nprint('\\033]2;NATIVE_COMMAND\\007',flush=True)\ntime.sleep(45)\n")
 command = '/usr/bin/python3 -u ' + shlex.quote(str(probe)) + ''' "space arg" 'single arg' "" '$HOME' "a\\q"'''
 subprocess.run(['.cache/debug/activate-fugue-debug', str(p.pid)], check=True, capture_output=True)
 wid = state()['id']; d.wait_for_foreground(s,wid); children = d.descendants(p.pid)
 active(); subprocess.run(['.cache/debug/material-matrix-ui',str(p.pid),str(wid),str(s/'position.json'),'place-main'],check=True,capture_output=True)
 first = state()['panes'][0]; original = first['id']; identity = first['viewIdentity']; cwd = first['cwd']
 active(); raw('key',window=wid,keyCode=43,text=',',modifiers=['command'])
 d.wait_for(s,lambda r:r['windows'][0]['settingsWindow'].get('key'),'Owned Settings ready')
 result = subprocess.run(['.cache/debug/settings-navigation-ui',str(p.pid),str(s/'settings-ui.json'),'session',command],capture_output=True,text=True,timeout=35)
 e['nativeReport'] = json.loads((s/'settings-ui.json').read_text())
 assert result.returncode == 0 and e['nativeReport']['passed'], e['nativeReport']
 w = d.wait_for(s,lambda r:d.foreground_ready(r['windows'][0]) and not r['windows'][0]['settingsVisible'],'Settings closed')['windows'][0]
 expected = {'format':'fugue-terminal-session-v1','preferGeneratedTitles':False,'startupCommand':command}
 assert w['terminalSession'] == expected
 assert next(v for v in w['panes'] if v['id']==original)['viewIdentity'] == identity
 active(); raw('key',window=wid,keyCode=17,text='t',modifiers=['command'])
 w = d.wait_for(s,lambda r:len(r['windows'][0]['tabs'])==2 and any(v.get('reportedTitle')=='NATIVE_COMMAND' for v in r['windows'][0]['panes']),'New tab command started')['windows'][0]
 tab = next(v for v in w['panes'] if v.get('reportedTitle')=='NATIVE_COMMAND')
 active(); raw('key',window=wid,keyCode=2,text='d',modifiers=['command'])
 w = d.wait_for(s,lambda r:len([v for v in r['windows'][0]['panes'] if v.get('reportedTitle')=='NATIVE_COMMAND'])==2,'Split command started')['windows'][0]
 commands = [v for v in w['panes'] if v.get('reportedTitle')=='NATIVE_COMMAND']
 for pane in commands:
  record = json.loads((s/(pane['id']+'.json')).read_text())
  assert record['argv']==['space arg','single arg','','$HOME','aq'],record
  assert Path(record['cwd']).resolve()==Path(cwd).resolve(),record
  assert pane['title']=='NATIVE_COMMAND'
 e['commandPaneIDs'] = [v['id'] for v in commands]
 scope = raw('hello')['preferencesScope']; assert scope.rsplit('/',1)[-1].startswith('fugue-debug-')
 end = time.monotonic()+4; payload = None
 while time.monotonic()<end:
  saved = subprocess.run(['defaults','export',scope,'-'],capture_output=True)
  values = plistlib.loads(saved.stdout) if saved.returncode==0 else {}
  if isinstance(values.get('terminalSession'),bytes):
   payload = json.loads(values['terminalSession']); break
  time.sleep(.05)
 assert payload==expected
 (s/'terminal-session.json').write_text(json.dumps(payload,indent=2)+'\n')
 e.update(liveBindingsPassed=True,literalArgumentsPassed=True,tabAndSplitDirectoryPassed=True,existingTerminalPreserved=True,scenarioPassed=True)
except Exception as error:
 import traceback
 e.update(error=str(error),traceback=traceback.format_exc())
 try: e['failureState']=raw('state')
 except Exception: pass
finally:
 children.update(d.descendants(p.pid))
 try: raw('quit'); p.wait(timeout=6)
 except Exception as error:
  e['cleanupError']=str(error)
  if p.poll() is None: p.terminate(); p.wait(timeout=3)
 end=time.monotonic()+3
 while children & d.live_pids() and time.monotonic()<end: time.sleep(.05)
 e.update(exitCode=p.returncode,socketRemoved=not(s/'control.sock').exists(),remainingChildren=sorted(children & d.live_pids()),finishedAt=time.time())
 e['passed']=bool(e.get('scenarioPassed')) and p.returncode==0 and e['socketRemoved'] and not e['remainingChildren']
 output=ROOT/'.cache/session-settings-batch-current-attempt.json';output.write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:(ROOT/'.cache/session-settings-batch.json').write_text(json.dumps(e,indent=2)+'\n')
 print({k:v for k,v in e.items() if k not in ['nativeReport','failureState','traceback']})
assert e['passed'], e.get('error','Batch did not pass')
