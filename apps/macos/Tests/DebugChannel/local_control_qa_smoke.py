"""Brief foreground lease: same QA code sections in a re-signed private clone."""
import hashlib,importlib.util,json,os,plistlib,shutil,struct,subprocess,tempfile,time,uuid
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
QA=ROOT/'.cache/qa/FugueQA.app';helper=ROOT/'.cache/debug/local-control-foreground'
assert helper.stat().st_mtime>=(ROOT/'apps/macos/Tests/DebugChannel/LocalControlForeground.swift').stat().st_mtime
assert all(q.stat().st_mtime<=(QA/'Contents/MacOS/FugueQA').stat().st_mtime for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file())
previous=json.loads(subprocess.check_output([str(helper)],text=True));assert not previous['locked'],'Desktop locked; no foreground batch started'
folder=Path(tempfile.mkdtemp(prefix='fugue-qa-control-',dir='/tmp')).resolve();bundle=folder/'FugueControlQA.app';endpoint=None;domain='local.fugue.control-qa.'+uuid.uuid4().hex
p=None;registry=None;children=set();client_env={k:v for k,v in os.environ.items()if k not in ['FUGUE_SOCKET','FUGUE_CLI','FUGUE_PANE','FUGUE_SESSION']};report={'folder':str(folder),'domain':domain,'passed':False,'responses':[],'startedAt':time.time()}
def preferences(name):
 value=subprocess.run(['defaults','export',name,'-'],capture_output=True)
 return hashlib.sha256(value.stdout).hexdigest()if value.returncode==0 else None
baseline=preferences('local.fugue.qa')
def code_sections(binary):
 data=binary.read_bytes();header=struct.unpack_from('<8I',data);assert header[0]==0xfeedfacf
 result=[];position=32
 for _ in range(header[4]):
  command,size=struct.unpack_from('<II',data,position)
  if command==0x19:
   count=struct.unpack_from('<I',data,position+64)[0]
   for index in range(count):
    section=position+72+index*80;name=data[section:section+16].split(b'\0')[0].decode();segment=data[section+16:section+32].split(b'\0')[0].decode()
    length=struct.unpack_from('<Q',data,section+40)[0];offset=struct.unpack_from('<I',data,section+48)[0];flags=struct.unpack_from('<I',data,section+64)[0]
    if flags&255 not in [1,12,18]:result.append((segment,name,length,hashlib.sha256(data[offset:offset+length]).hexdigest()))
  position+=size
 return result
def admitted():
 value=json.loads(subprocess.check_output([str(helper),'inspect',str(p.pid)],text=True))
 assert value.get('ownedForeground')and not value['locked'],'Actual foreground loss; do not reacquire'
def call(verb,*args,cleanup=False):
 if not cleanup:admitted()
 value=subprocess.run([str(bundle/'Contents/Resources/bin/fugue'),verb,'--socket',str(endpoint),'--json',*args],capture_output=True,text=True,timeout=7,env=client_env)
 assert value.returncode==0,(verb,value.stdout,value.stderr)
 result=json.loads(value.stdout);report['responses'].append(result);return result
