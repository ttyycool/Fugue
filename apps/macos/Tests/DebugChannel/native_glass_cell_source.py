import importlib.util,json,os,shlex,subprocess,sys,time
from pathlib import Path
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
spec=importlib.util.spec_from_file_location('d',ROOT/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
d.require_interactive_desktop('--no-build'not in sys.argv,optimized=True)
helper=ROOT/'.cache/debug/glass-native-ui';source=ROOT/'apps/macos/Tests/DebugChannel/GlassNativeUI.swift'
if not helper.exists()or source.stat().st_mtime>helper.stat().st_mtime:subprocess.run(['swiftc',str(source),'-o',str(helper)],check=True)
s,p=d.launch(build=False,optimized=True);children=set();started=time.monotonic();e={'session':str(s),'pid':p.pid,'passed':False,'cases':[]}
def raw(op,**kw):return d.exchange(s,{'op':op,**kw})
def state():return raw('state',text='capture')['windows'][0]
def admitted():
 w=state()
 if not d.foreground_ready(w):raise RuntimeError('Owned foreground lost; input/capture stopped')
 return w
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],capture_output=True,check=True)
 wid=state()['id'];d.wait_for_foreground(s,wid);admitted();raw('appearance',window=wid,value='light')
 selection=state()['themes'];selection['light']='lavender-postcard';raw('theme',window=wid,themes=selection)
 raw('interface',window=wid,interface={'format':'fugue-interface-appearance-v1','style':'glass','tintWithTheme':False,'paneGlass':False})
 w=d.wait_for(s,lambda r:r['windows'][0]['panes'][0].get('themeID')=='lavender-postcard'and r['windows'][0]['panes'][0].get('interfaceAppearance',{}).get('style')=='glass','Mounted fixture theme/interface')['windows'][0]
 identity=w['panes'][0]['viewIdentity'];cell=w['panes'][0]['cellSize'];control=s/'cell-control';children=d.descendants(p.pid)
 command='python3 -u '+shlex.quote(str(ROOT/'apps/macos/Tests/DebugChannel/GlassCellFixture.py'))+' '+shlex.quote(str(control))+'\n'
 admitted();raw('text',window=wid,text=command)
 d.wait_for(s,lambda r:r['windows'][0]['panes'][0].get('viewport','').startswith('FUGUE_CELL_COLOR_SOURCE_READY'),'Executed cell fixture')
 from PIL import Image
 for phase in ['default','oscSame','resetOSC']:
  admitted()
  if phase!='default':
   control.write_text(phase);deadline=time.monotonic()+3
   while not Path(str(control)+'.ack').exists()or Path(str(control)+'.ack').read_text()!=phase:
    admitted()
    if time.monotonic()>deadline:raise RuntimeError('Fixture phase deadline')
    time.sleep(.03)
  result=subprocess.run([str(helper),str(p.pid),str(s/(phase+'.json')),'capture'],capture_output=True,text=True,timeout=8)
  assert result.returncode==0,(result.stdout,result.stderr)
  w=admitted();pane=w['panes'][0];assert pane['viewIdentity']==identity and pane['cellSize']==cell
  native=json.loads((s/(phase+'.json')).read_text());im=Image.open(native['screenshot']).convert('RGB');scale=im.width/w['content']['width'];observed={}
  for row,name,expected in [(3,'default',None),(5,'rgb-same',(247,244,251)),(7,'palette-same',(247,244,251)),(9,'inverse',(64,55,79)),(11,'rgb-other',(80,20,120))]:
   x=pane['actual']['x']+pane['firstCell']['x']+40*cell['width']+cell['width']/2
   y=pane['actual']['y']+pane['firstCell']['y']+(row-1)*cell['height']+cell['height']/2
   color=im.getpixel((int(x*scale),int(y*scale)));observed[name]=color
   if expected is None:assert max(abs(a-b)for a,b in zip(color,(247,244,251)))>2,('Default material unexpectedly matched theme background',color)
   else:assert max(abs(a-b)for a,b in zip(color,expected))<=1,(phase,name,color,expected)
  e['cases'].append({'phase':phase,'native':native,'pixels':observed,'interface':w['interfaceAppearance']})
 e['scenarioPassed']=True
except Exception as error:
 import traceback
 e.update(error=str(error),traceback=traceback.format_exc())
 try:e['failureState']=raw('state',text='capture')
 except Exception:pass
finally:
 children.update(d.descendants(p.pid))
 try:raw('quit');p.wait(timeout=6)
 except Exception as error:
  e['cleanupError']=str(error)
  if p.poll()is None:p.terminate();p.wait(timeout=3)
 deadline=time.monotonic()+3
 while children&d.live_pids()and time.monotonic()<deadline:time.sleep(.05)
 e.update(exitCode=p.returncode,socketRemoved=not(s/'control.sock').exists(),remainingChildren=sorted(children&d.live_pids()),duration=time.monotonic()-started)
 e['passed']=bool(e.get('scenarioPassed'))and e['exitCode']==0 and e['socketRemoved']and not e['remainingChildren']
 (s/'cell-source-evidence.json').write_text(json.dumps(e,indent=2)+'\n')
 Path('.cache/glass-cell-source-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:Path('.cache/glass-cell-source-native.json').write_text(json.dumps(e,indent=2)+'\n')
 print(json.dumps({k:v for k,v in e.items()if k!='failureState'},indent=2))
assert e['passed']
