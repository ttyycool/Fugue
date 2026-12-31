"""Background-only contract/responder validation. No OS input or activation."""
import hashlib,importlib.util,json,os,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
assert json.loads((ROOT/'docs/debug-channel.schema.json').read_text())==d.protocol_schema()
s,p=d.launch(build=False,optimized=True,background=True);children=set();e=dict(session=str(s),pid=p.pid,passed=False,binarySHA256=hashlib.sha256(d.APP.read_bytes()).hexdigest(),delivery='AppKit responder replay',hardwareDeliveryQualified=False)
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
try:
 hello=raw('hello');e['desktopAtHello']=hello.get('desktop',hello.get('desktopStatus'));assert hello['executionMode']=='background'
 w=state();wid=w['id'];raw('animation',window=wid,value='off');raw('split',window=wid,axis='columns')
 w=d.wait_for(s,lambda r:len(r['windows'][0]['panes'])==2 and all(v['mounted']and v.get('actual',{}).get('width',0)>100 and not v['starting']for v in r['windows'][0]['panes']),'Background panes mounted')['windows'][0]
 time.sleep(.08);w=state();pane=next(v for v in w['panes']if v['focused']);e['initialGeometry']={v['id']:v.get('actual')for v in w['panes']};paneID=pane['id'];identity={v['id']:v['viewIdentity']for v in w['panes']};width=pane['actual']['width'];children=d.descendants(p.pid)
 base=dict(op='gesture',window=wid,pane=paneID,action='pinch',value='changed',x=.05,y=0)
 for invalid in [dict(base,action='zoom'),dict(base,value='unknown'),dict(base,x=.5),dict(base,y=1),{k:v for k,v in base.items()if k!='pane'},dict(base,extra=True)]:
  assert not d.exchange(s,invalid,check=False)['ok'],invalid
 def replay(delta):
  raw('gesture',window=wid,pane=paneID,action='pinch',value='began',x=0,y=0)
  for _ in range(12):raw('gesture',window=wid,pane=paneID,action='pinch',value='changed',x=delta,y=0)
  raw('gesture',window=wid,pane=paneID,action='pinch',value='ended',x=0,y=0)
 replay(.05)
 w=d.wait_for(s,lambda r:r['windows'][0]['zoomed']==paneID and next(v['actual']['width']for v in r['windows'][0]['panes']if v['id']==paneID)>width*1.5,'Responder replay expanded actual native view')['windows'][0]
 sibling=next(v['id']for v in w['panes']if v['id']!=paneID)
 assert not d.exchange(s,dict(base,pane=sibling),check=False)['ok'],'Hidden responder accepted replay'
 replay(-.05)
 w=d.wait_for(s,lambda r:r['windows'][0]['zoomed']==''and abs(next(v['actual']['width']for v in r['windows'][0]['panes']if v['id']==paneID)-width)<1,'Responder replay restored actual native views')['windows'][0]
 for style,hide,reveal in [('left',-30,30),('right',30,-30)]:
  raw('tabStyle',window=wid,value=style)
  d.wait_for(s,lambda r:r['windows'][0]['tabStyle']==style,'Background sidebar style')
  for delta,expected in [(hide,False),(reveal,True)]:
   raw('gesture',window=wid,pane=paneID,action='sidebar',value='began',x=0,y=0)
   for _ in range(10):raw('gesture',window=wid,pane=paneID,action='sidebar',value='changed',x=delta,y=0)
   raw('gesture',window=wid,pane=paneID,action='sidebar',value='ended',x=0,y=0)
   w=d.wait_for(s,lambda r:r['windows'][0]['sidebarVisible']==expected,'Background sidebar replay')['windows'][0]
 e['sidebarResponderPassed']=True
 assert {v['id']:v['viewIdentity']for v in w['panes']}==identity
 assert not w['active'] and not w['key']
 assert next(v['trackpadEvents']for v in w['panes']if v['id']==paneID)>0
 e.update(contractRejectedInvalid=True,actualGeometryPassed=True,preservedNativeViews=True,remainedBackground=True,scenarioPassed=True)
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
 e.update(exitCode=p.returncode,socketRemoved=not(s/'control.sock').exists(),remainingChildren=sorted(children&d.live_pids()))
 e['passed']=bool(e.get('scenarioPassed'))and p.returncode==0 and e['socketRemoved']and not e['remainingChildren']
 (s/'responder-gestures-report.json').write_text(json.dumps(e,indent=2)+'\n')
 (ROOT/'.cache/responder-gestures-background-current.json').write_text(json.dumps(e,indent=2)+'\n')
 print({k:v for k,v in e.items()if k not in ['traceback','failureState']})
assert e['passed'],e.get('error','Background responder validation failed')
