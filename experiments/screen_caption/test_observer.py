import unittest
import base64
from unittest.mock import patch

import observer


class ObserverTest(unittest.IsolatedAsyncioTestCase):
    async def test_model_decides_even_if_words_overlap(self):
        text = "我想了解停止播放的操作"
        for route in observer.ROUTES:
            with patch.object(observer, "infer", return_value=route) as infer:
                result = await observer.observe(
                    None, None, None, dict(text=text, goal="听音乐", id=3), lambda **kwargs: None
                )
                self.assertEqual(result["intent"], route)
                self.assertEqual(result["text"], text)
                infer.assert_awaited_once()
                self.assertEqual(infer.await_args.kwargs["choices"], observer.ROUTES)

    async def test_no_handoff_without_previous_goal(self):
        with patch.object(observer, "infer", return_value="APPEND") as model:
            result = await observer.classify(None, 8, "换一个", {})
            self.assertEqual(result, "WAIT")
            self.assertNotIn("APPEND", model.await_args.kwargs["choices"])

    async def test_unknown_label_does_not_dispatch(self):
        with patch.object(observer, "infer") as model:
            self.assertEqual(await observer.classify(None, 1, "<|SOA|>", {}), "WAIT")
            model.assert_not_called()
        for label in ("", "OPEN 计算器", "APPEND"):
            with patch.object(observer, "infer", return_value=label):
                self.assertEqual(await observer.classify(None, 1, "你好", {}), "WAIT")

    async def test_audio_and_typed_share_router(self):
        for decision in ("STOP", "WAIT"):
            audio = base64.b64encode(bytes(3200))
            with (
                patch.object(observer, "transcribe", return_value="一句话"),
                patch.object(observer, "classify", return_value=decision) as route,
            ):
                packet = dict(id=8, audio=audio, image="bad image")
                r = await observer.observe(None, None, lambda *_: (None, {"speech_ms": 100}), packet, None)
                self.assertEqual(r["intent"], decision)
                self.assertEqual(route.await_args.args[2], "一句话")

    async def test_silence_never_dispatches(self):
        with patch.object(observer, "infer") as model:
            result = await observer.observe(
                None,
                None,
                lambda *_: (None, {"speech_ms": 0}),
                dict(id=1, audio=base64.b64encode(bytes(3200))),
                None,
            )
            self.assertEqual(result["intent"], "WAIT")
            model.assert_not_called()
