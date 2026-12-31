"""One lease: real Settings, OSC from a PTY, activity policies and final cleanup."""
import hashlib,importlib.util,json,os,plistlib,shlex,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop(False,optimized=True)
assert all(q.stat().st_mtime<=d.APP.stat().st_mtime for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file()),'Stale candidate'
for binary,source in [('settings-navigation-ui','SettingsNavigationNativeUI.swift'),('notification-activity-ui','NotificationActivityNativeUI.swift')]:assert (ROOT/'.cache/debug'/binary).stat().st_mtime>=(ROOT/'apps/macos/Tests/DebugChannel'/source).stat().st_mtime,'Compile helpers before foreground'
s,p=d.launch(build=False,optimized=True);children=set();report={'session':str(s),'pid':p.pid,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'passed':False,'startedAt':time.time(),'phases':[]}
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
def active():
 w=state();panel=w.get('settingsWindow',{})
 assert d.foreground_ready(w)or(w.get('active')and panel.get('key')and panel.get('visible')),'Owned foreground lost; do not reacquire'
def key(code,text,flags=[]):active();raw('key',window=wid,keyCode=code,text=text,modifiers=flags)
def settings(mode):
 key(43,',',['command']);wait(lambda w:w['settingsWindow'].get('key'),'Settings ready');active();output=s/(mode+'.json')
 r=subprocess.run([str(ROOT/'.cache/debug/settings-navigation-ui'),str(p.pid),str(output),mode],capture_output=True,text=True,timeout=30)
 v=json.loads(output.read_text());v.update(helperExit=r.returncode,stdout=r.stdout,stderr=r.stderr);report['phases'].append(v);assert r.returncode==0 and v['passed'],v
 return wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Settings returned')
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 w=settings('notifications-main');assert w['notifications']['position']=='top-left'and not w['notifications']['playSounds']and not w['notifications']['includeIdleProcesses']
 command='/usr/bin/python3 -u '+shlex.quote(str(ROOT/'apps/macos/Tests/DebugChannel/NotificationFixture.py'))+'\n';active();raw('text',window=wid,text=command)
 w=wait(lambda w:w['notificationRequestCount']==1 and w['activityDockBadgeCount']==1,'Real OSC and status callbacks')
 assert w['lastTerminalNotification']['title']=='Fugue Notification Probe'and w['lastTerminalNotification']['body']=='Owned local notification'
 assert w['activityEntryCount']==1 and w['dockBadgeLabel']=='1'
 original=w['panes'][0]['id'];assert next(v for v in w['panes']if v['id']==original)['tabAttentionState']==3
 w=settings('notifications-policy');assert not w['notifications']['terminalNotifications']and w['activityEntryCount']==2 and w['activityDockBadgeCount']==0 and w['dockBadgeLabel']==''
 assert next(v for v in w['panes']if v['id']==original)['tabAttentionState']==-1
 key(45,'n');time.sleep(.2);assert state()['notificationRequestCount']==1,'Disabled OSC notification was routed'
 key(47,'.',['command']);wait(lambda w:w['activityVisible'],'Activity popup opened')
 output=s/'activity-rows.json';r=subprocess.run([str(ROOT/'.cache/debug/notification-activity-ui'),str(p.pid),str(output)],capture_output=True,text=True,timeout=8)
 v=json.loads(output.read_text());v.update(helperExit=r.returncode,stdout=r.stdout,stderr=r.stderr);report['phases'].append(v);assert r.returncode==0 and v['passed'],v
 wait(lambda w:d.foreground_ready(w)and not w['activityVisible'],'Activity returned focus')
 scope=raw('hello')['preferencesScope'];saved=plistlib.loads(subprocess.run(['defaults','export',scope,'-'],capture_output=True,check=True).stdout)
 assert json.loads(saved['notifications'])==state()['notifications']
 report.update(runtimePassed=True,persistencePassed=True,osPermissionRequested=False,osBannerDeliveryProven=False,scenarioPassed=True)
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
 (s/'notifications-report.json').write_text(json.dumps(report,indent=2)+'\n');(ROOT/'.cache/notifications-current-attempt.json').write_text(json.dumps(report,indent=2)+'\n')
 if report['passed']:(ROOT/'.cache/notifications-batch.json').write_text(json.dumps(report,indent=2)+'\n')
 print({k:v for k,v in report.items()if k not in ['failureState','traceback','phases']})
assert report['passed'],report.get('error','Notification batch failed')
