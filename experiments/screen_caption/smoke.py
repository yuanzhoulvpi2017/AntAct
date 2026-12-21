"""Exercise image, speech with unchanged image, and silent duplicate via SSH protocol."""

import base64
import io
import json
import subprocess
from pathlib import Path
import wave

import numpy as np
from PIL import Image


def main():
    here = Path(__file__).resolve().parent
    with wave.open(str(here.parent / "streaming_input/fixtures/first.wav")) as f:
        assert (f.getframerate(), f.getsampwidth(), f.getnchannels()) == (16000, 2, 1)
        audio = f.readframes(f.getnframes())
    audio += bytes(-len(audio) % 3200)
    buf = io.BytesIO()
    Image.new("RGB", (960, 600), "blue").save(buf, format="JPEG")
    frame = base64.b64encode(buf.getvalue())
    noise = np.random.default_rng(42).normal(0, 500, 16000).astype("<i2").tobytes()
    data = b"\n".join([
        frame, frame + b" " + base64.b64encode(audio),
        frame + b" " + base64.b64encode(noise), frame, b"",
    ])
    result = subprocess.run(
        ["bash", str(here / "worker.sh"), "--mic"],
        input=data,
        stdout=subprocess.PIPE,
        check=True,
    )
    replies = []
    text = ""
    for row in result.stdout.splitlines():
        if row.startswith(b"ANTACT "):
            event = json.loads(row[7:])
            text += event.get("delta", "")
            if "done" in event:
                replies.append((text, event))
                text = ""
    print(replies)
    assert len(replies) == 4 and replies[0][0] and "图书馆" in replies[1][0]
    assert replies[1][1]["speech_ms"] > 0
    assert replies[2][1].get("skipped") == "no_speech" and not replies[2][0]
    assert replies[3][1].get("unchanged") and not replies[3][0]


if __name__ == "__main__":
    main()
