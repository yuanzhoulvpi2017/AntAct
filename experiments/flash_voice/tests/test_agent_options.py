"""Exercise the real AgentScope toolkit and outbound model schema entirely offline."""

import asyncio
import json
import unittest

import httpx2

from agent.conversation import Conversation
from agent.models import make_model


class AgentOptionsTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.events = []
        self.requests = []
        self.answers = []
        self.model = make_model("offline-fixture")
        await self.model.client._client.aclose()
        self.model.client._client = httpx2.AsyncClient(transport=httpx2.MockTransport(self.mock))
        self.session = Conversation(self.model, self.events.append)
        await self.session.submit(dict(op="hello", browser=True, desktop=True))
        self.worker = self.session.worker

    async def asyncTearDown(self):
        await self.session.interrupt()
        await self.model.client.close()

    def mock(self, request):
        self.requests.append(json.loads(request.content))
        reply = self.answers.pop(0)
        delta = dict(role="assistant")
        if isinstance(reply, str):
            delta["content"] = reply
            reason = "stop"
        else:
            name, args = reply
            delta["tool_calls"] = [dict(index=0, id=f"demo{len(self.requests)}", type="function",
                                        function=dict(name=name, arguments=json.dumps(args)))]
            reason = "tool_calls"
        chunk = dict(id="test", object="chat.completion.chunk", created=123, model="deepseek-flash",
                     choices=[dict(index=0, delta=delta, finish_reason=reason)])
        return httpx2.Response(200, headers={"Content-Type": "text/event-stream"},
                               content=f"data: {json.dumps(chunk)}\n\ndata: [DONE]\n\n".encode())

    async def ask(self, tools, *answers, op="say"):
        seq = max((e.get("seq", 0) for e in self.events), default=0) + 1
        self.answers = list(answers)
        await self.session.accept(dict(seq=seq, op=op, text=f"主题{seq}", enabledTools=tools))
        await asyncio.wait_for(self.session.job, 5)
        self.assertIs(self.session.worker, self.worker)
        self.assertTrue(self.events[-1].get("done"), self.events)
        self.assertFalse(self.answers)
        exposed = {item["function"]["name"] for item in self.requests[-1]["tools"]}
        controls = {"pause_answer", "cancel_task", "listen_silently", "resume_reading"}
        self.assertTrue(controls <= exposed)
        return exposed - controls

    async def test_switch_in_one_conversation(self):
        names = ["computer", "browser_open", "browser_click", "calculate"]
        self.assertEqual(await self.ask(names, "第一条回复"), set(names))
        self.assertIn("computer", self.requests[0]["messages"][0]["content"])
        self.assertEqual(await self.ask([], "仅对话"), set())
        for name in names:
            self.assertIsNone(await self.worker.toolkit.get_tool(name))
            self.assertNotIn(name, self.requests[-1]["messages"][0]["content"])
        self.assertIn("第一条回复", json.dumps(self.requests[-1]["messages"], ensure_ascii=False))
        await self.session.accept(dict(seq=3, op="pause"))
        self.assertEqual(await self.ask(["calculate"], ("calculate", {"expression": "21*2"}),
                                        "计算结果", op="resume"), {"calculate"})
        self.assertIn("42", str(self.requests[-1]["messages"]))
        self.assertEqual(await self.ask(names, "恢复"), set(names))

    async def test_general_delegation_schema(self):
        await self.ask(["computer"], "已检查")
        schema = next(t["function"] for t in self.requests[-1]["tools"] if t["function"]["name"] == "computer")
        self.assertEqual(set(schema["parameters"]["properties"]), {"action", "app", "task"})
        self.assertNotIn("drawing", str(schema))
        self.assertNotIn("puppy", str(schema))
        self.assertNotIn("绘图", str(self.requests[-1]["messages"][0]))

    async def test_disabled_calls_are_not_executed(self):
        self.assertEqual(await self.ask([], ("computer", {"action": "start", "task": "test"}),
                                        "未执行"), set())
        self.assertEqual(await self.ask(["browser_fill"],
                                        ("browser_fill", dict(ref="a", effect="ordinary", text="test", enter=True)),
                                        "未提交"), {"browser_fill"})
        self.assertIn("已在设置中关闭", str(self.requests[-1]["messages"]))
        self.assertFalse(any("desktop" in e or "browser" in e for e in self.events))

    async def test_unknown_names_and_missing_drivers(self):
        await self.session.submit(dict(op="hello", browser=False, desktop=False))
        self.assertEqual(await self.ask(["unknown", "computer", "browser_open", "current_time"],
                                        "工具清单"), {"current_time"})
        self.assertEqual(await self.ask("calculate", "无效配置"), set())


if __name__ == "__main__":
    unittest.main()
