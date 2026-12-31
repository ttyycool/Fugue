"""Packaged load-only contract, warning context examples, static licenses and standalone run."""
import hashlib,json,os,plistlib,shutil,subprocess,tempfile
from pathlib import Path
from jsonschema import Draft202012Validator
ROOT=Path(__file__).resolve().parents[4];os.chdir(ROOT)
app=ROOT/'.cache/qa/FugueQA.app';info=plistlib.loads((app/'Contents/Info.plist').read_bytes());binary=app/'Contents/MacOS'/info['CFBundleExecutable']
schema=json.loads((ROOT/'docs/lua-keymap.schema.json').read_text());validator=Draft202012Validator(schema)
report={'binarySHA256':hashlib.sha256(binary.read_bytes()).hexdigest(),'passed':False,'cases':[]}
def check(executable,path,expected):
 r=subprocess.run([str(executable),'--check-config',str(path)],capture_output=True,text=True,timeout=8,env={**os.environ,'PATH':'/usr/bin:/bin'})
 assert r.returncode==expected,r.stderr;value=json.loads(r.stdout);validator.validate(value);return value
example=check(binary,ROOT/'docs/examples/action-arguments.lua',0)
assert not example['diagnostics']and len(example['bindings'])==2
args=example['actions'][0]['args'];assert args['required']==['index']and args['additionalProperties']is False and args['properties']['label']['type']=='string'
report['cases'].append('packaged-shorthand-load-only')
partial=check(binary,ROOT/'apps/macos/Tests/FugueTests/Fixtures/reference-action-arguments-1696.lua',1)
assert len(partial['bindings'])==50 and len(partial['actions'])==47 and len(partial['diagnostics'])==3
report['cases'].append('source-partial-declarations')
diagnostic=Draft202012Validator(schema['$defs']['diagnostic']);diagnostic.validate(json.loads((ROOT/'docs/examples/action-argument-diagnostic.json').read_text()));diagnostic.validate({'severity':'warning','message':'legacy','source':'init.lua:1'})
report['cases'].append('optional-diagnostic-context-and-legacy')
for name in ('JSONSchema-LICENSE','Go-Runtime-LICENSE'):assert not (app/'Contents/Resources'/name).exists(),name
report['cases'].append('no-go-runtime-licenses')
dependencies='\n'.join(subprocess.check_output(['otool','-L',str(binary)],text=True).splitlines()[1:]);assert '.cache/'not in dependencies and 'libFugueSchema'not in dependencies
symbols=subprocess.check_output(['nm','-U',str(binary)],text=True);assert 'runtime.main'not in symbols and 'go:'not in symbols
report['cases'].append('pure-swift-schema-no-go-runtime')
with tempfile.TemporaryDirectory(prefix='fugue-schema-standalone-')as tmp:
 copy=Path(tmp)/'FugueQA.app';shutil.copytree(app,copy,symlinks=True)
 draft=Path(tmp)/'init.lua';draft.write_text((ROOT/'docs/examples/action-arguments.lua').read_text())
 value=check(copy/'Contents/MacOS'/info['CFBundleExecutable'],draft,0);assert value['actions']==example['actions']or value['actions'][0]['args']==args
 report['cases'].append('standalone-without-go-on-path')
report.update(passed=True,standaloneCopyRemoved=True,windowsOrPTYsStarted=False)
(ROOT/'.cache/action-schema-cli-report.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(report,indent=2))
