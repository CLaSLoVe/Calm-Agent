import ast,json,re,subprocess,shutil,sys,itertools
from pathlib import Path
path=Path(sys.argv[1] if len(sys.argv)>1 else "Orvlet/Resources/PackageResolver.txt")
fn=next(n for n in ast.parse(path.read_text()).body if getattr(n,"name","")=="acceptable")
python=False
exec(compile(ast.Module([fn],type_ignores=[]),str(path),"exec"))
versions=['0.0.0','0.0.1','0.1.2','0.2.0','1.0.0','1.2.0','1.2.4','1.4.1','1.8.0','2.0.0','2.1.0','3.0.3']
ranges=[op+v for op,v in itertools.product(['','^','~','<','<=','>','>=','='],['0','0.0','0.1','0.0.1','1','1.x','1.2','1.2.*','1.2.0','2.1.0'])]
ranges+=['*','>= 1.2.0','~ 1.2.0','1.2.3 - 1.5.0','1 - 1.2','1.2 - 2','^0.1 || >= 1.2 < 2','v1.2.4', '>=1.2.0 <1.3.0','1.2.x || 2']
pairs=list(itertools.product(versions,ranges))
npm=Path(shutil.which("npm")).resolve().parents[1]/'node_modules/semver'
expected=json.loads(subprocess.check_output(['node','-e',"const semver=require(process.argv[1]);console.log(JSON.stringify(JSON.parse(require('fs').readFileSync(0)).map(([v,r])=>semver.satisfies(v,r))))",str(npm)],input=json.dumps(pairs).encode()))
bad=[(v,r,want) for (v,r),want in zip(pairs,expected) if acceptable(v,r)!=want]
print(path,len(pairs),'stable comparisons;',len(bad),'mismatches',bad[:12])
assert not bad
