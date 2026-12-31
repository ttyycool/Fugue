"""One lease for mode/search UI, live palette keys and a real Lua palette action."""
import hashlib,importlib.util,json,os,subprocess,time,sys
from pathlib import Path

ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
remaining=sys.argv[1:]==['--remaining'];palette_only=sys.argv[1:]==['--palette-only']
assert not sys.argv[1:]or remaining or palette_only,'Usage: native_keymap_presentation_batch.py [--remaining|--palette-only]'
checkpoint=None
if remaining or palette_only:
 checkpoint=json.loads((ROOT/'.cache/keymap-presentation-current-attempt.json').read_text())
 retained=checkpoint.get('retainedSearchCheckpoint',checkpoint.get('native',{}))
 assert retained.get('physicalSearchPassed')and retained.get('sequenceFunctionSearchPassed'),'No qualified search checkpoint to retain'
 if palette_only:assert checkpoint.get('retainedModeCheckpoint',checkpoint.get('native',{})).get('modeSectionPassed'),'No qualified mode checkpoint to retain'
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop(False,optimized=True)
assert all(q.stat().st_mtime<=d.APP.stat().st_mtime for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file()),'Stale candidate'
helper=ROOT/'.cache/debug/settings-navigation-ui';source=ROOT/'apps/macos/Tests/DebugChannel/SettingsNavigationNativeUI.swift'
assert helper.exists()and helper.stat().st_mtime>=source.stat().st_mtime,'Compile native helper before taking foreground'
config="""
fugue.action{name='work',title='Work Tab',description='Open the daily workspace',keywords='project dashboard',run=function(ctx)
  assert(ctx.origin=='palette','Wrong invocation origin')
  fugue.client.queue('client.tab.new')
end}
fugue.action{name='needs_arguments',title='Needs Arguments',args={type='object',required={'name'},properties={name={type='string'}}},run=function() end}
fugue.unbind('cmd+t','client.tab.new')
fugue.bind('cmd+k','client.tab.new')
fugue.bind('cmd+[KeyY]','work')
fugue.bind('ctrl+b>f12','work')
fugue.mode('navigation',{exclusive=false})
fugue.bind('navigation/left','pane.focus.left')
fugue.bind('navigation/right','pane.focus.right')
fugue.unbind('navigation/cmd+w')
"""
s,p=d.launch(build=False,optimized=True,config_text=config);children=set();report={'session':str(s),'pid':p.pid,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'passed':False,'startedAt':time.time()}
if checkpoint:
 report['retainedSearchCheckpoint']=checkpoint.get('retainedSearchCheckpoint',{'report':checkpoint['session']+'/keymap-presentation-report.json','binarySHA256':checkpoint['binarySHA256'],'physicalSearchPassed':True,'sequenceFunctionSearchPassed':True})
 if palette_only:report['retainedModeCheckpoint']=checkpoint.get('retainedModeCheckpoint',{'report':checkpoint['session']+'/keymap-presentation-report.json','binarySHA256':checkpoint['binarySHA256'],'modeSectionPassed':True})
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
def active():
 w=state();panel=w.get('settingsWindow',{})
 assert d.foreground_ready(w)or(w.get('active')is True and panel.get('key')is True and panel.get('visible')is True),'Owned foreground lost; do not reacquire'
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True)
 wid=state()['id'];d.wait_for_foreground(s,wid)
 wait(lambda w:w.get('configuration',{}).get('loaded')and not w['configuration']['loading'],'Private config loaded')
 active();raw('animation',window=wid,value='off')
 before=len(state()['tabs'])
 active();raw('key',window=wid,text=',',keyCode=43,modifiers=['command'])
 wait(lambda w:w['settingsWindow'].get('key'),'Settings ready')
 output=s/'keymap-presentation-native.json'
 mode='keymap-presentation-palette'if palette_only else'keymap-presentation-remaining'if remaining else'keymap-presentation'
 result=subprocess.run([str(helper),str(p.pid),str(output),mode],capture_output=True,text=True,timeout=45)
 value=json.loads(output.read_text());report['native']={**value,'helperExit':result.returncode,'stdout':result.stdout,'stderr':result.stderr}
 assert result.returncode==0 and value['passed'],value
 wait(lambda w:d.foreground_ready(w)and w['palette']['visible']and w['palette']['query']=='dashboard','Custom palette action ready')
 active();report['paletteImage']=raw('screenshot',window=wid)['path']
 active();raw('key',window=wid,text='\r',keyCode=36,modifiers=[])
 w=wait(lambda w:len(w['tabs'])==before+1 and not w['palette']['visible'],'Actual Return executes Lua action and queued native tab')
 assert not w['configuration']['error'],w['configuration']
 report['luaPaletteRuntimePassed']=True;report['scenarioPassed']=True
except Exception as error:
 import traceback
 report.update(error=str(error),traceback=traceback.format_exc())
 try:report['failureState']=raw('state')
 except Exception:pass
 try:
  if d.foreground_ready(state()):report['failureImage']=raw('screenshot',window=wid)['path']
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
 (s/'keymap-presentation-report.json').write_text(json.dumps(report,indent=2)+'\n')
 (ROOT/'.cache/keymap-presentation-current-attempt.json').write_text(json.dumps(report,indent=2)+'\n')
 if report['passed']:(ROOT/'.cache/keymap-presentation-batch.json').write_text(json.dumps(report,indent=2)+'\n')
 print({k:v for k,v in report.items()if k not in ['failureState','traceback','native']})
assert report['passed'],report.get('error','Keymap presentation batch failed')
