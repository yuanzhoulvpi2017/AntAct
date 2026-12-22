"""Real AgentScope/DeepSeek with a simulated Mac. Never invokes a desktop action."""

import asyncio
import os
import logging

import main


async def test(model):
    responses = []
    board = main.Board(lambda event: responses.append(event))
    for seq, text in enumerate(
        (
            "打开浏览器，进入B站，然后搜索编程教程",
            "把刚才的关键词换成旅行",
            "打开计算器，然后计算八十九乘七十八等于多少",
            "打开浏览器，搜索B站",
        ),
        1,
    ):
        turn = board.start({"text": text, "id": seq, "intent": "APPEND" if seq == 2 else "NEW"})
        job = asyncio.create_task(turn.run(model))
        calls = []
        while not job.done():
            await asyncio.sleep(0.02)
            while responses:
                req = responses.pop(0)
                if "call" not in req:
                    continue
                calls.append((req["tool"], req["args"]))
                turn.receipt(
                    dict(
                        req,
                        receipt="result",
                        ok=True,
                        detail="成功",
                        data={
                            "app": "计算器",
                            "buttons": list("0123456789") + ["等于", "乘", "加", "全部清除"],
                        }
                        if req["tool"] == "ax_snapshot"
                        else "成功",
                    )
                )
        await job
        print(seq, turn.meta["state"], turn.meta["detail"], calls, flush=True)
        assert turn.meta["state"] == "completed"
        if seq in (1, 2, 4):
            assert calls == [
                (
                    "web_search",
                    {"site": "B站" if seq < 4 else "", "query": {1: "编程教程", 2: "旅行", 4: "B站"}[seq]},
                )
            ]
        else:
            assert calls[:3] == [
                ("open_app", {"name": "计算器"}),
                ("ax_snapshot", {}),
                ("ax_press", {"buttons": ["全部清除", "8", "9", "乘", "7", "8", "等于"]}),
            ]
            assert all(name == "ax_snapshot" for name, _ in calls[3:])


async def start():
    logging.disable(logging.CRITICAL)
    model = main.build_model(os.environ["DEEPSEEK_API_KEY"])
    try:
        await asyncio.wait_for(test(model), 90)
    finally:
        await model.client.close()


if __name__ == "__main__":
    asyncio.run(start())
