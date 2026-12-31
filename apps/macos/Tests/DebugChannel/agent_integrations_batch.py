"""One foreground app: actual integration controls and installed hook in a PTY."""
import hashlib,importlib.util,json,os,subprocess,time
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
 w=state();assert d.foreground_ready(w)or(w.get('active')and w.get('settingsWindow',{}).get('key')),'Foreground lost; do not reacquire'
def key(code,text,flags=[]):active();raw('key',window=wid,keyCode=code,text=text,modifiers=flags)
def settings(mode):
 key(43,',',['command']);d.wait_for(s,lambda v:v['windows'][0]['settingsWindow'].get('key'),'Settings key');output=s/(mode+'.json')
 r=subprocess.run([str(ROOT/'.cache/debug/settings-navigation-ui'),str(p.pid),str(output),mode],capture_output=True,text=True,timeout=25)
 value=json.loads(output.read_text());value.update(exit=r.returncode,stdout=r.stdout,stderr=r.stderr);report['phases'].append(value);assert r.returncode==0 and value['passed'],value
 d.wait_for(s,lambda v:d.foreground_ready(v['windows'][0])and not v['windows'][0]['settingsVisible'],'Settings returned')
def cli(*args):
 active();r=subprocess.run([str(CLI),*args],capture_output=True,text=True,cwd=s,timeout=8);assert r.returncode==0,(args,r.stdout,r.stderr);return json.loads(r.stdout)
try:
 for name in ['.claude','.codex']:(s/name).mkdir(exist_ok=True)
 original={'keep':True,'hooks':{'SessionStart':[{'hooks':[{'type':'command','command':'printf existing'}]}]}}
 settings_path=s/'.claude/settings.local.json';settings_path.write_text(json.dumps(original))
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],check=True,capture_output=True);wid=state()['id'];d.wait_for_foreground(s,wid)
 settings('agent-integrations-enable')
 status=cli('skill','status','--project','--json');assert all(item['state']in ['current','unsupported']for a in status['harnesses']for item in a['items'])
 report['status']=status
 sessions=cli('ls','--socket',str(s/'local.sock'),'--json')['sessions'];sid=sessions[0]['session_id']
 created=cli('run','--socket',str(s/'local.sock'),'-s',sid,'--json','--','/usr/bin/python3','-u',str(ROOT/'apps/macos/Tests/DebugChannel/AgentHookFixture.py'),str(s))
 d.wait_for(s,lambda v:(s/'hook-result.json').exists(),'Installed SessionStart and guide execution')
 hook=json.loads((s/'hook-result.json').read_text());assert hook['context']['block_id']==created['block_id'];report['hook']=hook
 cli('kill','--socket',str(s/'local.sock'),'-b',created['block_id'],'--json')
 settings('agent-integrations-remove')
 assert json.loads(settings_path.read_text())==original
 assert not(s/'.agents/skills/fugue/SKILL.md').exists()and not(s/'.claude/skills/fugue/SKILL.md').exists()
 assert not state()['agentIntegrations']['enabled']
 report.update(scenarioPassed=True,actualSettingsInstallRemove=True,installedSessionStartContext=True,dynamicSkillGuide=True,foreignHookPreserved=True)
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
 report.update(exitCode=p.returncode,socketsRemoved=not(s/'control.sock').exists()and not(s/'local.sock').exists(),remainingChildren=sorted(children&d.live_pids()),finishedAt=time.time())
 report['passed']=bool(report.get('scenarioPassed'))and p.returncode==0 and report['socketsRemoved']and not report['remainingChildren']
 (s/'agent-integrations-report.json').write_text(json.dumps(report,indent=2)+'\n');(ROOT/'.cache/agent-integrations-current-attempt.json').write_text(json.dumps(report,indent=2)+'\n')
 print({k:v for k,v in report.items()if k not in ['failureState','traceback','phases','status','hook']})
assert report['passed'],report.get('error','Agent batch failed')
