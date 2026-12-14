"""Emit an isolated goal-round-50 fixture to stdin, or inspect a previous result.

Example from the checkout root
    python3 Tests/check_interactive_apps.py spectrum | python3 scripts/check.py --generative-latency .local/spectrum --latency-case goal-round-50
    python3 Tests/check_interactive_apps.py spectrum .local/spectrum/result.json
"""
import argparse
import json
from pathlib import Path

PROMPTS = {
    "spectrum": ["做一个调色盘，带颜色选择和复制功能。", "要求上面有个色盘，就是可以点击选择颜色"],
    "swatches": ["想要一张所见即所得的选色卡。上面铺满可以直接点的彩色色块，点一下就预览并显示色号，再按一下复制到剪贴板。"],
    "grid": ["做一个可以点亮或熄灭任意格子的 4 行 8 列节奏编辑器，点亮的格子显示出来，显示总共点亮几格，还要能一键清空。"],
}

PROBE = """
const controls = [...document.querySelectorAll('button,[role=button],[tabindex],[data-color],[data-hex]')];
const options = controls.filter(e=>!e.hasAttribute('data-copy') && !e.innerText?.trim() && e.getBoundingClientRect().width);
const canvas = document.querySelector('canvas');
const choices = canvas ? [canvas,canvas] : [options[1] || options[0], options.at(-1)];
const before = document.body.innerText, changes = [];
for (const [i,el] of choices.entries()) {
    if (!el) continue;
    const r = el.getBoundingClientRect(), x = r.left + r.width*(i ? 0.8 : 0.2), y = r.top + r.height*0.4;
    const target = document.elementFromPoint(x,y);
    if (!target) continue;
    for (const k of ['pointerdown','mousedown','pointerup','mouseup','click']) {
        target.dispatchEvent(new PointerEvent(k,{clientX:x,clientY:y,bubbles:true,pointerType:'mouse',
            pointerId:1,buttons:k.endsWith('down') ? 1 : 0}));
    }
    await new Promise(resolve=>setTimeout(resolve,100));
    changes.push([document.body.innerText, document.querySelector('[data-copy]')?.getAttribute('data-copy') || '']);
}
document.querySelector('[data-copy]')?.click();
const result = {before,changes,canvas:!!canvas,width:innerWidth,contentWidth:document.body.scrollWidth};
"""
CLEAR = """
const clear = controls.find(e=>/clear|reset|清空/i.test(e.textContent));
if (clear) {
    clear.click();
    await new Promise(resolve=>setTimeout(resolve,100));
    result.clear = document.body.innerText;
}
"""


def inspect(data):
    for index, shot in enumerate(data.get("snapshots", [])):
        result = shot["result"]
        print(index, shot["id"], result["before"], result["changes"])
        print("Stored", shot["state"], "pasteboard", shot.get("copied"), "reset", result.get("clear"))
    print("Review the before/after PNGs and app checks if the generated controls differ from the probe.")
    print("Focus taken", data.get("focusTaken"), "errors", data.get("error"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("case", choices=PROMPTS)
    parser.add_argument("result", nargs="?", type=Path)
    args = parser.parse_args()
    if args.result:
        inspect(json.loads(args.result.read_text()))
    else:
        prompts = PROMPTS[args.case]
        probe = PROBE + (CLEAR if args.case == "grid" else "") + "return result"
        print(json.dumps(dict(id=args.case, kind="software", title=args.case, prompts=prompts,
                              expect=[], observeInteractions=True, probes=[probe] * len(prompts)), ensure_ascii=False))
