"""One owned instance: gesture switch, actual native delivery, pane zoom and sidebar."""
import argparse,hashlib,importlib.util,json,os,plistlib,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
parser=argparse.ArgumentParser();parser.add_argument('--no-build',action='store_true');parser.add_argument('--sidebar-only',action='store_true');args=parser.parse_args()
d.require_interactive_desktop(not args.no_build,optimized=True)
assert not [str(p)for p in (ROOT/'apps/macos/Sources').rglob('*')if p.is_file()and p.stat().st_mtime>d.APP.stat().st_mtime],'Stale Debug app'
for binary,source in [('gesture-ui','GestureNativeUI.swift'),('settings-navigation-ui','SettingsNavigationNativeUI.swift'),('material-matrix-ui','MaterialMatrixNativeUI.swift')]:
 path=ROOT/'.cache/debug'/binary;src=ROOT/'apps/macos/Tests/DebugChannel'/source
 if not path.exists()or path.stat().st_mtime<src.stat().st_mtime:subprocess.run(['swiftc',str(src),'-o',str(path)],check=True)
subprocess.run(['.cache/debug/gesture-ui','--check-codec'],check=True,capture_output=True)
s,p=d.launch(build=False,optimized=True);children=set();e=dict(session=str(s),pid=p.pid,binarySHA256=hashlib.sha256(d.APP.read_bytes()).hexdigest(),passed=False,startedAt=time.time(),cases=[])
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def active():assert d.foreground_ready(state()),'Owned foreground lost; do not reactivate'
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
def toggle_settings(label):
 active();raw('key',window=wid,keyCode=43,text=',',modifiers=['command']);wait(lambda w:w['settingsWindow'].get('key'),'Owned Settings ready')
 report=s/(label+'-ui.json');result=subprocess.run(['.cache/debug/settings-navigation-ui',str(p.pid),str(report),'gestures'],capture_output=True,text=True,timeout=20)
 value=json.loads(report.read_text());assert result.returncode==0 and value['passed'],value
 return wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Settings closed')
