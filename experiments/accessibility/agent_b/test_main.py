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
        replies = iter(["PRESS 秒表", "OPEN 浏览器", "SITE_SEARCH B站|编程教程"])
        calls = []

        def handle(request):
            self.assertEqual(str(request.url), "https://api.deepseek.com/chat/completions")
            body = json.loads(request.content)
            self.assertEqual(body["thinking"], {"type": "disabled"})
            self.assertEqual(body["model"], "deepseek-flash")
            self.assertEqual(body["response_format"], {"type": "json_object"})
            self.assertNotIn("secret-local-data", request.content.decode())
            calls.append(body["messages"])
            return httpx.Response(200, json={
                "id": "test", "object": "chat.completion", "created": 1,
                "model": body["model"],
                "choices": [{"index": 0, "finish_reason": "stop", "message": {
                    "role": "assistant", "content": json.dumps({"plan": next(replies)}),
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
            search = {"text": "打开浏览器，进入B站，然后搜索编程教程", "apps": ["浏览器"]}
            self.assertEqual(await main.propose(model, search), "SITE_SEARCH B站|编程教程")
            self.assertEqual(len(calls), 3)
            self.assertIn("PRESS 按钮名", json.dumps(calls[0][0], ensure_ascii=False))
            self.assertNotIn("SITE_SEARCH", json.dumps(calls[0][0], ensure_ascii=False))
            self.assertIn("SITE_SEARCH", json.dumps(calls[1][0], ensure_ascii=False))
            self.assertNotIn("PRESS 按钮名", json.dumps(calls[1][0], ensure_ascii=False))
            self.assertIn("validation_error", json.dumps(calls[2]))
            self.assertEqual(await main.propose(model, {"text": "在其他网站搜索编程教程"}), "WAIT")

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

    def test_search_is_grounded_in_explicit_current_text(self):
        for text, plan, expected in [
            ("打开浏览器，搜索b站", "SEARCH B站", "SEARCH B站"),
            ("对，打开浏览器，然后搜索 B 站。", "SEARCH b站", "SEARCH B站"),
            ("然后搜索B站", "SEARCH B站", "SEARCH B站"),
            ("打开浏览器，然后搜索B站", "SEARCH B站", "SEARCH B站"),
            ("搜索 B 站", "SEARCH B站", "SEARCH B站"),
            ("请在默认浏览器中搜索 Swift UI！", "SEARCH swiftUI", "SEARCH Swift UI"),
            ("请帮我搜索一下“清明节”！", "SEARCH 清明节", "SEARCH 清明节"),
            ("搜索 OpenAI API", "SEARCH openai api", "SEARCH OpenAI API"),
        ]:
            ctx = main.context({"text": text, "apps": [], "buttons": []})
            self.assertEqual(main.validate({"plan": plan}, ctx), expected)
        for text, plan in [
            ("搜索星空", "SEARCH 星空图片"), ("搜索星空图片", "SEARCH 星空"),
            ("不要搜索星空", "SEARCH 星空"), ("搜索星空，取消", "SEARCH 星空"),
            ("星空", "SEARCH 星空"), ("打开浏览器", "SEARCH 星空"),
            ("搜索 https://example.org", "SEARCH https://example.org"),
            ("搜索 example.org", "SEARCH example.org"), ("搜索星空", "SEARCH 星空\n"),
            ("搜索星空", "SEARCH 星空|点击"), ("搜索星空\n", "SEARCH 星空"),
            ("搜索星空，然后打开第一条结果", "SEARCH 星空"),
            ("搜索星空 改成太阳", "SEARCH 星空改成太阳"),
            ("搜索星空", "OPEN 浏览器"), ("搜索星空", "PRESS 搜索"),
            ("如何搜索星空", "SEARCH 星空"), ("不要打开浏览器", "OPEN 浏览器"),
        ]:
            ctx = main.context({"text": text, "apps": ["浏览器"], "buttons": ["搜索"],
                                "scene": "搜索星空", "prior": "搜索星空"})
            with self.assertRaises(ValueError, msg=text):
                main.validate({"plan": plan}, ctx)

    def test_site_search_keeps_site_and_entire_query(self):
        plan = "SITE_SEARCH B站|编程教程"
        for text in ("打开浏览器，进入b站，然后搜索编程教程", "在 B 站上搜索编程教程",
                     "哔哩哔哩搜编程教程", "进入 bilibili，再搜索一下“编程教程”。"):
            ctx = main.context({"text": text, "apps": ["浏览器"], "app": "计算器",
                                "buttons": ["搜索"], "scene": "搜索别的词", "prior": "搜索旅行"})
            self.assertEqual(ctx["search_plan"], plan)
            self.assertEqual(main.validate({"plan": plan}, ctx), plan)
            for bad in ["OPEN 浏览器", "SEARCH 编程教程", "PRESS 搜索",
                        "SITE_SEARCH B站|编程", "SITE_SEARCH 其他站|编程教程",
                        "SITE_SEARCH B站|编程教程|发送", "SITE_SEARCH B站|https://example.org"]:
                with self.assertRaises(ValueError, msg=(text, bad)):
                    main.validate({"plan": bad}, ctx)
        for text in ("搜索B站", "在B站搜索", "在其他网站搜索编程教程", "进入B站，然后搜索编程教程并打开第一条",
                     "不要在B站搜编程教程", "在B站搜索https://example.com", "在B站搜索编程教程，然后点击"):
            ctx = main.context({"text": text, "apps": ["浏览器"]})
            with self.assertRaises(ValueError, msg=text):
                main.validate({"plan": plan}, ctx)
            with self.assertRaises(ValueError, msg=text):
                main.validate({"plan": "OPEN 浏览器"}, ctx)

    def test_search_correction(self):
        ctx = main.context({"text": "搜索C站", "prior": "搜索B站", "update": "改成C站", "supersedes": 5})
        self.assertEqual(main.validate({"plan": "SEARCH c 站"}, ctx), "SEARCH C站")
        with self.assertRaises(ValueError):
            main.validate({"plan": "SEARCH B站"}, ctx)
        ctx["update"] = "先不要搜索"
        with self.assertRaises(ValueError):
            main.validate({"plan": "SEARCH C站"}, ctx)

    async def test_heartbeat_and_handoff(self):
        out, requests = asyncio.Queue(), asyncio.Queue()
        seen, cancelled = [], []

        async def mock(model, req, history):
            seen.append((main.context(req), history))
            if req["id"] == 1:
                try:
                    await asyncio.sleep(3)
                except asyncio.CancelledError:
                    cancelled.append(req["id"])
                    return "SEARCH B站"
            return "SEARCH C站"

        async def send(**event):
            await requests.put(json.dumps(event))

        async def next_event():
            return await asyncio.wait_for(out.get(), timeout=2)

        with patch.object(main, "propose", mock):
            worker = asyncio.create_task(main.serve(None, requests.get, out.put_nowait))
            await send(id=1, text="搜索B站", update="")
            self.assertEqual((await next_event())["tasks"][-1]["state"], "planning")
            await send(id=2, text=" WAIT ")
            await send(id=3, text=" ")
            await send(id=4, text="搜索B站", update="WAIT", supersedes=1)
            await send(id=5, text="搜索错误", supersedes=999)
            self.assertIn("error", await next_event())
            self.assertEqual(cancelled, [])
            await send(id=6, text="搜索C站", prior="搜索B站", update="改成C站", supersedes=1)
            self.assertEqual((await next_event())["tasks"][0]["state"], "interrupted")
            tasks = (await next_event())["tasks"]
            self.assertEqual([t["id"] for t in tasks], [1, 6])
            self.assertEqual(tasks[1]["supersedes"], 1)
            self.assertEqual(tasks[1]["update"], "改成C站")
            self.assertEqual((await next_event())["tasks"][-1]["state"], "proposed")
            self.assertEqual((await next_event())["plan"], "SEARCH C站")
            await send(id=6, receipt="started")
            self.assertEqual((await next_event())["tasks"][-1]["state"], "running")
            await send(id=7, text="WAIT")
            await send(id=6, receipt="completed")
            self.assertEqual((await next_event())["tasks"][-1]["state"], "completed")
            await requests.put("")
            await worker
        self.assertEqual(cancelled, [1])
        self.assertEqual(len(seen), 2)
        self.assertEqual(seen[1][0]["supersedes"], 1)
        self.assertEqual(seen[1][1][-1]["state"], "interrupted")

    def test_open_browser_needs_current_candidate(self):
        for apps in [[], ["浏览器"], ["浏览器", "浏览器"]]:
            ctx = main.context({"text": "打开浏览器", "apps": apps})
            if len(apps) == 1:
                self.assertEqual(main.validate({"plan": "OPEN 浏览器"}, ctx), "OPEN 浏览器")
            else:
                with self.assertRaises(ValueError):
                    main.validate({"plan": "OPEN 浏览器"}, ctx)

    async def test_total_deadline_includes_slow_cancellation(self):
        rows = iter(['{"id":1,"text":"搜索太阳"}', ""])
        events = []
        late = asyncio.Event()

        async def readline():
            return next(rows)

        async def mock(*args):
            try:
                await asyncio.sleep(2)
            except asyncio.CancelledError:
                await late.wait()
                return "SEARCH 太阳"

        with patch.object(main, "propose", mock), patch.object(main, "PLAN_TIMEOUT", 0.01):
            await asyncio.wait_for(main.serve(None, readline, events.append), 0.5)
            late.set()
            await asyncio.sleep(0)
        self.assertIn("超时", events[-1]["error"])
        self.assertEqual(events[-2]["tasks"][-1]["state"], "failed")
        self.assertFalse(any("plan" in e for e in events))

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
            await send(id=2, text="继续", after_open=True, supersedes=1)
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
        self.assertEqual(seen[-1], [{"id": 1, "state": "completed", "action": "OPEN",
                                    "steps_done": 0, "update": "", "supersedes": 0}])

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
            board.create_plan({"id": 2, "text": "改口", "supersedes": 1})
            self.assertEqual(board.history()[-1].get("confirmed_steps"), expected)
            self.assertNotIn("private", str(board.history()))
            board.create_plan({"id": 3, "text": "新任务"})
            self.assertTrue(all("confirmed_steps" not in h for h in board.history()))


if __name__ == "__main__":
    unittest.main()
