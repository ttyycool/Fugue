"""Focused paint retest only; earlier count/layout/control cases are not repeated."""
import hashlib,importlib.util,json,os,subprocess,time
from pathlib import Path
from PIL import Image
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop(False,optimized=True)
assert not [str(q)for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file()and q.stat().st_mtime>d.APP.stat().st_mtime],'Stale Debug app'
helper=ROOT/'.cache/debug/settings-navigation-ui';src=ROOT/'apps/macos/Tests/DebugChannel/SettingsNavigationNativeUI.swift'
if not helper.exists()or src.stat().st_mtime>helper.stat().st_mtime:subprocess.run(['swiftc',str(src),'-o',str(helper)],check=True)
s,p=d.launch(build=False,optimized=True);children=set();e=dict(session=str(s),pid=p.pid,binarySHA256=hashlib.sha256(d.APP.read_bytes()).hexdigest(),passed=False,startedAt=time.time())
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def active():assert d.foreground_ready(state()),'Owned foreground lost; do not reactivate'
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
def shot(label,tab):
 active();w=state();result=raw('screenshot',window=wid);im=Image.open(result['path']).convert('RGB')
 strip=next(c for c in w['controls']if c['kind']=='NativeTabStripView'and not c['hidden'])
 r=next(t['rect']for t in strip['tabs']if t['id']==tab);sx=im.width/w['content']['width'];sy=im.height/w['content']['height']
 # Only the program tiles, excluding colored text, traffic lights and pane chrome.
 box=(round((r['x']+9)*sx),round((r['y']+2)*sy),round((r['x']+41)*sx),round((r['y']+r['height']-2)*sy))
 cropped=im.crop(box);blue=sum(b-r>30 and b-g>10 for r,g,b in cropped.getdata());dark=sum(max(r,g,b)<210 for r,g,b in cropped.getdata())
 e[label]={'path':result['path'],'box':box,'bluePixels':blue,'coveredPixels':dark};return blue,dark
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 active();subprocess.run(['.cache/debug/material-matrix-ui',str(p.pid),str(wid),str(s/'position.json'),'place-main'],check=True,capture_output=True)
 active();raw('animation',window=wid,value='off')
 for i in range(2):
  if i:active();raw('split',window=wid,axis='columns');wait(lambda w:len(w['panes'])==2,'Second owned pane')
  pane=next(v for v in state()['panes']if v['focused']);active();raw('text',window=wid,text="exec /usr/bin/python3 -c 'import time;time.sleep(45)'\n")
  wait(lambda w:any(v['id']==pane['id']and v['programIcon']=='python'for v in w['panes']),'Owned Python started')
 w=state();group=w['selectedTab'];identities={v['id']:v['viewIdentity']for v in w['panes']};children=d.descendants(p.pid)
 active();raw('key',window=wid,keyCode=43,text=',',modifiers=['command']);wait(lambda w:w['settingsWindow'].get('key'),'Owned Settings ready')
 result=subprocess.run([str(helper),str(p.pid),str(s/'settings-ui.json'),'tab-icon-colors'],capture_output=True,text=True,timeout=20)
 e['nativeReport']=json.loads((s/'settings-ui.json').read_text());assert result.returncode==0 and e['nativeReport']['passed']
 w=wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Settings closed')
 assert w['tabIcons']['colorMode']=='activePanes'and w['tabIcons']['maximumIcons']==3
 assert {v['id']:v['viewIdentity']for v in w['panes']}==identities
 blue,covered=shot('selectedGroup',group);assert blue>30 and covered>30,e['selectedGroup']
 active();raw('key',window=wid,keyCode=17,text='t',modifiers=['command']);wait(lambda w:len(w['tabs'])==2,'Group becomes inactive')
 blue,covered=shot('inactiveGroup',group);assert blue==0 and covered>30,e['inactiveGroup']
 e.update(conditionalPaintPassed=True,existingTerminalsPreserved=True,scenarioPassed=True)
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
 (s/'tab-icon-colors-focused-report.json').write_text(json.dumps(e,indent=2)+'\n')
 (ROOT/'.cache/tab-icon-colors-focused-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:(ROOT/'.cache/tab-icon-colors-focused.json').write_text(json.dumps(e,indent=2)+'\n')
 print({k:v for k,v in e.items()if k not in ['nativeReport','failureState','traceback']})
assert e['passed'],e.get('error','Focused paint check failed')