try:
 shutil.copytree(QA,bundle,symlinks=True);info=bundle/'Contents/Info.plist';value=plistlib.loads(info.read_bytes());value.update(CFBundleIdentifier=domain,CFBundleName='FugueControlQA',CFBundleDisplayName='Fugue Control QA');info.write_bytes(plistlib.dumps(value))
 subprocess.run(['codesign','--force','--deep','--sign','-',str(bundle)],check=True,capture_output=True)
 source_hash=hashlib.sha256((QA/'Contents/MacOS/FugueQA').read_bytes()).hexdigest();assert code_sections(QA/'Contents/MacOS/FugueQA')==code_sections(bundle/'Contents/MacOS/FugueQA');report.update(qaBinarySHA256=source_hash,binarySHA256=hashlib.sha256((bundle/'Contents/MacOS/FugueQA').read_bytes()).hexdigest(),codeSectionsUnchanged=True)
 config=folder/'init.lua';config.write_text('-- Owned QA context; do not load user config.\n')
 env={**os.environ,'SHELL':'/bin/sh','FUGUE_CONFIG':str(config),'FUGUE_SHELL_INTEGRATION':'0','HISTFILE':'/dev/null'}
 for key in ['ENV','BASH_ENV','FUGUE_SOCKET','FUGUE_CLI','FUGUE_PANE','FUGUE_SESSION']:env.pop(key,None)
 log=open(folder/'app.log','wb');p=subprocess.Popen([str(bundle/'Contents/MacOS/FugueQA'),'--cwd',str(folder)],env=env,stdout=log,stderr=subprocess.STDOUT);log.close();report['pid']=p.pid;endpoint=Path('/tmp')/('fugue-'+str(os.getuid()))/(str(p.pid)+'.sock');registry=endpoint.with_suffix('.json')
 end=time.monotonic()+8
 while time.monotonic()<end:
  assert p.poll()is None,'Owned QA app exited'
  front=json.loads(subprocess.check_output([str(helper),'inspect',str(p.pid)],text=True))
  if endpoint.exists()and front.get('ownedForeground'):break
  time.sleep(.04)
 else:raise AssertionError('QA did not establish foreground; no native input performed')
 report['foregroundStartedAt']=time.time()
 identity=call('whoami');original=identity['block_id']
 discovered=subprocess.run([str(bundle/'Contents/Resources/bin/fugue'),'whoami','--json'],capture_output=True,text=True,timeout=7,env=client_env)
 assert discovered.returncode==0 and json.loads(discovered.stdout)['block_id']==original,'Normal live-app discovery failed'
 report['defaultDiscoveryPassed']=True
 created=call('run','--','/usr/bin/printf','QA_CONTROL_OK\\n')
 end=time.monotonic()+5
 while time.monotonic()<end:
  captured=call('capture','-b',created['block_id'])
  if 'QA_CONTROL_OK'in captured['text']:break
  time.sleep(.04)
 else:raise AssertionError('QA command output missing')
 call('kill','-b',created['block_id'])
 # Hand the screen back only while this owned app still owns it.
 subprocess.run([str(helper),'restore',str(p.pid),str(previous['frontmostPID'])],check=True,capture_output=True)
 report['foregroundEndedAt']=time.time()
 children.update(d.descendants(p.pid));call('kill','-b',original,cleanup=True);p.wait(timeout=7)
 report.update(scenarioPassed=True,lastPaneKillAcknowledged=True,normalQAServerAndPackagedCLI=True)
except Exception as error:
 import traceback
 report.update(error=str(error),traceback=traceback.format_exc())
finally:
 if p:
  children.update(d.descendants(p.pid))
  if p.poll()is None:
   subprocess.run([str(helper),'restore',str(p.pid),str(previous['frontmostPID'])],capture_output=True)
   p.terminate()
   try:p.wait(timeout=7)
   except subprocess.TimeoutExpired:p.kill();p.wait(timeout=3)
  report['exitCode']=p.returncode
 end=time.monotonic()+3
 while children&d.live_pids()and time.monotonic()<end:time.sleep(.04)
 subprocess.run(['defaults','delete',domain],capture_output=True)
 subprocess.run(['/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister','-u',str(bundle)],capture_output=True)
 shutil.rmtree(bundle,ignore_errors=True)
 for base in ['Library/Application Support','Library/Caches','Library/Saved Application State']:
  generated=Path.home()/base/(domain+('.savedState'if base.endswith('State')else''))
  if generated.exists():shutil.rmtree(generated)
 report.update(publicSocketRemoved=endpoint is None or not endpoint.exists(),registryRemoved=registry is None or not registry.exists(),remainingChildren=sorted(children&d.live_pids()),originalQAPreferencesUnchanged=baseline==preferences('local.fugue.qa'),bundleRemoved=not bundle.exists(),finishedAt=time.time())
 report['passed']=bool(report.get('scenarioPassed'))and report.get('exitCode')==0 and report['publicSocketRemoved']and report['registryRemoved']and not report['remainingChildren']and report['originalQAPreferencesUnchanged']
 (folder/'qa-control-report.json').write_text(json.dumps(report,indent=2)+'\n');(ROOT/'.cache/local-control-qa-attempt.json').write_text(json.dumps(report,indent=2)+'\n')
 print({k:v for k,v in report.items()if k not in ['traceback','responses']})
assert report['passed'],report.get('error','QA control smoke failed')
