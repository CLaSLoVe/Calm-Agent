"""Archive the first observations of the frozen 50 on a single isolated build."""
import csv, hashlib, json, statistics, sys
from collections import Counter
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
src=Path(sys.argv[1]); dst=Path(sys.argv[2]) if len(sys.argv)>2 else ROOT/'docs/architecture/evidence/sol-standard-50-rootfix'
old=dst.parent/'sol-standard-50'
def load(path): return json.loads(path.read_text())
def save(path,value): path.write_text(json.dumps(value,ensure_ascii=False,indent=2)+'\n')
tasks=load(dst/'tasks.json'); manifest=load(src/'manifest.json')
assert (dst/'tasks.json').read_bytes()==(old/'tasks.json').read_bytes()
assert len(tasks)==len({t['id'] for t in tasks})==50
assert hashlib.sha256((dst/'tasks.json').read_bytes()).hexdigest()==manifest['fixtureSHA256']
previous={r['id']:r for r in load(old/'results.json')['rows']}
rows=[]; sent=Counter(); recv=Counter()
for task in tasks:
    id=task['id']; folder=src/id; proc=load(folder/'process.json')
    row=load(folder/'result.json') if (folder/'result.json').exists() else dict(ok=False,id=id,error='进程未留下可核实交付')
    assert row['id']==id
    row['process']=proc
    trace=row.get('trace',[])
    for event in trace:
        if event['event']=='wire_sent': sent[(event.get('model'),event.get('serviceTier'))]+=1
        if event['event']=='wire_received': recv[event.get('serviceTier','unreported')]+=1
    # Log the slot and observations even when the process did not finish.
    rows.append(row)
elapsed=load(src/'elapsed.json')
save(dst/'results.json',dict(manifest=manifest,elapsed=elapsed,rows=rows))
with (dst/'timings.csv').open('w',newline='') as f:
    w=csv.writer(f); w.writerow(['id','title','frozen_pass','first_pass','delivery_seconds','observed_seconds','process_seconds','failed_checks','sent_model_tier','received_tier'])
    for task,r in zip(tasks,rows):
        t=r.get('trace',[])
        w.writerow([task['id'],task['title'],previous[r['id']]['ok'],r['ok'],r.get('deliverySeconds'),r.get('observedSeconds'),r['process']['wallSeconds'],','.join(k for k,v in r.get('checks',{}).items() if not v),','.join(e['model']+'/'+e['serviceTier'] for e in t if e['event']=='wire_sent'),','.join(e.get('serviceTier','unreported') for e in t if e['event']=='wire_received')])
ok=sum(r['ok'] for r in rows)
def status(r):return '通过' if r['ok'] else '未通过'
t=[r['deliverySeconds'] for r in rows if r['ok'] and 'deliverySeconds' in r]
lines=['# 冻结 50 题的首次验收','','同一份隔离签名构建串行提交 50 个目标。题库与原题库逐字节一致。每项只提交一次，多轮追问属于该项目本身。运行开始后没有改产品、重建、补跑或改判。','',f'**本轮 {ok}/50 通过**。原 [47/50 冻结记录](../sol-standard-50/report.md) 保持原样。','', '| 原失败题 | 本轮首次结果 |', '| --- | --- |']
for i in [22,37,47]:lines.append(f'| {tasks[i]["id"]} {tasks[i]["title"]} | {status(rows[i])} |')
lines+=['','## 费用和耗时','','实际发送 '+ '、'.join(f'{n} 次 {m}（service_tier={tier}）' for (m,tier),n in sent.items())+'。服务端实际回执为 '+ '、'.join(f'{n} 次 {tier}' for tier,n in recv.items())+'。',f'整批墙钟 {elapsed["batchWallSeconds"]:.1f} 秒，包含每题的隔离进程启动和验收观察，不含构建。'+(f'通过项目的交付观测中位数 {statistics.median(t):.2f} 秒，最长 {max(t):.2f} 秒。' if t else ''),'','[逐题耗时及判据](timings.csv) · [原话和附件](tasks.json) · [实际交付与模型回执](results.json) · [根因与边界](verification.md)','','## 逐题结果','','| 编号 | 目标 | 冻结记录 | 本轮首次 |','| --- | --- | --- | --- |']
for task,r in zip(tasks,rows):lines.append(f'| {r["id"]} | {task["title"]} | {status(previous[r["id"]])} | {status(r)} |')
(dst/'report.md').write_text('\n'.join(lines)+'\n')
