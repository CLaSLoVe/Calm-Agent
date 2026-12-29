"""One paid pass of ten fresh goals on a signed, isolated native build."""
import csv
import datetime
import hashlib
import json
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import urlsplit

from acceptance_model import require_standard_transport
from build_workspace import ROOT, acquire_build_slot, use_workspace


def load(path):
    return json.loads(path.read_text())


def save(path, value):
    with path.open('x') as f:
        json.dump(value, f, ensure_ascii=False, indent=2)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check(task, raw, status, elapsed):
    checks = dict(raw.get('checks', {}))
    turns = raw.get('turns', [])
    replies = [t['bar'].strip() for t in turns]
    if task.get('exactAnswer'):
        checks['exactReply'] = replies == task['expect']
    if task.get('exactText'):
        checks['exactText'] = replies == [task['exactText']]
    if task['kind'] == 'fileFollow':
        checks['exactFollowup'] = replies[1:] == task['expect']
    if task['kind'] == 'source':
        def match(url):
            u = urlsplit(url)
            return u.hostname in task['hosts'] and u.path in (task['path'], task['path'] + '.txt', task['path'] + '.html')
        checks['sameOriginal'] = match(raw.get('opened', '')) and any(
            match(d['url']) and set(task['terms']) <= set(d['hits']) for d in raw.get('fetchedDocuments', []))
    if task['kind'] == 'software':
        expected_cards = 2 if task.get('interleavedFile') else 1
        if 'previewMirrored' in task:
            checks['singleReopenedTool'] = (len(raw.get('cards', [])) == 1 and checks.get('previewPixels') is True
                                            and checks.get('reopenedPreviewPixels') is True and checks.get('closed') is True)
        else:
            checks['singleReopenedTool'] = len(raw.get('cards', [])) == expected_cards and task['outputs'][-1] in raw.get('reopened', '')
        if task.get('interleavedFile'):
            checks['independentFile'] = (raw.get('file', {}).get('name') == task['filename']
                                         and all(checks.get(k) for k in ('separateFile', 'fileUnchanged', 'restoredObjects', 'sameCard')))
            if task.get('interleavedQuestion'):
                checks['independentAnswer'] = checks.get('independentAnswer') is True
    trace = raw.get('trace', [])
    sent = [(e.get('model'), e.get('serviceTier')) for e in trace if e['event'] == 'wire_sent']
    tiers = [e.get('serviceTier') for e in trace if e['event'] == 'wire_received']
    checks['transport'] = bool(sent) and set(sent) == {('gpt-6.2-sol', 'default')}
    checks['reportedTier'] = len(tiers) == len(sent) and set(tiers) == {'default'}
    checks['recordedDelivery'] = bool(turns) and raw.get('deliverySeconds') is not None
    checks['noUnexpectedCard'] = task['kind'] not in ('bar','attached','conversation','source','revisionAtChoice') or not raw.get('cards')
    return dict(id=task['id'], title=task['title'], ok=status == 0 and raw.get('ok') is True and all(checks.values()),
                checks=checks, seconds=round(elapsed, 3), delivered=raw.get('deliverySeconds'), exit=status,
                sent=len(sent), receivedTiers=tiers, error=raw.get('error'))


def main():
    use_workspace()
    acquire_build_slot()
    base = ROOT / 'docs/architecture/evidence'
    folder = (base / sys.argv[1]).resolve()
    app = Path(sys.argv[2]).resolve()
    if folder.parent != base or app.parent.parent != ROOT / '.build-native' or app.name != 'Ferrila.app':
        raise SystemExit('Expected a new evidence folder and a private build.')
    exe = app / 'Contents/MacOS/Ferrila'
    require_standard_transport(exe)
    verify = ['codesign', '--verify', '--deep', '--strict', str(app)]
    subprocess.run(verify, check=True)
    manifest = folder / 'tasks.json'
    tasks = load(manifest)
    prompts = {tuple(c['prompts']) for c in tasks}
    seen = set()
    for path in base.rglob('*tasks.json'):
        if path == manifest:
            continue
        data = load(path)
        if isinstance(data, list):
            seen.update(tuple(c['prompts']) for c in data if isinstance(c, dict) and 'prompts' in c)
    if len(tasks) != 10 or len(prompts) != 10 or prompts & seen or len({c['id'] for c in tasks}) != 10:
        raise SystemExit('Require ten distinct, previously unused goals.')
    if any(not c['id'].isalnum() or c.get('codexEnabled') for c in tasks):
        raise SystemExit('Only local isolated tests are supported.')
    image = exe.with_name('Ferrila.debug.dylib')
    build = dict(utc=datetime.datetime.now(datetime.timezone.utc).isoformat(), app=str(app.relative_to(ROOT)),
                 sha256=digest(image), tasks=digest(manifest), model='gpt-6.2-sol', service_tier='default')
    save(folder / 'build.json', build)
    rows = []
    for task in tasks:
        dest = folder / 'observations' / task['id']
        dest.mkdir(parents=True, exist_ok=False)
        start = time.monotonic()
        command = [sys.executable, 'scripts/check.py', '--skip-build', '--app', str(exe),
                   '--generative-latency', str(dest), '--latency-case', 'goal-round-50']
        with (dest / 'process.log').open('xb') as log:
            status = subprocess.run(command, input=json.dumps(task, ensure_ascii=False).encode(),
                                    stdout=log, stderr=subprocess.STDOUT).returncode
        raw = load(dest / 'result.json') if (dest / 'result.json').exists() else {'error': 'Missing observation'}
        result = check(task, raw, status, time.monotonic() - start)
        save(dest / 'first.json', result)
        rows.append(result)
        print(task['id'], result['ok'], result['sent'], flush=True)
        if sum(r['sent'] for r in rows) >= 32 or (result['sent'] and not result['checks']['transport']):
            break
    save(folder / 'results.json', rows)
    with (folder / 'timings.csv').open('x') as f:
        w = csv.writer(f)
        keys = ['id','title','ok','delivered','seconds','sent']
        w.writerow(keys)
        w.writerows([[r[k] for k in keys] for r in rows])
    subprocess.run(verify, check=True)
    if digest(image) != build['sha256'] or digest(manifest) != build['tasks']:
        raise SystemExit('Build or manifest changed.')


if __name__ == '__main__':
    main()
