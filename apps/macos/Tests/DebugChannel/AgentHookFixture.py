"""Executes only this fixture's installed managed hook and generated skill entry."""
import json,os,re,select,subprocess,sys,time,tty
from pathlib import Path
tty.setraw(0);root=Path(sys.argv[1])
context=json.loads(subprocess.check_output([os.environ['FUGUE_CLI'],'whoami','--json'],text=True,timeout=5))
settings=json.loads((root/'.claude/settings.local.json').read_text())
hooks=[h for group in settings['hooks']['SessionStart']for h in group['hooks']if h.get('command','').endswith('# fugue-managed-session-start-v1')];assert len(hooks)==1
result=subprocess.run(['/bin/sh','-c',hooks[0]['command']],capture_output=True,text=True,timeout=6)
assert result.returncode==0 and all(context[k]in result.stdout for k in ['block_id','window_id','session_id'])
entry=(root/'.agents/skills/fugue/SKILL.md').read_text();command=re.search(r'```sh\n(.*?)\n```',entry,re.S)[1]
guide=subprocess.run(['/bin/sh','-c',command],capture_output=True,text=True,timeout=5)
assert guide.returncode==0 and '# Fugue'in guide.stdout and 'skill setup'in guide.stdout
temporary=root/'hook-result.pending';temporary.write_text(json.dumps({'context':context,'hookContext':result.stdout,'skillGuidePassed':True},indent=2)+'\n');temporary.replace(root/'hook-result.json')
os.write(1,b'AGENT_HOOK_AND_GUIDE_OK\r\n')
end=time.monotonic()+45
while time.monotonic()<end:
 if select.select([0],[],[],.1)[0]and not os.read(0,4096):break
