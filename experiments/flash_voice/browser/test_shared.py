"""Exercise the real MV3 worker and native host using a throwaway Chrome for Testing profile."""

import asyncio
import json
import tempfile
from pathlib import Path

from playwright.async_api import async_playwright

from driver import SharedWindow
from install import install
from fixture import HOME, RESULTS, CUSTOM, exercise_visual_flow


async def main():
    async with async_playwright() as pw:
        with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
            profile = Path(tmp) / "Profile"
            support = Path(tmp) / "Support"
            extension = install(support, profile)
            assert "debugger" not in json.loads((extension / "manifest.json").read_text())["permissions"]
            extension = install(support, profile, visual=True)
            ctx = await pw.chromium.launch_persistent_context(
                profile,
                channel="chromium",
                headless=True,
                chromium_sandbox=True,
                args=[f"--load-extension={extension}", f"--disable-extensions-except={extension}"],
            )
            bridge = SharedWindow(support)

            async def deny(_):
                return False

            async def run(name, **args):
                return await bridge.run(name, args, deny)

            async def site(route):
                url = route.request.url
                if not url.startswith("https://travel.example/"):
                    return await route.abort()
                body = RESULTS if "/results" in url else HOME
                if "/custom" in url:
                    body = CUSTOM
                body += """<p id="status" style="position:fixed;right:10px;top:0"></p><script>
                  if(location.pathname==='/personal') localStorage.setItem('fixture','active');
                  if(localStorage.getItem('fixture')==='active')document.getElementById('status').textContent='已登录测试账号';
                  </script>"""
                await route.fulfill(content_type="text/html; charset=utf-8", body=body)

            try:
                await ctx.route("**/*", site)
                personal = ctx.pages[0]
                await personal.goto("https://travel.example/personal")
                worker = (
                    ctx.service_workers[0]
                    if ctx.service_workers
                    else await ctx.wait_for_event("serviceworker", timeout=6000)
                )
                print("Loaded", worker.url)
                await worker.evaluate("toggleConnection()")
                for _ in range(50):
                    if await worker.evaluate("!!session?.windowId"):
                        break
                    await asyncio.sleep(0.1)
                assert await worker.evaluate("!!session?.windowId"), "Native host connection failed"
                data = await run("open", url="https://travel.example/", new_tab=False)
                assert "已登录测试账号" in data["text"] and "secret-not-for-snapshot" not in str(data), data
                assert len((await run("tabs", action="list", tab=0))["tabs"]) == 1
                def custom_page():
                    return next(p for p in ctx.pages if p.url.endswith("/custom"))

                await exercise_visual_flow(run, custom_page, shared=True)
                image = await run("visual_view")
                other_id = await worker.evaluate("""async () =>
                  (await chrome.tabs.create({windowId:session.windowId,url:home,active:true})).id""")
                try:
                    await run("visual_click", frame=image["frame"], x=48, y=42, label="展开地图", effect="ordinary")
                except ValueError:
                    assert await custom_page().title() == "svg"
                else:
                    raise AssertionError("Clicked an inactive tab")
                await worker.evaluate("id=>chrome.tabs.remove(id)", other_id)
                data = await run("open", url="https://travel.example/", new_tab=False)

                def ref(label):
                    return next(c["ref"] for c in data["controls"] if c["label"] == label)

                denied = await run("click", ref=ref("发送消息"), effect="ordinary")
                assert denied["denied"]
                data = await run("fill", ref=ref("目的地"), text="杭州", enter=True, effect="ordinary")
                assert "湖蓝七号" in data["text"], data
                data = await run("history", direction="back")
                data = await run("click", ref=ref("详情"), effect="ordinary")
                assert len((await run("tabs", action="list", tab=0))["tabs"]) == 2
                # Simulate a manually created tab. Its true Chrome ID is never
                # usable as a tool reference. Also move one managed tab away.
                await worker.evaluate("""async () => {
                   const other=await chrome.tabs.create({windowId:session.windowId,url:home});
                   await new Promise(resolve => setTimeout(resolve,100));
                   await chrome.tabs.update(other.id,{url:'https://travel.example/manual'});
                   await chrome.windows.create({tabId:session.tabs.get(2),focused:false});
                }""")
                await asyncio.sleep(0.3)
                assert len((await run("tabs", action="list", tab=0))["tabs"]) == 1
                for op in ("switch", "close"):
                    try:
                        await run("tabs", action=op, tab=2)
                    except ValueError:
                        pass
                    else:
                        raise AssertionError("Moved tab was still reachable")
                await run("tabs", action="close", tab=1)
                assert any(p.url.endswith("/manual") for p in ctx.pages)
                assert any(p.url.endswith("/intro") for p in ctx.pages)
                assert not personal.is_closed() and personal.url.endswith("/personal")
                await worker.evaluate("toggleConnection()")
                await asyncio.sleep(0.25)
                try:
                    await run("read", wait_ms=0)
                except ValueError:
                    pass
                else:
                    raise AssertionError("Tool still connected after disconnect")
                print(
                    "PASS same-site test state, Enter, approval, only created tabs, manual tab, detachment, disconnect and original window preserved"
                )
            finally:
                await bridge.close()
                await ctx.close()


if __name__ == "__main__":
    asyncio.run(main())
