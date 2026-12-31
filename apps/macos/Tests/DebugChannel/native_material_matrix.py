import argparse,hashlib,importlib.util,json,os,shlex,subprocess,time,sys
from pathlib import Path
from PIL import Image
root=Path(__file__).resolve().parents[4];os.chdir(root);spec=importlib.util.spec_from_file_location('d',root/'scripts/fugue-debug.py');d=importlib.util.module_from_spec(spec);spec.loader.exec_module(d)
parser=argparse.ArgumentParser();parser.add_argument('appearance',choices=['light','dark']);parser.add_argument('--no-build',action='store_true');args=parser.parse_args();appearanceOnly=args.appearance
d.require_interactive_desktop(not args.no_build,optimized=True)
helper=root/'.cache/debug/material-matrix-ui';source=root/'apps/macos/Tests/DebugChannel/MaterialMatrixNativeUI.swift'
if not helper.exists()or source.stat().st_mtime>helper.stat().st_mtime:subprocess.run(['swiftc',str(source),'-o',str(helper)],check=True)
s,p=d.launch(build=False,optimized=True);children=set();started=time.monotonic();e={'session':str(s),'pid':p.pid,'binarySHA256':hashlib.sha256(d.APP.read_bytes()).hexdigest(),'samples':[],'passed':False}
def raw(op,**kw):return d.exchange(s,{'op':op,**kw})
def state():return raw('state',text='capture')['windows'][0]
def admitted(settings=False):
 w=state();ok=w['active']and w['visible']and w['occlusionVisible']and(w['settingsWindow'].get('key')if settings else d.foreground_ready(w))
 if not ok:raise RuntimeError('Owned material matrix foreground lost')
 return w
def ui(mode,path):
 result=subprocess.run([str(helper),str(p.pid),str(wid),str(path),mode],capture_output=True,text=True,timeout=8)
 assert result.returncode==0,(result.stdout,result.stderr)
try:
 subprocess.run(['.cache/debug/activate-fugue-debug',str(p.pid)],capture_output=True,check=True);wid=state()['id'];d.wait_for_foreground(s,wid);admitted();children=d.descendants(p.pid)
 raw('appearance',window=wid,value='light');themes=state()['themes'];themes.update(light='lavender-postcard',dark='merino-dark');raw('theme',window=wid,themes=themes)
 control=s/'material-control';admitted();raw('text',window=wid,text='python3 -u '+shlex.quote(str(root/'apps/macos/Tests/DebugChannel/GlassCellFixture.py'))+' '+shlex.quote(str(control))+'\n')
 d.wait_for(s,lambda r:r['windows'][0]['panes'][0].get('viewport','').startswith('FUGUE_CELL_COLOR_SOURCE_READY'),'Material fixture executed');w=state();identity=w['panes'][0]['viewIdentity'];cell=w['panes'][0]['cellSize']
 for appearance in ([appearanceOnly]if appearanceOnly else['light','dark']):
  admitted();raw('appearance',window=wid,value=appearance)
  d.wait_for(s,lambda r:r['windows'][0]['panes'][0]['viewDark']==(appearance=='dark'),'Rendered scheme')
  control.write_text('matrix-'+appearance);deadline=time.monotonic()+3
  while not Path(str(control)+'.ack').exists()or Path(str(control)+'.ack').read_text()!='matrix-'+appearance:
   admitted();assert time.monotonic()<deadline;time.sleep(.03)
  for name,glass,tint,panes in [('classicTinted',False,True,False),('classicNeutral',False,False,False),('glassNeutral',True,False,False),('glassTinted',True,True,False),('paneGlassTinted',True,True,True),('paneGlassNeutral',True,False,True)]:
   admitted();raw('interface',window=wid,interface={'format':'fugue-interface-appearance-v1','style':'glass'if glass else'classic','tintWithTheme':tint,'paneGlass':panes});time.sleep(.15)
   for key in [True,False]:
    if not key:
     admitted();raw('key',window=wid,keyCode=43,text=',',modifiers=['command']);d.wait_for(s,lambda r:r['windows'][0]['settingsWindow'].get('key'),'Settings key')
    w=admitted(settings=not key);assert w['panes'][0]['viewIdentity']==identity and w['panes'][0]['cellSize']==cell
    label=name+('-active'if key else'-settings-key');path=s/(appearance+'-'+label+'.png');ui('capture',path)
    w=admitted(settings=not key);im=Image.open(path).convert('RGB');scale=im.width/w['content']['width'];strip=next(c for c in w['controls']if c['kind']=='NativeTabStripView');rect=strip['tabs'][0]['rect'];tabx=rect['x']+rect['width']/2
    colors={field:im.getpixel((int(x*scale),int(y*scale)))for field,x,y in [('outer',4,400),('toolbar',640,23),('header',640,64),('body',640,400),('edgeBody',32,400),('tab',tabx,10)]}
    e['samples'].append({'appearance':appearance,'name':label,'path':str(path),'pixels':colors,'materials':w['materials'],'viewAlpha':w['panes'][0].get('viewAlpha'),'mainFocused':key,'windowActive':w['windowActive']})
    if not key:ui('done',s/'done.json');d.wait_for_foreground(s,wid)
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
 e.update(exitCode=p.returncode,remainingChildren=sorted(children&d.live_pids()),socketRemoved=not(s/'control.sock').exists(),duration=time.monotonic()-started);e['capturePassed']=bool(e.get('scenarioPassed'))and p.returncode==0 and not e['remainingChildren']and e['socketRemoved'];e['passed']=e['capturePassed']
 if e['capturePassed']:
  try:
   from check_material_matrix import check
   rawReport=s/'material-matrix-capture.json';rawReport.write_text(json.dumps(e,indent=2)+'\n');comparison=check([rawReport]);e['colorAgreement']=comparison;e['passed']=comparison['passed']
  except Exception as error:e['comparisonError']=str(error);e['passed']=False
 (s/'material-matrix.json').write_text(json.dumps(e,indent=2)+'\n');Path('.cache/fugue-material-matrix-'+(appearanceOnly or'all')+'-current-attempt.json').write_text(json.dumps(e,indent=2)+'\n')
 if e['passed']:Path('.cache/fugue-material-matrix-'+(appearanceOnly or'all')+'.json').write_text(json.dumps(e,indent=2)+'\n')
 print(json.dumps({k:v for k,v in e.items()if k not in ['samples','failureState']},indent=2))
assert e['passed']
