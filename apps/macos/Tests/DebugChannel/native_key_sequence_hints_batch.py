"""One owned app for pending keys, expanded/nested/mode hints and the Settings switch."""
import hashlib,importlib.util,json,os,plistlib,subprocess,time,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
diagnose=sys.argv[1:]==['--diagnose-prefix'];hints_only=sys.argv[1:]==['--hints-only']
assert not sys.argv[1:]or diagnose or hints_only,'Usage: native_key_sequence_hints_batch.py [--diagnose-prefix|--hints-only]'
checkpoint=None
if hints_only:
 checkpoint=json.loads((ROOT/'.cache/shortcut-discovery-native-checkpoint.json').read_text())
 assert checkpoint['phase']['functionSearchPassed']and checkpoint['phase']['modeQualifiedSearchPassed']
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop(False,optimized=True)
assert all(p.stat().st_mtime<=d.APP.stat().st_mtime for p in (ROOT/'apps/macos/Sources').rglob('*')if p.is_file()),'Stale candidate'
for binary,source in [('key-sequence-hint-ui','KeySequenceHintNativeUI.swift'),('settings-navigation-ui','SettingsNavigationNativeUI.swift')]:
 assert (ROOT/'.cache/debug'/binary).stat().st_mtime>=(ROOT/'apps/macos/Tests/DebugChannel'/source).stat().st_mtime,'Compile helpers before taking foreground'
config="""fugue.bind('ctrl+b>c','client.tab.new')
fugue.bind('ctrl+b>d','pane.split.right')
fugue.bind('ctrl+b>h>j','pane.focus.down')
fugue.bind('cmd+r','client.mode.enter',{name='navigation',once=true})
fugue.mode('navigation',{exclusive=false})
fugue.bind('navigation/j','client.tab.new')
fugue.unbind('navigation/cmd+w')
fugue.bind('cmd+k',function() return true end)
"""
s,p=d.launch(build=False,optimized=True,config_text=config);children=set();report={'session':str(s),'pid':p.pid,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'passed':False,'startedAt':time.time(),'phases':[]}
if checkpoint:report['retainedDiscoveryCheckpoint']=checkpoint
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
def active():
 w=state();panel=w.get('settingsWindow',{})
 assert d.foreground_ready(w)or(w.get('active')and panel.get('key')and panel.get('visible')),'Owned foreground lost; do not reacquire'
def key(code,text,flags=[]):active();raw('key',window=wid,keyCode=code,text=text,modifiers=flags)
def ui(mode,settings=False,before=None):
 active();output=s/(mode+'-'+str(len(report['phases']))+'.json');helper='settings-navigation-ui'if settings else'key-sequence-hint-ui'
 command=[str(ROOT/'.cache/debug'/helper),str(p.pid),str(output),mode]
 if before:
  trigger=s/(mode+'.trigger');worker=subprocess.Popen(command+[str(trigger)],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
  try:
   end=time.monotonic()+5
   while not Path(str(trigger)+'.ready').exists():
    active();assert worker.poll()is None,'Primed helper exited';assert time.monotonic()<end,'Helper readiness deadline';time.sleep(.01)
   before();trigger.write_text('ready')
   stdout,stderr=worker.communicate(timeout=20)
   r=subprocess.CompletedProcess(command,worker.returncode,stdout,stderr)
  finally:
   if worker.poll()is None:worker.terminate();worker.wait(timeout=3)
 else:r=subprocess.run(command,capture_output=True,text=True,timeout=20)
 value=json.loads(output.read_text());value.update(helperExit=r.returncode,stdout=r.stdout,stderr=r.stderr);report['phases'].append(value)
 assert r.returncode==0 and value['passed'],value
def setting(value):
 key(43,',',['command']);wait(lambda w:w['settingsWindow'].get('key'),'Settings ready')
 ui('hint-on'if value else'hint-off',True)
 wait(lambda w:d.foreground_ready(w)and w['terminalInput']['showKeySequenceHints']==value,'Hint switch returned to terminal')
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 wait(lambda w:w['configuration']['loaded']and not w['configuration']['loading'],'Private configuration ready')
 active();raw('animation',window=wid,value='off');before=len(state()['tabs'])
 if not diagnose and not hints_only:
  key(43,',',['command']);wait(lambda w:w['settingsWindow'].get('key'),'Discovery Settings ready');ui('shortcut-discovery',True)
  wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Discovery returned to terminal')
 def prefix():
  key(11,'b',['control']);wait(lambda w:bool(w['configuration']['pending']),'Prefix pending')
  if diagnose:
   report['prefixPostedAt']=time.time();time.sleep(.55);active()
   report['earlyState']=raw('state');report['earlyImage']=raw('screenshot',window=wid)['path'];report['earlyCapturedAt']=time.time()
 ui('expand',before=prefix);active();report['expandedImage']=raw('screenshot',window=wid)['path']
 assert state()['activeInput']['kind']=='terminal','Show Keys stole keyboard input'
 key(53,'\x1b');wait(lambda w:not w['configuration']['pending'],'Escape retires prefix');ui('absent')
 key(11,'b',['control']);key(4,'h');ui('nested');active();report['nestedImage']=raw('screenshot',window=wid)['path']
 key(53,'\x1b')
 key(15,'r',['command']);wait(lambda w:w['configuration']['modes']==['navigation'],'Mode entered');ui('mode')
 active();report['modeImage']=raw('screenshot',window=wid)['path'];key(38,'j')
 wait(lambda w:not w['configuration']['modes']and len(w['tabs'])==before+1,'Once mode completes and exits');ui('absent')
 setting(False);key(11,'b',['control']);ui('absent')
 key(8,'c');wait(lambda w:len(w['tabs'])==before+2,'Disabled hint preserves key dispatch')
 setting(True);key(11,'b',['control']);ui('prefix')
 wait(lambda w:not w['configuration']['pending'],'Pending timeout');ui('absent')
 key(11,'b',['control']);key(8,'c');wait(lambda w:len(w['tabs'])==before+3,'Enabled hint preserves dispatch')
 values=plistlib.loads(subprocess.run(['defaults','export',raw('hello')['preferencesScope'],'-'],capture_output=True,check=True).stdout)
 assert json.loads(values['terminalInput'])==state()['terminalInput']
 report.update(runtimePassed=True,persistencePassed=True,scenarioPassed=True)
except Exception as error:
 import traceback
 report.update(error=str(error),traceback=traceback.format_exc())
 try:
  report['failureState']=raw('state')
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
 (s/'key-sequence-hints-report.json').write_text(json.dumps(report,indent=2)+'\n');(ROOT/'.cache/key-sequence-hints-current-attempt.json').write_text(json.dumps(report,indent=2)+'\n')
 if report['passed']:(ROOT/'.cache/key-sequence-hints-batch.json').write_text(json.dumps(report,indent=2)+'\n')
 print({k:v for k,v in report.items()if k not in ['failureState','traceback','phases']})
assert report['passed'],report.get('error','Hint batch failed')
