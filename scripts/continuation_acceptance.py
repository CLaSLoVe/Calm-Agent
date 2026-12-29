"""Freeze a new 50-goal batch; submit each goal once to the isolated signed app."""
import csv, datetime, hashlib, json, subprocess, sys, time
from pathlib import Path
from build_workspace import acquire_build_slot, use_workspace
from acceptance_model import require_standard_transport
ROOT=Path(__file__).resolve().parents[1]
BASE=ROOT/'docs/architecture/evidence'
def load(p):return json.loads(p.read_text())
def write(p,d):
    with p.open('x') as f:json.dump(d,f,ensure_ascii=False,indent=2)
def digest(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def spec(c):return {k:v for k,v in c.items() if k not in ('id','inheritedFrom')}
def priors(folder):
    failed={}; seen=set()
    def record(c,ok):
        key=tuple(c['prompts']);seen.add(key)
        if not ok:failed[key]=spec(c)
    for loc in ['sol-standard-50','sol-standard-50-rootfix','sol-standard-50-rootfix-48']:
        root=BASE/loc
        rows={d['id']:d for d in load(root/'results.json')['rows']}
        for c in load(root/'tasks.json'):record(c,rows[c['id']]['ok'])
    for key,manifest in [('first','tasks'),('transfer','transfer-tasks')]:
        root=BASE/'goal-acceptance'
        for c in load(root/(manifest+'.json')):record(c,load(root/key/(c['id']+'.json'))['ok'])
    for prior in sorted(folder.parent.glob('r[0-9][0-9]')):
        if prior>=folder:break
        rows={r['id']:r for r in load(prior/'results.json')}
        for c in load(prior/'tasks.json'):record(c,rows[c['id']]['ok'])
    return seen,failed
def main():
    use_workspace();acquire_build_slot()
    folder=(BASE/'goal-continuation'/sys.argv[1]).resolve();app=(ROOT/sys.argv[2]).resolve()
    assert folder.parent==BASE/'goal-continuation' and app.parent.parent==ROOT/'.build-native' and app.name=='Ferrila.app'
    exe=app/'Contents/MacOS/Ferrila';require_standard_transport(exe)
    verify=['codesign','--verify','--deep','--strict',str(app)]; subprocess.run(verify,check=True)
    tasks=load(folder/'tasks.json')
    seen,failed=priors(folder)
    manifest={tuple(c['prompts']):spec(c) for c in tasks}
    assert len(manifest)==len(tasks)==50 and len({c['id'] for c in tasks})==50
    assert all(manifest.get(k)==s for k,s in failed.items())
    assert not (set(manifest)&(seen-failed.keys()))
    start=time.monotonic()
    write(folder/'build.json',dict(utc=datetime.datetime.now(datetime.timezone.utc).isoformat(),app=str(app.relative_to(ROOT)),sha256=digest(exe.with_name('Ferrila.debug.dylib')),tasks=digest(folder/'tasks.json'),inherited=len(failed),new=50-len(failed)))
    rows=[]
    for c in tasks:
        dest=folder/'observations'/c['id'];dest.mkdir(parents=True,exist_ok=False)
        before=time.monotonic()
        try:
            p=subprocess.run([sys.executable,'scripts/check.py','--skip-build','--app',str(exe),'--generative-latency',str(dest),'--latency-case','goal-round-50'],input=json.dumps(c,ensure_ascii=False).encode(),stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=420)
            (dest/'process.log').write_bytes(p.stdout);code=p.returncode
        except subprocess.TimeoutExpired as err:
            (dest/'process.log').write_bytes(err.stdout or b'');code='timeout'
        raw=load(dest/'result.json') if (dest/'result.json').exists() else dict(ok=False,error='No verifiable result from the process')
        row=dict(id=c['id'],title=c['title'],ok=raw['ok'] and code==0,exit=code,checks=raw.get('checks',{}),seconds=round(time.monotonic()-before,2),delivered=raw.get('deliverySeconds'),error=raw.get('error'))
        turns=raw.get('turns',[])
        if c.get('exactAnswer'):
            row['checks']['exactAtDestination']=[t.get('bar','').strip() for t in turns]==c['expect']
        if c['kind']=='source':
            row['checks']['materialActuallyRead']=any(set(c['terms'])<=set(v.get('hits',[])) for v in raw.get('fetchedDocuments',[]))
        if any(v is False for v in row['checks'].values()):row['ok']=False
        trace=raw.get('trace',[]); sent=[(x.get('model'),x.get('serviceTier')) for x in trace if x['event']=='wire_sent'];tiers=[x.get('serviceTier') for x in trace if x['event']=='wire_received']
        if not sent or set(sent)!={('gpt-6.2-sol','default')} or any(t not in ('default','unreported',None) for t in tiers):row['ok']=False
        row['sent']=len(sent);row['receivedTiers']=tiers
        rows.append(row);write(dest/'first.json',row)
        print(row['id'],row['ok'],row['seconds'],flush=True)
    subprocess.run(verify,check=True)
    write(folder/'results.json',rows)
    with (folder/'timings.csv').open('x') as f:
        w=csv.writer(f);w.writerow(['id','title','pass','delivery_s','process_s','requests']);w.writerows([[r[k] for k in ('id','title','ok','delivered','seconds','sent')] for r in rows])
    (folder/'report.md').write_text('# 首次原生交付验收\n\n通过 '+str(sum(r['ok'] for r in rows))+'/50。整批 '+str(round(time.monotonic()-start,2))+' 秒。每题仅提交一次。\n\n|任务|首次结果|交付观测（秒）|\n|---|---|---:|\n'+''.join('|['+r['title']+'](observations/'+r['id']+'/result.json)|'+('通过' if r['ok'] else '失败')+'|'+str(round(r['delivered'],2) if r['delivered'] is not None else '—')+'|\n' for r in rows))
if __name__=='__main__':main()
