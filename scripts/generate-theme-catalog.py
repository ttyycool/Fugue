#!/usr/bin/env python3
"""Export declared sRGB source theme data; preserve independent native defaults."""
import hashlib,json,re,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parent.parent

def generate(source,native):
 raw=source.read_bytes();reference_bytes=native.read_bytes();records=json.loads(raw);reference=json.loads(reference_bytes)
 assert reference['format']=='fugue-reference-native-chrome-colors-v1' and reference['colorSpace']=='srgb'
 def color(value):
  if re.fullmatch(r'#[0-9a-fA-F]{6}',value):return int(value[1:],16)
  values=value.split();assert len(values)==3 and all(v.isdecimal()and 0<=int(v)<=255 for v in values),value
  return int(values[0])<<16|int(values[1])<<8|int(values[2])
 themes=[];ids=set()
 for t in records:
  assert re.fullmatch(r'[a-z0-9][a-z0-9-]*',t['id'])and t['id']not in ids;ids.add(t['id']);assert t['appearance']in ['light','dark']
  s=t['source'];css=t['cssVariables'];get=lambda k:color(css[k]);assert len(s['ansi'])==16 and not s['paletteBase']and not s['paletteOverrides']
  ansi=list(map(color,s['ansi']))
  assert ansi==[get('--super-tt-'+str(i))for i in range(16)]
  for key,field in [('fg','foreground'),('cursor','cursor'),('selection','selectionBackground'),('selection-foreground','selectionForeground')]:assert get('--super-tt-'+key)==color(s[field])
  r=reference['themes'].get(t['id'],{})
  if r:assert color(r['paneHeader'])==color(s['background'])==color(r['terminalBackground'])
  role=lambda key,fallback:color(r[key])if key in r else fallback
  inactive=role('inactivePaneSurface',get('--super-sidebar'));compact=role('compactInactivePaneSurface',get('--super-sidebar'))
  fields={'foreground':color(s['foreground']),'background':color(s['background']),'cursor':color(s['cursor']),
   'selection':color(s['selectionBackground']),'chrome':get('--super-bg'),'inactive_surface':inactive,'border':get('--super-border'),
   'selection_foreground':color(s['selectionForeground']),'raised_surface':get('--super-raised'),'secondary':get('--super-text-secondary'),
   'tertiary':get('--super-text-tertiary'),'surface':get('--super-pane'),'window_surface':role('windowSurface',get('--super-bg')),
   'accent_solid':get('--super-accent-solid'),'accent_on_solid':get('--super-accent-on-solid'),'selected_tab_surface':role('selectedTab',get('--super-raised')),
   'compact_inactive_surface':compact,'compact_inactive_header_surface':role('compactInactiveHeaderSurface',compact),
   'floating_inactive_surface':role('floatingInactivePaneSurface',compact),
   'horizontal_tab_track':role('horizontalTabTrack',get('--super-raised'if t['appearance']=='dark'else'--super-border')),
   'horizontal_tab_divider':role('horizontalTabDivider',get('--super-border-strong')),
   'horizontal_tab_stroke_outer':role('horizontalTabStrokeOuter',get('--super-border'))}
  fields['horizontal_tab_stroke_inner']=role('horizontalTabStrokeInner',fields['horizontal_tab_stroke_outer'])
  themes.append({'id':t['id'],'name':t['name'],'appearance':t['appearance'],'colors':fields,'ansi':ansi,
   'paletteGenerate':s['paletteGenerate'],'paletteHarmonious':s['paletteHarmonious'],'nativeRolesMeasured':bool(r),'cursorText':color(s['cursorText'])})
 return {'format':'fugue-theme-catalog-v1','colorSpace':'srgb','sourceSHA256':hashlib.sha256(raw).hexdigest(),
  'nativeReferenceSHA256':hashlib.sha256(reference_bytes).hexdigest(),'unmeasuredPolicy':'Native overrides exist only for the independently sampled defaults; other chrome roles use declared semantic CSS sRGB colors, not claimed native pixel parity.','themes':sorted(themes,key=lambda t:t['id'])}
def generate_display_p3(source):
 raw=source.read_bytes();records=json.loads(raw);themes=[]
 def parse(value):
  match=re.fullmatch(r'color\(display-p3 ([0-9.]+) ([0-9.]+) ([0-9.]+)\)',value)
  assert match,value
  result=list(map(float,match.groups()))+[1.0];assert all(0<=v<=1 for v in result);return result
 for t in records:
  native=t['source']['displayP3'];roles={key:parse(native[field])for key,field in [('foreground','foreground'),('background','background'),('cursor','cursor'),('cursorText','cursorText'),('selection','selectionBackground'),('selectionForeground','selectionForeground')]}
  palette=[]
  for item in t['palette']:
   assert item['colorSpace']=='display-p3'and item['alpha']==1
   value=[item[k]for k in ['red','green','blue','alpha']];assert all(0<=v<=1 for v in value);palette.append(value)
  assert len(palette)==256
  assert all(palette[i]==parse(native['ansi'][str(i)])for i in range(16))
  themes.append({'id':t['id'],'roles':roles,'palette':palette})
 return {'format':'fugue-display-p3-theme-catalog-v1','colorSpace':'display-p3','sourceSHA256':hashlib.sha256(raw).hexdigest(),'themes':sorted(themes,key=lambda t:t['id'])}
if __name__=='__main__':
 if len(sys.argv)not in [3,4]:raise SystemExit('Usage: python3 scripts/generate-theme-catalog.py <installed-themes.json> <srgb-output.json> [display-p3-output.json]')
 source=Path(sys.argv[1]);output=generate(source,ROOT/'scripts/data/reference-native-chrome-colors.json');Path(sys.argv[2]).write_text(json.dumps(output,indent=2,sort_keys=True)+'\n');print('Exported',len(output['themes']),'sRGB themes')
 if len(sys.argv)==4:
  output=generate_display_p3(source);Path(sys.argv[3]).write_text(json.dumps(output,indent=2,sort_keys=True)+'\n');print('Exported',len(output['themes']),'separately typed Display P3 themes')
