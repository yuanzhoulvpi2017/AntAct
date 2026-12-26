"""Exercise both real AgentScope loops, using only synthetic Mac and API responses."""

import asyncio
import base64
import json
import os
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import httpx2

from agent.conversation import Conversation
from agent.desktop.agent import DESKTOP
from agent.models import make_model
from agent.desktop.paths import compile_strokes
from tests.strokes import EXAMPLE


def frame(number=1, **kwargs):
    # A different opaque JPEG payload per turn lets the transport detect stale image reuse.
    marker = bytes.fromhex("ffd8fffe0003") + bytes([number]) + bytes.fromhex("ffd9")
    return dict(
        ok=True, frame=number, width=1000, height=1000, jpeg=base64.b64encode(marker).decode(), **kwargs
    )


class DesktopTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.events = []
        self.calls = asyncio.Queue()
        self.requests = []
        self.desktop_thinking = []
        self.main = []
        self.child = []
        await self.start_session(make_model("fixture"))

    async def start_session(self, model):
        self.model = model
        await self.model.client._client.aclose()
        self.model.client._client = httpx2.AsyncClient(transport=httpx2.MockTransport(self.mock))
        self.session = Conversation(self.model, self.send)
        await self.session.submit(dict(op="hello", browser=True, desktop=True))
        self.worker = self.session.worker

    async def asyncTearDown(self):
        await self.session.interrupt()
        await self.model.client.close()
        # DeepSeek defaults to thinking if the SDK omits the parameter.
        for setting in self.desktop_thinking:
            self.assertEqual(setting, {"type": "disabled"})

    def mock(self, request):
        body = json.loads(request.content)
        names = {tool["function"]["name"] for tool in body.get("tools", [])}
        child = "locate_target" in names or not names
        if child and body["model"] == "deepseek-flash":
            self.desktop_thinking.append(body.get("thinking"))
        self.requests.append((child, names, body["messages"]))
        responses = self.child if child else self.main
        if not responses:
            self.events.append({"error": "Unexpected model request"})
        response = responses.pop(0)
        delta = dict(role="assistant")
        if response is None:
            delta["content"] = "中断"
            reason = "length"
        elif isinstance(response, str):
            delta["content"] = response
            reason = "stop"
        else:
            name, args = response
            fn = dict(name=name, arguments=json.dumps(args))
            delta["tool_calls"] = [
                dict(
                    index=0,
                    id="call" + str(len(self.requests)),
                    type="function",
                    function=fn,
                )
            ]
            reason = "tool_calls"
        chunk = dict(
            id="fixture",
            object="chat.completion.chunk",
            created=123,
            model=body["model"],
            choices=[dict(index=0, delta=delta, finish_reason=reason)],
        )
        return httpx2.Response(
            200,
            headers={"Content-Type": "text/event-stream"},
            content=f"data: {json.dumps(chunk)}\n\ndata: [DONE]\n\n".encode(),
        )

    def send(self, event):
        self.events.append(event)
        if "desktop" in event or "browser" in event:
            self.calls.put_nowait(event)

    async def say(self, seq, text):
        await self.session.accept(dict(op="say", seq=seq, text=text))
        self.assertIs(self.worker, self.session.worker)

    async def next_call(self, name):
        event = await asyncio.wait_for(self.calls.get(), 4)
        call = event.get("desktop") or event["browser"]
        self.assertEqual(call["name"], name)
        return dict(op="tool_result", seq=event["seq"], id=call["id"])

    async def finish(self):
        await asyncio.wait_for(self.session.job, 4)
        self.assertTrue(self.events[-1].get("done"), self.events)
        self.assertFalse([e for e in self.events if "error" in e])
        self.assertFalse(self.child or self.main)
        self.assertFalse(self.session.tools.waiting)

    async def test_web_click_handoff(self):
        # A text-only main agent delegates to the normal Desktop loop.
        main = make_model("fixture", model_id="deepseek-v4-pro")
        self.addAsyncCleanup(main.client.close)
        await main.client._client.aclose()
        main.client._client = httpx2.AsyncClient(transport=httpx2.MockTransport(self.mock))
        self.session = Conversation(main, self.send, child_model=self.model)
        await self.session.submit(dict(op="hello", browser=True, desktop=True, sharedChrome=True))
        self.main = [
            ("browser_click", dict(ref="e1", effect="ordinary")),
            ("browser_click", dict(ref="e2", effect="ordinary")),
            "已选择下一步。",
        ]
        self.child = [
            ("mouse_click", dict(x=64, y=115, frame=8, target="展开", expected="下一步", effect="ordinary")),
            "已看到下一步。",
        ]
        await self.session.accept(dict(op="say", seq=1, text="无关的私人信息。展开并点击下一步", visualClick=True))
        first = await self.next_call("click")
        self.assertTrue(self.events[-1]["browser"]["args"]["try_visual"])
        await self.session.submit(dict(**first, result=dict(ok=False, unclicked=True, label="展开")))
        view = await self.next_call("visual_view")
        self.assertEqual(self.events[-1]["browser"]["args"], {"ref": "e1"})
        await self.session.submit(dict(**view, result=frame(8)))
        click = await self.next_call("visual_click")
        self.assertEqual(self.events[-1]["browser"]["args"],
                         dict(frame=8, x=64, y=115, label="展开", effect="ordinary"))
        await self.session.submit(dict(**click, result=dict(ok=True, controls=[dict(ref="e2", label="下一步")])))
        verify = await self.next_call("visual_view")
        self.assertFalse(self.events[-1]["browser"]["args"]["ref"])
        await self.session.submit(dict(**verify, result=frame(9)))
        result = await self.next_call("click")
        self.assertEqual(self.events[-1]["browser"]["args"]["ref"], "e2")
        await self.session.submit(dict(**result, result=dict(ok=True, title="完成")))
        await self.finish()
        self.assertEqual([child for child, _, _ in self.requests], [False, True, True, False, False])
        self.assertIn("mouse_click", self.requests[1][1])
        self.assertNotIn("mouse_click", self.requests[2][1])
        self.assertIn(frame(8)["jpeg"], str(self.requests[1][2]))
        self.assertIn(frame(9)["jpeg"], str(self.requests[2][2]))
        self.assertNotIn(frame(8)["jpeg"], str(self.requests[2][2]))
        for child, names, messages in self.requests:
            self.assertEqual("base64," in str(messages), child)
            if child:
                self.assertEqual(messages[0]["content"], DESKTOP)
                self.assertNotIn("type_text", names)
                self.assertNotIn("无关的私人信息", str(messages))
            else:
                self.assertIn("补点", str(messages))
        self.assertIn("下一步", str(self.requests[3][2]))
        self.assertFalse(any("desktop" in e for e in self.events))

    async def test_web_visual_target_and_denial(self):
        self.main = [("browser_click", dict(target="画布左上角蓝色图标", effect="send_message")),
                     ("browser_click", dict(target="再次尝试", effect="ordinary")), "停止。"]
        self.child = [("mouse_click", dict(x=35,y=14,frame=2,target="蓝色图标",expected="发送",effect="ordinary"))]
        await self.session.accept(dict(op="say", seq=1, text="点击蓝色图标", visualClick=True))
        view = await self.next_call("visual_view")
        await self.session.submit(dict(**view, result=frame(2)))
        point = await self.next_call("visual_click")
        self.assertEqual(self.events[-1]["browser"]["args"]["effect"], "send_message")
        await self.session.submit(dict(**point, result=dict(ok=False, denied=True)))
        await self.finish()
        self.assertTrue(self.calls.empty())

    async def test_web_no_guess_or_repeat(self):
        self.main = [("browser_click", dict(ref="a", effect="ordinary")),
                     ("browser_click", dict(ref="b", effect="ordinary")),
                     ("browser_click", dict(target="图标", effect="ordinary")),
                     ("browser_read", {}),
                     ("browser_click", dict(target="图标", effect="ordinary")), "未操作。"]
        self.child = [("mouse_click", dict(x=1000, y=1, frame=9, target="图标", expected="选择", effect="ordinary")),
                      "无法确定位置。"]
        await self.session.accept(dict(op="say", seq=1, text="点击", visualClick=True))
        for result in [dict(ok=True), dict(ok=False, error="超时，可能已点击")]:
            receipt = await self.next_call("click")
            await self.session.submit(dict(**receipt, result=result))
        read = await self.next_call("read")
        self.assertIn("上次点击可能已生效", str(self.requests[-1]))
        await self.session.submit(dict(**read, result=dict(ok=True, controls=[])))
        view = await self.next_call("visual_view")
        await self.session.submit(dict(**view, result=frame(9)))
        await self.finish()
        self.assertIn("无法确定", str(self.requests[-1]))
        self.assertTrue(self.calls.empty())

    async def test_web_requires_opt_in_and_all_tools(self):
        all_tools = {"browser_read", "browser_click", "computer"}
        for seq, omit in enumerate([None, "browser_read", "computer"], 1):
            self.main = [("browser_click", dict(target="图标", effect="ordinary")),
                         ("computer", dict(action="start", task="操作", app="当前网页")), "未操作。"]
            await self.session.accept(dict(op="say", seq=seq, text="点击", visualClick=omit is not None,
                                           enabledTools=sorted(all_tools - {omit})))
            await self.finish()
            self.assertTrue(self.calls.empty())

    async def test_web_computer_multi_step(self):
        self.main = [("computer", dict(action="start", task="展开日历并选择日期", app="当前网页")),
                     ("computer", dict(action="wait")), ("computer", dict(action="wait")),
                     ("browser_click", dict(ref="next", effect="ordinary")), "完成。"]
        self.child = [
            ("zoom_region", dict(frame=11, x=420, y=310, factor=4)),
            ("mouse_click", dict(frame=12, x=504, y=508, target="日历", expected="展开", effect="ordinary")),
            ("mouse_scroll", dict(frame=13, x=700, y=500, lines=3)),
            ("mouse_click", dict(frame=14, x=600, y=580, target="日期", expected="选中", effect="ordinary")),
            "已选中日期。",
        ]
        await self.session.accept(dict(op="say", seq=1, text="选择日期后继续", visualClick=True))
        async def respond(name, result):
            event = await self.next_call(name)
            args = next(e["browser"]["args"] for e in self.events
                        if e.get("browser", {}).get("id") == event["id"])
            await self.session.submit(dict(**event, result=result))
            return args

        def page(i, **kwargs):
            return frame(i, scope="tab1", canScroll=True, **kwargs)
        await respond("visual_view", page(11))
        crop = await respond("visual_view", page(12, zoom=4, region=[295,185,545,435],
                                                  viewport=[295,185,545,435]))
        self.assertEqual(crop["crop"], [420,310,4])
        self.assertEqual(crop["scope"], "tab1")
        args = await respond("visual_click", dict(ok=True, text="已展开"))
        self.assertEqual((args["x"],args["y"],args["frame"]), (421,312,12))
        await respond("visual_view", page(13))
        scroll = await respond("visual_scroll", dict(ok=True))
        self.assertEqual(scroll, dict(frame=13, x=700, y=500, lines=3))
        await respond("visual_view", page(14))
        await respond("visual_click", dict(ok=True, controls=[dict(ref="next",label="继续")]))
        await respond("visual_view", page(15))
        await respond("click", dict(ok=True))
        await self.finish()
        delegated = [(names, messages) for child,names,messages in self.requests if child]
        self.assertEqual(len(delegated), 5)
        for names, messages in delegated:
            self.assertEqual(messages[0]["content"], DESKTOP)
            self.assertIn("mouse_click", names)
            self.assertIn("mouse_scroll", names)
            self.assertTrue(names.isdisjoint({"type_text", "draw_strokes", "drag_window", "press_return"}))
        self.assertIn("日历", str(delegated[-1]))
        self.assertIn("next", str(self.requests[-1]))

    async def test_web_stop_during_click(self):
        self.main = [("browser_click", dict(target="日历", effect="ordinary")), "未操作。"]
        self.child = [("mouse_click", dict(frame=1,x=44,y=80,target="日历",expected="展开",effect="ordinary"))]
        await self.session.accept(dict(op="say", seq=1, text="选日期", visualClick=True))
        await self.session.submit(dict(**await self.next_call("visual_view"), result=frame(1)))
        click = await self.next_call("visual_click")
        await self.session.accept(dict(op="cancel", seq=2))
        self.assertTrue(any(e.get("abort") == click["id"] for e in self.events))
        self.assertTrue(self.session.tools.desktop.job.done())
        self.assertTrue(self.calls.empty())

    async def test_web_changed_tab_after_input(self):
        self.main = [("browser_click", dict(target="日历", effect="ordinary")), "操作结果待核对。"]
        self.child = [("mouse_click", dict(frame=1, x=45, y=50, target="日历", expected="展开", effect="ordinary"))]
        await self.session.accept(dict(op="say", seq=1, text="打开日历", visualClick=True))
        await self.session.submit(dict(**await self.next_call("visual_view"), result=frame(1, scope="a")))
        await self.session.submit(dict(**await self.next_call("visual_click"), result=dict(ok=True)))
        verify = await self.next_call("visual_view")
        self.assertEqual(self.events[-1]["browser"]["args"]["scope"], "a")
        await self.session.submit(dict(**verify, result=frame(2, scope="b")))
        await self.finish()
        self.assertEqual(self.session.tools.desktop.state, "failed")
        self.assertIn("已发出网页操作", str(self.requests[-1]))
        self.assertIn("专用标签已切换", str(self.requests[-1]))
        self.assertNotIn(frame(2)["jpeg"], str(self.requests))
        self.assertTrue(self.calls.empty())

    async def test_web_no_concurrent_navigation_or_disabled_scroll(self):
        self.main = [
            ("computer", dict(action="start", task="查看日期", app="当前网页")),
            ("browser_open", dict(url="https://travel.example/")),
            ("computer", dict(action="wait")), "已观察。",
        ]
        self.child = ["已显示目标日期。"]
        await self.session.accept(dict(op="say", seq=1, text="看日期", visualClick=True,
                                       enabledTools=["browser_open", "browser_read", "browser_click", "computer"]))
        view = await self.next_call("visual_view")
        await self.session.submit(dict(**view, result=frame(1, scope="a", canScroll=True)))
        await self.finish()
        names = next(names for child, names, _ in self.requests if child)
        self.assertNotIn("mouse_scroll", names)
        self.assertIn("正在操作网页", str(self.requests[-1]))
        self.assertTrue(self.calls.empty())

    async def test_supervision(self):
        self.main = [
            ("computer", dict(action="start", task="点击搜索框，输入杭州并回车")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "查询完成。",
        ]
        self.child = [
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=1, x=235, y=715, effect="ordinary"),
            ),
            ("type_text", dict(frame=2, text="杭州", effect="ordinary")),
            ("press_return", dict(frame=3, effect="ordinary")),
            "窗口显示了杭州。",
        ]
        await self.say(1, "私人上下文。点搜索框输入杭州并回车")
        start = await self.next_call("start")
        await self.session.submit(dict(**start, result=frame(app="测试", title="不回传的标题")))
        click = await self.next_call("click")
        await self.session.submit(dict(**click, result=frame(2, receipt="已点击")))
        typing = await self.next_call("type")
        async with asyncio.timeout(4):
            while len([r for r in self.requests if not r[0]]) < 3:
                await asyncio.sleep(0.01)
        self.assertIn("已点击", str([m for c, _, m in self.requests if not c][-1]))
        await self.session.submit(dict(**typing, result=frame(3, receipt="已输入")))
        enter = await self.next_call("return")
        await self.session.submit(dict(**enter, result=frame(4, receipt="已回车")))
        await self.finish()
        self.assertEqual(
            [e["desktop"]["args"] for e in self.events if e.get("desktop", {}).get("name") == "click"],
            [dict(frame=1, x=235, y=715, effect="ordinary")],
        )
        seen = []
        for child, names, messages in self.requests:
            images = [
                part["image_url"]["url"]
                for m in messages
                if isinstance(m["content"], list)
                for part in m["content"]
                if part["type"] == "image_url"
            ]
            if child:
                seen.append(images)
            else:
                self.assertFalse(images)
                self.assertNotIn("base64", str(messages))
            if child:
                self.assertEqual(
                    names,
                    {
                        "mouse_click",
                        "mouse_scroll",
                        "press_return",
                        "desktop_read",
                        "type_text",
                        "zoom_region",
                        "focus_region",
                        "draw_strokes",
                        "plan_steps",
                        "locate_target",
                        "plan_motion",
                        "follow_motion",
                        "drag_window",
                    },
                )
                self.assertNotIn("私人上下文", str(messages))
            else:
                self.assertTrue({"computer", "calculate", "browser_click", "pause_answer"} <= names)
                self.assertNotIn("mouse_click", names)
                self.assertNotIn("draw_strokes", names)
                self.assertNotIn("不回传的标题", str(messages))
        self.assertEqual(seen, [["data:image/jpeg;base64," + frame(i)["jpeg"]] for i in range(1, 5)])
        self.assertIsNone(self.session.tools.desktop.view.frame)
        self.assertIn("窗口显示了杭州", str(self.requests[-1]))
        self.assertEqual("".join(e.get("delta", "") for e in self.events), "查询完成。")

    async def test_one_prompt_for_unrelated_goals(self):
        prompts = []
        for seq, (goal, app) in enumerate(
            [
                ("检查当前界面", "测试窗口"),
                ("输入一行文字", "编辑器"),
                ("在备忘录画小狗", "备忘录"),
            ],
            1,
        ):
            self.main = [
                ("computer", dict(action="start", app=app, task=goal)),
                ("computer", dict(action="wait")),
                "已检查。",
            ]
            self.child = ["已完成。"]
            await self.say(seq, goal)
            await self.session.submit(dict(**await self.next_call("start"), result=frame(seq, app=app)))
            await self.finish()
            messages = [m for child, _, m in self.requests if child][-1]
            prompts.append(next(m["content"] for m in messages if m["role"] == "system"))
            self.assertIn(goal, str(messages))
            self.assertEqual(self.session.tools.desktop.state, "observed")
        self.assertTrue(all(p == prompts[0] for p in prompts))
        for special in ("备忘录", "画笔", "小狗", "计算器", "puppy", "draw_strokes"):
            self.assertNotIn(special, str(prompts[0]))

    async def test_plan_and_persistent_focus_are_not_input(self):
        self.main = [
            ("computer", dict(action="start", task="核对当前两个面板")),
            ("computer", dict(action="wait")),
            "已核对。",
        ]
        self.child = [
            ("plan_steps", dict(steps=["核对第一个面板", "核对第二个面板"])),
            ("focus_region", dict(frame=1, bounds=[200, 0, 1000, 900])),
            ("focus_region", dict(frame=2, bounds=[])),
            "已查看。",
        ]
        await self.say(1, "核对当前两个面板")
        await self.session.submit(dict(**await self.next_call("start"), result=frame()))
        for n, bounds in [(2, [200, 0, 1000, 900]), (3, [])]:
            result = await self.next_call("focus")
            self.assertEqual(self.events[-1]["desktop"]["args"], dict(frame=n - 1, edges=bounds))
            await self.session.submit(dict(**result, result=frame(n, focusedRegion=bool(bounds))))
        await self.finish()
        child = [(names, messages) for c, names, messages in self.requests if c]
        self.assertIn("plan_steps", child[0][0])
        for names, messages in child[1:]:
            self.assertNotIn("plan_steps", names)
            self.assertIn("核对第一个面板", str(messages[-1]))
        self.assertIn("已固定工作区域", str(child[2][1][-1]))
        self.assertNotIn("已固定工作区域", str(child[3][1][-1]))
        self.assertEqual(self.session.tools.desktop.state, "observed")
        self.assertFalse(self.session.tools.desktop.performed)

    async def test_repeated_input_when_display_changes(self):
        self.main = [
            ("computer", dict(action="start", task="连续按两次加号")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "完成。",
        ]
        self.child = [
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=i, x=300, y=700, effect="ordinary"),
            )
            for i in (1, 2)
        ] + ["数值已增加两次。"]
        await self.say(1, "连续按两次加号")
        await self.session.submit(dict(**await self.next_call("start"), result=frame()))
        for i in (2, 3):
            await self.session.submit(
                dict(**await self.next_call("click"), result=frame(i, unchanged=False, receipt="已单击"))
            )
        await self.finish()
        self.assertEqual(self.session.tools.desktop.state, "done")
        self.assertEqual(self.session.tools.desktop.performed, {"click"})

    async def test_unexecuted_click_cannot_complete_a_task(self):
        self.main = [
            ("computer", dict(action="start", task="点一下按钮")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "未完成。",
        ]
        self.child = [
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=1, x=50, y=50, effect="ordinary"),
            ),
            "完成。",
        ]
        await self.say(1, "点一下按钮")
        await self.session.submit(dict(**await self.next_call("start"), result=frame()))
        await self.session.submit(
            dict(
                **await self.next_call("click"), result=frame(2, executed=False, receipt="布局已变化，未执行")
            )
        )
        await self.finish()
        self.assertEqual(self.session.tools.desktop.state, "observed")
        self.assertFalse(self.session.tools.desktop.performed)

    def test_stroke_validation(self):
        with self.assertRaises(ValueError):
            compile_strokes(["puppy"])
        ellipse, line = compile_strokes(["O50 50 10 20", "M10 10 L90 90"])
        self.assertEqual(ellipse[0], ellipse[-1])
        self.assertEqual(compile_strokes(["O50 50 10 20 Z"]), [ellipse])
        with self.assertRaisesRegex(ValueError, "共 2 条无效.*第 1 条路径.*C 需要 6 个数.*第 3 条路径"):
            compile_strokes(["M1 2 C1 3 L5 6", "M10 10 L20 20", "O20 20 30 40"])
        self.assertEqual(line, [[100, 100], [900, 900]])
        for bad in [
            ["M0 0"],
            ["L1 2"],
            ["M0 0 C5 10"],
            ["O5 5 10 10"],
            ["M1 2 L-2 0"],
            ["M1 1 L2 2 Z L9 9"],
            ["M0 0 L1 2"] * 25,
            ["M1 2 L4 4", "open -a Finder"],
        ]:
            with self.assertRaises(ValueError):
                compile_strokes(bad)

    async def test_drawing_batch(self):
        self.main = [
            ("computer", dict(action="start", task="在空白画布上画小狗")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "画好了。",
        ]
        area = dict(frame=1, left=50, top=150, right=950, bottom=975, effect="ordinary")
        self.child = [
            ("draw_strokes", dict(**area, strokes=[])),
            ("draw_strokes", dict(**area, strokes=["M1 1 L200 1"])),
            ("draw_strokes", dict(**area, strokes=EXAMPLE)),
            "已看到小狗轮廓、耳朵和项圈。",
        ]
        await self.say(1, "在空白画布上画小狗")
        start = await self.next_call("start")
        await self.session.submit(dict(**start, result=frame()))
        draw = await self.next_call("draw")
        self.assertEqual(self.events[-1]["desktop"]["args"], dict(**area, paths=compile_strokes(EXAMPLE)))
        await self.session.submit(
            dict(**draw, result=frame(2, drawn=len(EXAMPLE), ink=True, receipt="绘图完成，请核对"))
        )
        await self.finish()
        self.assertEqual(self.session.tools.desktop.state, "done")
        child = [m for c, _, m in self.requests if c]
        self.assertIn("未落笔", str(child[2]))
        self.assertIn("先只提交一条", str(child[2]))
        self.assertIn(frame(2)["jpeg"], str(child[-1]))
        self.assertNotIn(frame(1)["jpeg"], str(child[-1]))
        self.assertNotIn(EXAMPLE[0], str([m for c, _, m in self.requests if not c]))

    async def test_notes_select_pen_then_draw(self):
        self.main = [
            ("computer", dict(action="start", app="备忘录", task="在附件上画垂耳小狗")),
            *(("computer", dict(action="wait")) for _ in range(3)),
            "已画好。",
        ]
        area = dict(frame=4, left=80, top=160, right=940, bottom=900, effect="file_change")
        self.child = [
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=1, x=530, y=100, effect="ordinary"),
            ),
            ("desktop_read", dict(observation="局部已选中")),
            ("desktop_read", dict(observation="局部已选中")),
            ("desktop_read", dict(observation="局部已选中")),  # hidden and rejected even if hallucinated
            ("draw_strokes", dict(**area, strokes=EXAMPLE)),
            "已在画布看到小狗轮廓。",
        ]
        await self.say(1, "备忘录附件上画只小狗")
        for name, shot in [
            ("start", frame(app="备忘录")),
            ("click", frame(2, receipt="已单击")),
            ("read", frame(3, unchanged=True)),
            ("read", frame(4, unchanged=True)),
        ]:
            await self.session.submit(dict(**await self.next_call(name), result=shot))
        draw = await self.next_call("draw")
        self.assertEqual(self.events[-1]["desktop"]["args"], dict(**area, paths=compile_strokes(EXAMPLE)))
        requests = [(names, messages) for child, names, messages in self.requests if child]
        self.assertNotIn("desktop_read", requests[-1][0])
        self.assertIn("当前目标", str(requests[-1][1]))
        self.assertNotIn("puppy", str(requests[0][1]))
        await self.session.submit(dict(**draw, result=frame(5, drawn=22, ink=True, receipt="已发送 22 笔")))
        await self.finish()
        self.assertEqual(self.session.tools.desktop.drawn, 22)
        self.assertEqual(self.session.tools.desktop.state, "done")
        self.assertIsNone(self.session.tools.desktop.view.last_full)

    async def test_no_strokes_is_not_success(self):
        self.main = [
            ("computer", dict(action="start", app="备忘录", task="画小狗")),
            ("computer", dict(action="wait")),
            "未画。",
        ]
        self.child = ["画好了"]
        await self.say(1, "画小狗")
        await self.session.submit(dict(**await self.next_call("start"), result=frame()))
        await self.finish()
        self.assertEqual(self.session.tools.desktop.state, "observed")
        self.assertIn("未执行任何输入或修改", str(self.requests[-1]))

    async def test_palette_return_and_no_ink(self):
        self.main = [
            ("computer", dict(action="start", app="备忘录", task="画个圆")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "未确认。",
        ]
        self.child = [
            ("desktop_read", dict(observation="已核对", return_to_window=True)),
            (
                "draw_strokes",
                dict(
                    frame=2,
                    left=180,
                    top=250,
                    right=850,
                    bottom=820,
                    strokes=["O50 50 38 38"],
                    effect="ordinary",
                ),
            ),
            "画好了。",
        ]
        await self.say(1, "画个圆")
        await self.session.submit(dict(**await self.next_call("start"), result=frame(popup=True)))
        read = await self.next_call("read")
        self.assertEqual(self.events[-1]["desktop"]["args"], {"returnToWindow": True})
        await self.session.submit(dict(**read, result=frame(2)))
        draw = await self.next_call("draw")
        await self.session.submit(
            dict(**draw, result=frame(3, drawn=1, unchanged=True, receipt="已发送 1 笔"))
        )
        await self.finish()
        self.assertEqual(self.session.tools.desktop.state, "failed")
        self.assertIn("未核实完整笔迹", str(self.requests[-1]))

    async def test_resume_on_notes_pen_menu(self):
        self.main = [
            ("computer", dict(action="start", app="备忘录", task="画小狗")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "已核对。",
        ]
        area = dict(left=200, top=170, right=800, bottom=850, effect="ordinary", strokes=EXAMPLE)
        self.child = [
            ("desktop_read", dict(observation="局部已选中")),
            ("draw_strokes", dict(frame=2, **area)),
            ("draw_strokes", dict(frame=3, **area)),  # never dispatch duplicate strokes
            "有小狗。",
        ]
        await self.say(1, "画小狗")
        await self.session.submit(
            dict(**await self.next_call("start"), result=frame(popup=True, canDismiss=True))
        )
        read = await self.next_call("read")
        self.assertEqual(self.events[-1]["desktop"]["args"], {"returnToWindow": True})
        self.assertNotIn("draw_strokes", self.requests[-1][1])
        await self.session.submit(dict(**read, result=frame(2)))
        draw = await self.next_call("draw")
        self.assertIn("已离开菜单", str(self.requests[-1]))
        await self.session.submit(dict(**draw, result=frame(3, drawn=22, ink=True, receipt="已发送 22 笔")))
        await self.finish()
        self.assertEqual(self.session.tools.desktop.state, "done")
        self.assertEqual(self.session.tools.desktop.drawn, 22)

    async def test_changed_toolbar_is_not_ink(self):
        self.main = [
            ("computer", dict(action="start", app="备忘录", task="画小狗")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "未核实。",
        ]
        self.child = [
            (
                "draw_strokes",
                dict(frame=1, left=200, top=170, right=800, bottom=850, effect="ordinary", strokes=EXAMPLE),
            ),
            "画完了。",
        ]
        await self.say(1, "画小狗")
        await self.session.submit(dict(**await self.next_call("start"), result=frame()))
        draw = await self.next_call("draw")
        await self.session.submit(
            dict(**draw, result=frame(2, drawn=22, unchanged=False, ink=False, receipt="已发送 22 笔"))
        )
        await self.finish()
        self.assertEqual(self.session.tools.desktop.state, "failed")
        self.assertIn('"ink_verified": false', str(self.requests[-1]))

    async def test_same_zoom_and_redispatch_are_bounded(self):
        task = dict(action="start", app="备忘录", task="新建一条笔记并画小狗")
        self.main = [
            ("computer", task),
            ("computer", dict(action="wait")),
            ("computer", task),
            "未完成。",
        ]
        self.child = [
            ("zoom_region", dict(frame=1, x=700, y=410, factor=2)),
            ("desktop_read", dict(observation="局部已选中")),
            ("zoom_region", dict(frame=3, x=700, y=400, factor=2)),
            ("zoom_region", dict(frame=3, x=700, y=410, factor=2)),
        ]
        await self.say(1, task["task"])
        await self.session.submit(dict(**await self.next_call("start"), result=frame(app="备忘录")))
        await self.session.submit(dict(**await self.next_call("zoom"), result=frame(2, zoom=2)))
        await self.session.submit(dict(**await self.next_call("read"), result=frame(3, unchanged=True)))
        await self.finish()
        self.assertIn("本轮该窗口的操作已停止", str(self.requests[-1]))
        self.assertEqual(self.session.tools.desktop.state, "failed")
        self.assertTrue(self.calls.empty())

    async def test_recover_from_passive_loop_keeps_goal_and_receipt(self):
        self.main = [
            ("computer", dict(action="start", task="选择条目后读取编号")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "已核实。",
        ]
        self.child = [
            ("mouse_click", dict(target="条目", expected="已选中", frame=1, x=200, y=600, effect="ordinary")),
            ("zoom_region", dict(frame=2, x=400, y=320, factor=2)),
            ("desktop_read", dict(observation="局部已选中")),
            ("zoom_region", dict(frame=4, x=400, y=320, factor=2)),
            "已选中，编号为三。",
        ]
        await self.say(1, "选择条目后读取编号")
        for name, shot in [
            ("start", frame()),
            ("click", frame(2, receipt="已点击一次")),
            ("zoom", frame(3, zoom=2)),
            ("read", frame(4, unchanged=True)),
        ]:
            await self.session.submit(dict(**await self.next_call(name), result=shot))
        await self.finish()
        names, messages = [(ns, ms) for child, ns, ms in self.requests if child][-1]
        self.assertFalse({"zoom_region", "desktop_read"} & names)
        self.assertFalse(any(m["role"] == "tool" for m in messages))
        self.assertIn("已点击一次", str(messages))
        self.assertIn("选择条目后读取编号", str(messages))
        self.assertIn("局部已选中", str(messages))
        self.assertNotIn("局部已选中", str(self.session.tools.desktop.receipts))
        self.assertEqual(self.session.tools.desktop.state, "done")
        self.assertTrue(self.calls.empty())

    async def test_dismissed_menu_repeated_click_crops_without_input(self):
        self.main = [
            ("computer", dict(action="start", task="选择相邻按钮")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "已选中。",
        ]
        button = dict(target="按钮", expected="选中", effect="ordinary")
        self.child = [
            ("mouse_click", dict(**button, frame=1, x=400, y=100)),
            ("desktop_read", dict(observation="菜单不符", return_to_window=True)),
            ("mouse_click", dict(**button, frame=3, x=400, y=100)),
            ("mouse_click", dict(**button, frame=4, x=670, y=400)),
            "已选择旁边的按钮。",
        ]
        await self.say(1, "选择相邻按钮")
        for name, shot in [
            ("start", frame()),
            ("click", frame(2, popup=True, canDismiss=True, receipt="已单击")),
            ("read", frame(3)),
            ("zoom", frame(4, zoom=4, viewport=[275, 0, 525, 250], focusPixel=[500, 400])),
            ("click", frame(5, receipt="已点击相邻位置")),
        ]:
            await self.session.submit(dict(**await self.next_call(name), result=shot))
        await self.finish()
        turns = [m for child, _, m in self.requests if child]
        self.assertIn("菜单不符", str(turns[-2][-1]))
        self.assertIn("已放大被拦截的落点", str(turns[-2][-1]))
        self.assertIn("x=500, y=400", str(turns[-2][-1]))
        self.assertEqual(self.session.tools.desktop.receipts, ["已单击", "已点击相邻位置"])

    async def test_opt_in_trace_excludes_content(self):
        self.main = [
            ("computer", dict(action="start", task="测试私密任务")),
            ("computer", dict(action="wait")),
            "仅查看。",
        ]
        self.child = [("desktop_read", dict(observation="私密观察")), "私密结果"]
        with TemporaryDirectory() as tmp:
            trace = Path(tmp) / "tools.jsonl"
            with patch.dict(os.environ, ANTACT_PROBE_TOOLS=str(trace)):
                await self.say(1, "测试私密任务")
                await self.session.submit(dict(**await self.next_call("start"), result=frame()))
                await self.session.submit(dict(**await self.next_call("read"), result=frame(2)))
                await self.finish()
            entries = [json.loads(line) for line in trace.read_text().splitlines()]
        self.assertEqual(
            [entry.get("tool", entry.get("event")) for entry in entries], ["model", "desktop_read", "model"]
        )
        self.assertNotIn("私密", str(entries))
        self.assertNotIn(frame()["jpeg"], str(entries))

    async def test_truncation_retries_before_input_only(self):
        self.main = [
            ("computer", dict(action="start", task="点一下目标")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "已停止。",
        ]
        self.child = [
            None,
            ("mouse_click", dict(target="控件", expected="选中", frame=1, x=330, y=700, effect="ordinary")),
            None,
        ]
        await self.say(1, "点一下目标")
        await self.session.submit(dict(**await self.next_call("start"), result=frame()))
        await self.session.submit(dict(**await self.next_call("click"), result=frame(2, receipt="已单击")))
        await self.finish()
        worker = self.session.tools.desktop
        self.assertEqual(worker.state, "failed")
        self.assertIn("输出过长", worker.result)
        self.assertEqual(worker.receipts, ["已单击"])
        self.assertEqual(len([1 for child, _, _ in self.requests if child]), 3)
        self.assertTrue(self.calls.empty())

    async def test_unchanged_brush_click_is_not_replayed(self):
        self.main = [
            ("computer", dict(action="start", app="备忘录", task="画小狗")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "未完成。",
        ]
        self.child = [
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=1, x=510, y=930, effect="ordinary"),
            ),
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=2, x=512, y=930, effect="ordinary"),
            ),
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=3, x=500, y=720, effect="ordinary"),
            ),
        ]
        await self.say(1, "画小狗")
        await self.session.submit(dict(**await self.next_call("start"), result=frame(app="备忘录")))
        await self.session.submit(
            dict(**await self.next_call("click"), result=frame(2, receipt="已单击", unchanged=True))
        )
        zoom = await self.next_call("zoom")
        self.assertEqual(self.events[-1]["desktop"]["args"], dict(frame=2, factor=4, x=512, y=930))
        await self.session.submit(dict(**zoom, result=frame(3, zoom=4, viewport=[387, 750, 637, 1000])))
        await self.finish()
        self.assertIn("已放大被拦截的落点", str([m for c, _, m in self.requests if c][-1]))
        self.assertEqual(self.session.tools.desktop.state, "failed")
        self.assertTrue(self.calls.empty())

    async def test_no_text_only_fallback(self):
        self.main = [
            ("computer", dict(action="start", task="点按钮")),
            ("computer", dict(action="wait")),
            "没有截图。",
        ]
        await self.say(1, "点按钮")
        call = await self.next_call("start")
        await self.session.submit(dict(**call, result=dict(ok=True, controls=[dict(label="按钮")])))
        await self.finish()
        self.assertFalse(any(child for child, _, _ in self.requests))
        self.assertEqual(self.session.tools.desktop.state, "failed")

    async def test_long_delegation_and_popup(self):
        # Cross both former limits in a single turn. The desktop task remains
        # active while B checks progress, then sees only the current menu image.
        self.main = [
            ("computer", dict(action="start", task="找到并选择人民币")),
            *[("computer", dict(action="status")) for _ in range(16)],
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "已完成。",
        ]
        self.child = [
            *(("desktop_read", dict(observation="局部已选中")) for _ in range(17)),
            ("mouse_scroll", dict(frame=18, x=350, y=600, lines=2)),
            ("zoom_region", dict(frame=19, x=300, y=700, factor=8)),
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=20, x=459, y=500, effect="ordinary"),
            ),
            "已选中人民币。",
        ]
        await self.say(1, "选择人民币")
        start = await self.next_call("start")
        await self.session.submit(dict(**start, result=frame()))
        for number in range(2, 19):
            read = await self.next_call("read")
            await self.session.submit(dict(**read, result=frame(number, popup=True)))
        scroll = await self.next_call("scroll")
        self.assertEqual(self.events[-1]["desktop"]["args"]["lines"], 2)
        await self.session.submit(dict(**scroll, result=frame(19, popup=True, receipt="滚动列表")))
        zoom = await self.next_call("zoom")
        await self.session.submit(dict(**zoom, result=frame(20, popup=True, zoom=8)))
        click = await self.next_call("click")
        request = [m for child, _, m in self.requests if child][-1]
        self.assertIn("弹出列表或面板局部图", str(request))
        self.assertNotIn(frame(19)["jpeg"], str(request))
        await self.session.submit(dict(**click, result=frame(21, receipt="点击")))
        await self.finish()
        self.assertEqual(self.session.tools.desktop.state, "done")
        self.assertEqual(self.session.tools.desktop.result, "已选中人民币。")

    async def test_visual_zoom(self):
        self.main = [
            ("computer", dict(action="start", task="点右上角的小图标")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "已点。",
        ]
        self.child = [
            ("zoom_region", dict(frame=1, x=946, y=160, factor=4)),
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=2, x=766, y=430, effect="ordinary"),
            ),
            "图标已选中。",
        ]
        await self.say(1, "点右上角的小图标")
        start = await self.next_call("start")
        await self.session.submit(dict(**start, result=frame()))
        zoom = await self.next_call("zoom")
        self.assertEqual(self.events[-1]["desktop"]["args"], dict(frame=1, x=946, y=160, factor=4))
        await self.session.submit(dict(**zoom, result=frame(2, zoom=4)))
        click = await self.next_call("click")
        self.assertEqual(self.events[-1]["desktop"]["args"], dict(frame=2, x=766, y=430, effect="ordinary"))
        request = [messages for child, _, messages in self.requests if child][-1]
        self.assertIn("局部图（放大 4 倍）", str(request))
        self.assertIn(frame(2)["jpeg"], str(request))
        self.assertNotIn(frame(1)["jpeg"], str(request))
        await self.session.submit(dict(**click, result=frame(3, receipt="已点击")))
        await self.finish()
        self.assertEqual(self.session.tools.desktop.receipts, ["已点击"])

    async def test_finish_while_b_speaks(self):
        self.main = [
            ("computer", dict(action="start", task="看窗口")),
            "正在看。",
            "看到了。",
        ]
        self.child = ["窗口显示白鹭。"]
        await self.say(1, "看当前窗口")
        call = await self.next_call("start")
        await self.session.submit(dict(**call, result=frame(app="演示")))
        await self.finish()
        self.assertIn("窗口显示白鹭", str(self.requests[-1]))
        self.assertEqual("".join(e.get("delta", "") for e in self.events), "正在看。看到了。")

    async def test_stop_during_child_tool(self):
        self.main = [
            ("computer", dict(action="start", task="按两次")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="status")),
            ("computer", dict(action="stop")),
            "已停止。",
        ]
        self.child = [
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=1, x=235, y=715, effect="ordinary"),
            ),
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=2, x=235, y=715, effect="ordinary"),
            ),
        ]
        await self.say(1, "点两次")
        start = await self.next_call("start")
        await self.session.submit(dict(**start, result=frame(app="测试")))
        first = await self.next_call("click")
        await self.session.submit(dict(**first, result=frame(2, receipt="第一步")))
        second = await self.next_call("click")
        await self.finish()
        self.assertEqual(self.session.tools.desktop.state, "stopped")
        self.assertEqual(self.events.count(dict(seq=1, abort=second["id"])), 1)
        await self.session.submit(dict(**second, result=dict(ok=True, receipt="迟到")))
        self.assertEqual(self.session.tools.desktop.receipts, ["第一步"])

    async def test_redirect_before_input(self):
        await self.redirect_before_input()

    async def test_gpt_followup(self):
        await self.session.interrupt()
        await self.model.client.close()
        await self.start_session(make_model("fixture", "openai", "gpt-5.4"))
        await self.redirect_before_input()

    async def redirect_before_input(self):
        self.main = [
            ("computer", dict(action="start", task="点搜索框，输入上海")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
        ]
        self.child = [
            (
                "mouse_click",
                dict(target="目标控件", expected="状态变化", frame=1, x=235, y=715, effect="ordinary"),
            ),
            ("type_text", dict(frame=2, text="上海", effect="ordinary")),
        ]
        await self.say(1, "输入上海")
        start = await self.next_call("start")
        await self.session.submit(dict(**start, result=frame(app="测试")))
        first = await self.next_call("click")
        await self.session.submit(dict(**first, result=frame(2, receipt="已点击")))
        pending = await self.next_call("type")
        self.main = [
            ("computer", dict(action="update", task="改成成都")),
            ("computer", dict(action="wait")),
            "已改为成都。",
        ]
        self.child = [
            ("type_text", dict(frame=3, text="成都", effect="ordinary")),
            "成都已输入。",
        ]
        await self.say(2, "改成成都")
        new = await self.next_call("start")
        revised = [
            messages
            for child, _, messages in self.requests
            if not child and "用户最新消息" in str(messages[-1])
        ]
        self.assertTrue(revised)
        self.assertIn("点搜索框，输入上海", str(revised[0][-1]))
        self.assertIn("已点击", str(revised[0][-1]))
        self.assertIn("改成成都", str(revised[0][-1]))
        self.assertIn(dict(seq=1, abort=pending["id"]), self.events)
        await self.session.submit(dict(**new, result=frame(3, app="测试")))
        typing = await self.next_call("type")
        self.assertIn("已点击", str([m for c, _, m in self.requests if c][-1]))
        await self.session.submit(dict(**typing, result=frame(4, receipt="输入成都")))
        await self.finish()
        self.assertEqual(self.session.tools.desktop.receipts, ["已点击", "输入成都"])

    async def test_denial_does_not_erase_prior_progress(self):
        self.main = [
            ("computer", dict(action="start", task="点击输入框后填写内容")),
            ("computer", dict(action="wait")),
            ("computer", dict(action="wait")),
            "停止了。",
        ]
        self.child = [
            ("mouse_click", dict(target="输入框", expected="聚焦", frame=1, x=32, y=42, effect="ordinary")),
            ("type_text", dict(frame=2, text="新内容", effect="file_change")),
        ]
        await self.say(1, "点击输入框后填写内容")
        await self.session.submit(dict(**await self.next_call("start"), result=frame()))
        await self.session.submit(dict(**await self.next_call("click"), result=frame(2, receipt="已点击")))
        await self.session.submit(
            dict(**await self.next_call("type"), result=dict(ok=False, denied=True, error="未获确认"))
        )
        await self.finish()
        report = json.loads(self.session.tools.desktop.report())
        self.assertEqual(report["state"], "denied")
        self.assertEqual(report["performed"], ["click"])
        self.assertEqual(report["actions"], ["已点击"])
        self.assertIn("此前已有输入", report["result"])
        self.assertIn("未执行「输入文字」", report["result"])
        self.assertNotIn("新内容", report["result"])
        self.assertTrue(self.calls.empty())

    async def test_interrupt_and_update(self):
        self.main = [
            ("computer", dict(action="start", task="输入杭州")),
            ("computer", dict(action="wait")),
        ]
        await self.say(1, "输入杭州")
        old = await self.next_call("start")
        await self.session.accept(dict(op="pause", seq=2))
        self.assertIn(dict(seq=1, abort=old["id"]), self.events)
        self.assertEqual(self.session.tools.desktop.state, "paused")
        self.main = [
            ("computer", dict(action="update", task="改成苏州")),
            ("computer", dict(action="wait")),
            "停止了。",
        ]
        await self.say(3, "改成苏州")
        new = await self.next_call("start")
        self.assertEqual(
            [e["desktop"]["args"]["task"] for e in self.events if "desktop" in e],
            ["输入杭州", "改成苏州"],
        )
        await self.session.submit(dict(**old, result=dict(ok=True)))
        await self.session.submit(dict(**new, result=dict(ok=False, denied=True, error="拒绝")))
        await self.finish()
        self.assertFalse(any(c for c, _, _ in self.requests))
        self.assertEqual(self.session.tools.desktop.state, "denied")
        self.main = [("browser_read", {}), "网页正常。"]
        await self.say(4, "现在读取网页")
        call = await self.next_call("read")
        self.assertIn("browser", self.events[-1])
        await self.session.submit(dict(**call, result=dict(ok=True, title="测试")))
        await self.finish()


if __name__ == "__main__":
    unittest.main()
