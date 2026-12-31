"""One owned lease: file keys, GUI deltas, copy controls, reload, modes and reset."""
import hashlib,importlib.util,json,os,plistlib,subprocess,time
from pathlib import Path
from jsonschema import Draft202012Validator
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop(False,optimized=True)
assert all(q.stat().st_mtime<=d.APP.stat().st_mtime for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file()),'Stale candidate'
for binary,source in [('settings-navigation-ui','SettingsNavigationNativeUI.swift'),('material-matrix-ui','MaterialMatrixNativeUI.swift')]:
 path=ROOT/'.cache/debug'/binary;src=ROOT/'apps/macos/Tests/DebugChannel'/source
 if not path.exists()or path.stat().st_mtime<src.stat().st_mtime:subprocess.run(['swiftc',str(src),'-o',str(path)],check=True)
def configuration(letter):return "fugue.bind('cmd+"+letter+"','client.tab.new')\nfugue.bind('ctrl+b','client.mode.enter',{name='nav',once=true})\nfugue.bind('nav/c','client.tab.new')\n"
s,p=d.launch(build=False,optimized=True,config_text=configuration('k'));children=set();report={'session':str(s),'pid':p.pid,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'passed':False,'startedAt':time.time(),'cases':[]}
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
def active():
 w=state();panel=w.get('settingsWindow',{})
 assert d.foreground_ready(w)or(w.get('active')is True and panel.get('key')is True and panel.get('visible')is True),'Owned foreground lost; do not reacquire'
def settings():
 active();raw('key',window=wid,text=',',keyCode=43,modifiers=['command']);wait(lambda w:w['settingsWindow'].get('key'),'Settings ready')
def ui(mode):
 active();output=s/(mode+'.json')
 result=subprocess.run(['.cache/debug/settings-navigation-ui',str(p.pid),str(output),mode,str(s/'init.lua')],capture_output=True,text=True,timeout=30)
 value=json.loads(output.read_text());value.update(helperExit=result.returncode,helperStdout=result.stdout,helperStderr=result.stderr);report['cases'].append(value);assert result.returncode==0 and value['passed'],value
 return wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Settings returned to terminal')
def key(code,text,flags=['command']):active();raw('key',window=wid,keyCode=code,text=text,modifiers=flags)
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 wait(lambda w:w.get('configuration',{}).get('loaded')and not w['configuration']['loading'],'Private file configuration ready')
 active();subprocess.run(['.cache/debug/material-matrix-ui',str(p.pid),str(wid),str(s/'position.json'),'place-main'],check=True,capture_output=True)
 active();raw('animation',window=wid,value='off');before=len(state()['tabs'])
 settings();w=ui('file-config-prepare')
 Draft202012Validator(json.loads((ROOT/'docs/shortcuts.schema.json').read_text())).validate(w['shortcuts'])
 assert w['shortcuts']['format']=='fugue-shortcuts-v2'
 item=next(v for v in w['shortcuts']['overrides']if v['action']=='newTab')
 assert item['sequence'][0]['key']=='y'and item['removed'][0][0]['key']=='t'
 key(40,'k');wait(lambda w:len(w['tabs'])==before+1,'File binding creates tab')
 key(16,'y');wait(lambda w:len(w['tabs'])==before+2,'GUI binding creates tab')
 key(17,'t');time.sleep(.12);assert len(state()['tabs'])==before+2,'Removed default remained active'
 key(11,'b',['control']);wait(lambda w:w['configuration']['modes']==['nav'],'File mode entered')
 key(8,'c',[]);wait(lambda w:len(w['tabs'])==before+3 and not w['configuration']['modes'],'Once mode performs one action then exits')
 report['fileGuiAndModeRuntimePassed']=True
 changed=configuration('z');(s/'init.lua').write_text(changed)
 settings();w=ui('file-config-reload')
 key(6,'z');wait(lambda w:len(w['tabs'])==before+4,'Reloaded file alias creates tab')
 key(16,'y');wait(lambda w:len(w['tabs'])==before+5,'GUI key survives file reload')
 key(40,'k');time.sleep(.12);assert len(state()['tabs'])==before+5,'Old file alias remained active'
 settings();w=ui('file-config-reset')
 assert not w['shortcuts']['overrides']and(s/'init.lua').read_text()==changed
 key(17,'t');wait(lambda w:len(w['tabs'])==before+6,'GUI reset restores default')
 key(6,'z');w=wait(lambda w:len(w['tabs'])==before+7,'GUI reset retains file alias')
 key(16,'y');time.sleep(.12);assert len(state()['tabs'])==before+7,'GUI addition survived Reset All'
 scope=raw('hello')['preferencesScope'];assert scope.rsplit('/',1)[-1].startswith('fugue-debug-')
 saved=subprocess.run(['defaults','export',scope,'-'],capture_output=True,check=True);values=plistlib.loads(saved.stdout)
 assert json.loads(values['shortcuts'])==state()['shortcuts']
 result=subprocess.run([str(d.APP),'--check-config',str(s/'gui-export.lua')],capture_output=True,text=True,timeout=8)
 assert result.returncode==0,result.stderr;exported=json.loads(result.stdout)
 Draft202012Validator(json.loads((ROOT/'docs/lua-keymap.schema.json').read_text())).validate(exported)
 assert len(exported['bindings'])==1 and len(exported['removals'])==1
 (s/'export-check.json').write_text(result.stdout)
 report.update(runtimePassed=True,persistencePassed=True,exportRoundTripPassed=True,scenarioPassed=True)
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
 (s/'file-keymap-report.json').write_text(json.dumps(report,indent=2)+'\n');(ROOT/'.cache/file-keymap-current-attempt.json').write_text(json.dumps(report,indent=2)+'\n')
 if report['passed']:(ROOT/'.cache/file-keymap-batch.json').write_text(json.dumps(report,indent=2)+'\n')
 print({key:value for key,value in report.items()if key not in ['failureState','traceback','cases']})
assert report['passed'],report.get('error','File keymap batch failed')
