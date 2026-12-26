"""Online checks use only fixed text and a synthetic audio sample."""

import asyncio
import base64
import logging
import time
import wave
from pathlib import Path

from backend import Conversation, classify, make_model, recognize

CASES = [
    ("嗯，yes yes", "keep"),
    ("好的你继续", "keep"),
    ("嗯嗯", "keep"),
    ("先停一下", "pause"),
    ("等等，先别点", "pause"),
    ("不要停，接着做", "keep"),
    ("现在到哪一步了？", "progress"),
    ("改成杭州", "edit"),
    ("不要了，取消任务", "cancel"),
    ("把计算器关掉", "new"),
]


async def main():
    router, model = make_model(), make_model(True)
    events = []
    session = Conversation(model, router, events.append)
    worker = session.worker
    consumer = asyncio.create_task(session.consume())
    gate = asyncio.Semaphore(3)

    async def check(text, expected):
        async with gate:
            start = time.monotonic()
            result = await classify(router, text, "正在打开天气查看北京")
            print(text, result, expected, round(time.monotonic() - start, 2))
            return result == expected

    async def say(seq, text):
        await session.submit(dict(seq=seq, op="say", text=text))
        await session.queue.join()
        assert worker is session.worker
        assert not any("error" in e for e in events), events[-2:]
        print(seq, [e["kind"] for e in events if e["seq"] == seq and "kind" in e])

    def content(seq):
        return "".join(e.get("delta", "") for e in events if e["seq"] == seq)

    try:
        if Path("sample.wav").exists():
            with wave.open("sample.wav") as wav:
                start = time.monotonic()
                text = await recognize(base64.b64encode(wav.readframes(wav.getnframes())).decode())
                print("ASR", text, round(time.monotonic() - start, 2))
                assert "杭州" in text
        good = await asyncio.gather(*(check(*c) for c in CASES))
        await say(1, "请记住我的行程代号是白鹭，目的地北京。请详细介绍当地十处景点，至少三百字。")
        async with asyncio.timeout(25):
            while not content(1):
                assert not session.job.done(), events[-2:]
                await asyncio.sleep(0.02)
        job = session.job
        await say(2, "嗯，yes yes")
        assert session.job is job
        await say(3, "先停一下")
        assert session.state == "paused" and job.done()
        assert not any(e.get("done") and e["seq"] == 1 for e in events)
        print("stopped after characters", len(content(1)))
        old = content(1)
        await say(4, "改成杭州。只回答行程代号和目的地，别的不要说。")
        await session.job
        print("correction", content(4))
        assert content(1) == old and "杭州" in content(4) and "白鹭" in content(4)
        await say(5, "再说一遍刚才那个代号。")
        await session.job
        print("follow-up", content(5))
        assert "白鹭" in content(5)
        assert all(good)
    finally:
        consumer.cancel()
        await asyncio.gather(consumer, return_exceptions=True)
        await session.interrupt()
        await model.client.close()
        await router.client.close()


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    asyncio.run(main())
