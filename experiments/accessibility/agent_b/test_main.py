"""Offline JSON protocol, SDK wire request and cancellation tests."""

import asyncio
import json
import unittest
from unittest.mock import patch

import httpx
from agentscope.model import DeepSeekChatModel

import main


class PlannerTest(unittest.IsolatedAsyncioTestCase):
    async def test_real_sdk_mock_transport(self):
        def handle(request):
            self.assertEqual(str(request.url), "https://api.deepseek.com/chat/completions")
            body = json.loads(request.content)
            self.assertEqual(body["thinking"], {"type": "disabled"})
            self.assertEqual(body["model"], "deepseek-flash")
            self.assertEqual(body["response_format"], {"type": "json_object"})
            self.assertNotIn("secret-local-data", request.content.decode())
            return httpx.Response(200, json={
                "id": "test", "object": "chat.completion", "created": 1,
                "model": body["model"],
                "choices": [{"index": 0, "finish_reason": "stop", "message": {
                    "role": "assistant", "content": '{"plan":"PRESS 秒表"}',
                }}],
                "usage": {"prompt_tokens": 10, "completion_tokens": 3, "total_tokens": 13},
            })

        async with httpx.AsyncClient(transport=httpx.MockTransport(handle)) as client:
            def setup(**kwargs):
                kwargs["client_kwargs"]["http_client"] = client
                return DeepSeekChatModel(**kwargs)

            with patch("agentscope.model.DeepSeekChatModel", side_effect=setup) as factory:
                factory.Parameters = DeepSeekChatModel.Parameters
                model = main.build_model("offline")
            req = {"text": "切换到秒表", "app": "时钟", "buttons": ["秒表", "计时器"],
                   "audio": "secret-local-data", "image": "secret-local-data"}
            self.assertEqual(await main.propose(model, req), "PRESS 秒表")

    def test_contract(self):
        ctx = main.context({"text": "请求", "apps": ["时钟"], "buttons": ["甲", "乙", "乙"]})
        for plan in ["WAIT", "OPEN 时钟", "PRESS 甲", "PRESS 甲|甲"]:
            self.assertEqual(main.validate({"plan": plan}, ctx), plan)
        for plan in ["OPEN 其他", "PRESS 乙", "PRESS 甲|", "PRESS 不存在", "PRESS 甲\n",
                     "PRESS " + "|".join(["甲"] * 13), "RUN x"]:
            with self.assertRaises(ValueError):
                main.validate({"plan": plan}, ctx)
        ctx["after_open"] = True
        with self.assertRaises(ValueError):
            main.validate({"plan": "OPEN 时钟"}, ctx)

    async def test_cancel(self):
        events, started, cancelled = [], asyncio.Queue(), []
        queue = asyncio.Queue()

        async def mock(model, req, task_list):
            await started.put(req["id"])
            if req["id"] < 3:
                try:
                    await asyncio.sleep(10)
                except asyncio.CancelledError:
                    cancelled.append(req["id"])
            return "WAIT"

        with patch.object(main, "propose", mock):
            worker = asyncio.create_task(main.serve(None, queue.get, events.append))
            for n in (1, 2, 3):
                await queue.put(json.dumps({"id": n, "text": "测试"}))
                self.assertEqual(await asyncio.wait_for(started.get(), 2), n)
                if n == 2:
                    await queue.put('{"cancel":2}')
            await queue.put("")
            await worker
        self.assertEqual(cancelled, [1, 2])
        self.assertEqual([event["id"] for event in events if "id" in event], [3])
        self.assertEqual([row["state"] for row in events[-2]["tasks"]],
                         ["interrupted", "interrupted", "wait"])

    async def test_progress(self):
        out, queue = asyncio.Queue(), asyncio.Queue()
        seen = []

        async def mock(model, req, task_list):
            seen.append(task_list)
            return "PRESS 甲|乙" if req.get("after_open") else "OPEN 应用"

        async def send(**data):
            await queue.put(json.dumps(data))

        async def expect(states):
            event = await asyncio.wait_for(out.get(), 2)
            self.assertEqual([t["state"] for t in event["tasks"]], states)
            return event["tasks"][-1]

        with patch.object(main, "propose", mock):
            worker = asyncio.create_task(main.serve(None, queue.get, out.put_nowait))
            await send(id=1, text="测试密文")
            await expect(["planning"])
            await expect(["proposed"])
            self.assertEqual((await out.get())["plan"], "OPEN 应用")
            await send(id=1, receipt="started")
            await expect(["running"])
            await send(id=1, receipt="completed")
            await expect(["completed"])
            await send(id=2, text="继续", after_open=True)
            await expect(["completed", "planning"])
            await expect(["completed", "proposed"])
            self.assertEqual((await out.get())["plan"], "PRESS 甲|乙")
            await send(id=1, receipt="failed")
            await send(id=2, receipt="step", detail="甲")
            await expect(["completed", "running"])
            await send(cancel=2)
            last = await expect(["completed", "interrupted"])
            self.assertEqual(last["steps"], ["甲"])
            await send(id=2, receipt="completed")
            await send(id=2, text="重放")
            await queue.put("")
            await worker
        self.assertTrue(out.empty())
        self.assertEqual(seen[-1], [{"id": 1, "state": "completed", "action": "OPEN", "steps_done": 0}])

    def test_max_tasks_and_failures(self):
        out = []
        board = main.TaskBoard(out.append)
        for i in range(17):
            board.create_plan({"id": i, "text": "请求"})
            board.proposed({"plan": "PRESS 标签"})
            board.receipt({"id": i, "receipt": "failed"})
        tasks = out[-1]["tasks"]
        self.assertEqual([t["id"] for t in tasks], list(range(5, 17)))
        self.assertTrue(all(t["state"] == "failed" for t in tasks))
        self.assertEqual(len(board.state.tasks_context.tasks), 12)

    def test_confirmed_steps_only_from_last_interrupted_plan(self):
        for steps, expected in [
            (["8", "9"], ["8", "9"]), (["9"], None), ([], None),
            (["8", "private"], None), (["8", "9", "乘", "乘"], None),
        ]:
            board = main.TaskBoard(lambda _: None)
            board.create_plan({"id": 1, "text": "原始指令"})
            board.proposed({"plan": "PRESS 8|9|乘"})
            for step in steps:
                board.receipt({"id": 1, "receipt": "step", "detail": step})
            board.create_plan({"id": 2, "text": "改口"})
            self.assertEqual(board.history()[-1].get("confirmed_steps"), expected)
            self.assertNotIn("private", str(board.history()))
            board.create_plan({"id": 3, "text": "新任务"})
            self.assertTrue(all("confirmed_steps" not in h for h in board.history()))


if __name__ == "__main__":
    unittest.main()
