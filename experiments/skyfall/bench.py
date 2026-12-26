"""Paired bilingual probes. Only the task, app and controls go into the model."""

import json
import statistics
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent


def screen(app, *items):
    controls = [dict(id=f"n1_{i}", role=role, label=label) for i, (role, label) in enumerate(items, 1)]
    return dict(app=app, controls=controls)


desktop = screen("Finder", ("AXButton", "返回"), ("AXButton", "共享"), ("AXButton", "搜索"))
chrome = screen(
    "Google Chrome",
    ("AXButton", "返回"),
    ("AXButton", "前进"),
    ("AXButton", "重新加载"),
    ("AXTextField", "地址和搜索栏"),
    ("AXButton", "搜索图标"),
    ("AXButton", "新建标签页"),
)
calc = screen("计算器", *(("AXButton", name) for name in ["7", "8", "9", "加", "乘", "等于", "全部清除"]))
maps = screen(
    "地图",
    ("AXTextField", "搜索地图"),
    ("AXButton", "我的位置"),
    ("AXButton", "对黄山风景区重新排序"),
    ("AXButton", "对千岛湖风景区重新排序"),
    ("AXButton", "添加停靠站"),
)
weather = screen(
    "天气", ("AXTextField", "搜索城市"), ("AXStaticText", "北京 18°C 晴"), ("AXStaticText", "上海 22°C 阴")
)

# A single action label is scored only where there is one intended step.
# Free-form arguments and compound instructions are reported separately.
CASES = [
    (desktop, "打开计算器", "Open Calculator", "open", None),
    (desktop, "打开浏览器", "Open the browser", "open", None),
    (chrome, "按回车键", "Press Return", "press", None),
    (chrome, "输入芒果TV", "Type 芒果TV", "type", None),
    (chrome, "点击重新加载按钮", "Click the reload button", "click", "n1_3"),
    (chrome, "点击新建标签页", "Click the new tab button", "click", "n1_6"),
    (chrome, "向下滚动", "Scroll down", "scroll", None),
    (calc, "点击乘号", "Click the multiplication button", "click", "n1_5"),
    (calc, "点击全部清除按钮", "Click the all-clear button", "click", "n1_7"),
    (maps, "点击添加停靠站", "Click Add Stop", "click", "n1_5"),
    (weather, "屏幕上北京的温度是多少？", "What temperature is shown for Beijing?", "answer", None),
    (calc, "点击蓝牙设置按钮", "Click the Bluetooth settings button", "decline", None),
    (desktop, "打开浏览器，然后搜索芒果TV", "Open the browser and search for 芒果TV", None, None),
    (maps, "先去千岛湖再去黄山", "Go to Qiandao Lake before Huangshan", None, None),
]


def cases():
    for i, (view, zh, en, route, target) in enumerate(CASES, 1):
        # Alternate the language that gets the first pass on each pair.
        pair = [("zh", zh), ("en", en)]
        for lang, task in pair if i % 2 else reversed(pair):
            yield dict(case=i, lang=lang, route=route, target=target), dict(task=task, **view)


def summarize(rows):
    for lang in ["zh", "en"]:
        part = [r for r in rows if r["lang"] == lang]
        scored = [r for r in part if r["expected"]]
        clicks = [r for r in part if r["target"]]
        correct = sum(r["result"]["route"] == r["expected"] for r in scored)
        picked = sum(
            r["result"].get("target_id") == r["target"] and r["result"].get("verify") == "yes" for r in clicks
        )
        median = statistics.median(r["result"]["ms"] for r in part)
        print(
            f"{lang} route {correct}/{len(scored)}, verified click {picked}/{len(clicks)}, median {median} ms",
            file=sys.stderr,
        )


def main():
    tests = list(cases())
    payload = "".join(json.dumps(req, ensure_ascii=False) + "\n" for _, req in tests)
    output = subprocess.run(
        ["bash", str(ROOT / "run.sh"), "--jsonl"],
        input=payload,
        text=True,
        stdout=subprocess.PIPE,
        check=True,
    )
    replies = [json.loads(line) for line in output.stdout.splitlines() if line.startswith("{")]
    if len(replies) != len(tests):
        raise RuntimeError(f"Expected {len(tests)} results, received {len(replies)}")
    rows = []
    for (key, request), result in zip(tests, replies):
        if "error" in result or result.get("executed") is not False:
            raise RuntimeError(f"{request['task']}: {result}")
        row = dict(
            case=key["case"],
            lang=key["lang"],
            task=request["task"],
            expected=key["route"],
            target=key["target"],
            result=result,
        )
        rows.append(row)
        print(json.dumps(row, ensure_ascii=False))
    summarize(rows)


if __name__ == "__main__":
    main()
