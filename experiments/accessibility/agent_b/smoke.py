"""Real DeepSeek and AgentScope, with synthetic AX data and no desktop side effects."""

import asyncio
import logging
import os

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
                    assert i == 2 and args == {"target": "n1", "value": "北京"}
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


async def start():
    logging.disable(logging.CRITICAL)
    model = main.build_model(os.environ["DEEPSEEK_API_KEY"])
    try:
        await asyncio.wait_for(test(model), 100)
    finally:
        await model.client.close()


if __name__ == "__main__":
    asyncio.run(start())
