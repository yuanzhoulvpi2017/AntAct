import asyncio
import json
import logging
import os
import sys
from pathlib import Path
import httpx

from agentscope.agent import Agent, InjectionConfig, ReActConfig
from agentscope.credential import DeepSeekCredential
from agentscope.message import SystemMsg, TextBlock, UserMsg
from agentscope.model import DeepSeekChatModel
from agentscope.event import TextBlockDeltaEvent

KINDS = {"keep", "pause", "cancel", "resume", "progress", "edit", "new"}
LISTEN = """判断主对话中的最新一句。仅返回一个英文标签。
keep 语气词、附和、普通肯定、噪声、无意义转写，不批准任何操作。
pause 明确要求暂缓。cancel 取消当前任务。resume 明确要求继续。progress 询问当前任务进度。
edit 对当前目标补充或纠正。new 新任务、独立问题、要求关闭应用或停止媒体播放。
resume 仅表示原样续讲。要求重复、解释、复述、查询以前的细节属于 edit。active 时只让对方继续说、不改变要求属于 keep。
按整句语义理解。先否定旧要求再说新目标时保留新目标。提到暂停一词不等于要求暂停。"""


def make_model(stream=False):
    key = os.getenv("DEEPSEEK_API_KEY")
    if not key:
        path = Path.home() / ".config/antact/deepseek.env"
        if path.is_symlink() or path.stat().st_mode & 0o077 or path.stat().st_uid != os.getuid():
            raise ValueError("config permissions")
        name, _, key = path.read_text().strip().partition("=")
        if name != "DEEPSEEK_API_KEY" or not key or "\n" in key:
            raise ValueError("config")
    return DeepSeekChatModel(
        credential=DeepSeekCredential(api_key=key, base_url="https://api.deepseek.com"),
        model="deepseek-flash",
        parameters=DeepSeekChatModel.Parameters(thinking_enable=False, temperature=0, max_tokens=400),
        stream=stream,
        max_retries=0,
        client_kwargs={"timeout": 22.0, "max_retries": 0},
    )


WORK = """你是 AntAct，和用户持续进行一场自然的中文口语对话。直接回答最新问题，结合之前的要求。
短答优先，一般两三句即可。用户改口时只更新被纠正的部分。若回答被截断，按最新补充继续。
当前只有对话能力，不能看屏、操控电脑或联网查实况。遇到相关请求坦诚说明限制，不假装已经执行。
使用适合朗读的纯文本。"""


async def classify(model, text, goal="", state="active"):
    message = json.dumps(dict(current=goal, state=state, latest=text), ensure_ascii=False)
    response = await model([SystemMsg("system", LISTEN), UserMsg("user", message)])
    kind = "".join(b.text for b in response.content if isinstance(b, TextBlock)).lower().strip()
    if kind not in KINDS:
        raise ValueError("unknown intent")
    if kind == "resume" and state == "active":
        return "keep"
    return kind


async def recognize(audio):
    async with httpx.AsyncClient(trust_env=False, timeout=5) as client:
        res = await client.post("http://127.0.0.1:18082/v1/audio/transcriptions", json={"audio": audio})
        res.raise_for_status()
        return res.json()["text"].strip()


def emit(value):
    print(json.dumps(value, ensure_ascii=False), flush=True)


