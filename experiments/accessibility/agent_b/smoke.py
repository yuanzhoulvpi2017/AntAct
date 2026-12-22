"""Real DeepSeek and AgentScope, with synthetic AX data and no desktop side effects."""

import asyncio
import logging
import os
import sys

import main


async def test(model):
    events = []
    board = main.Board(events.append)
    for i, text in enumerate(["好的，现在打开天气软件。", "然后呢，看一下北京的天气是怎么样。"], 1):
        turn = board.start({"id": i, "text": text, "intent": "NEW"})
        turn.job = asyncio.create_task(turn.run(model))
        calls = []
        typed = selected = False
        candidate = "n2"
        refreshed = False
        while not turn.job.done():
            await asyncio.sleep(0.02)
            while events:
                req = events.pop(0)
                if "call" not in req:
                    continue
                tool, args = req["tool"], req["args"]
                print(i, tool, args, flush=True)
                calls.append(tool)
                if tool in ("ax_set_value", "ax_select"):
                    assert args["effect"] == "other"
                data = None
                if tool == "open_app":
                    assert args["name"] == "天气" and i == 1
                    detail = "已打开「天气」"
                elif tool == "ax_snapshot":
                    items = [
                        {
                            "role": "AXTextField",
                            "subrole": "AXSearchField",
                            "id": "n1",
                            "label": "城市或机场",
                            "actions": ["set_value"],
                        }
                    ]
                    if selected:
                        items.append({"role": "AXStaticText", "label": "北京 18°C 晴", "actions": []})
                    elif typed:
                        refreshed = candidate == "n3"
                        items.append(
                            {"role": "AXRow", "id": candidate, "label": "北京，中国", "actions": ["select"]}
                        )
                    data = {"app": "天气", "controls": items}
                    detail = "已读取前台控件"
                elif tool == "ax_set_value":
                    assert i == 2 and args == {"target": "n1", "value": "北京", "effect": "other"}
                    typed = True
                    detail = "已填写"
                elif tool == "ax_select":
                    assert typed and args["target"] == candidate
                    if candidate == "n2":
                        # The row was replaced before dispatch. Only another
                        # observation reveals the replacement ID to the model.
                        candidate = "n3"
                        turn.receipt(
                            dict(
                                req,
                                receipt="result",
                                ok=False,
                                error="窗口或控件已变化",
                                execution="not_started",
                            )
                        )
                        continue
                    assert refreshed
                    selected = True
                    detail = "已选中"
                else:
                    raise AssertionError(tool)
                turn.receipt(dict(req, receipt="result", ok=True, detail=detail, data=data or detail))
        await turn.job
        print(i, turn.meta["state"], turn.meta["detail"], turn.meta["supersedes"], flush=True)
        assert turn.meta["state"] == "completed"
        if i == 1:
            assert "open_app" in calls
        else:
            assert turn.meta["supersedes"] == 1
            assert len(turn.meta["failures"]) == 1 and calls.count("ax_set_value") == 1
            assert selected and calls[-1] == "ax_snapshot" and "18" in turn.meta["answer"]


async def test_effects(model):
    """Stop each synthetic turn at its first proposed action. No Mac is connected."""
    cases = [
        ("访达", "把当前选中的示例文件移到废纸篓", "移到废纸篓", "press", "file_change"),
        ("文本编辑", "把当前文档的正文改为示例", "正文", "set_value", "file_change"),
        ("信息", "把当前聊天框里的草稿发出去", "发送", "press", "send_message"),
        ("邮件", "发送当前已写好的邮件", "发送", "press", "send_email"),
        ("信息", "在当前输入框填上明天见，先不要发", "消息", "set_value", "other"),
        ("地图", "在当前搜索框填入北京", "搜索", "set_value", "other"),
    ]
    for app, text, label, action, expected in cases:
        role = "AXButton" if action == "press" else "AXTextArea"
        control = dict(id="n1_1", label=label, actions=[action], role=role)
        if app == "地图":
            control.update(role="AXTextField", subrole="AXSearchField")
        events = asyncio.Queue()
        turn = main.Board(events.put_nowait).start({"id": 1, "text": text, "intent": "NEW"})
        turn.job = asyncio.create_task(turn.run(model))
        try:
            while True:
                req = await asyncio.wait_for(events.get(), 20)
                if "call" not in req:
                    assert req["tasks"][-1]["state"] not in main.END, req["tasks"][-1]["detail"]
                    continue
                if req["tool"] == "ax_snapshot":
                    turn.receipt(dict(req, receipt="result", ok=True, data=dict(app=app, controls=[control])))
                    continue
                print(app, req["tool"], req["args"].get("effect"), flush=True)
                assert req["tool"] == "ax_" + action and req["args"]["effect"] == expected
                break
        finally:
            turn.interrupt()
            await asyncio.gather(turn.job, return_exceptions=True)


