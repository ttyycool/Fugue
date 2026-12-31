"""One background app: real public CLI, exact argv, VT keys, layout and cleanup."""
import hashlib,importlib.util,json,os,subprocess,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
CLI=ROOT/'.cache/debug/FugueDebug.app/Contents/Resources/bin/fugue'
assert all(q.stat().st_mtime<=d.APP.stat().st_mtime for q in (ROOT/'apps/macos/Sources').rglob('*')if q.is_file()),'Stale candidate'
s,p=d.launch(build=False,optimized=True,background=True);children=set();report={'session':str(s),'pid':p.pid,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'passed':False,'startedAt':time.time(),'responses':[]}
def call(verb,*args,json_output=True,check=True):
 argv=[str(CLI),verb,'--socket',str(s/'local.sock')]+(['--json']if json_output else[])+list(args)
 result=subprocess.run(argv,capture_output=True,text=True,timeout=7)
 if check:assert result.returncode==0,(argv,result.returncode,result.stdout,result.stderr)
 value=json.loads(result.stdout)if json_output and result.returncode==0 else result
 if json_output and result.returncode==0:report['responses'].append(value)
 return value
def wait(fn,label):
 end=time.monotonic()+8
 while time.monotonic()<end:
  value=fn()
  if value:return value
  assert p.poll()is None,'Owned app exited';time.sleep(.04)
 raise AssertionError(label)
def capture(block):return call('capture','-b',block)['text']
try:
 listing=call('ls');assert len(listing['sessions'])==1
 original=listing['sessions'][0]['windows'][0]['blocks'][0]['block_id'];session=listing['sessions'][0]['session_id']
 context_file=s/'context.json';literal='literal $HOME; $(printf wrong) 你好'
 created=call('run','-s',session,'--','/usr/bin/python3','-u',str(ROOT/'apps/macos/Tests/DebugChannel/LocalControlFixture.py'),str(context_file),literal)
 target=created['block_id'];wait(lambda:'CONTEXT_OK'in capture(target),'Owned program context')
 context=json.loads(context_file.read_text());assert context['argument']==literal and context['context']['block_id']==target
 assert Path(context['socket'])==s/'local.sock'and Path(context['cli'])==CLI
 sent='text 你好 $HOME';call('send','-b',target,sent)
 expected=sent.encode().hex();wait(lambda:'RXHEX='+expected in capture(target),'Literal PTY input')
 call('send-key','-b',target,'up');expected+='1b4f41';wait(lambda:'RXHEX='+expected in capture(target),'VT application-cursor encoding')
 call('send-key','-b',target,'ctrl+c');expected+='03';wait(lambda:'RXHEX='+expected in capture(target),'Control-C in raw PTY')
 call('send-key','-b',target,'enter');expected+='0d';wait(lambda:'RXHEX='+expected in capture(target),'Enter in raw PTY')
 extra=call('split','-b',target,'--split','right','--','/usr/bin/tail','-f','/dev/null')
 inspected=call('session','inspect',session);tabs=inspected['sessions'][0]['windows'];selected=next(v for v in tabs if v['window_id']==created['window_id'])
 assert len(selected['blocks'])==2 and selected['layout']['type']=='split'and selected['layout']['axis']=='columns'
 call('zoom','-b',target,'--on');inspected=call('window','ls','-w',created['window_id']);assert inspected['windows'][0]['zoomed_block_id']==target
 call('zoom','-b',target,'--off');assert call('window','ls','-w',created['window_id'])['windows'][0]['zoomed_block_id']is None
 # Invalid/stale commands must not fall back to the focused terminal.
 bad=call('capture','-b','block:11111111-1111-1111-1111-111111111111',check=False);assert bad.returncode!=0
 call('kill','-b',extra['block_id']);call('kill','-b',target)
 blocks=call('block','ls')['blocks'];assert [v['block_id']for v in blocks]==[original]
 guide=subprocess.run([str(CLI),'skill','show'],capture_output=True,text=True,timeout=5);assert guide.returncode==0 and 'FUGUE_PANE'in guide.stdout
 report.update(scenarioPassed=True,backgroundOnly=True,actualInheritedCLIContext=True,exactArgv=True,literalInput=True,vtApplicationCursorAndControlKeys=True,splitZoomClose=True,staleTargetRejected=True,acceptedUnrelatedSuitesReplayed=False)
except Exception as error:
 import traceback
 report.update(error=str(error),traceback=traceback.format_exc())
 try:report['failureState']=d.exchange(s,{'op':'state','text':'capture'})
 except Exception:pass
finally:
 children.update(d.descendants(p.pid))
 try:d.exchange(s,{'op':'quit'});p.wait(timeout=6)
 except Exception as error:
  report['cleanupError']=str(error)
  if p.poll()is None:p.terminate();p.wait(timeout=3)
 end=time.monotonic()+3
 while children&d.live_pids()and time.monotonic()<end:time.sleep(.05)
 report.update(exitCode=p.returncode,debugSocketRemoved=not(s/'control.sock').exists(),publicSocketRemoved=not(s/'local.sock').exists(),remainingChildren=sorted(children&d.live_pids()),finishedAt=time.time())
 report['passed']=bool(report.get('scenarioPassed'))and p.returncode==0 and report['debugSocketRemoved']and report['publicSocketRemoved']and not report['remainingChildren']
 (s/'local-control-report.json').write_text(json.dumps(report,indent=2)+'\n');(ROOT/'.cache/local-control-current-attempt.json').write_text(json.dumps(report,indent=2)+'\n')
 print({k:v for k,v in report.items()if k not in ['failureState','traceback','responses']})
assert report['passed'],report.get('error','Local control batch failed')
