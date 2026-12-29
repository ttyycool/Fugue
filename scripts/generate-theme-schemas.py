#!/usr/bin/env python3
"""Generate persisted custom-theme contracts from the bundled catalog role contract."""
import json,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parent.parent

def generate():
 catalog=json.loads((ROOT/'scripts/data/theme-catalog.schema.json').read_text())
 record=catalog['properties']['themes']['items']
 custom=json.loads(json.dumps(record))
 custom_id={'type':'string','pattern':'^custom-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$'}
 custom['properties'].update(id=custom_id,nativeRolesMeasured={'const':False},name={'type':'string','minLength':1,'maxLength':255},sourceFileName={'type':'string','minLength':1,'maxLength':255,'description':'Base filename only; no source directory is persisted.'},cursorText={'type':'integer','minimum':0,'maximum':16777215},paletteOverrides={'type':'object','maxProperties':240,'additionalProperties':False,'patternProperties':{'^(1[6-9]|[2-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5])$':{'type':'integer','minimum':0,'maximum':16777215}}})
 custom['required']=list(dict.fromkeys(custom['required']+['sourceFileName','cursorText','paletteOverrides']))
 custom['properties']['paletteBase']={'type':'object','minProperties':240,'maxProperties':240,'additionalProperties':False,'patternProperties':custom['properties']['paletteOverrides']['patternProperties']}
 custom['properties']['paletteEnabled']={'type':'boolean','description':'Editor extended-palette enablement. Omission retains legacy file-import behavior.'}
 custom['properties']['appearance']={'enum':['light','dark']}
 custom['$schema']='https://json-schema.org/draft/2020-12/schema';custom['title']='Fugue imported normalized sRGB theme v1'
 manual=json.loads(json.dumps(custom));manual['required'].remove('sourceFileName');manual['title']='Fugue normalized sRGB custom theme v1'
 selection=json.loads((ROOT/'docs/workspace-themes.schema.json').read_text());selection.pop('$schema',None)
 preferences={'$schema':'https://json-schema.org/draft/2020-12/schema','title':'Fugue theme preferences v1','type':'object','additionalProperties':False,'required':['format','selection','customThemes'],'properties':{'format':{'const':'fugue-theme-preferences-v1'},'selection':selection,'customThemes':{'type':'array','maxItems':256,'items':{'$ref':'#/$defs/customTheme'}}},'$defs':{'customTheme':{k:v for k,v in manual.items()if k!='$schema'}}}
 return {'docs/imported-theme.schema.json':custom,'docs/custom-theme.schema.json':manual,'docs/theme-preferences.schema.json':preferences}
if __name__=='__main__':
 for name,data in generate().items():
  text=json.dumps(data,indent=2)+'\n'
  if '--write'in sys.argv:(ROOT/name).write_text(text)
  elif (ROOT/name).read_text()!=text:raise SystemExit(name+' is stale; run python3 scripts/generate-theme-schemas.py --write')
 print('Theme persistence schemas agree with the catalog role contract')