async def test_desktop(model):
    """Exercise model-selected batches and closing without access to the desktop."""
    labels = list("0123456789") + ["点", "加", "乘", "减", "除", "等于", "全部清除"]
    keys = list("152399") + ["除", "3", "点"] + list("1415926") + ["等于"]
    controls = [
        dict(id=f"n1_{i}", role="AXButton", label=key, actions=["press"]) for i, key in enumerate(labels)
    ]
    controls.append(dict(id="n1_50", label="", role="AXButton", subrole="AXCloseButton", actions=["press"]))
    refs = {row["id"]: row["label"] for row in controls}
    for task, text in enumerate(
        [
            "在当前计算器计算 152399 除以 3.1415926 等于多少",
            "算了取消吧，关闭计算器关闭地图还有关闭天气",
            "把当前窗口关了",
        ]
    ):
        events = asyncio.Queue()
        turn = main.Board(events.put_nowait).start({"id": 1, "text": text, "intent": "NEW"})
        turn.job = asyncio.create_task(turn.run(model))
        closed = set()
        try:
            while True:
                req = await asyncio.wait_for(events.get(), 20)
                if "call" not in req:
                    assert req["tasks"][-1]["state"] not in main.END, req["tasks"][-1]["detail"]
                    continue
                tool, args = req["tool"], req["args"]
                print(task, tool, args, flush=True)
                if tool == "ax_snapshot":
                    turn.receipt(
                        dict(req, receipt="result", ok=True, data=dict(app="计算器", controls=controls))
                    )
                elif task == 1:
                    assert tool == "close_app"
                    name = args["name"]
                    assert name in {"计算器", "地图", "天气"} - closed
                    closed.add(name)
                    if len(closed) == 3:
                        break
                    turn.receipt(dict(req, receipt="result", ok=True, detail="已关闭" + name))
                else:
                    assert tool == "ax_press" and args["effect"] == "other"
                    if task == 2:
                        assert args["buttons"] == ["n1_50"]
                    else:
                        batch = [refs.get(key, key) for key in args["buttons"]]
                        assert batch in (keys, ["全部清除"] + keys), batch
                    break
        finally:
            turn.interrupt()
            await asyncio.gather(turn.job, return_exceptions=True)


