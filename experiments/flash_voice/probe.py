"""Run a fixed text conversation with the deployed agent. No microphone or websites."""

import asyncio
import logging
import os

from agent.conversation import Conversation
from agent.models import make_model


async def main():
    model = make_model(provider=os.getenv("ANTACT_PROVIDER", "deepseek"), model_id=os.getenv("ANTACT_MODEL"))
    events = []
    session = Conversation(model, events.append)
    worker = session.worker
    consumer = asyncio.create_task(session.consume())

    def content(seq):
        return "".join(e.get("delta", "") for e in events if e["seq"] == seq)

    async def say(seq, text, *, until_chars=0, reading=False):
        await session.submit(dict(seq=seq, op="say", text=text, reading=reading))
        await session.queue.join()
        assert worker is session.worker
        received = [e for e in events if e.get("seq") == seq and e.get("kind") == "message"]
        assert len(received) == 1 and received[0]["text"] == text, events[-2:]
        assert any(
            msg.role == "user" and any(getattr(b, "text", None) == text for b in msg.content)
            for msg in worker.state.context
        ), "final text did not reach the same agent"
        async with asyncio.timeout(50):
            if until_chars:
                while len(content(seq)) < until_chars:
                    assert not session.job.done(), events[-2:]
                    await asyncio.sleep(0.01)
            else:
                await session.job
        assert not any("error" in e for e in events), events[-2:]
        print(seq, session.state, len(content(seq)), content(seq)[:45])
        return content(seq)

    try:
        question = await say(
            1,
            "写一篇500字左右的文章，介绍彩虹的形成过程和长城是怎么修建的。先问我是否按这个主题写，等我确认后再动笔。",
        )
        assert len(question) < 200 and ("？" in question or "确认" in question)
        article = await say(2, "是的，确定。")
        assert "彩虹" in article and "长城" in article and len(article) >= 350

        await say(
            3, "我的行程代号是白鹭，目的地北京。请详细介绍当地十处景点，每个景点讲三句话。", until_chars=85
        )
        await say(4, "嗯嗯，yes yes", until_chars=48)
        print("Continuation:", content(3)[-36:], "→", content(4)[:36])
        assert content(4)[:36] not in content(3), "the reply repeated a passage after a backchannel"
        frozen = content(4)
        await say(5, "先停一下")
        assert session.state == "paused" and events[-1].get("kind") == "pause"
        assert content(4) == frozen
        corrected = await say(6, "改成杭州。只回答行程代号和目的地，别的不要说。")
        assert "杭州" in corrected and "白鹭" in corrected
        await say(7, "接下来先问我是否要去上海，等我答复。")
        changed = await say(8, "不是，去成都。只回答代号和新目的地。")
        assert "成都" in changed and "白鹭" in changed
        await say(9, "取消这项任务。")
        assert session.state == "idle" and events[-1].get("kind") == "cancel"
        print(
            "PASS confirmation, interruption, correction, follow-up and cancellation in one AgentScope session"
        )
    finally:
        consumer.cancel()
        await asyncio.gather(consumer, return_exceptions=True)
        await session.interrupt()
        await model.client.close()


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    asyncio.run(main())
