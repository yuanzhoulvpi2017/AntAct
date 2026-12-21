"""One native AsyncLLM streaming request, three multimodal updates."""

import argparse
import asyncio
import json
import time
from pathlib import Path

import soundfile as sf
from PIL import Image
from vllm import AsyncEngineArgs, SamplingParams
from vllm.engine.protocol import StreamingInput
from vllm.sampling_params import RequestOutputKind
from vllm.v1.engine.async_llm import AsyncLLM

ROOT = Path(__file__).resolve().parent
REQUEST = "antact-mm"
THINK_TAGS = ("<think>", "</think>")
CASES = [
    (
        "first",
        "red",
        "请记住暗号「山茶」，暂时不要说出暗号。本轮编号甲。",
        "甲",
        "红",
        "图书馆",
    ),
    ("second", "blue", "本轮编号乙。", "乙", "蓝", "公园"),
    ("third", "yellow", "本轮编号丙。", "丙", "黄", "咖啡"),
]


def prepare(engine, index):
    name, color, instruction, *_ = CASES[index]
    audio, rate = sf.read(ROOT / "fixtures" / f"{name}.wav", dtype="float32")
    if audio.ndim != 1 or rate != 16000 or len(audio) == 0:
        raise ValueError(f"Expected non-empty 16 kHz mono WAV: {name}")
    question = (
        instruction + "只用一句话回答本轮编号、当前图片的颜色和当前录音中的见面地点。"
    )
    if index == 2:
        question += "最后附上第一轮的暗号。"
    # vLLM drops the previous sampled stop token before appending the update.
    prefix = "<|im_end|>\n" if index else ""
    prompt = prefix + engine.get_tokenizer().apply_chat_template(
        [
            {
                "role": "user",
                "content": "(<image>./</image>)(<audio>./</audio>)\n" + question,
            }
        ],
        tokenize=False,
        add_generation_prompt=True,
        enable_thinking=False,
    )
    media = {"image": Image.new("RGB", (224, 224), color), "audio": (audio, rate)}
    (inputs,) = engine.renderer.render_cmpl(
        [{"prompt": prompt, "multi_modal_data": media}]
    )
    return StreamingInput(prompt=inputs)


async def run(engine, mode):
    from interrupt_scheduler import INTERRUPTED

    interrupt = mode == "interrupt"
    started = time.monotonic()
    trace = []
    gates = [asyncio.Event() for _ in CASES]

    def record(event, i, **data):
        row = dict(
            ms=round((time.monotonic() - started) * 1000, 2),
            event=event,
            chunk=i + 1,
            **data,
        )
        trace.append(row)
        print(json.dumps(row, ensure_ascii=False), flush=True)

    async def inputs():
        for i in range(len(CASES)):
            if i:
                await gates[i - 1].wait()
            record("prepare", i)
            chunk = await asyncio.to_thread(prepare, engine, i)
            record("submit", i)
            yield chunk
            record("accepted", i)

    params = SamplingParams(
        temperature=0,
        max_tokens=64,
        output_kind=RequestOutputKind.DELTA,
        # Interrupted turns can reopen the empty reasoning block. Prevent
        # generation of either delimiter rather than filtering the text.
        bad_words=list(THINK_TAGS),
    )
    i = 0
    answers = [""] * len(CASES)
    async with asyncio.timeout(90):
        async for output in engine.generate(inputs(), params, request_id=REQUEST):
            if output.request_id != REQUEST:
                raise RuntimeError("unexpected request id")
            for part in output.outputs:
                if part.text:
                    record("delta", i, text=part.text)
                    answers[i] += part.text
                    # Compare the two sync modes at the same semantic point.
                    if mode == "native" or CASES[i][4] in answers[i]:
                        gates[i].set()
                if part.finish_reason is not None:
                    record(
                        "end",
                        i,
                        reason=part.finish_reason,
                        stop_reason=part.stop_reason,
                    )
                    expected = interrupt and i < len(CASES) - 1
                    if (part.stop_reason == INTERRUPTED) != expected:
                        raise RuntimeError(
                            f"Unexpected boundary at chunk {i + 1}: {part.stop_reason}"
                        )
                    if part.finish_reason != "stop":
                        raise RuntimeError(f"Unexpected stop: {part.finish_reason}")
                    gates[i].set()
                    i += 1
    print("answers", answers)
    if any(tag in answer for answer in answers for tag in THINK_TAGS):
        raise RuntimeError("Unexpected thinking markup in raw output")
    if i != len(CASES):
        raise RuntimeError(f"Only {i} completed chunks")
    for j, (_, _, _, label, color, place) in enumerate(CASES):
        if interrupt and j < len(CASES) - 1:
            if (
                label not in answers[j]
                or color not in answers[j]
                or place in answers[j]
            ):
                raise RuntimeError("Expected a partial answer before the location")
            continue
        if not all(s in answers[j] for s in (label, color, place)):
            raise RuntimeError(f"Wrong multimodal answer for chunk {j + 1}")
    if "山茶" not in answers[-1] or any("山茶" in a for a in answers[:-1]):
        raise RuntimeError("Hidden first-turn marker recall failed")
    events = [(r["event"], r["chunk"]) for r in trace]
    for j in range(1, len(CASES)):
        boundary = (
            events.index(("end", j))
            if interrupt
            else max(k for k, e in enumerate(events) if e == ("delta", j))
        )
        if not (
            events.index(("delta", j))
            < events.index(("prepare", j + 1))
            < events.index(("accepted", j + 1))
            < boundary
        ):
            raise RuntimeError(f"No overlapping input at chunk {j}")
    print("PASS", REQUEST)


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument(
        "--scheduler", choices=["native", "sync", "interrupt"], default="native"
    )
    args = parser.parse_args()
    interrupt = args.scheduler == "interrupt"
    print("scheduler", args.scheduler)
    engine = AsyncLLM.from_engine_args(
        AsyncEngineArgs(
            model=str(Path(args.model).resolve()),
            trust_remote_code=True,
            async_scheduling=None if args.scheduler == "native" else False,
            scheduler_cls="interrupt_scheduler.InterruptScheduler"
            if interrupt
            else None,
            dtype="bfloat16",
            max_model_len=8192,
            max_num_seqs=1,
            max_num_batched_tokens=2048,
            gpu_memory_utilization=0.90,
            enforce_eager=True,
            generation_config="vllm",
            limit_mm_per_prompt={"image": 1, "audio": 1, "video": 0},
        )
    )
    try:
        await run(engine, args.scheduler)
    finally:
        engine.shutdown()


if __name__ == "__main__":
    asyncio.run(main())
