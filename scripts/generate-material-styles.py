"""Preserve reference app material rules and their color provenance as data."""
import hashlib,json,math,plistlib,re,sys
from pathlib import Path

def build(app):
 app=Path(app)
 roots=list((app/'Contents/Resources').glob('*.bundle/Contents/Resources/MaterialStyles-Modern.json'))
 if len(roots)!=1:raise ValueError('Expected one material style bundle')
 base=roots[0].parent
 paths={key:base/('MaterialStyles-'+name+'.json')for key,name in [('modern','Modern'),('blendTheme','BlendTheme'),('system','System'),('useTheme','UseTheme')]};themes=app/'Contents/Resources/SuperUI_SuperDesignTokens.bundle/Contents/Resources/themes.json'
 def check(node):
  if isinstance(node,dict):
   if 'windowMaterial'in node and node['windowMaterial']not in ['hudWindow','windowBackground','underWindowBackground']:raise ValueError('Unsupported native window material')
   if {'red','green','blue','alpha'}<=node.keys():
    if not all(isinstance(node[k],(int,float))and math.isfinite(node[k])for k in ['red','green','blue','alpha'])or not 0<=node['alpha']<=1:raise ValueError('Invalid material color')
   for value in node.values():check(value)
  elif isinstance(node,list):
   for value in node:check(value)
 styles={k:json.loads(p.read_text())for k,p in paths.items()}
 for value in styles.values():
  if value['version']!=2 or value['palette']not in ['macOS','theme']:raise ValueError('Unsupported source material version/palette')
  check(value)
 palettes={}
 for theme in json.loads(themes.read_text()):
  record={'roles':theme['semantic']}
  p3=theme['source'].get('displayP3',{}).get('background','');match=re.fullmatch(r'color\(display-p3 ([\d.eE+-]+) ([\d.eE+-]+) ([\d.eE+-]+)\)',p3)
  if match:record['terminalBackground']={'colorSpace':'display-p3',**dict(zip(['red','green','blue'],map(float,match.groups()))),'alpha':1}
  check(record);palettes[theme['id']]=record
 info=plistlib.loads((app/'Contents/Info.plist').read_bytes());files=[*paths.values(),themes]
 return {'format':'fugue-interface-materials-v1','reference':{'build':str(info['CFBundleVersion']),'sourceFiles':{p.name:hashlib.sha256(p.read_bytes()).hexdigest()for p in files}},'styles':styles,'themePalettes':palettes}
if __name__=='__main__':
 if len(sys.argv)!=3:raise SystemExit('Usage: generate-material-styles.py <installed-app> <output>')
 output=Path(sys.argv[2]);output.parent.mkdir(parents=True,exist_ok=True);output.write_text(json.dumps(build(sys.argv[1]),indent=2,sort_keys=True)+'\n')