class Conversation:
    def __init__(self, model, router, send=emit):
        self.worker = Agent(
            name="AntAct",
            system_prompt=WORK,
            model=model,
            injection_config=InjectionConfig(inject_runtime_state=False),
            react_config=ReActConfig(interruption_raise_cancelled_error=True),
        )
        self.router, self.send = router, send
        self.generation = 0
        self.goal = ""
        self.state = "idle"
        self.job = None
        self.pending = None
        self.queue = asyncio.Queue(maxsize=24)

    async def interrupt(self):
        self.generation += 1
        if self.job:
            self.job.cancel()
            await asyncio.gather(self.job, return_exceptions=True)
            self.job = None

    async def answer(self, seq, version):
        try:
            has_text = False
            async with asyncio.timeout(45):
                async for event in self.worker.reply_stream():
                    if version != self.generation:
                        return
                    if isinstance(event, TextBlockDeltaEvent):
                        has_text |= bool(event.delta.strip())
                        self.send(dict(seq=seq, delta=event.delta))
            if version == self.generation:
                if not has_text:
                    raise RuntimeError("Empty response")
                self.state = "idle"
                self.send(dict(seq=seq, done=True))
        except Exception as e:
            if version == self.generation:
                self.state = "paused"
                self.send(dict(seq=seq, error="回答中断，可继续 · " + type(e).__name__))

    async def accept(self, req):
        seq = req["seq"]
        text = req.get("text", "").strip()
        if req.get("audio"):
            try:
                text = await recognize(req["audio"]) or text
            except Exception:
                self.send(dict(seq=seq, notice="复核不可用，沿用本机听写" if text else "未听清，请重说"))
        if req["op"] == "say":
            if not text:
                self.send(dict(seq=seq, kind="keep"))
                return
            kind = await classify(self.router, text, self.goal, self.state)
        else:
            kind = req["op"]
        if kind == "pause" and req.get("reading") and self.state == "idle":
            self.state = "playback"
            self.send(dict(seq=seq, kind="hold", state=self.state))
            return
        if kind == "resume" and self.state == "playback":
            self.state = "idle"
            self.send(dict(seq=seq, kind="play", state=self.state))
            return
        if kind == "resume" and self.state == "idle":
            kind = "edit" if self.goal else "keep"
        if kind in ("keep", "progress") or (kind == "resume" and self.state == "active"):
            self.send(dict(seq=seq, kind=kind if kind != "resume" else "keep", state=self.state))
            return
        await self.interrupt()
        if kind in ("pause", "cancel"):
            self.state = "paused" if self.goal and kind == "pause" else "idle"
            if kind == "cancel":
                self.goal = ""
                await self.worker.observe(UserMsg("user", "取消上一项，不再继续。"))
            self.send(dict(seq=seq, kind=kind, state=self.state))
            return
        if kind == "resume":
            text = "接着上次暂停的内容继续，不要重复已说过的部分。"
        elif kind == "new":
            self.goal = text[:2000]
        else:
            self.goal = (self.goal + "\n" + text)[-2000:]
        await self.worker.observe(UserMsg("user", text))
        self.state = "active"
        self.send(dict(seq=seq, kind=kind, text=text, state=self.state))
        self.job = asyncio.create_task(self.answer(seq, self.generation))

    async def consume(self):
        while True:
            req = await self.queue.get()
            self.pending = asyncio.create_task(self.accept(req))
            try:
                await self.pending
            except asyncio.CancelledError:
                if asyncio.current_task().cancelling():
                    raise
            except Exception as e:
                self.send(dict(seq=req["seq"], error="未能处理这句话 · " + type(e).__name__))
            finally:
                self.pending = None
                self.queue.task_done()

    async def submit(self, req):
        if req["op"] in ("pause", "cancel"):
            while not self.queue.empty():
                self.queue.get_nowait()
                self.queue.task_done()
            if self.pending:
                self.pending.cancel()
                await asyncio.gather(self.pending, return_exceptions=True)
            await self.accept(req)
        elif req["op"] in ("say", "resume") and not self.queue.full():
            self.queue.put_nowait(req)
        else:
            self.send(dict(seq=req["seq"], error="输入过多，请稍后再试"))


async def serve():
    model, router = make_model(True), make_model()
    session = Conversation(model, router)
    consumer = asyncio.create_task(session.consume())
    emit({"ready": True})
    try:
        while raw := await asyncio.to_thread(sys.stdin.buffer.readline):
            await session.submit(json.loads(raw))
    finally:
        consumer.cancel()
        await asyncio.gather(consumer, return_exceptions=True)
        await session.interrupt()
        await model.client.close()
        await router.client.close()


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    asyncio.run(serve())
