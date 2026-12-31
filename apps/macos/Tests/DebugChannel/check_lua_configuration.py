"""One background batch against the packaged, one-shot Lua validation entry point."""
import argparse,hashlib,json,re,shutil,subprocess,tempfile,time
from pathlib import Path
from jsonschema import Draft202012Validator
ROOT=Path(__file__).resolve().parents[4]
parser=argparse.ArgumentParser();parser.add_argument('--app',type=Path,default=ROOT/'.cache/qa/FugueQA.app');args=parser.parse_args()
app=args.app.resolve();info=app/'Contents/Info.plist'
assert app.is_dir() and app.name in ['FugueQA.app','FugueDebug.app'], 'Use an explicit candidate package'
binary=app/'Contents/MacOS'/('FugueQA'if app.name=='FugueQA.app'else'FugueDebug')
schema=json.loads((ROOT/'docs/lua-keymap.schema.json').read_text());Draft202012Validator.check_schema(schema);validator=Draft202012Validator(schema)
report={'app':str(app),'binarySHA256':hashlib.sha256(binary.read_bytes()).hexdigest(),'passed':False,'cases':[],'startedAt':time.time()}
artifacts=ROOT/'.cache/lua-configuration-cli-artifacts';artifacts.mkdir(exist_ok=True)
def run(executable,case,arguments,expected,document=True):
 result=subprocess.run([str(executable),*map(str,arguments)],capture_output=True,text=True,timeout=8)
 entry={'case':case,'exitCode':result.returncode,'expected':expected};report['cases'].append(entry)
 assert result.returncode==expected,(case,result.returncode,result.stdout,result.stderr)
 (artifacts/(case+'.stdout')).write_text(result.stdout);(artifacts/(case+'.stderr')).write_text(result.stderr)
 if document:
  value=json.loads(result.stdout);validator.validate(value);entry['bindings']=len(value['bindings']);entry['errors']=sum(d['severity']=='error'for d in value['diagnostics']);return value
 assert not result.stdout,(case,'unexpected stdout');return result.stderr
try:
 basic=run(binary,'source-fixture',['--check-config',ROOT/'apps/macos/Tests/FugueTests/Fixtures/reference-keymap-load-1696.lua'],0)
 oracle=json.loads((ROOT/'apps/macos/Tests/FugueTests/Fixtures/reference-keymap-load-1696.json').read_text())
 assert len(basic['bindings'])==oracle['bindings']and len(basic['removals'])==oracle['removals']and len(basic['modes'])==oracle['modes']
 example=run(binary,'example',['--check-config',ROOT/'docs/examples/keymap-module.lua'],0)
 assert len(example['actions'])==1
 partial=run(binary,'partial-errors',['--check-config',ROOT/'apps/macos/Tests/FugueTests/Fixtures/reference-config-key-grammar-1696.lua'],1)
 assert len(partial['bindings'])==5 and len(partial['diagnostics'])==3
 with tempfile.TemporaryDirectory(prefix='fugue-lua-cli-',dir=ROOT/'.cache')as temporary:
  folder=Path(temporary);bad=folder/'invalid.lua';bad.write_text('fugue.bind(')
  assert 'invalid.lua'in run(binary,'syntax-error',['--check-config',bad],1,False)
  assert 'Usage:'in run(binary,'usage',['--check-config'],64,False)
  copy=folder/app.name;shutil.copytree(app,copy,symlinks=True)
  copied=copy/'Contents/MacOS'/binary.name
  run(copied,'standalone-package',['--check-config',ROOT/'docs/examples/keymap-module.lua'],0)
  support=copy/'Contents/Resources/Fugue_Fugue.bundle/LuaConfig/keymap.lua';assert support.is_file();support.unlink()
  assert 'support is missing'in run(copied,'missing-packaged-support',['--check-config',ROOT/'docs/examples/keymap-module.lua'],1,False)
 resources=app/'Contents/Resources/Fugue_Fugue.bundle'
 for directory in ['ShellIntegration','ProgramGlyphs','Themes','InterfaceMaterials','SettingsArt','LuaConfig']:assert(resources/directory).is_dir(),directory
 assert(app/'Contents/Resources/Lua-LICENSE').read_bytes()==(ROOT/'shared/lua/LICENSE').read_bytes()
 dependencies=subprocess.check_output(['otool','-L',str(binary)],text=True).splitlines()[1:]
 assert not any(re.search(r'/(liblua|libluajit)[^/]*\.dylib',line)for line in dependencies),dependencies
 subprocess.run(['codesign','--verify','--strict',str(app)],check=True,capture_output=True)
 report.update(passed=True,standaloneResourcesPassed=True,missingResourceDidNotFallBackToCheckout=True,luaStaticallyBundled=True,temporaryCopyRemoved=True)
except Exception as error:
 report['error']=str(error);raise
finally:
 report['finishedAt']=time.time();(ROOT/'.cache/lua-configuration-cli-batch.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps({k:v for k,v in report.items()if k!='cases'},indent=2))
