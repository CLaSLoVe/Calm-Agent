"""Summarize a completed round without rerunning any model or hiding failures."""
import argparse, csv, json, math
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
DEST=ROOT/'docs/architecture/evidence/sol-standard-50'
labels={'bar':'一次性回答','conversation':'多轮改约束','source':'查证并打开原文','file':'转换并交付文件','software':'持久小软件','fileFollow':'文件后追问','native':'原生倒计时','nativePause':'原生操作后改目标','attached':'本地附件问答','apiFile':'公开数据写文件','authored':'链接排版'}
def q(data,p):
    s=sorted(data); i=(len(s)-1)*p
    return s[math.floor(i)]+(i%1)*(s[math.ceil(i)]-s[math.floor(i)])
def fmt(n):return '—' if n is None else f'{n:.2f}'
def load(p): return json.loads(p.read_text())
def report(folder):
    tasks=load(DEST/'tasks.json'); manifest=load(folder/'manifest.json'); elapsed=load(folder/'elapsed.json')['batchWallSeconds']
    import hashlib
    assert hashlib.sha256((DEST/'tasks.json').read_bytes()).hexdigest()==manifest['fixtureSHA256']
    rec=[]
    for c in tasks:
        dest=folder/c['id']; proc=load(dest/'process.json')
        r=load(dest/'result.json') if (dest/'result.json').exists() else dict(id=c['id'],kind=c['kind'],title=c['title'],ok=False,error='进程未产出结果')
        r['processSeconds']=proc['wallSeconds'];r['prompts']=c['prompts'];rec.append(r)
    path=DEST/'timings.csv'
    with path.open('w',newline='') as f:
        w=csv.writer(f);w.writerow(['id','task','kind','passed','delivery_observed_s','first_card_observed_s','attempt_observed_s','process_wall_s','failed_checks'])
        for r in rec:w.writerow([r['id'],r['title'],r['kind'],r['ok'],r.get('deliverySeconds'),r.get('firstCardSeconds'),r.get('observedSeconds'),r['processSeconds'],','.join(k for k,v in r.get('checks',{}).items() if not v)])
    success=[r for r in rec if r.get('ok')];times=[r['deliverySeconds'] for r in success]; slow=sorted(success,key=lambda x:x['deliverySeconds'],reverse=True)[:5]
    delay=[r for r in rec if r.get('deliverySeconds') is not None]
    lines=['# 50 个新目标的实际交付和耗时','',f'本轮使用原生 macOS Debug 构建，标准档 gpt-6.2-sol。逐项结果见[耗时表](timings.csv)，完整用户原话见[冻结题库](tasks.json)，计时和故障注入方法见[验收方法](method.md)。[失败分析和后续验证](verification.md)单独保留，未计入原批次通过数。','',
           f'**完整通过 {len(success)}/{len(rec)}。** {len(delay)} 项记录到目的地观测时间；观测到某一步不代表整个任务合格。50 项串行墙钟 {elapsed:.1f} 秒（{elapsed/60:.2f} 分钟），含启动、验收操作及安静观察，不含构建和中断实验。通过项交付时间合计 {sum(times):.1f} 秒。',
           '',f'成功任务 P50 **{q(times,.5):.2f} 秒**、P75 {q(times,.75):.2f} 秒、P90 **{q(times,.9):.2f} 秒**、P95 {q(times,.95):.2f} 秒、最大 {max(times):.2f} 秒。分位数采用线性插值。成功项中超过 10 秒 {sum(x>10 for x in times)} 项，超过 30 秒 {sum(x>30 for x in times)} 项。失败等待不参与这些分位数。','',
           '最慢的完整交付依次为'+ '、'.join(f'{r["id"]} {r["title"]} {r["deliverySeconds"]:.2f} 秒' for r in slow)+'。','',
           '| 类型 | 通过/总数 | 成功中位数（秒） | 最慢成功（秒） |','| --- | ---: | ---: | ---: |']
    for k,label in labels.items():
        a=[r for r in rec if r['kind']==k]; t=[r['deliverySeconds'] for r in a if r['ok']]
        lines.append(f'| {label} | {len(t)}/{len(a)} | {fmt(q(t,.5) if t else None)} | {fmt(max(t) if t else None)} |')
    lines+=['','## 逐项结果','','交付列为观测上界。若只交付了一部分或有额外打扰，该列可有数字，整项仍判失败。无可核实交付以 — 表示。观察列从第一次回车到最后一次核对或放弃，不含最后额外的 1.1 秒安静观察。','',
            '| 编号 | 目标 | 交付（秒） | 观察（秒） | 全项判定 |','| ---: | --- | ---: | ---: | --- |']
    for r in rec:
        gap=', '.join(k for k,v in r.get('checks',{}).items() if not v);why='通过' if r['ok'] else '未通过 '+str(r.get('error',gap)).replace('|','/').replace('\n',' ')[:155]
        lines.append(f'| {r["id"]} | {r["title"]} | {fmt(r.get("deliverySeconds"))} | {fmt(r.get("observedSeconds"))} | {why} |')
    lines+=['','## 已有 Ultrafast 记录','',
            '12 月 3 日的[同类实测](../../../../.local/sol-luna-dec03/report.md)保留了实际服务端 tier 回执。Sol Ultrafast 有 10 次交互卡成功样本，其中五次纸张换算。旧题是重复的简单卡，新题每个只做一次，模型上下文、执行器和缓存条件也有变化。']
    history=ROOT/'.local/sol-luna-dec03/study/results.json'
    if history.exists():
        base=[x for x in load(history) if x.get('model')=='gpt-6.2-sol' and x['id'] in ('paper-mass','proof-stages') and x.get('ok') and any(e.get('tier')=='ultrafast' for e in x['trace'])]
        new=[r for r in success if r['kind']=='software']
        if base and new:
            old=q([x['committedSeconds'] for x in base],.5)
            early=q([x['firstCardSeconds'] for x in new if 'firstCardSeconds' in x],.5)
            effect=q([x['effectSeconds'] for x in base],.5)
            lo=q([x['turns'][0]['settled'] for x in new],.5);hi=q([x['deliverySeconds'] for x in new],.5)
            lines += ['',f'两组最接近的时点是宿主出现卡片。历史 {len(base)} 项中位 {old:.2f} 秒，本轮 {len(new)} 个通过的小软件为 {early:.2f} 秒，差 {early-old:+.2f} 秒。两套驱动观察卡片的方式略有差别。历史首次点击见效中位 {effect:.2f} 秒。本轮没有独立记录首次点击生效的瞬间，但首次点击发生在输入流程结束之后，且在重新打开核验之前，因此对应中位数介于 {lo:.2f} 和 {hi:.2f} 秒之间。后者还包含额外操作和持久化验证。不能把全部差值归因于服务档。']
    lines+=['','上一轮出处、多轮、文件和持久工具的 pressure.json 有逐次模型耗时与秒级诊断时间，没有逐项从回车计到目的地的时钟。不能把模型耗时相加当成交付基线。没有针对这 50 项重跑 Ultrafast。','']
    (DEST/'report.md').write_text('\n'.join(lines))
    compact=[{k:v for k,v in r.items() if k not in ['trace']}|{'modelRequests':[{k:e[k] for k in ('model','serviceTier','stage') if k in e} for e in r.get('trace',[]) if e.get('event')=='model_request']} for r in rec]
    (DEST/'results.json').write_text(json.dumps(dict(manifest=manifest,batchWallSeconds=elapsed,rows=compact),ensure_ascii=False,indent=2)+'\n')
if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('folder',type=Path); report(p.parse_args().folder)
