"""One pass of frozen local goals. Paid requests share the Swift transport's USD cap."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

from acceptance_model import require_standard_transport
from build_workspace import ROOT, acquire_build_slot, use_workspace
from goal_smoke import check, load, save


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('manifest', type=Path)
    parser.add_argument('--limit-micros', required=True, type=int)
    parser.add_argument('--key-file', type=Path, help='Use a transient test key via stdin, without updating the app')
    parser.add_argument('--state-machines', action='store_true',
                        help='Also verify offline state transitions on this same build')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--resume', action='store_true',
                      help='Continue only unattempted tasks using the original ledger and ceiling')
    mode.add_argument('--extend', action='store_true',
                      help='Add fresh goals in the same folder. The limit includes all earlier reservations.')
    args = parser.parse_args()
    use_workspace()
    acquire_build_slot()
    manifest = args.manifest.resolve()
    folder = manifest.parent
    limit = args.limit_micros
    if not 0 < limit <= 5_000_000:
        sys.exit('Specify a positive budget in millionths of USD within the Swift transport ceiling')
    tasks = load(manifest)
    if not tasks or any(not t['id'].isalnum() or 'codexEnabled' in t or
                        t['kind'] not in ('bar','conversation','attached','file','fileFollow','software','documents')
                        for t in tasks) or len({t['id'] for t in tasks}) != len(tasks):
        sys.exit('Expected distinct isolated goal IDs and supported metered goals')
    digest = hashlib.sha256(manifest.read_bytes()).hexdigest()
    ledger = folder / 'budget.json'
    rows = []
    suffix = ''
    if args.extend:
        if not (folder / 'build.json').is_file() or any((folder / t['id']).exists() for t in tasks):
            sys.exit('Expected an existing experiment and new task IDs')
        previous = sum(load(ledger)['reservedMicros'])
        if previous >= limit or sum(load(v)['reservedMicros'] for v in folder.glob('*/verdict.json')) != previous:
            sys.exit('Exhausted or unreconciled shared budget')
        suffix = '-' + digest[:12]
    elif args.resume:
        first = load(folder / 'build.json')
        if first['manifest'] != digest or first['limitMicros'] != limit:
            sys.exit('Cannot change frozen goals or budget')
        for task in tasks:
            dest = folder / task['id']
            if not dest.exists():
                break
            rows.append(load(dest / 'verdict.json'))
        if sum(row['reservedMicros'] for row in rows) != sum(load(ledger)['reservedMicros']):
            sys.exit('Unreconciled budget. No requests sent.')
        if len(rows) == len(tasks):
            sys.exit('No unattempted goals')
        suffix = '-' + str(len(rows))
    elif ledger.exists() or (folder / 'build.json').exists():
        sys.exit('An existing experiment cannot be replayed with a fresh budget')
    work = Path(os.environ['ORVLET_RUN_DIR']) / 'trial'
    with (folder / f'build{suffix}.log').open('w') as log:
        subprocess.run(['scripts/build.sh', 'Debug'], cwd=ROOT, stdout=log, stderr=subprocess.STDOUT,
                       env=dict(os.environ, ORVLET_DERIVED_DATA=str(work)), check=True)
    app = work / 'Build/Products/Debug/Ferrila.app'
    exe = app / 'Contents/MacOS/Ferrila'
    image = exe.with_name('Ferrila.debug.dylib')
    if not image.exists():
        image = exe
    require_standard_transport(exe)
    data = image.read_bytes()
    if not all(marker in data for marker in (b'FERRILA_TRIAL_LIMIT_MICROS', b'metered-goal', b'/responses/input_tokens')):
        sys.exit('Missing metered test transport')
    prefix = b''
    if args.key_file:
        key = args.key_file.read_bytes().strip()
        if b'ORVLET_TRIAL_KEY_STDIN' not in data or not key.startswith(b'sk-') or len(key.split()) != 1 or not key.isascii():
            sys.exit('Transient key or test transport unavailable')
        prefix = key + b'\n'
    save(folder / f'build{suffix}.json', dict(binary=hashlib.sha256(data).hexdigest(), manifest=digest, limitMicros=limit))
    if not args.resume and not args.extend:
        save(ledger, dict(countRequests=0, reservedMicros=[]))
    start = len(rows)
    for task in tasks[len(rows):]:
        if hashlib.sha256(manifest.read_bytes()).hexdigest() != digest:
            sys.exit('Manifest changed')
        dest = folder / task['id']
        dest.mkdir()
        before = sum(load(ledger)['reservedMicros'])
        with (dest / 'trial.log').open('xb') as log:
            proc = subprocess.run([sys.executable, 'scripts/check.py', '--skip-build', '--app', str(exe),
                                   '--generative-latency', str(dest), '--latency-case', 'metered-goal'],
                                  input=prefix + json.dumps(task, ensure_ascii=False).encode(), cwd=ROOT,
                                  env=dict(os.environ, FERRILA_TRIAL_LIMIT_MICROS=str(limit),
                                           ORVLET_TRIAL_KEY_STDIN='1' if prefix else '0'),
                                  stdout=log, stderr=subprocess.STDOUT)
        raw = load(dest / 'result.json')
        row = check(task, raw, proc.returncode, raw['observedSeconds'])
        replies = [t['bar'].strip() for t in raw['turns']]
        if task['kind'] in ('bar','conversation','attached'):
            row['checks']['exactReply'] = replies == task['expect']
        if task['kind'] == 'file':
            row['checks']['filename'] = raw.get('file', {}).get('name') == task['filename']
        total = sum(load(ledger)['reservedMicros'])
        row['reservedMicros'] = total - before
        row['rejections'] = [{k:e.get(k) for k in ('status','reasonCode')}
                             for e in raw.get('diagnostics', []) if e.get('event') == 'trial_rejected']
        row['ok'] = row['ok'] and all(row['checks'].values())
        rows.append(row)
        save(dest / 'verdict.json', row)
        print(task['id'], row['ok'], 'sent', row['sent'], 'total reserved', total, flush=True)
        if not row['checks']['transport'] or total <= before or total >= limit or not row['checks']['reportedTier']:
            break
    save(folder / f'results{suffix}.json', rows)
    offline = 0
    if args.state_machines:
        offline = subprocess.run([sys.executable, 'scripts/check.py', '--skip-build',
                                  '--app', str(exe), 'state-machines'], cwd=ROOT).returncode
    return int(offline != 0 or len(rows) != len(tasks) or not all(r['ok'] for r in rows[start:]))


if __name__ == '__main__':
    sys.exit(main())
