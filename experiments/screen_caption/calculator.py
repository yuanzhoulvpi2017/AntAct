"""Voice to a small calculator action vocabulary. No desktop control on Ubuntu."""

import asyncio
import base64
import itertools
import re
import sys
import time

import numpy as np

NUMBER = r"(0|[1-9][0-9]{0,3})"
COMMAND = rf"(WAIT|OPEN|CALC {NUMBER}[-+*/]{NUMBER}=)"
SYSTEM = """把用户的话翻译成计算器操作。
打开计算器但没说任何数字：OPEN
计算两个整数：CALC 后面跟一个空格、算式和等号。数字用阿拉伯数字，运算符用 + - * /。只写原式，不计算结果。
其他情况含否定、取消、闲聊、不完整算式：WAIT"""


async def recognize(engine, audio, seq, send):
    from vllm import SamplingParams
    from vllm.sampling_params import RequestOutputKind, StructuredOutputsParams

    prompt = engine.get_tokenizer().apply_chat_template(
        [{"role": "system", "content": SYSTEM},
         {"role": "user", "content": "(<audio>./</audio>)\n请输出指令。"}],
        tokenize=False, add_generation_prompt=True, enable_thinking=False,
    )
    (item,) = engine.renderer.render_cmpl(
        [{"prompt": prompt, "multi_modal_data": {"audio": (audio, 16000)}}]
    )
    params = SamplingParams(
        temperature=0, max_tokens=24, output_kind=RequestOutputKind.DELTA,
        structured_outputs=StructuredOutputsParams(regex=COMMAND),
    )
    text = ""
    reason = None
    async for result in engine.generate(item, params, request_id=f"calc-{seq}"):
        for out in result.outputs:
            if out.text:
                text += out.text
                if send:
                    send(seq=seq, delta=out.text)
            reason = out.finish_reason
    if reason != "stop" or not re.fullmatch(COMMAND, text):
        return "WAIT"
    return text


async def serve(engine, vad, check_speech, send):
    await recognize(engine, np.zeros(16000, dtype=np.float32), 0, None)
    send(ready=True, mode="calculator")
    for seq in itertools.count(1):
        line = await asyncio.to_thread(sys.stdin.buffer.readline, 260000)
        if not line:
            break
        if not line.endswith(b"\n"):
            raise ValueError("Truncated audio")
        raw = base64.b64decode(line[:-1], validate=True)
        if not 3200 <= len(raw) <= 192000 or len(raw) % 3200:
            raise ValueError("Expected 1–60 complete 100 ms PCM chunks")
        start = time.monotonic()
        audio, metrics = check_speech(vad, np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768)
        if metrics["speech_ms"]:
            command = await recognize(engine, audio, seq, send)
        else:
            metrics["skipped"] = "no_speech"
            command = "WAIT"
        send(done=seq, command=command, ms=round((time.monotonic() - start) * 1000), **metrics)
