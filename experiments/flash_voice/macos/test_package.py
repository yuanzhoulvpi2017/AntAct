"""Run under the bundled Python in an empty HOME. Never use a real token or page."""

import asyncio
import json
from pathlib import Path
import subprocess
import sys

import httpx2
from playwright.async_api import async_playwright

app = Path(sys.argv[1])
voice = app / "Contents/Resources/voice"
assert Path(sys.executable).is_relative_to(app)
assert all(Path(path).is_relative_to(app) for path in sys.path)
sys.path.insert(0, str(voice))
from agent.conversation import Conversation  # noqa: E402
from agent.models import make_model  # noqa: E402
from agent.toolbox import arithmetic  # noqa: E402


async def check():
    parts = ["## 你好", "杭州\n\n", "1. **西", "湖**\n", "2. `运河`"]
    controls = {"pause_answer", "cancel_task", "listen_silently", "resume_reading"}
    expected = None

    def mock(request):
        assert request.url.host == "api.deepseek.com"
        assert request.headers["Authorization"] == "Bearer offline-fixture"
        payload = json.loads(request.content)
        assert payload["model"] == "deepseek-flash" and payload["stream"]
        names = {t["function"]["name"] for t in payload["tools"]}
        if expected is None:
            assert {"calculate", "browser_click", "computer"} <= names
        else:
            assert names == controls | set(expected), names
        assert "mouse_click" not in names
        stream = []
        for index, part in enumerate(parts):
            delta = dict(content=part)
            if index == 0:
                delta["role"] = "assistant"
            reason = "stop" if index == len(parts) - 1 else None
            chunk = dict(id="test", object="chat.completion.chunk", created=123, model=payload["model"],
                         choices=[dict(index=0, delta=delta, finish_reason=reason)])
            stream.append(f"data: {json.dumps(chunk)}\n\n")
        return httpx2.Response(200, headers={"Content-Type": "text/event-stream"},
                               content=("".join(stream) + "data: [DONE]\n\n").encode())

    model = make_model("offline-fixture")
    await model.client._client.aclose()
    model.client._client = httpx2.AsyncClient(transport=httpx2.MockTransport(mock))
    events = []
    session = Conversation(model, events.append)
    await session.submit(dict(op="hello", browser=True, desktop=True))
    worker = session.worker
    await session.accept({"seq": 1, "op": "say", "text": "你好"})
    await session.job
    assert events[-1].get("done") and "".join(parts) == "".join(e.get("delta", "") for e in events), events
    for seq, expected in enumerate([[], ["calculate", "browser_open"]], start=2):
        await session.accept(dict(seq=seq, op="say", text="继续", enabledTools=expected))
        await session.job
        assert session.worker is worker and events[-1].get("done"), events
    await model.client.close()
    assert "offline-fixture" not in str(events)
    assert arithmetic("89*78") == "6942"
    print("PASS bundled AgentScope, mocked DeepSeek Markdown stream and per-turn tool selection")

    async with async_playwright() as pw:
        assert pw.chromium.name == "chromium"
    # Exercise the installer with a temporary home and verify the embedded host path.
    home = Path.home()
    assert home.samefile(Path.cwd()) and home.name == "Clean Mac 测试"
    subprocess.run([sys.executable, "-I", "-B", voice / "browser/install.py"], check=True,
                   stdout=subprocess.DEVNULL)
    bridge = home / "Library/Application Support/AntAct/VoiceBridge"
    assert str(sys.executable) in (bridge / "host").read_text()
    assert (bridge / "Extension/inspect.js").is_file()
    manifest = bridge / "Extension/manifest.json"
    assert "debugger" not in json.loads(manifest.read_text())["permissions"]
    subprocess.run([sys.executable, "-I", "-B", voice / "browser/install.py", "--visual"],
                   check=True, stdout=subprocess.DEVNULL)
    assert "debugger" in json.loads(manifest.read_text())["permissions"]
    assert not (app / ".env").exists()
    print("PASS embedded Playwright and isolated extension installation")


asyncio.run(check())
