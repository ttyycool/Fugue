import importlib.util,json,os,subprocess,sys,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
mode='glass';d.require_interactive_desktop('--no-build' not in sys.argv,optimized=True)
helper=ROOT/'.cache/debug/glass-native-ui';source=ROOT/'apps/macos/Tests/DebugChannel/GlassNativeUI.swift'
if not helper.exists() or source.stat().st_mtime>helper.stat().st_mtime:subprocess.run(['swiftc',str(source),'-o',str(helper)],check=True)
s,p=d.launch(build=False,optimized=True);start=time.monotonic();children=set();e={'session':str(s),'pid':p.pid,'mode':mode,'passed':False}
def raw(op,**kw):return d.exchange(s,{'op':op,**kw})
def state():return raw('state',text='capture')['windows'][0]
def wait(fn,label):return d.wait_for(s,lambda r:bool(r['windows'])and fn(r['windows'][0]),label,timeout=6)['windows'][0]
def admitted():
 w=state()
 if not d.foreground_ready(w):raise RuntimeError('Owned editor foreground lost; input stopped')
 return w
def call(op,**kw):admitted();return raw(op,window=wid,**kw)

try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],capture_output=True,check=True)
 d.wait_for_foreground(s,state()['id']);w=admitted();wid=w['id'];children=d.descendants(p.pid)
 call('appearance',value='light')
 selection=w['themes'];selection['light']='lavender-postcard';call('theme',themes=selection)
 w=wait(lambda w:w['panes'][0].get('themeID')=='lavender-postcard','Theme painted')
 identity=w['panes'][0]['viewIdentity'];cell=w['panes'][0]['cellSize'];e['initialState']=w;e['cases']=[]
 valid={'format':'fugue-interface-appearance-v1','style':'classic','tintWithTheme':True,'paneGlass':False}
 for invalid in [{**valid,'extra':True},{**valid,'format':'future'},{**valid,'style':'unknown'},{**valid,'paneGlass':None},{**valid,'tintWithTheme':'true'}]:
  rejected=d.exchange(s,{'op':'interface','window':wid,'interface':invalid},check=False)
  assert rejected['ok']is False
 assert state()['interfaceAppearance']==valid
 e['invalidWireRequestsRejected']=True
 import base64,shlex
 fixture=r"""import os,tty,termios,time,select,json
old=termios.tcgetattr(0);tty.setraw(0);end=time.monotonic()+45;responses=[]
try:
 os.write(1,b'\x1b[2J\x1b[HGlass material sample\r\nDefault theme foreground\r\n\x1b[48;2;80;20;120mExplicit purple background\x1b[0m\r\n\x1b[31mRed\x1b[32m Green\x1b[34m Blue\x1b[0m\r\n')
 while time.monotonic()<end:
  os.write(1,b'\x1b]10;?\x07\x1b]11;?\x07')
  until=time.monotonic()+.15;data=b''
  while time.monotonic()<until:
   if select.select([0],[],[],.03)[0]:data+=os.read(0,4096)
  if data:responses.append(data.decode('utf-8','replace'));open(OUTPUT,'w').write(json.dumps(responses))
  if b'Z' in data:break
finally:termios.tcsetattr(0,termios.TCSANOW,old)
""".replace('OUTPUT',repr(str(s/'osc-responses.json')))
 command="python3 -c "+shlex.quote('import base64;exec(base64.b64decode('+repr(base64.b64encode(fixture.encode()).decode())+'))')+'\n'
 call('text',text=command);wait(lambda w:'Glass material sample'in w['panes'][0].get('viewport',''),'Raw PTY sample')
 def ui(mode):
  if mode!='capture':
   call('key',keyCode=43,text=',',modifiers=['command']);wait(lambda w:w['settingsWindow'].get('key'),'Settings key')
  result=subprocess.run([str(helper),str(p.pid),str(s/(str(len(e['cases']))+'-'+mode+'.json')),mode],capture_output=True,text=True,timeout=12)
  assert result.returncode==0,(result.stdout,result.stderr)
  w=wait(lambda w:not w['settingsVisible']and w['key'],'Terminal focus restored')
  if mode!='capture':
   d.wait_for_foreground(s,wid);time.sleep(.3)
   captured=subprocess.run([str(helper),str(p.pid),str(s/(str(len(e['cases']))+'-'+mode+'.json')),'capture'],capture_output=True,text=True,timeout=8)
   assert captured.returncode==0,(captured.stdout,captured.stderr)
  assert w['panes'][0]['viewIdentity']==identity and w['panes'][0]['cellSize']==cell
  assert w['panes'][0]['interfaceAppearance']==w['interfaceAppearance']
  from PIL import Image
  native=json.loads((s/(str(len(e['cases']))+'-'+mode+'.json')).read_text())
  sharp=Image.open(native['screenshot']).convert('RGB').tobytes().count(bytes([80,20,120]))
  assert sharp>1000,('Foreground/background were obscured by native material',mode,sharp)
  e['cases'].append({'sharpPurplePixelCount':sharp,'mode':mode,'interface':w['interfaceAppearance'],'materials':w['materials'],'native':json.loads((s/(str(len(e['cases']))+'-'+mode+'.json')).read_text())})
  return w
 ui('capture');w=ui('glass');assert w['interfaceAppearance']['style']=='glass'
 assert any(m['visible']and m['kind']=='liquidGlass'for m in w['materials'])
 w=ui('panes');assert w['interfaceAppearance']['paneGlass']is True
 w=ui('tint');assert w['interfaceAppearance']['tintWithTheme']is False
 w=ui('classic');assert w['interfaceAppearance']['paneGlass']is True and w['interfaceAppearance']['style']=='classic'
 w=ui('tint');assert w['interfaceAppearance']['tintWithTheme']is True
 assert not any(m['visible']and m['kind']in ['liquidGlass','visualEffect']for m in w['materials'])
 call('text',text='Z');wait(lambda w:w['panes'][0].get('program')=='bash','Raw PTY exit')
 responses=json.loads((s/'osc-responses.json').read_text());assert responses and all('rgb:f7f7/f4f4/fbfb'in r and 'rgb:4040/3737/4f4f'in r for r in responses),responses
 e['oscResponses']=responses;e['rawThemeStable']=True
 call('interface',interface={'format':'fugue-interface-appearance-v1','style':'glass','tintWithTheme':True,'paneGlass':True})
 e['motion']=[]
 for action,extra in [('split',{'axis':'columns'}),('zoom',{}),('zoom',{}),('closePane',{})]:
  result=call('sample',action=action,duration=.9,interval=.02,**extra);e['motion'].append(result)
  assert result['foregroundEligible']
  end=result['frames'][-1]['state']
  assert len(end['panes'])==(2 if action in ['split','zoom']else 1)
  for pane in end['panes']:
   if pane['presentationEligible']:
    target=end['canvas']if end['zoomed']==pane['id']else pane['target']
    assert abs(pane['actual']['width']-target['width'])<1 and abs(pane['actual']['height']+pane['headerHeight']-target['height'])<1
  assert any(p['viewIdentity']==identity and p['inputDocument']=='window'for p in end['panes'])
 call('find');call('text',text='Glass');w=wait(lambda w:any(p.get('searchQuery')=='Glass'for p in w['panes']),'Find query')
 call('key',keyCode=53,text='');wait(lambda w:not w['panes'][0].get('searchOpen'),'Find dismissed')
 e['finalState']=state();e['scenarioPassed']=True
 e['cadence']=[d.motion_cadence(m)for m in e['motion']]
except Exception as error:
 import traceback
 e.update(error=str(error),traceback=traceback.format_exc())
 try:e['failureState']=raw('state',text='capture')
 except Exception:pass
finally:
 children.update(d.descendants(p.pid))
 try:
  if p.poll()is None:raw('quit')
  p.wait(timeout=6)
 except Exception as error:
  e['cleanupError']=str(error)
  if p.poll()is None:p.terminate();p.wait(timeout=3)
 deadline=time.monotonic()+3
 while children&d.live_pids()and time.monotonic()<deadline:time.sleep(.05)
 e.update(exitCode=p.returncode,socketRemoved=not(s/'control.sock').exists(),remainingChildren=sorted(children&d.live_pids()),duration=time.monotonic()-start)
 e['passed']=bool(e.get('scenarioPassed'))and p.returncode==0 and e['socketRemoved']and not e['remainingChildren']
 Path('.cache/glass-native.json').write_text(json.dumps(e,indent=2)+'\n')
 print(json.dumps({k:v for k,v in e.items()if k not in ['failureState','initialState','finalState','motion']},indent=2))
assert e['passed']
