import unittest
import base64
from unittest.mock import patch

import observer


class ObserverTest(unittest.IsolatedAsyncioTestCase):
    async def test_empty_transcript_retries_once_only_with_speech(self):
        packet = dict(id=7, audio=base64.b64encode(bytes(3200)))
        for partial in (False, True):
            for retry in ("打开浏览器", ""):
                with (
                    patch.object(observer, "transcribe", side_effect=[" ", retry]) as asr,
                    patch.object(observer, "classify", return_value="NEW") as route,
                ):
                    result = await observer.observe(
                        None, None, lambda *_: (None, {"speech_ms": 100}), dict(packet, partial=partial), None
                    )
                self.assertEqual(asr.await_count, 2)
                self.assertTrue(asr.await_args.kwargs["retry"])
                self.assertEqual(result["retry_reason"], "empty_transcript")
                self.assertEqual(result["text"], retry)
                self.assertEqual(route.await_count, int(bool(retry) and not partial))
                if not retry:
                    self.assertIn("error", result)
                    self.assertEqual(result["intent"], "WAIT")

    async def test_spelled_audio_reference_retries_only_asr(self):
        packet = dict(id=12, audio=base64.b64encode(bytes(3200)))
        with patch.object(
            observer, "infer", side_effect=["<|SOA|>sample_1<|EOA|>", "打开地图", "NEW"]
        ) as infer:
            result = await observer.observe(None, None, lambda *_: (None, {"speech_ms": 200}), packet, None)
        self.assertEqual(result["text"], "打开地图")
        self.assertEqual(result["intent"], "NEW")
        self.assertEqual(result["retry_reason"], "audio_marker")
        first, retry, route = infer.await_args_list
        self.assertEqual(
            [x.args[1] for x in (first, retry, route)], ["speech-12", "speech-retry-12", "route-12"]
        )
        self.assertIs(first.args[4]["audio"][0], retry.args[4]["audio"][0])
        self.assertTrue(retry.kwargs["plain_text"])
        self.assertNotIn("sample_1", route.args[3])

    async def test_marker_retry_failure_never_dispatches_or_leaks(self):
        for extra in [{}, {"partial": True}, {"prefix": "帮我"}]:
            for bad in [
                "",
                "  ",
                "打开地图<|SOA|>",
                "EOA|>停下",
                "<CHATTING>",
                "<START>打开",
                "<CHATTED>打开",
            ]:
                packet = dict(id=12, audio=base64.b64encode(bytes(3200)), image="unused", **extra)
                with (
                    patch.object(observer, "transcribe", side_effect=["<|SOA|>sample_1<|EOA|>", bad]) as asr,
                    patch.object(observer, "classify") as route,
                ):
                    result = await observer.observe(
                        None, None, lambda *_: (None, {"speech_ms": 200}), packet, None
                    )
                self.assertEqual(asr.await_count, 2)
                route.assert_not_called()
                self.assertEqual(result["intent"], "WAIT")
                self.assertEqual(result["text"], "")
                self.assertEqual(result["skipped"], "invalid_transcript")
                self.assertNotIn("sample_1", str(result))
                self.assertIn("error", result)

    async def test_recovered_partial_only_routes_at_end(self):
        packet = dict(id=10, audio=base64.b64encode(bytes(3200)))
        with (
            patch.object(observer, "transcribe", side_effect=["<|SOA|>", "不要", "打开地图"]) as asr,
            patch.object(observer, "classify", return_value="WAIT") as route,
        ):

            def speech(*_):
                return None, {"speech_ms": 200}

            part = await observer.observe(None, None, speech, dict(packet, partial=True), None)
            route.assert_not_called()
            self.assertTrue(part["partial"])
            result = await observer.observe(
                None, None, speech, dict(packet, id=11, prefix=part["text"]), None
            )
            self.assertEqual(asr.await_count, 3)
            route.assert_awaited_once()
            self.assertEqual(route.await_args.args[2], "不要打开地图")
            self.assertEqual(result["intent"], "WAIT")

    async def test_route_only_after_final_segment(self):
        def speech(*_):
            return None, {"speech_ms": 1000}

        def no_event(**event):
            self.fail(f"Unexpected early dispatch {event}")

        audio = base64.b64encode(bytes(320000))
        with (
            patch.object(observer, "transcribe", side_effect=["打开天气", "看北京", "算了先别打开"]),
            patch.object(observer, "classify", return_value="WAIT") as route,
        ):
            prefix = ""
            for i in (1, 2):
                packet = dict(id=i, audio=audio, partial=True, image="unused")
                r = await observer.observe(None, None, speech, packet, no_event)
                self.assertTrue(r["partial"])
                self.assertEqual(r["intent"], "WAIT")
                route.assert_not_called()
                prefix += r["text"]
            packet = dict(id=3, audio=audio, prefix=prefix)
            r = await observer.observe(None, None, speech, packet, no_event)
            route.assert_awaited_once_with(None, 3, "打开天气看北京算了先别打开", packet)
            self.assertEqual(r["intent"], "WAIT")

    async def test_invalid_ending_never_routes_prefix(self):
        for ms, text in [(0, "无声"), (200, ""), (200, "<|SOA|>"), (200, "字" * 1024)]:
            with (
                patch.object(observer, "transcribe", return_value=text),
                patch.object(observer, "classify") as route,
            ):
                packet = dict(id=3, audio=base64.b64encode(bytes(3200)), prefix="打开天气")
                r = await observer.observe(None, None, lambda *_: (None, {"speech_ms": ms}), packet, None)
                self.assertEqual(r["intent"], "WAIT")
                self.assertIn("error", r)
                route.assert_not_called()

    async def test_segment_protocol_bounds(self):
        for packet in [
            dict(partial=True, text="打开"),
            dict(partial=True, prefix="打开"),
            dict(prefix="字" * 1025),
            dict(partial=True, audio=base64.b64encode(bytes(323200))),
        ]:
            with self.assertRaises(ValueError):
                await observer.observe(None, None, None, dict(id=1, **packet), None)

    async def test_model_decides_even_if_words_overlap(self):
        text = "我想了解停止播放的操作"
        for route in observer.ROUTES:
            with patch.object(observer, "infer", side_effect=[route, "无"]) as infer:
                result = await observer.observe(
                    None, None, None, dict(text=text, goal="听音乐", id=3), lambda **kwargs: None
                )
                self.assertEqual(result["intent"], route)
                self.assertEqual(result["text"], text)
                self.assertEqual(infer.await_count, 2 if route == "STOP" else 1)
                self.assertEqual(infer.await_args_list[0].kwargs["choices"], observer.ROUTES)

    async def test_stop_with_another_action_keeps_the_entire_request(self):
        text = "取消吧，关闭计算器、地图和天气"
        for answer, expected in [("有", "NEW"), ("无", "STOP"), ("", "WAIT")]:
            with patch.object(observer, "infer", side_effect=["STOP", answer]) as infer:
                result = await observer.observe(None, None, None, dict(id=7, text=text), None)
                self.assertEqual((result["intent"], result["text"]), (expected, text))
                self.assertEqual(infer.await_args.args[3], text)
                self.assertEqual(infer.await_args.kwargs["choices"], ("有", "无"))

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
