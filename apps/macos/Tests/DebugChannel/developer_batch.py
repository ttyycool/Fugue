"""One lease for developer copy/gating and an actual outdated-integration update."""
import hashlib,importlib.util,json,os,plistlib,subprocess,time,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop(False,optimized=True)
assert all(q.stat().st_mtime<=d.APP.stat().st_mtime for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file()),'Stale candidate'
assert (ROOT/'.cache/debug/settings-navigation-ui').stat().st_mtime>=(ROOT/'apps/macos/Tests/DebugChannel/SettingsNavigationNativeUI.swift').stat().st_mtime
CLI=ROOT/'.cache/debug/FugueDebug.app/Contents/Resources/bin/fugue';s,p=d.launch(build=False,optimized=True);children=set();report={'session':str(s),'pid':p.pid,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'passed':False,'startedAt':time.time(),'phases':[]}
def raw(op,**fields):return d.exchange(s,{'op':op,**fields})
def state():return raw('state')['windows'][0]
def active():
 w=state();assert d.foreground_ready(w)or(w.get('active')and w.get('settingsWindow',{}).get('key')),'Actual foreground loss; do not reacquire'
def settings(mode):
 active();raw('key',window=wid,keyCode=43,text=',',modifiers=['command']);d.wait_for(s,lambda v:v['windows'][0]['settingsWindow'].get('key'),'Settings key');output=s/(mode+'.json')
 r=subprocess.run([str(ROOT/'.cache/debug/settings-navigation-ui'),str(p.pid),str(output),mode],capture_output=True,text=True,timeout=25);value=json.loads(output.read_text());value.update(exit=r.returncode,stdout=r.stdout,stderr=r.stderr);report['phases'].append(value);assert r.returncode==0 and value['passed'],value
 d.wait_for(s,lambda v:d.foreground_ready(v['windows'][0])and not v['windows'][0]['settingsVisible'],'Settings returned');return value
def cli(*args):
 active();r=subprocess.run([str(CLI),*args],capture_output=True,text=True,cwd=s,timeout=8);assert r.returncode==0,(args,r.stdout,r.stderr);return json.loads(r.stdout)
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 if sys.argv[1:]==['--visual-only']:
  settings('developer-scrolled-visual');report.update(scenarioPassed=True,visualOnly=True)
 else:
  details=settings('developer-details');endpoint=details['copiedEndpoint']
  identity=cli('whoami','--socket',endpoint,'--json');assert identity['app_pid']==p.pid
  assert not state()['developer']['enabled']
  scope=raw('hello')['preferencesScope'];saved=plistlib.loads(subprocess.run(['defaults','export',scope,'-'],capture_output=True,check=True).stdout);assert json.loads(saved['developer'])==state()['developer']
  cli('skill','setup','--project','--agent','claude','--json');skill=s/'.claude/skills/fugue/SKILL.md';skill.write_text(skill.read_text()+'\nprevious installed revision\n')
  status=cli('skill','status','--project','--json');assert next(a for a in status['harnesses']if a['id']=='claude')['items'][0]['state']=='outdated'
  settings('agent-integrations-update')
  status=cli('skill','status','--project','--json');assert all(i['state']in ['current','unsupported']for a in status['harnesses']for i in a['items'])
  cli('skill','remove','--project','--json')
  report.update(scenarioPassed=True,copiedEndpointAcceptedByCLI=True,developerGateAndPersistence=True,copyDetailsPassed=details['copiedDetailsPassed'],actualIntegrationUpdate=True)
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
 while children&d.live_pids()and time.monotonic()<end:time.sleep(.04)
 report.update(exitCode=p.returncode,socketsRemoved=not(s/'control.sock').exists()and not(s/'local.sock').exists(),remainingChildren=sorted(children&d.live_pids()),finishedAt=time.time())
 report['passed']=bool(report.get('scenarioPassed'))and p.returncode==0 and report['socketsRemoved']and not report['remainingChildren']
 (s/'developer-report.json').write_text(json.dumps(report,indent=2)+'\n');(ROOT/('.cache/developer-visual-attempt.json'if sys.argv[1:]==['--visual-only']else'.cache/developer-current-attempt.json')).write_text(json.dumps(report,indent=2)+'\n')
 print({k:v for k,v in report.items()if k not in ['failureState','traceback','phases']})
assert report['passed'],report.get('error','Developer batch failed')
