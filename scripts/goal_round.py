"""One background native build and one pass of the frozen standard-tier cases."""
import argparse, datetime, hashlib, json, os, subprocess, sys, time
from pathlib import Path
from build_workspace import use_workspace, acquire_build_slot
from acceptance_model import require_standard_transport
ROOT = Path(__file__).resolve().parents[1]
def main():
    p=argparse.ArgumentParser(); p.add_argument('output',type=Path); p.add_argument('--signed-app',type=Path); args=p.parse_args()
    use_workspace(); acquire_build_slot()
    out=args.output.resolve(); out.mkdir(parents=True,exist_ok=True)
    spec=(ROOT/'docs/architecture/evidence/sol-standard-50/tasks.json').read_bytes(); cases=json.loads(spec)
    if (out/'manifest.json').exists(): raise SystemExit('This batch already started. No automatic replay.')
    build=Path(os.environ['ORVLET_RUN_DIR'])/'native'
    subprocess.run([sys.executable,'scripts/build-native-chromium.py','Debug','--cef','media','--build-root',str(build)],cwd=ROOT,check=True)
    exe=build/'Build/Products/Debug/Ferrila.app/Contents/MacOS/Ferrila'
    if args.signed_app:
        app=args.signed_app.resolve()
        if app.exists() or (app.parent.parent != ROOT/'.build-native' or app.name != 'Ferrila.app'): raise SystemExit('Use a new isolated rootfix app path')
        subprocess.run([sys.executable,'scripts/build_workspace.py','--keep-debug',str(exe.parents[2]),str(app)],check=True)
        subprocess.run(['codesign','--verify','--deep','--strict',str(app)],check=True)
        exe=app/'Contents/MacOS/Ferrila'
    require_standard_transport(exe)
    manifest=dict(fixtureSHA256=hashlib.sha256(spec).hexdigest(),binarySHA256=hashlib.sha256(exe.read_bytes()).hexdigest(),debugSHA256=hashlib.sha256(exe.with_name('Ferrila.debug.dylib').read_bytes()).hexdigest(),startUTC=datetime.datetime.now(datetime.timezone.utc).isoformat(),tier='default',model='gpt-6.2-sol')
    (out/'manifest.json').write_text(json.dumps(manifest,indent=2))
    def invoke(case,dest,data=b''):
        dest.mkdir(exist_ok=True)
        return subprocess.run([sys.executable,'scripts/check.py','--skip-build','--app',str(exe),'--generative-latency',str(dest),'--latency-case',case],cwd=ROOT,input=data,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=495)
    if not args.signed_app:
        faults=out/'restart'
        a=invoke('journal-fault',faults); b=invoke('journal-fault',faults) if a.returncode==73 else None
        print('crash probe',a.returncode, b.returncode if b else '-',flush=True)
        (out/'fault.log').write_bytes(a.stdout+(b.stdout if b else b''))
    start=time.monotonic()
    for c in cases:
        dest=out/c['id']; before=time.monotonic()
        result=invoke('goal-round-50',dest,json.dumps(c,ensure_ascii=False).encode())
        (dest/'run.log').write_bytes(result.stdout)
        record=json.loads((dest/'result.json').read_text()) if (dest/'result.json').exists() else {}
        (dest/'process.json').write_text(json.dumps(dict(exit=result.returncode,wallSeconds=time.monotonic()-before)))
        print(c['id'],c['title'],record.get('ok'),round(time.monotonic()-before,2),flush=True)
    (out/'elapsed.json').write_text(json.dumps(dict(batchWallSeconds=time.monotonic()-start,endUTC=datetime.datetime.now(datetime.timezone.utc).isoformat())))
if __name__=='__main__': main()
