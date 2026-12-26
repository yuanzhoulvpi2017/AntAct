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
        await route.fulfill(status=200, content_type="text/html; charset=utf-8", body=html)


if __name__ == "__main__":
    asyncio.run(Driver(Fixture()).listen())
