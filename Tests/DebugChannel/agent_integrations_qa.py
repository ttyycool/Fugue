"""One filesystem batch through packaged QA CLI, including a quoted app path."""
import hashlib,json,os,re,shutil,subprocess,tempfile,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[2];QA=ROOT/'.cache/qa/FugueQA.app'
folder=Path(tempfile.mkdtemp(prefix='fugue-agent-cli-',dir='/tmp')).resolve();app=folder/"Fugue App's.app";project=folder/'project';project.mkdir();report={'folder':str(folder),'passed':False,'responses':[],'startedAt':time.time()}
env={k:v for k,v in os.environ.items()if k not in ['FUGUE_CLI','FUGUE_SOCKET','FUGUE_PANE','FUGUE_SESSION']}
def call(action,*args,expected=0):
 p=subprocess.run([str(app/'Contents/Resources/bin/fugue'),'skill',action,'--project','--json',*args],cwd=project,env=env,capture_output=True,text=True,timeout=8)
 assert p.returncode==expected,(p.returncode,p.stdout,p.stderr)
 value=json.loads(p.stdout);report['responses'].append(value);return value
try:
 shutil.copytree(QA,app,symlinks=True);assert (app/'Contents/MacOS/FugueQA').read_bytes()==(QA/'Contents/MacOS/FugueQA').read_bytes();report['binarySHA256']=hashlib.sha256((QA/'Contents/MacOS/FugueQA').read_bytes()).hexdigest()
 (project/'.claude').mkdir();settings=project/'.claude/settings.local.json';original={'unrelated':42,'hooks':{'Stop':[{'hooks':[{'type':'command','command':'printf keep'}]}]}};settings.write_text(json.dumps(original))
 agents=['--agent','claude','--agent','codex','--agent','agy']
 call('setup',*agents,'--dry-run');assert not(project/'.agents').exists()
 call('setup',*agents);again=call('setup',*agents);assert all(s['change']in ['unchanged','skipped']for s in again['steps'])
 status=call('status');assert all(i['state']in ['current','unsupported']for a in status['harnesses']for i in a['items'])and all(not a['session_naming']for a in status['harnesses'])
 skill=project/'.agents/skills/fugue/SKILL.md';text=skill.read_text();script=re.search(r'```sh\n(.*?)\n```',text,re.S)[1]
 p=subprocess.run(['/bin/sh','-c',script],cwd=project,env=env,capture_output=True,text=True,timeout=6);assert p.returncode==0 and '# Fugue'in p.stdout and 'Rename the workspace only when the user asks'in p.stdout
 call('setup',*agents,'--session-naming');preserved=call('setup',*agents);assert all(s['change']in ['unchanged','skipped']for s in preserved['steps'])
 status_on=call('status');assert all(a['session_naming']for a in status_on['harnesses'])
 script_on=re.search(r'```sh\n(.*?)\n```',skill.read_text(),re.S)[1]
 p_on=subprocess.run(['/bin/sh','-c',script_on],cwd=project,env=env,capture_output=True,text=True,timeout=6);assert p_on.returncode==0 and "Give the workspace a label describing the user's task"in p_on.stdout
 show_on=subprocess.run([str(app/'Contents/Resources/bin/fugue'),'skill','show','--session-naming=true'],cwd=project,env=env,capture_output=True,text=True,timeout=6);assert show_on.returncode==0 and show_on.stdout==p_on.stdout
 call('setup','--session-naming=false',*agents);assert all(not a['session_naming']for a in call('status')['harnesses'])
 bad_opt=subprocess.run([str(app/'Contents/Resources/bin/fugue'),'skill','status','--project','--session-naming'],cwd=project,env=env,capture_output=True,text=True,timeout=6);assert bad_opt.returncode!=0
 document=json.loads(settings.read_text());hook=next(h for g in document['hooks']['SessionStart']for h in g['hooks']if h['command'].endswith('# fugue-managed-session-start-v1'));report['generatedHook']=hook
 p=subprocess.run(['/bin/sh','-c',hook['command']],cwd=project,env=env,capture_output=True,text=True,timeout=6);assert p.returncode==0 and p.stdout==''
 validation=subprocess.run([str(ROOT/'.cache/schema-validation-venv/bin/python'),'/Users/developer/.codex/skills/.system/skill-creator/scripts/quick_validate.py',str(skill.parent)],capture_output=True,text=True,timeout=6);assert validation.returncode==0,(validation.stdout,validation.stderr);report['skillValidation']=validation.stdout.strip()
 call('remove');assert json.loads(settings.read_text())==original
 assert not skill.exists()
 foreign=project/'.claude/skills/fugue/SKILL.md';foreign.parent.mkdir(parents=True,exist_ok=True);foreign.write_text('foreign skill')
 call('setup','--agent','claude',expected=1);assert foreign.read_text()=='foreign skill'
 call('setup','--agent','claude','--force');assert '<!-- Installed by fugue skill setup. -->'in foreign.read_text()
 call('remove');assert json.loads(settings.read_text())==original
 report.update(scenarioPassed=True,exactQABinary=True,quotedAppPath=True,idempotence=True,dryRun=True,sessionNamingPreserveAndToggle=True,dynamicGuideFallback=True,outsideFugueHookSilent=True,foreignConflictAndExplicitForce=True,foreignSettingsPreserved=True)
except Exception as error:
 import traceback
 report.update(error=str(error),traceback=traceback.format_exc())
finally:
 shutil.rmtree(app,ignore_errors=True);shutil.rmtree(project,ignore_errors=True)
 report.update(ownedAppAndProjectRemoved=not app.exists()and not project.exists(),finishedAt=time.time());report['passed']=bool(report.get('scenarioPassed'))and report['ownedAppAndProjectRemoved']
 (folder/'agent-qa-report.json').write_text(json.dumps(report,indent=2)+'\n');(ROOT/'.cache/agent-integrations-qa-attempt.json').write_text(json.dumps(report,indent=2)+'\n')
 print({k:v for k,v in report.items()if k not in ['responses','generatedHook','traceback']})
assert report['passed'],report.get('error','Agent QA failed')
