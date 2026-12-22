"""Offline tests using the installed AgentScope loop and a mock DeepSeek endpoint."""

import asyncio
import json
import unittest
from unittest.mock import patch

import httpx
from agentscope.model import DeepSeekChatModel

import main


def request(i, text="打开计算器", intent="NEW", parent=0):
    return {"id": i, "text": text, "intent": intent, "supersedes": parent}


class PlannerTest(unittest.IsolatedAsyncioTestCase):
    async def test_real_tool_schemas_and_receipts(self):
        events = []
        board = main.Board(events.append)
        previous = board.start(request(1, "上轮的独立任务"))
        previous.update("completed", "已完成旧任务")
        turn = board.start(request(2))
        calls = [
            ("read_plan", {}),
            ("revise_plan", {"steps": ["open_app"], "continue_from": 0}),
            ("open_app", {"name": "计算器"}),
            ("ax_snapshot", {}),
            ("ax_press", {"buttons": ["n3_31"], "effect": "other"}),
            ("revise_plan", {"steps": ["ax_snapshot", "ax_press"], "continue_from": 0}),
            ("ax_snapshot", {}),
            ("ax_press", {"buttons": ["n4_56"], "effect": "other"}),
            ("finish_plan", {"completed": True, "answer": "已打开"}),
        ]
        received = []

        def respond(req):
            body = json.loads(req.content)
            received.append(body)
            index = len(received) - 1
            assistant = {"role": "assistant", "content": "已完成"}
            if index < len(calls):
                name, args = calls[index]
                assistant.update(
                    content=None,
                    tool_calls=[
                        dict(
                            id=f"call_{index}",
                            type="function",
                            function={"name": name, "arguments": json.dumps(args)},
                        )
                    ],
                )
            return httpx.Response(
                200,
                json={
                    "id": "test",
                    "object": "chat.completion",
                    "created": 1,
                    "model": body["model"],
                    "choices": [
                        {
                            "index": 0,
                            "finish_reason": "tool_calls" if index < len(calls) else "stop",
                            "message": assistant,
                        }
                    ],
                    "usage": {"prompt_tokens": 40, "completion_tokens": 10, "total_tokens": 50},
                },
            )

        async with httpx.AsyncClient(transport=httpx.MockTransport(respond)) as client:

            def setup(**kwargs):
                kwargs["client_kwargs"]["http_client"] = client
                return DeepSeekChatModel(**kwargs)

            with patch("agentscope.model.DeepSeekChatModel", side_effect=setup) as factory:
                factory.Parameters = DeepSeekChatModel.Parameters
                model = main.build_model("mock")
            job = asyncio.create_task(turn.run(model))
            for _ in range(100):
                if turn.pending or job.done():
                    break
                await asyncio.sleep(0.02)
            self.assertEqual(
                {t["function"]["name"] for t in received[0]["tools"]},
                {
                    "read_plan",
                    "revise_plan",
                    "ax_snapshot",
                    "open_app",
                    "close_app",
                    "ax_press",
                    "ax_move",
                    "ax_set_value",
                    "ax_select",
                    "ax_confirm",
                    "finish_plan",
                },
            )
            for tool in received[0]["tools"]:
                fn = tool["function"]
                if fn["name"] == "ax_move":
                    self.assertEqual(set(fn["parameters"]["properties"]["direction"]["enum"]), {"up", "down"})
                if fn["name"] in {"ax_press", "ax_move", "ax_select", "ax_set_value", "ax_confirm"}:
                    params = fn["parameters"]
                    self.assertIn("effect", params["required"])
                    self.assertEqual(
                        set(params["properties"]["effect"]["enum"]),
                        {"other", "file_change", "send_message", "send_email"},
                    )
            self.assertEqual(received[0]["thinking"], {"type": "disabled"})
            payload = json.dumps(received[0]["messages"], ensure_ascii=False)
            self.assertIn("上轮的独立任务", payload)
            self.assertNotIn("NEW", payload)
            self.assertEqual(events[-1].get("tool"), "open_app", events[-1])
            self.assertFalse(job.done())
            self.assertEqual(turn.meta["state"], "running")
            turn.receipt({"id": 2, "call": 1, "receipt": "result", "ok": True, "detail": "Mac 回执"})
            for call, button in [(2, "n3_31"), (4, "n4_56")]:
                for index, tool in [(call, "ax_snapshot"), (call + 1, "ax_press")]:
                    async with asyncio.timeout(3):
                        while not turn.pending or turn.serial < index:
                            self.assertFalse(job.done())
                            await asyncio.sleep(0.01)
                    self.assertEqual(events[-1]["tool"], tool)
                    result = dict(id=2, call=index, receipt="result", ok=True)
                    if tool == "ax_snapshot":
                        result["data"] = {"app": "计算器", "controls": [{"id": button, "actions": ["press"]}]}
                    else:
                        self.assertEqual(events[-1]["args"]["buttons"], [button])
                        if index == 3:
                            result.update(ok=False, error="窗口或控件已变化", execution="not_started")
                        else:
                            result.update(detail="按下按钮")
                    turn.receipt(result)
            await asyncio.wait_for(job, 3)
            self.assertEqual(turn.meta["state"], "completed")
            self.assertIn("窗口或控件已变化", json.dumps(received[5]["messages"][-1], ensure_ascii=False))
            self.assertIn("not_started", json.dumps(received[5]["messages"][-1]))
            self.assertEqual(len(turn.meta["failures"]), 1)
            self.assertEqual(len(turn.meta["items"]), 4)
            self.assertIn("Mac 回执", json.dumps(received[-1]["messages"], ensure_ascii=False))
            self.assertEqual(turn.meta["items"][0]["state"], "completed")

    async def test_handoff_uses_same_context_and_ignores_old_receipt(self):
        board = main.Board(lambda event: None)
        first = board.start(request(1))
        first.revise_plan(["open_app", "ax_press"], 0)
        job = asyncio.create_task(first.open_app("计算器"))
        await asyncio.sleep(0)
        first.receipt(dict(id=1, call=1, receipt="result", ok=True, detail="opened"))
        await job
        second_call = asyncio.create_task(first.ax_press(["8", "9"], "other"))
        await asyncio.sleep(0)
        first.receipt(dict(id=1, call=2, receipt="step", detail="8"))
        second = board.start(request(2, "换成别的算式", "APPEND", 1))
        self.assertIs(first.board.context, second.board.context)
        self.assertEqual(second.meta["plan_id"], 1)
        self.assertEqual(second.read_plan()[0]["steps"], ["8"])
        self.assertEqual([i["state"] for i in second.read_plan()[0]["items"]], ["completed", "interrupted"])
        first.receipt(dict(id=1, call=2, receipt="result", ok=True))
        self.assertFalse(second_call.done())
        second_call.cancel()
        await asyncio.gather(second_call, return_exceptions=True)
        self.assertEqual(first.meta["state"], "interrupted")
        self.assertEqual(second.meta["state"], "planning")
        third = board.start(request(3, "打开时钟"))
        self.assertEqual([r["id"] for r in third.read_plan()], [1, 2, 3])
        self.assertEqual(third.meta["plan_id"], 3)
        third.revise_plan(["ax_snapshot"], continue_from=1)
        self.assertEqual(third.meta["plan_id"], 1)
        self.assertEqual(third.meta["supersedes"], 1)
        third.revise_plan(["ax_snapshot"], continue_from=4)
        self.assertEqual(third.meta["supersedes"], 1)
        self.assertEqual(first.meta["state"], "interrupted")

    async def test_same_tick_receipt_before_takeover(self):
        board = main.Board(lambda event: None)
        first = board.start(request(1))
        job = asyncio.create_task(first.open_app("计算器"))
        await asyncio.sleep(0)
        first.receipt(dict(id=1, call=1, receipt="result", ok=True, detail="opened"))
        second = board.start(request(2, "然后计算", "APPEND", 1))
        self.assertEqual(second.read_plan()[0]["items"][0]["state"], "completed")
        self.assertNotEqual(first.task.state, "completed")
        await asyncio.gather(job, return_exceptions=True)

    async def test_open_candidates_are_not_an_execution(self):
        turn = main.Board(lambda event: None).start(request(1, "打开编辑器"))
        turn.revise_plan(["open_app"], 0)
        job = asyncio.create_task(turn.open_app("编辑器"))
        await asyncio.sleep(0)
        options = ["Visual Studio Code", "文本编辑"]
        turn.receipt(dict(id=1, call=1, receipt="options", candidates=options))
        data = await job
        self.assertFalse(data["opened"])
        self.assertEqual(data["candidates"], options)
        self.assertFalse(turn.observed)
        turn.finish_plan(True, "错误的成功")
        self.assertEqual(turn.meta["state"], "planning")
        retry = asyncio.create_task(turn.open_app(options[0]))
        await asyncio.sleep(0)
        turn.receipt(dict(id=1, call=1, receipt="result", ok=True))
        self.assertFalse(retry.done())
        turn.receipt(dict(id=1, call=2, receipt="proposed"))
        self.assertEqual(turn.meta["state"], "proposed")
        turn.receipt(dict(id=1, call=2, receipt="result", ok=True, detail="已打开 Visual Studio Code"))
        await retry
        self.assertEqual(len(turn.meta["items"]), 1)
        self.assertEqual(turn.meta["items"][0]["state"], "completed")

    async def test_effect_survives_tool_call_and_approval(self):
        events = []
        turn = main.Board(events.append).start(request(1))
        for i, (effect, op) in enumerate(
            [
                ("send_message", turn.ax_press(["n1"], "send_message")),
                ("file_change", turn.ax_set_value("n2", "文档", "file_change")),
                ("send_email", turn.ax_confirm("n3", "send_email")),
                ("other", turn.ax_select("n4", "other")),
                ("file_change", turn.ax_move("n5", "down", "file_change")),
            ],
            1,
        ):
            job = asyncio.create_task(op)
            await asyncio.sleep(0)
            self.assertEqual(events[-1]["args"]["effect"], effect)
            if effect != "other":
                turn.receipt(dict(id=1, call=i, receipt="proposed"))
                self.assertEqual(turn.meta["state"], "proposed")
                self.assertFalse(job.done())
            turn.receipt(dict(id=1, call=i, receipt="result", ok=True, detail="模拟回执"))
            await job

    async def test_move_requires_verified_receipt(self):
        events = []
        turn = main.Board(events.append).start(request(1))
        turn.revise_plan(["ax_move"], 0)
        await turn.ax_move("n1_3", "delete", "other")
        self.assertEqual(turn.serial, 0)
        job = asyncio.create_task(turn.ax_move("n1_3", "up", "other"))
        await asyncio.sleep(0)
        self.assertEqual(events[-1]["tool"], "ax_move")
        self.assertEqual(events[-1]["args"], dict(target="n1_3", direction="up", effect="other"))
        turn.receipt(dict(id=1, call=1, receipt="result", ok=False, error="未核实顺序", execution="unknown"))
        self.assertEqual((await job)["error"], "未核实顺序")
        self.assertEqual(turn.meta["state"], "recovering")
        self.assertFalse(any(i["state"] == "completed" for i in turn.meta["items"]))

    async def test_wrong_call_confirm_failure_and_duplicate(self):
        events = []
        turn = main.Board(events.append).start(request(3))
        job = asyncio.create_task(turn.ax_set_value("n1_2", "北京", "other"))
        await asyncio.sleep(0)
        turn.receipt(dict(id=3, call=2, receipt="result", ok=True))
        turn.receipt(dict(id=1, call=1, receipt="result", ok=True))
        self.assertFalse(job.done())
        turn.receipt(dict(id=3, call=1, receipt="proposed"))
        self.assertEqual(turn.meta["state"], "proposed")
        turn.receipt(dict(id=3, call=1, receipt="result", ok=True, detail="已提交"))
        await job
        turn.receipt(dict(id=3, call=1, receipt="result", ok=False))
        self.assertEqual(turn.serial, 1)
        job = asyncio.create_task(turn.ax_snapshot())
        await asyncio.sleep(0)
        turn.receipt(dict(id=3, call=2, receipt="result", ok=False, error="窗口已变化"))
        result = await job
        self.assertEqual(result["error"], "窗口已变化")
        self.assertEqual(result["execution"], "unknown")
        self.assertTrue(turn.active)
        self.assertEqual(turn.meta["state"], "recovering")
        turn.finish_plan(False, "暂时无法读取")
        self.assertEqual(turn.meta["state"], "wait")
        self.assertEqual(turn.serial, 2)

    async def test_stale_confirmation_can_change_plan_without_replaying_fill(self):
        events = []
        board = main.Board(events.append)
        turn = board.start(request(1, "查询路线"))
        turn.revise_plan(["ax_set_value", "ax_confirm"], 0)
        job = asyncio.create_task(turn.ax_set_value("n4_113", "黄山风景区", "other"))
        await asyncio.sleep(0)
        turn.receipt(dict(id=1, call=1, receipt="result", ok=True, detail="已填写"))
        await job
        job = asyncio.create_task(turn.ax_confirm("n4_113", "other"))
        await asyncio.sleep(0)
        error = "没有有效的界面快照，旧控件编号已失效"
        turn.receipt(dict(id=1, call=2, receipt="result", ok=False, error=error, execution="not_started"))
        result = await job
        self.assertEqual(
            result,
            dict(ok=False, tool="ax_confirm", call=2, error=error, execution="not_started", pressed=[]),
        )
        self.assertEqual(turn.serial, 2)
        turn.revise_plan([], 0)
        turn.finish_plan(True, "没有新证据")
        self.assertTrue(turn.active)
        turn.revise_plan(["ax_snapshot"], 0)
        job = asyncio.create_task(turn.ax_snapshot())
        await asyncio.sleep(0)
        turn.receipt(dict(id=1, call=3, receipt="result", ok=True, data={"app": "地图"}))
        self.assertEqual(await job, {"app": "地图"})
        turn.finish_plan(True, "已核实")
        self.assertEqual(turn.meta["state"], "completed")
        self.assertEqual(turn.meta["items"][0]["receipt"], "已填写")
        self.assertEqual(
            [e["tool"] for e in events if "tool" in e], ["ax_set_value", "ax_confirm", "ax_snapshot"]
        )
        self.assertEqual(board.start(request(2)).read_plan()[0]["failures"], [result])

    async def test_partial_action_recovery_stops_on_takeover(self):
        board = main.Board(lambda event: None)
        turn = board.start(request(1))
        job = asyncio.create_task(turn.ax_press(["8", "9"], "other"))
        await asyncio.sleep(0)
        turn.receipt(dict(id=1, call=1, receipt="step", detail="8"))
        turn.receipt(dict(id=1, call=1, receipt="result", ok=False, error="焦点变化", execution="unknown"))
        failure = await job
        self.assertEqual(failure["pressed"], ["8"])
        self.assertEqual(failure["execution"], "unknown")
        other = board.start(request(2, "换一个", "APPEND", 1))
        turn.receipt(dict(id=1, call=1, receipt="result", ok=True))
        await turn.ax_snapshot()
        self.assertEqual(turn.serial, 1)
        self.assertEqual(turn.meta["state"], "interrupted")
        self.assertEqual(other.read_plan()[0]["failures"], [failure])
        self.assertEqual(other.read_plan()[0]["steps"], ["8"])

    async def test_protocol_wait_ignored_and_cancel(self):
        events, incoming = [], asyncio.Queue()

        async def fake(turn, _):
            await turn.open_app("计算器")

        with patch.object(main.Turn, "run", fake):
            server = asyncio.create_task(main.serve(None, incoming.get, events.append))
            await incoming.put(json.dumps(request(1)))
            for _ in range(10):
                await asyncio.sleep(0)
            await incoming.put(json.dumps(request(2, "只是聊天", "WAIT")))
            await incoming.put(json.dumps(request(3, "改口", "APPEND", 99)))
            await asyncio.sleep(0.01)
            self.assertIn("error", events[-1])
            self.assertEqual(events[-2]["tool"], "open_app")
            await incoming.put(json.dumps({"cancel": 1}))
            await incoming.put("")
            await server
            self.assertEqual(events[-1]["tasks"][0]["state"], "interrupted")

    async def test_batch_and_normal_close_are_individual_calls(self):
        events = []
        turn = main.Board(events.append).start(request(1))
        turn.revise_plan(["ax_press", "close_app"], 0)
        buttons = [
            "1",
            "5",
            "2",
            "3",
            "9",
            "9",
            "除以",
            "3",
            "小数点",
            "1",
            "4",
            "1",
            "5",
            "9",
            "2",
            "6",
            "等于",
        ]
        batch = asyncio.create_task(turn.ax_press(buttons, "other"))
        await asyncio.sleep(0)
        self.assertEqual(events[-1]["args"]["buttons"], buttons)
        before = len(events)
        for key in buttons:
            turn.receipt(dict(id=1, call=1, receipt="step", detail=key))
        self.assertEqual(turn.read_plan()[-1]["steps"], buttons)
        self.assertLess(len(events) - before, len(buttons))
        turn.receipt(dict(id=1, call=1, receipt="result", ok=True))
        await batch
        close = asyncio.create_task(turn.close_app("地图"))
        await asyncio.sleep(0)
        self.assertEqual(events[-1], dict(id=1, call=2, tool="close_app", args={"name": "地图"}))
        turn.receipt(dict(id=1, call=2, receipt="result", ok=True, detail="已关闭地图"))
        await close
        self.assertEqual(turn.serial, 2)

    async def test_no_arbitrary_site_or_script(self):
        board = main.Board(lambda event: None)
        turn = board.start(request(1))
        await turn.ax_set_value("n1", "line\nbreak", "other")
        await turn.ax_press(["x|y"], "other")
        await turn.ax_press(["a"] * 49, "other")
        self.assertEqual(turn.serial, 0)
        for i in range(2, 20):
            board.start(request(i))
        self.assertEqual(len(board.rows()), 12)
        page = board.owner.read_plan()
        older = board.owner.read_plan(before=page[0]["id"])
        self.assertEqual([r["id"] for r in older + page], list(range(1, 20)))

    async def test_read_only_result_and_shared_state(self):
        board = main.Board(lambda event: None)
        first = board.start(request(1, "打开应用"))
        first.finish_plan(True, "未经回执")
        self.assertEqual(first.meta["state"], "planning")
        job = asyncio.create_task(first.open_app("天气"))
        await asyncio.sleep(0)
        first.receipt(dict(id=1, call=1, receipt="result", ok=True, detail="已打开天气"))
        await job
        first.finish_plan(True, "已打开天气")
        second = board.start(request(2, "然后呢", "NEW"))
        self.assertEqual(second.read_plan()[0]["items"][0]["receipt"], "已打开天气")
        job = asyncio.create_task(second.ax_snapshot())
        await asyncio.sleep(0)
        data = dict(app="天气", controls=[dict(label="示例温度")])
        second.receipt(dict(id=2, call=1, receipt="result", ok=True, data=data))
        self.assertEqual(await job, data)
        second.finish_plan(True, "这是读到的结果")
        self.assertEqual(second.meta["state"], "completed")
        self.assertEqual(second.meta["answer"], "这是读到的结果")
        self.assertNotIn("示例温度", json.dumps(board.rows(), ensure_ascii=False))


if __name__ == "__main__":
    unittest.main()
