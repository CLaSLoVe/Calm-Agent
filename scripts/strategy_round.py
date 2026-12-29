"""Run only new execution-strategy goals, serially in an isolated macOS build."""
import argparse,json,os,subprocess,sys
from pathlib import Path
from build_workspace import use_workspace,acquire_build_slot
from acceptance_model import require_standard_transport
root=Path(__file__).resolve().parents[1]
def main():
    ap=argparse.ArgumentParser();ap.add_argument('output',type=Path);ap.add_argument('--app',type=Path);ap.add_argument('--cases',nargs='*')
    ap.add_argument('--manifest',type=Path,default=root/'docs/architecture/evidence/execution-strategy/goals.json')
    ap.add_argument('--keep-app',type=Path,default=root/'.build-native/strategy-round/Ferrila.app')
    args=ap.parse_args();use_workspace();acquire_build_slot();out=args.output.resolve();out.mkdir(parents=True,exist_ok=True)
    app=args.app or args.keep_app
    if args.app is None:
        build=Path(os.environ['ORVLET_RUN_DIR'])/'native'
        subprocess.run([sys.executable,'scripts/build-native-chromium.py','Debug','--cef','media','--build-root',str(build)],check=True)
        subprocess.run([sys.executable,'scripts/build_workspace.py','--keep-debug',str(build/'Build/Products/Debug/Ferrila.app'),str(app)],check=True)
    exe=app/'Contents/MacOS/Ferrila';require_standard_transport(exe);subprocess.run(['codesign','--verify','--deep','--strict',str(app)],check=True)
    cases=json.loads(args.manifest.read_text())
    for case in cases:
        if args.cases and case['id'] not in args.cases:continue
        folder=out/case['id'];folder.mkdir()
        if case['kind'] in ('delegate','delegateFollow','receiptOnly'):
            repo=folder/'bench';repo.mkdir();subprocess.run(['git','init','-q',str(repo)],check=True)
            if case['kind'] != 'receiptOnly': (repo/'series.txt').write_text('8\n3\n6\n')
            case['prompts']=[v.replace('{repo}',str(repo)) for v in case['prompts']]
            case['proofFile']=str(repo/('checksum.txt' if case['kind']=='receiptOnly' else 'measured.txt'))
        p=subprocess.run([sys.executable,'scripts/check.py','--skip-build','--app',str(exe),'--generative-latency',str(folder),'--latency-case','goal-round-50'],input=json.dumps(case,ensure_ascii=False).encode(),stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=420)
        (folder/'check.log').write_bytes(p.stdout);r=folder/'result.json';print(case['id'],json.loads(r.read_text())['ok'] if r.exists() else p.returncode,flush=True)
    subprocess.run([sys.executable,'scripts/check.py','--skip-build','--app',str(exe),'native-adguard'],env=dict(os.environ,ORVLET_TEST_ADGUARD_DIR=str(Path.home()/'Library/Application Support/Orvlet/Chromium/Extensions/AdGuard')),check=True)
if __name__=='__main__':main()
