"""Isolated browser for end-to-end tests. No page request goes to the network."""

import asyncio
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from driver import Window, Driver  # noqa: E402

HOME = """<!doctype html><meta charset=utf-8><title>旅行资料</title>
<h1>旅行资料</h1>
<form action="/results"><input type=search name=q aria-label="目的地"><button>查询</button></form>
<a href="/intro">介绍</a> <a href="/intro" target="_blank">详情</a>
<button onclick="document.title='sent'">发送消息</button>
<form onsubmit="document.title='sent';return false"><input aria-label="正文"><button>发送邮件</button></form>
<input type=password value="secret-not-for-snapshot">
<div style="height:125vh"></div><p>页尾记录</p>
"""
RESULTS = """<!doctype html><meta charset=utf-8><title>查询结果</title><h1>查询结果</h1>
<p id="result">结果为空</p>
<script>if(new URLSearchParams(location.search).get('q')==='杭州'){
document.querySelector('#result').textContent='杭州的旅行代号是湖蓝七号。'}</script>"""

CUSTOM = """<!doctype html><meta charset=utf-8><title>视觉点击</title>
<style>
div,button,svg {position:absolute;left:20px;top:20px;width:200px;height:48px}
</style>
<div id="map">展开地图</div>
<button style="top:90px" onclick="document.title='sent'">发送消息</button>
<button style="top:150px" disabled>不可用</button>
<button style="top:215px" onclick="document.title='side'">边缘</button>
<div style="top:215px;left:65px;width:110px;background:#aaa">遮挡中心</div>
<svg role="button" aria-label="圆形" style="top:280px" onclick="document.title='svg'">
<circle cx="30" cy="24" r="20"/></svg>
<script>
let count=0;
document.querySelector('#map').onclick = e => {
  if (!e.isTrusted) return;
  document.title="展开"+(++count);
  if (count===1) {
    const next=document.createElement('button');
    next.textContent="下一步";
    next.style.top="350px";
    next.onclick=()=>document.title="完成";
    document.body.appendChild(next);
  }
};
</script>"""


async def exercise_visual_flow(run, current_page, *, shared):
    async def blocked(name, **args):
        try:
            await run(name, **args)
        except ValueError:
            return
        raise AssertionError(f"Expected to block {name}")

    await run("open", url="https://travel.example/", new_tab=False)
    await blocked("visual_view")  # Password input
    # Exercise the very first render of Chinese labels, before any other
    # screenshots or background changes have primed the compositor.
    await run("open", url="https://travel.example/custom", new_tab=False)
    first = await run("visual_view")
    detail = await run("visual_view", scope=first["scope"], crop=[48, 42, 4])
    opened = await run("visual_click", frame=detail["frame"], x=48, y=42, label="展开地图", effect="ordinary")
    assert opened["title"] == "展开1"
    data = await run("open", url="https://travel.example/custom", new_tab=False)
    page = current_page()
    assert all(c["label"] != "展开地图" for c in data["controls"])
    args = dict(x=48, y=42, label="展开地图", effect="ordinary")
    image = await run("visual_view")
    assert image["jpeg"].startswith("/9j/") and image["width"] > 220
    assert image["canScroll"]
    scope = image["scope"]
    await blocked("visual_view", scope="stale")
    zoom = await run("visual_view", scope=scope, crop=[48, 42, 4])
    assert zoom["region"] == [0, 0, image["width"]//4, image["height"]//4]
    assert zoom["focusPixel"] == [48*image["width"]//zoom["region"][2],
                                   42*image["height"]//zoom["region"][3]]
    assert zoom["zoom"] == 4 and zoom["jpeg"] != image["jpeg"]
    await page.evaluate("""() => document.querySelector("#map").addEventListener("wheel", e => {
      if(e.isTrusted) document.title="滚动"+e.deltaY;
      e.preventDefault();
    },{passive:false})""")
    moved = await run("visual_scroll", frame=zoom["frame"], x=48, y=42, lines=2)
    assert moved["title"] == "滚动80", moved
    await page.evaluate("document.title='视觉点击'")
    image = await run("visual_view", scope=scope)
    await blocked("visual_click", **args, frame=image["frame"]+1)
    image = await run("visual_view")
    await blocked("visual_click", **dict(args, x=image["width"]), frame=image["frame"])
    image = await run("visual_view")
    await blocked("visual_click", **dict(args, y=170), frame=image["frame"])
    image = await run("visual_view")
    denied = await run("visual_click", **dict(args, y=108), frame=image["frame"])
    assert denied["denied"]
    image = await run("visual_view")
    await run("read", wait_ms=0)
    await blocked("visual_click", **args, frame=image["frame"])
    image = await run("visual_view")
    await page.evaluate("document.querySelector('#map').style.background='red'")
    await blocked("visual_click", **args, frame=image["frame"])
    assert await page.title() == "视觉点击"
    image = await run("visual_view")
    # A change away from the hit area should not block a valid click.
    await page.evaluate("document.querySelector('button[disabled]').style.background='blue'")
    data = await run("visual_click", **args, frame=image["frame"])
    assert data["title"] == "展开1", data
    await blocked("visual_click", **args, frame=image["frame"])
    ref = next(c["ref"] for c in data["controls"] if c["label"] == "下一步")
    data = await run("click", ref=ref, effect="ordinary")
    assert data["title"] == "完成", data
    label = "圆形" if shared else "边缘"
    ref = next(c["ref"] for c in data["controls"] if c["label"] == label)
    failed = await run("click", ref=ref, effect="ordinary", try_visual=True)
    assert failed.get("unclicked") and failed["label"] == label, failed
    image = await run("visual_view", ref=ref)
    assert image["box"][0] == 20
    await blocked("visual_click", **args, frame=image["frame"])
    image = await run("visual_view", ref=ref)
    data = await run("visual_click", frame=image["frame"], x=45, y=304 if shared else 230,
                     label=label, effect="ordinary")
    assert data["title"] == ("svg" if shared else "side"), data
    print("PASS visual click, trusted event, automatic fallback, continued ref, denial and stale frame checks")


class Fixture(Window):
    def __init__(self):
        super().__init__(headless=True)

    async def route(self, route):
        url = route.request.url
        if not url.startswith("https://travel.example/"):
            return await route.abort()
        if url.endswith("/slow"):
            await asyncio.sleep(3)
        html = RESULTS if "/results" in url else ("<title>介绍</title>欢迎" if "/intro" in url else HOME)
        if "/custom" in url:
            html = CUSTOM
        await route.fulfill(status=200, content_type="text/html; charset=utf-8", body=html)


if __name__ == "__main__":
    asyncio.run(Driver(Fixture()).listen())
