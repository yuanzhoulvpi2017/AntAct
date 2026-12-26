"""Exercise installed provider adapters on the wire with synthetic keys and images."""

import asyncio
import json
import unittest
from unittest.mock import patch

import httpx2

from agent.conversation import Conversation
from agent.models import MODELS, local_models, make_model

RESPONSES_URL = "https://api.openai.com/v1/responses"
GPT6 = {"gpt-6.3-astra": "low", "gpt-6.2-sol": "low", "gpt-6.1-terra": "none", "gpt-6-luna": "none"}


def response_stream(model, reply, number):
    """Exercise the SDK's real Responses event parser, including split tool arguments."""
    events, output = [], []

    def emit(kind, **data):
        event = dict(type="response." + kind, sequence_number=len(events), **data)
        events.append(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n")

    if GPT6[model] == "low":
        output.append(dict(type="reasoning", id=f"rs_{number}", summary=[], encrypted_content="fixture-reasoning"))
    index = len(output)
    if isinstance(reply, str):
        item = dict(type="message", id=f"msg_{number}", role="assistant", phase="final_answer",
                    content=[dict(type="output_text", text=reply, annotations=[])], status="completed")
        emit("output_item.added", output_index=index, item=dict(item, content=[], status="in_progress"))
        for part in (reply[:1], reply[1:]):
            emit("output_text.delta", item_id=item["id"], output_index=index, content_index=0, delta=part)
    else:
        name, args = reply
        arguments = json.dumps(args)
        item = dict(type="function_call", id=f"fc_{number}", call_id=f"call_{number}",
                    name=name, arguments=arguments, status="completed")
        emit("output_item.added", output_index=index, item=dict(item, arguments="", status="in_progress"))
        for part in (arguments[:5], arguments[5:]):
            emit("function_call_arguments.delta", item_id=item["id"], output_index=index, delta=part)
        emit("function_call_arguments.done", item_id=item["id"], output_index=index, name=name, arguments=arguments)
    emit("output_item.done", output_index=index, item=item)
    output.append(item)
    emit("completed", response=dict(id=f"resp_{number}", object="response", status="completed",
                                    model=model, output=output, usage=None))
    return httpx2.Response(200, headers={"Content-Type": "text/event-stream"}, content="".join(events).encode())


class ProviderTest(unittest.IsolatedAsyncioTestCase):
    endpoints = {
        "deepseek": "https://api.deepseek.com/chat/completions",
        "moonshot": "https://api.moonshot.cn/v1/chat/completions",
        "glm": "https://open.bigmodel.cn/api/paas/v4/chat/completions",
        "openai": "https://api.openai.com/v1/chat/completions",
    }

    def test_reject_cross_provider(self):
        for provider, model in [("openai", "deepseek-flash"), ("glm", "gpt-5.4-mini"),
                                ("moonshot", "https://example.org"), ("unknown", None)]:
            with self.assertRaises(ValueError):
                make_model("fake", provider, model)
        with self.assertRaises(ValueError):
            make_model("", "openai")

    async def test_invalid_key_never_falls_back(self):
        routes = [(provider, None) for provider in MODELS]
        routes.append(("openai", "gpt-6.1-terra"))
        for provider, model_id in routes:
            model = make_model("test-only", provider, model_id)
            await model.client._client.aclose()
            requests, events = [], []

            def reject(request):
                requests.append(str(request.url))
                return httpx2.Response(401, json={"error": {"message": "rejected test-only"}})

            model.client._client = httpx2.AsyncClient(transport=httpx2.MockTransport(reject))
            session = Conversation(model, events.append)
            try:
                with patch("agent.models.remote_key", side_effect=AssertionError("unexpected fallback")):
                    await session.accept(dict(seq=1, op="say", text="测试"))
                    await asyncio.wait_for(session.job, 5)
                self.assertEqual(requests, [RESPONSES_URL if model_id in GPT6 else self.endpoints[provider]])
                self.assertIn("Key 无效", events[-1]["error"])
                self.assertNotIn("test-only", str(events))
            finally:
                await session.interrupt()
                await model.client.close()

    async def test_routes(self):
        self.assertEqual(set(MODELS), set(self.endpoints))
        self.assertEqual(MODELS["openai"][0]["id"], "gpt-5.4-mini")
        self.assertLessEqual(set(GPT6), {m["id"] for m in MODELS["openai"] if m["vision"]})
        for provider, models in MODELS.items():
            for spec in models:
                with self.subTest(provider=provider, model=spec["id"]):
                    await self.check_route(provider, spec)

    async def test_roles(self):
        await self.check_roles("deepseek", "deepseek-flash")

    async def test_terra_observer(self):
        await self.check_roles("openai", "gpt-6.1-terra")

    async def test_sol_delegates_maps_to_terra(self):
        roles = dict(main=dict(provider="openai", model="gpt-6.2-sol"),
                     child=dict(provider="openai", model="gpt-6.1-terra"))
        main, child, observer = local_models(dict(op="configure", roles=roles, keys=dict(openai="fixture")))
        self.assertIs(child, observer)
        for success in (False, True):
            requests, events = [], []
            failure = "应用未响应窗口查询。"
            task = dict(action="start", app="Apple Maps", task="打开地图")
            replies = [("computer", task), ("computer", dict(action="wait")), "地图已打开" if success else failure]

            def respond(request):
                body = json.loads(request.content)
                requests.append(body)
                name = body["model"]
                reply = "地图窗口已出现" if name == child.model else replies.pop(0)
                return response_stream(name, reply, len(requests))

            def send(event):
                events.append(event)
                if "desktop" in event:
                    result = (dict(ok=True, app="地图", frame=1, width=100, height=100, jpeg="/9j//9k=")
                              if success else dict(ok=False, stopped=True, error=failure))
                    session.tools.resolve(dict(seq=event["seq"], id=event["desktop"]["id"], result=result))

            for model in (main, child):
                await model.client._client.aclose()
                model.client._client = httpx2.AsyncClient(transport=httpx2.MockTransport(respond))
            session = Conversation(main, send, child_model=child, vision_model=observer)
            try:
                await session.submit(dict(op="hello", desktop=True))
                await session.accept(dict(op="say", seq=1, text="打开地图", enabledTools=["computer"]))
                await asyncio.wait_for(session.job, 5)
                self.assertTrue(events[-1].get("done"), events)
                starts = [e["desktop"] for e in events if "desktop" in e]
                self.assertEqual([(s["name"], s["args"]["app"]) for s in starts], [("start", "Apple Maps")])
                self.assertEqual(sum(b["model"] == child.model for b in requests), int(success))
                for body in requests:
                    self.assertEqual("image_url" in str(body["input"]), body["model"] == child.model)
                self.assertIn("地图窗口已出现" if success else failure, str(requests[-1]["input"]))
            finally:
                await session.interrupt()
                for model in (main, child):
                    await model.client.close()

    async def test_terra_followup(self):
        model = make_model("fixture", "openai", "gpt-6.1-terra")
        requests, events = [], []
        replies = [("calculate", {"expression": "89*78"}), "答案是 6942。", "刚才算的是乘法。"]

        def respond(request):
            requests.append(json.loads(request.content))
            return response_stream(model.model, replies.pop(0), len(requests))

        await model.client._client.aclose()
        model.client._client = httpx2.AsyncClient(transport=httpx2.MockTransport(respond))
        session = Conversation(model, events.append)
        try:
            for seq, text, tools in [(1, "请计算 89 乘以 78", ["calculate"]), (2, "刚才算的是什么？", [])]:
                await session.accept(dict(seq=seq, op="say", text=text, enabledTools=tools))
                await asyncio.wait_for(session.job, 5)
                self.assertTrue(events[-1].get("done"), events)
            self.assertFalse(replies)
            result = next(i for i in requests[1]["input"] if i.get("type") == "function_call_output")
            self.assertEqual(result["call_id"], "call_1")
            self.assertIn("6942", result["output"])
            self.assertIn("答案是 6942。", str(requests[2]["input"]))
            self.assertNotIn("calculate", {tool["name"] for tool in requests[2]["tools"]})
            self.assertEqual("".join(e.get("delta", "") for e in events), "答案是 6942。刚才算的是乘法。")
        finally:
            await session.interrupt()
            await model.client.close()

    async def check_roles(self, observer, model_id):
        roles = dict(main=dict(provider="deepseek", model="deepseek-v4-pro"),
                     child=dict(provider="glm", model="glm-4.7"),
                     vision=dict(provider=observer, model=model_id))
        keys = dict(deepseek="fixture-main", glm="fixture-child")
        keys.setdefault(observer, "fixture-vision")
        config = dict(op="configure", roles=roles, keys=keys)
        with self.assertRaises(ValueError):
            local_models({**config, "keys": {"deepseek": "missing-child"}})
        with self.assertRaises(ValueError):
            local_models({**config, "roles": {**roles, "vision": roles["child"]}})
        same = local_models({**config, "roles": dict(main=roles["vision"], child=roles["vision"])})
        self.assertIs(same[0], same[1])
        self.assertIs(same[1], same[2])
        await same[0].client.close()
        main, child, vision = local_models(config)
        requests, events = [], []
        observation = "画布左上角空白坐标 80 180"
        replies = {
            main.model: [("computer", dict(action="start", app="备忘录", task="绘制圆形")),
                         ("computer", dict(action="wait")), ("computer", dict(action="wait")), "画好了"],
            child.model: [
                ("draw_strokes", dict(frame=1, left=80, top=180, right=800, bottom=900,
                                      strokes=[], effect="ordinary")),
                ("draw_strokes", dict(frame=1, left=80, top=180, right=800, bottom=900,
                                      strokes=["O50 50 20 20"], effect="ordinary")),
                "附件显示圆形。",
            ],
            vision.model: [observation, "看到了圆形图案。"],
        }

        def respond(request):
            body = json.loads(request.content)
            name = body["model"]
            requests.append((name, body, str(request.url), request.headers["Authorization"]))
            reply = replies[name].pop(0)
            if name in GPT6:
                return response_stream(name, reply, len(requests))
            delta = dict(role="assistant")
            if isinstance(reply, str):
                delta["content"] = reply
                reason = "stop"
            else:
                delta["tool_calls"] = [dict(index=0, type="function", id="c" + str(len(requests)),
                                            function=dict(name=reply[0], arguments=json.dumps(reply[1])))]
                reason = "tool_calls"
            chunk = dict(id="fixture", object="chat.completion.chunk", created=123, model=name,
                         choices=[dict(index=0, delta=delta, finish_reason=reason)])
            return httpx2.Response(200, headers={"Content-Type": "text/event-stream"},
                                   content=f"data: {json.dumps(chunk)}\n\ndata: [DONE]\n\n".encode())

        def send(event):
            events.append(event)
            if "desktop" in event:
                call = event["desktop"]
                result = dict(ok=True, frame=call["id"], width=1000, height=1000, jpeg="/9j//9k=")
                if call["name"] == "draw":
                    result.update(drawn=len(call["args"]["paths"]), ink=True, receipt="已发送 1 笔")
                session.tools.resolve(dict(seq=event["seq"], id=call["id"], result=result))

        for model in (main, child, vision):
            await model.client._client.aclose()
            model.client._client = httpx2.AsyncClient(transport=httpx2.MockTransport(respond))
        session = Conversation(main, send, child_model=child, vision_model=vision)
        try:
            await session.submit(dict(op="hello", browser=True, desktop=True))
            await session.accept(dict(seq=1, op="say", text="仅主助手知道。请在附件绘制圆形。"))
            await asyncio.wait_for(session.job, 5)
            self.assertTrue(events[-1].get("done"), events)
            self.assertFalse(any(replies.values()), replies)
            self.assertEqual(session.tools.desktop.drawn, 1)
            self.assertEqual(session.tools.desktop.state, "done")
            self.assertIsNone(session.tools.desktop.view.description)
            self.assertEqual([e["desktop"]["name"] for e in events if "desktop" in e], ["start", "draw"])
            for name, body, url, auth in requests:
                provider = {main.model: "deepseek", child.model: "glm", vision.model: observer}[name]
                self.assertEqual(auth, "Bearer " + keys[provider])
                self.assertEqual(url, RESPONSES_URL if name in GPT6 else self.endpoints[provider])
                self.assertEqual("base64," in str(body), name == vision.model)
                self.assertEqual("仅主助手知道" in str(body), name == main.model)
                if name == vision.model:
                    self.assertFalse(body.get("tools"))
                    if name in GPT6:
                        self.assertIs(body["store"], False)
                        self.assertNotIn("parallel_tool_calls", body)
                if name == main.model:
                    self.assertNotIn(observation, str(body))
                if name == child.model and "frame=1" in str(body):
                    self.assertIn(observation, str(body))
        finally:
            await session.interrupt()
            for model in (main, child, vision):
                await model.client.close()

    async def check_route(self, provider, spec):
        secret = "fixture-" + provider
        responses = spec["id"] in GPT6
        model = make_model(secret, provider, spec["id"])
        await model.client._client.aclose()
        requests, events = [], []

        def respond(request):
            body = json.loads(request.content)
            names = {(t if responses else t["function"])["name"] for t in body["tools"]}
            child = "mouse_click" in names
            requests.append((str(request.url), request.headers["Authorization"], body, child))
            if responses:
                reply = ("computer", dict(action="start", task="查看画布")) if len(requests) == 1 else (
                    "已检查" if child else "完成"
                )
                return response_stream(spec["id"], reply, len(requests))
            delta = {"role": "assistant"}
            reason = "stop"
            if len(requests) == 1 and spec["vision"]:
                if provider == "moonshot":
                    delta["reasoning_content"] = "fixture-reasoning"
                delta["tool_calls"] = [dict(
                    index=0, id="call_1", type="function",
                    function=dict(name="computer", arguments=json.dumps({"action": "start", "task": "查看画布"})),
                )]
                reason = "tool_calls"
            else:
                delta["content"] = "已检查" if child else "完成"
            chunk = dict(id="fixture", object="chat.completion.chunk", created=123, model=spec["id"],
                         choices=[dict(index=0, delta=delta, finish_reason=reason)])
            return httpx2.Response(200, headers={"Content-Type": "text/event-stream"},
                                   content=f"data: {json.dumps(chunk)}\n\ndata: [DONE]\n\n".encode())

        def send(event):
            events.append(event)
            if "desktop" in event:
                session.tools.resolve(dict(
                    seq=event["seq"], id=event["desktop"]["id"],
                    result=dict(ok=True, frame=1, width=100, height=100, jpeg="/9j//9k="),
                ))

        model.client._client = httpx2.AsyncClient(transport=httpx2.MockTransport(respond))
        session = Conversation(model, send)
        try:
            await session.submit(dict(op="hello", browser=True, desktop=True))
            await session.accept(dict(seq=1, op="say", text="你好"))
            await asyncio.wait_for(session.job, 5)
            self.assertTrue(events[-1].get("done"), events)
            self.assertNotIn(secret, str(events))
            self.assertNotIn("fixture-reasoning", str(events))
            if provider == "moonshot":
                self.assertTrue(any(
                    m.get("reasoning_content") == "fixture-reasoning" and m.get("tool_calls")
                    for _, _, body, child in requests if not child for m in body["messages"]
                ))
            self.assertIn("完成", "".join(event.get("delta", "") for event in events))
            self.assertEqual(any(child for _, _, _, child in requests), spec["vision"])
            if responses:
                history = [item for _, _, body, child in requests if not child for item in body["input"]]
                for kind in ("function_call", "function_call_output"):
                    self.assertTrue(any(item.get("type") == kind and item["call_id"] == "call_1" for item in history))
                if GPT6[spec["id"]] == "low":
                    self.assertTrue(any(item.get("encrypted_content") == "fixture-reasoning" for item in history))
            for url, auth, body, child in requests:
                self.assertEqual(url, RESPONSES_URL if responses else self.endpoints[provider])
                self.assertEqual(auth, "Bearer " + secret)
                self.assertEqual(body["model"], spec["id"])
                self.assertTrue(body["stream"])
                self.assertNotIn(secret, str(body))
                messages = body["input" if responses else "messages"]
                self.assertEqual("data:image/jpeg;base64," in str(messages), child)
                tools = {(t if responses else t["function"])["name"] for t in body["tools"]}
                self.assertEqual("computer" in tools, spec["vision"] and not child)
                self.assertEqual("draw_strokes" in tools, child)
                if provider in ("glm", "deepseek"):
                    self.assertEqual(body["thinking"]["type"], "disabled")
                elif provider == "moonshot":
                    self.assertEqual(body["reasoning_effort"], "low")
                    self.assertNotIn("thinking", body)
                elif provider == "openai":
                    self.assertFalse(body["parallel_tool_calls"])
                    self.assertNotIn("thinking", body)
                    if responses:
                        self.assertIs(body["store"], False)
                        self.assertEqual(body["reasoning"], {"effort": GPT6[spec["id"]]})
                        self.assertIn("max_output_tokens", body)
                        self.assertTrue(all(t["strict"] is False for t in body["tools"]))
                        for field in ("messages", "reasoning_effort", "max_tokens", "temperature", "previous_response_id"):
                            self.assertNotIn(field, body)
                        if child:
                            images = [part for item in messages for part in item.get("content", [])
                                      if part["type"] == "input_image"]
                            self.assertEqual(images, [dict(type="input_image", detail="original",
                                                          image_url="data:image/jpeg;base64,/9j//9k=")])
                    elif spec["id"].startswith("gpt-5"):
                        self.assertEqual(body["reasoning_effort"], "none")
                    else:
                        self.assertNotIn("reasoning_effort", body)
        finally:
            await session.interrupt()
            await model.client.close()


if __name__ == "__main__":
    unittest.main()
