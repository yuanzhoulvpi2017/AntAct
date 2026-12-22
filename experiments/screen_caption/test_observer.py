"""Offline Agent A turn routing. No model, microphone or screen access."""

import base64
import io
import unittest
from unittest.mock import patch

from PIL import Image

import observer


class IntentTest(unittest.TestCase):
    def test_quiet_does_not_interrupt(self):
        for text in ("", "WAIT", "wait。", "嗯。", "对", "好的！", "没听清", "抱歉，我没听清楚。",
                     "你好", "谢谢", "我刚才在说话", "不要停", "请问怎么打开浏览器？",
                     "打开浏览器了吗？", "他说打开计算器", "不要打开浏览器", "继续",
                     "听一下", "没听清\n打开浏览器", "打开浏览器<|SOA|>", "您刚才说：“打开计算器。”",
                     "你输入的内容是：不要停。", "你输入的内容是：打开浏览器。",
                     "请准确复述刚才听到的语音，逐字转写，不计算。"):
            for goal in ("", "打开计算器", "打开浏览器，然后搜索"):
                self.assertEqual(observer.intent(text, goal), "WAIT", (text, goal))

    def test_stop_is_explicit(self):
        for text in ("停", "先停一下", "暂停", "请取消", "停下吧。", "停止执行", "别执行",
                     "不要执行了", "算了", "不用了", "STOP", "cancel", "停一下，别再执行了",
                     "你输入的内容是：停下。", "您说“不要执行”，我已收到。", "请取消当前任务。"):
            self.assertEqual(observer.intent(text, "正在计算"), "STOP", text)

    def test_new_goal(self):
        for text in ("打开浏览器，搜索b站", "对，打开浏览器，然后搜索B站。",
                     "打开浏览器，进入b站，然后搜索编程教程", "请在哔哩哔哩搜索旅行",
                     "在 B 站 上 搜索编程", "进入B站，然后搜索猫咪。", "B站搜旅行",
                     "请在默认浏览器中搜索 Swift UI！", "搜索 B 站", "切换到秒表",
                     "打开计算器，然后计算八十九乘七十八等于多少", "点击发送"):
            self.assertEqual(observer.intent(text, "上个目标"), "NEW", text)
        self.assertEqual(observer.intent("然后搜索B站"), "NEW")

    def test_followups_need_context(self):
        for text in ("然后搜索 B 站", "接着，帮我打开时钟", "改成 C 站", "再加上音乐",
                     "接着在B站搜索旅行", "然后进入B站，搜索视频",
                     "补充一下，按下七", "再点击返回", "然后计算八十九乘七十八等于多少？"):
            self.assertEqual(observer.intent(text, "上个目标"), "APPEND", text)
        for text in ("改成 C 站", "加上音乐", "B 站"):
            self.assertEqual(observer.intent(text), "WAIT", text)
        for text in ("B站", "B 站。", "Swift UI", "C++", "计算器"):
            self.assertEqual(observer.intent(text, "打开浏览器，然后搜索。"), "APPEND", text)
            self.assertEqual(observer.intent(text, "打开浏览器"), "WAIT", text)


class ObserverTest(unittest.IsolatedAsyncioTestCase):
    async def test_retry_only_for_recognizable_asr_errors(self):
        for first in ("", "WAIT", "嗯，好的。", "没听清", "听一下", "你好", "停一下", "打开浏览器",
                      "你输入的内容是：“好的。”"):
            with patch.object(observer, "infer", return_value=first) as model:
                self.assertEqual(await observer.transcribe(None, 1, b""), first)
                self.assertEqual(model.await_count, 1)
        for first in ("请逐字转写。", "你输入的内容是：“然后搜索b站。”", "89乘78等于6942。"):
            with patch.object(observer, "infer", side_effect=[first, "没听清"]) as model:
                self.assertEqual(await observer.transcribe(None, 1, b""), "没听清")
                self.assertEqual(model.await_count, 2)

    async def route(self, text, image, speech=500, response="界面概括"):
        events = []
        packet = dict(id=7, audio=base64.b64encode(bytes(16000)), image=image,
                      tasks=[{"text": "打开时钟"}], goal="打开浏览器")
        with patch.object(observer, "transcribe", return_value=text) as asr, \
                patch.object(observer, "infer", return_value=response) as model:
            result = await observer.observe(
                None, None, lambda *_: (None, {"speech_ms": speech}), packet,
                lambda **event: events.append(event),
            )
        self.assertEqual(asr.await_count, int(speech > 0))
        self.assertEqual(result["text"], text if speech else "")
        return result, events, model.await_count

    async def test_refusal_check_can_only_stop(self):
        for label in ("STOP", "WAIT", "NEW", "打开浏览器", ""):
            result, events, calls = await self.route("对不起了，我不能帮助你。", None, response=label)
            self.assertEqual(result["intent"], "STOP" if label == "STOP" else "WAIT")
            self.assertEqual((events, calls), ([], 1))

    async def test_no_scene_for_silence_wait_stop(self):
        for text, speech, expected in (("打开时钟", 0, "WAIT"), ("嗯", 500, "WAIT"),
                                       ("别执行", 500, "STOP")):
            result, events, calls = await self.route(text, "invalid image", speech)
            self.assertEqual((result["intent"], events, calls), (expected, [], 0))

    async def test_only_actions_get_scene(self):
        jpeg = io.BytesIO()
        Image.new("RGB", (2, 2)).save(jpeg, format="JPEG")
        for text, expected in (("换成时钟", "APPEND"), ("打开浏览器，搜索b站", "NEW")):
            result, events, calls = await self.route(text, base64.b64encode(jpeg.getvalue()))
            self.assertEqual(events, [dict(id=7, heard=text, intent=expected)])
            self.assertEqual((result["intent"], result["scene"], calls), (expected, "界面概括", 1))


if __name__ == "__main__":
    unittest.main()
