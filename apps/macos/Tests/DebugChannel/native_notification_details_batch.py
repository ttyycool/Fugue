"""One foreground lease for all state-policy pages, sound choices and live effects."""
import hashlib,importlib.util,json,os,plistlib,shlex,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop(False,optimized=True)
assert all(q.stat().st_mtime<=d.APP.stat().st_mtime for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file()),'Stale candidate'
assert (ROOT/'.cache/debug/settings-navigation-ui').stat().st_mtime>=(ROOT/'apps/macos/Tests/DebugChannel/SettingsNavigationNativeUI.swift').stat().st_mtime,'Compile helper first'
s,p=d.launch(build=False,optimized=True);children=set();report={'session':str(s),'pid':p.pid,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'passed':False,'startedAt':time.time(),'phases':[]}
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def wait(fn,label):return d.wait_for(s,lambda r:fn(r['windows'][0]),label)['windows'][0]
def active():
 w=state();assert d.foreground_ready(w)or(w.get('active')and w.get('settingsWindow',{}).get('key')),'Owned foreground lost; do not reacquire'
def key(code,text,flags=[]):active();raw('key',window=wid,keyCode=code,text=text,modifiers=flags)
def settings(mode):
 key(43,',',['command']);wait(lambda w:w['settingsWindow'].get('key'),'Settings ready');active();output=s/(mode+'.json')
 r=subprocess.run([str(ROOT/'.cache/debug/settings-navigation-ui'),str(p.pid),str(output),mode],capture_output=True,text=True,timeout=35)
 v=json.loads(output.read_text());v.update(helperExit=r.returncode,stdout=r.stdout,stderr=r.stderr);report['phases'].append(v);assert r.returncode==0 and v['passed'],v
 return wait(lambda w:d.foreground_ready(w)and not w['settingsVisible'],'Settings returned')
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 w=settings('notifications-details')
 assert w['activitySoundRequestCount']==4 and w['lastActivitySound']=='ready'
 assert all(v['soundChoice']=='ready'for v in w['notifications']['policies'].values())
 assert not w['notifications']['policies']['blocked']['enabled']
 active();raw('text',window=wid,text='/usr/bin/python3 -u '+shlex.quote(str(ROOT/'apps/macos/Tests/DebugChannel/NotificationFixture.py'))+'\n')
 w=wait(lambda w:w['notificationRequestCount']==1 and w['activityEntryCount']==1,'Disabled live state filtered')
 assert w['activityDockBadgeCount']==0 and w['activitySoundRequestCount']==4 and w['panes'][0]['tabAttentionState']==-1
 w=settings('notifications-enable')
 assert w['activityEntryCount']==2 and w['activityDockBadgeCount']==1 and w['activitySoundRequestCount']==4 and w['notificationRequestCount']==1
 key(13,'w');wait(lambda w:w['activitySoundRequestCount']==5,'Selected Working sound')
 key(11,'b');w=wait(lambda w:w['activitySoundRequestCount']==6 and w['notificationRequestCount']==2,'Selected Blocked sound')
 assert w['lastActivitySound']=='ready'and w['activityDockBadgeCount']==1 and w['dockBadgeLabel']=='1'
 scope=raw('hello')['preferencesScope'];saved=plistlib.loads(subprocess.run(['defaults','export',scope,'-'],capture_output=True,check=True).stdout)
 assert json.loads(saved['notifications'])==w['notifications']
 report.update(scenarioPassed=True,allFourPolicyPagesPassed=True,actualPTYEnabledFilteringPassed=True,selectedSoundRequestsPassed=True,persistencePassed=True,osPermissionRequested=False,osBannerDeliveryProven=False)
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
 (s/'notification-details-report.json').write_text(json.dumps(report,indent=2)+'\n');(ROOT/'.cache/notification-details-current-attempt.json').write_text(json.dumps(report,indent=2)+'\n')
 print({k:v for k,v in report.items()if k not in ['failureState','traceback','phases']})
assert report['passed'],report.get('error','Notification detail batch failed')