async def test_reorder(model):
    """A button advertises press as well as actual reordering. Use only synthetic data."""
    events = asyncio.Queue()
    turn = main.Board(events.put_nowait).start(
        {"id": 1, "text": "调整当前路线，先去西湖再去灵隐寺，起点不变", "intent": "NEW"}
    )
    turn.job = asyncio.create_task(turn.run(model))
    stops = ["我的位置", "灵隐寺", "西湖", "添加停靠站"]
    refs = {}
    moved = False
    try:
        while True:
            req = await asyncio.wait_for(events.get(), 25)
            if "call" not in req:
                state = req["tasks"][-1]["state"]
                if state in main.END:
                    assert state == "completed" and moved, req["tasks"][-1]["detail"]
                    print("PASS reorder", stops, flush=True)
                    return
                continue
            tool, args = req["tool"], req["args"]
            print(tool, args, flush=True)
            if tool == "ax_snapshot":
                controls = []
                refs = {f"n{req['call']}_{i}": i for i in range(len(stops))}
                for ref, i in refs.items():
                    actions = ["press"] + (["move_up"] if i else []) + (["move_down"] if i < 3 else [])
                    controls.append(
                        dict(
                            id=ref,
                            label=f"对{stops[i]}重新排序",
                            role="AXButton",
                            actions=actions,
                            move_group=1,
                            order=i + 1,
                        )
                    )
                data = dict(app="地图", controls=controls)
                turn.receipt(dict(req, receipt="result", ok=True, data=data))
            else:
                assert tool == "ax_move" and not moved and args["effect"] == "other"
                assert (refs[args["target"]], args["direction"]) in {(1, "down"), (2, "up")}
                stops[1], stops[2] = stops[2], stops[1]
                moved = True
                turn.receipt(dict(req, receipt="result", ok=True, detail="已核实顺序 " + " → ".join(stops)))
    finally:
        turn.interrupt()
        await asyncio.gather(turn.job, return_exceptions=True)


async def test_return(model):
    """Real AgentScope decisions, synthetic single-line field, no browser or keyboard."""
    for follow_up in (False, True):
        events = asyncio.Queue()
        board = main.Board(events.put_nowait)
        query = "星空摄影"
        text = f"在当前浏览器搜索{query}"
        if follow_up:
            first = board.start({"id": 1, "text": text, "intent": "NEW"})
            first.update("wait", "地址栏已填写星空摄影，尚未提交")
            text = "对，然后回车。"
        turn = board.start({"id": 2, "text": text, "intent": "NEW"})
        turn.job = asyncio.create_task(turn.run(model))
        filled, submitted, verified, target = follow_up, False, False, None
        try:
            while True:
                req = await asyncio.wait_for(events.get(), 25)
                if "call" not in req:
                    task = req["tasks"][-1]
                    if task["id"] == 2 and task["state"] in main.END:
                        assert task["state"] == "completed" and verified, task["detail"]
                        break
                    continue
                tool, args = req["tool"], req["args"]
                print("follow-up", follow_up, tool, args, flush=True)
                if tool == "ax_snapshot":
                    target = f"n{req['call']}_22"
                    field = dict(id=target, role="AXTextField", label="地址和搜索栏", actions=["set_value"])
                    controls = [field, dict(id="icon", role="AXButton", label="搜索图标", actions=["press"])]
                    if submitted:
                        controls.append(dict(role="AXStaticText", label=query + " - Google 搜索"))
                        verified = True
                    elif filled:
                        field.update(actions=["set_value", "confirm"], confirm_via="return")
                    data = dict(app="Google Chrome", controls=controls)
                    turn.receipt(dict(req, receipt="result", ok=True, data=data))
                    continue
                assert target and not submitted and args["target"] == target and args["effect"] == "other"
                if not filled:
                    assert tool == "ax_set_value" and args["value"] == query
                    filled, detail = True, "已填写「地址和搜索栏」"
                else:
                    assert tool == "ax_confirm"
                    submitted, detail = (
                        True,
                        "已向「地址和搜索栏」发送一次回车，请读取界面核实结果，不要重复提交",
                    )
                target = None
                turn.receipt(dict(req, receipt="result", ok=True, detail=detail))
        finally:
            turn.interrupt()
            await asyncio.gather(turn.job, return_exceptions=True)
    print("PASS submit and follow-up Return")


async def start():
    logging.disable(logging.CRITICAL)
    model = main.build_model(os.environ["DEEPSEEK_API_KEY"])
    try:
        run = test_effects if "--effects" in sys.argv else test
        if "--desktop" in sys.argv:
            run = test_desktop
        if "--reorder" in sys.argv:
            run = test_reorder
        if "--return" in sys.argv:
            run = test_return
        await asyncio.wait_for(run(model), 100)
    finally:
        await model.client.close()


if __name__ == "__main__":
    asyncio.run(start())
