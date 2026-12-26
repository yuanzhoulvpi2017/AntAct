import asyncio
from driver import public_url, Driver
from fixture import Fixture, exercise_visual_flow


async def main():
    for url in [
        "file:///tmp/file",
        "http://127.1/",
        "https://[::1]/",
        "http://localhost",
        "https://user:pw@example.com",
        "javascript:alert(1)",
        "data:text/plain,Hello",
        "http://192.168.0.1/",
        "http://169.254.169.254/",
    ]:
        try:
            public_url(url)
        except ValueError:
            continue
        raise AssertionError(url)

    window = Fixture()
    confirmations = []

    async def deny(text):
        confirmations.append(text)
        return False

    async def run(name, **kwargs):
        return await window.run(name, kwargs, deny)

    def find(data, label):
        return next(c["ref"] for c in data["controls"] if c["label"] == label)

    try:
        # Interrupt the very first request while Chrome starts, then reuse it.
        first = asyncio.create_task(run("open", url="https://travel.example/slow", new_tab=False))
        await asyncio.sleep(0)
        assert window.startup is not None
        first.cancel()
        await asyncio.gather(first, return_exceptions=True)
        assert first.cancelled()
        data = await run("open", url="https://travel.example/", new_tab=False)
        assert "secret-not-for-snapshot" not in str(data)
        assert data["title"] == "旅行资料"
        print("Chrome", window.browser.version, data["controls"])
        ref = find(data, "目的地")
        data = await run("fill", ref=ref, text="杭州", effect="ordinary", enter=False)
        try:
            await run("press", ref=ref, key="Enter", effect="ordinary")
        except ValueError:
            pass
        else:
            raise AssertionError("stale ref accepted")
        data = await run("press", ref=find(data, "目的地"), key="Enter", effect="ordinary")
        assert "湖蓝七号" in data["text"], data
        data = await run("history", direction="back")
        denied = await run("click", ref=find(data, "发送消息"), effect="ordinary")
        assert denied["denied"] and len(confirmations) == 1 and await window.page.title() != "sent"
        denied = await run("fill", ref=find(data, "正文"), text="测试", effect="ordinary", enter=True)
        assert denied["denied"] and confirmations[-1].startswith("发送邮件")

        async def changed_during_approval(_):
            await window.page.get_by_text("发送消息", exact=True).evaluate(
                "el => el.textContent='其他操作'"
            )
            return True

        try:
            await window.run(
                "click", {"ref": find(data, "发送消息"), "effect": "ordinary"}, changed_during_approval
            )
        except ValueError:
            assert await window.page.title() != "sent"
        else:
            raise AssertionError("changed control accepted")
        data = await run("open", url="https://travel.example/", new_tab=False)
        driver = Driver(window)
        driver.key = (4, 7)
        driver.job = asyncio.create_task(
            driver.execute(
                {"name": "click", "args": {"ref": find(data, "发送消息"), "effect": "send_message"}}
            )
        )
        async with asyncio.timeout(3):
            while driver.confirmation is None:
                await asyncio.sleep(0.01)
        approval = driver.confirmation
        await driver.stop()
        assert approval.cancelled() and driver.confirmation is None and await window.page.title() != "sent"
        data = await run("click", ref=find(data, "详情"), effect="ordinary")
        assert data["title"] == "介绍"
        tabs = (await run("tabs", action="list", tab=0))["tabs"]
        assert len(tabs) == 2
        await run("tabs", action="switch", tab=tabs[0]["tab"])
        await run("tabs", action="close", tab=tabs[1]["tab"])
        data = await run("scroll", direction="down")
        assert "页尾记录" in data["text"]
        data = await run("scroll", direction="up")
        data = await run("fill", ref=find(data, "目的地"), text="杭州", effect="ordinary", enter=True)
        assert "湖蓝七号" in data["text"]
        driver.key = (5, 8)
        driver.job = asyncio.create_task(driver.execute({"name": "read", "args": {"wait_ms": 3000}}))
        await asyncio.sleep(0.05)
        await driver.stop()
        assert driver.job is None and driver.key is None
        await exercise_visual_flow(run, lambda: window.page, shared=False)
        view = await run("visual_view")
        driver.key = (6, 9)
        driver.job = asyncio.create_task(driver.execute({
            "name": "visual_click",
            "args": dict(frame=view["frame"], x=45, y=108, effect="ordinary", label="图标"),
        }))
        async with asyncio.timeout(4):
            while driver.confirmation is None:
                await asyncio.sleep(0.01)
        await driver.stop()
        assert await window.page.title() != "sent"
        print(
            "PASS open/read/fill/Enter/click/new tab/switch/close/back/scroll/denial/stale refs/cancel during startup, approval and read"
        )
    finally:
        await window.close()


if __name__ == "__main__":
    asyncio.run(main())