def gesture(label,kind,delta,paneID):
 active();w=state();pane=next(v for v in w['panes']if v['id']==paneID)
 before=pane['trackpadEvents']
 if kind=='pinch':
  raw('gesture',window=wid,pane=paneID,action='pinch',value='began',x=0,y=0)
  for _ in range(12):raw('gesture',window=wid,pane=paneID,action='pinch',value='changed',x=delta,y=0)
  raw('gesture',window=wid,pane=paneID,action='pinch',value='ended',x=0,y=0)
  report=s/(label+'-responder.json');report.write_text(json.dumps({'delivery':'AppKit responder replay','hardwareDeliveryQualified':False,'phaseCount':14},indent=2)+'\n')
 else:
  r=pane['actual'];geometry=json.loads(subprocess.check_output(['.cache/debug/gesture-ui','--geometry',str(p.pid),str(wid)],text=True))
  x=geometry['X']+r['x']+r['width']*.35;y=geometry['Y']+r['y']+r['height']*.45
  report=s/(label+'-packets.json')
  result=subprocess.run(['.cache/debug/gesture-ui',str(p.pid),str(wid),str(x),str(y),kind,str(delta),str(report)],capture_output=True,text=True,timeout=8)
  assert result.returncode==0,result.stdout+result.stderr
  payload=json.loads(report.read_text());assert payload['packetValidated']
 time.sleep(.08);active();w=state();after=next(v for v in w['panes']if v['id']==paneID)['trackpadEvents']
 e['cases'].append(dict(label=label,kind=kind,packetReport=str(report),receiptBefore=before,receiptAfter=after,zoomed=w['zoomed'],sidebarVisible=w['sidebarVisible']))
 return w,before,after
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 active();subprocess.run(['.cache/debug/material-matrix-ui',str(p.pid),str(wid),str(s/'position.json'),'place-main'],check=True,capture_output=True)
 active();raw('animation',window=wid,value='off')
 for i in range(2):
  if i:active();raw('split',window=wid,axis='columns');wait(lambda w:len(w['panes'])==2,'Second owned pane')
  pane=next(v for v in state()['panes']if v['focused']);active();raw('text',window=wid,text="exec /usr/bin/python3 -c 'import time;time.sleep(90)'\n")
  wait(lambda w:any(v['id']==pane['id']and v['programIcon']=='python'for v in w['panes']),'Owned program started')
 w=state();paneID=next(v['id']for v in w['panes']if v['focused']);initialWidth=next(v['actual']['width']for v in w['panes']if v['id']==paneID);identity={v['id']:v['viewIdentity']for v in w['panes']};children=d.descendants(p.pid)
 if args.sidebar_only:
  originalTab=w['selectedTab'];originalIDs={v['id']for v in w['panes']};originalChildren=d.descendants(p.pid)
  active();raw('newTab',window=wid)
  w=wait(lambda w:len(w['tabs'])==2 and w['selectedTab']!=originalTab,'Temporary lifecycle tab opened')
  assert all(next(v for v in w['panes']if v['id']==id)['acceptsInput']for id in originalIDs)
  assert originalChildren <= d.live_pids()
  active();raw('selectTab',window=wid,tab=originalTab)
  w=wait(lambda w:w['selectedTab']==originalTab and all(v['mounted']for v in w['panes']if v['id']in originalIDs),'Original terminals remounted')
  identity={v['id']:v['viewIdentity']for v in w['panes']if v['id']in originalIDs}
  e['hiddenTabPTYRetentionPassed']=True
 if not args.sidebar_only:
  w=toggle_settings('disabled');assert w['localPreferences']['usesTrackpadGestures'] is False
  w,before,after=gesture('pinch-disabled','pinch',.05,paneID);assert w['zoomed']=='';assert after>before,'Responder replay did not enter the owned pinch handler'
  w=toggle_settings('enabled');assert w['localPreferences']['usesTrackpadGestures'] is True
  w,before,after=gesture('pinch-expand','pinch',.05,paneID);w=wait(lambda w:w['zoomed']==paneID and next(v['actual']['width']for v in w['panes']if v['id']==paneID)>initialWidth*1.5,'Native pinch expanded receiving pane');assert after>before
  w,before,after=gesture('pinch-restore','pinch',-.05,paneID);wait(lambda w:w['zoomed']==''and abs(next(v['actual']['width']for v in w['panes']if v['id']==paneID)-initialWidth)<1,'Native pinch restored panes');assert after>before
 active();raw('tabStyle',window=wid,value='left');wait(lambda w:w['tabStyle']=='left'and w['sidebarVisible'],'Left sidebar ready');leftWidth=next(v['actual']['width']for v in state()['panes']if v['id']==paneID)
 w,before,after=gesture('left-hide','sidebar',-30,paneID);wait(lambda w:not w['sidebarVisible']and next(v['actual']['width']for v in w['panes']if v['id']==paneID)>leftWidth+30,'Left sidebar hidden');assert after>before
 w,before,after=gesture('left-reveal','sidebar',30,paneID);wait(lambda w:w['sidebarVisible']and abs(next(v['actual']['width']for v in w['panes']if v['id']==paneID)-leftWidth)<1,'Left sidebar revealed');assert after>before
 active();raw('tabStyle',window=wid,value='right');wait(lambda w:w['tabStyle']=='right'and w['sidebarVisible'],'Right sidebar ready')
 w,before,after=gesture('right-hide','sidebar',30,paneID);wait(lambda w:not w['sidebarVisible'],'Right sidebar hidden');assert after>before
 w,before,after=gesture('right-reveal','sidebar',-30,paneID);w=wait(lambda w:w['sidebarVisible'],'Right sidebar revealed');assert after>before
 assert all(next(v for v in w['panes']if v['id']==id)['viewIdentity']==value for id,value in identity.items())
 scope=raw('hello')['preferencesScope'];assert scope.rsplit('/',1)[-1].startswith('fugue-debug-')
 payload=None;end=time.monotonic()+4
 while payload is None and time.monotonic()<end:
  result=subprocess.run(['defaults','export',scope,'-'],capture_output=True);values=plistlib.loads(result.stdout)if result.returncode==0 else{}
  if isinstance(values.get('workspaceLocalPreferences'),bytes):payload=json.loads(values['workspaceLocalPreferences'])
  else:time.sleep(.05)
 if args.sidebar_only and payload is None:
  payload=w['localPreferences'];e['preferenceOrigin']='unmodified effective defaults'
 else:
  assert payload is not None and payload['usesTrackpadGestures'] is True;e['preferenceOrigin']='persisted setting'
 (s/'workspace-local.json').write_text(json.dumps(payload,indent=2)+'\n')
 e.update(scope='sidebar-only'if args.sidebar_only else'combined',responderPinchPassed=not args.sidebar_only,nativeSidebarReceiptPassed=True,pinchHardwareDeliveryQualified=False,settingsPassed=not args.sidebar_only,retainedTerminals=True,scenarioPassed=True)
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
 (s/'gestures-report.json').write_text(json.dumps(e,indent=2)+'\n')
 (ROOT/'.cache/gestures-batch-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:(ROOT/('.cache/gestures-sidebar-focused.json'if args.sidebar_only else'.cache/gestures-batch.json')).write_text(json.dumps(e,indent=2)+'\n')
 print({k:v for k,v in e.items()if k not in ['failureState','traceback']})
assert e['passed'],e.get('error','Gesture batch failed')
