"""Private Playwright window on the Mac. The only input is a small JSONL protocol."""

import asyncio
import ipaddress
import json
from pathlib import Path
import socket
import sys
from urllib.parse import urlsplit

from playwright.async_api import async_playwright, Error as BrowserError

SUPPORT = Path.home() / "Library/Application Support/AntAct/VoiceBridge"

# Share the label extraction between snapshot and dispatch. On Enter a form's
# submit button can determine the effect even when the field has a neutral name.
LABEL = r"""el => (el.ariaLabel||el.getAttribute('placeholder')||el.title||el.labels?.[0]?.innerText||
    (el.matches('input[type=submit],input[type=button]') ? el.value : '')||
    (el.isContentEditable ? '' : el.innerText)||el.querySelector('img[alt]')?.alt||el.name||'')
    .trim().replace(/\s+/g,' ').slice(0,96)"""
TARGET = (
    """(el, enter) => {
  const label = """
    + LABEL
    + """;
  const button = enter && el.form?.querySelector('button:not([type]),button[type=submit],input[type=submit]');
  return {label:label(el), submit:button ? label(button) : '', action:el.href||button?.formAction||el.form?.action||''};
}"""
)

# Only provide rendered labels and viewport text. Keep real node handles on the Mac.
SNAPSHOT = (
    """() => {
  const label = """
    + LABEL
    + """;
  const visible = el => {
    const r=el.getBoundingClientRect();
    return r.width>0 && r.height>0 && r.bottom>0 && r.right>0 &&
      r.left<innerWidth && r.top<innerHeight && el.checkVisibility({visibilityProperty:true,opacityProperty:true});
  };
  const controls = [], nodes=[];
  const selector='a[href],button,input,textarea,select,[role=button],[role=link],[role=searchbox],[role=textbox],[contenteditable=true],[tabindex="0"]';
  for(const el of document.querySelectorAll(selector)){
    if(!visible(el) || el.disabled || el.matches('input[type=password],input[type=file],input[type=hidden]')) continue;
    const role=el.getAttribute("role") || (el.tagName=='INPUT'?el.type:el.tagName.toLowerCase());
    nodes.push(el);
    controls.push({role,label:label(el)});
    if(nodes.length==60)break;
  }
  const parts=[], walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT);
  let size=0, count=0;
  while(size<2400 && count++<9000 && walker.nextNode()){
    const n=walker.currentNode, el=n.parentElement;
    if(!el || el.closest('script,style,noscript,input,textarea,[contenteditable=true]'))continue;
    const part=n.textContent.trim();
    if(!part||!visible(el))continue;
    parts.push(part.slice(0,2400-size)); size+=part.length+1;
  }
  return {nodes,controls,text:parts.join(' ')};
}"""
)

SENSITIVE = """el => !el.isConnected || el.matches(
 'input[type=password],input[type=file],input[type=hidden],[autocomplete*=password],[autocomplete=one-time-code],[autocomplete^=cc-]')"""
EFFECTS = {"send_email": "发送邮件", "send_message": "发送消息", "file_change": "修改或删除文件"}
KEYS = {"Enter", "Escape", "Tab", "Space", "ArrowUp", "ArrowDown"}


def public_url(url):
    if not isinstance(url, str) or len(url) > 4096 or "\\" in url or any(ord(c) < 32 for c in url):
        raise ValueError("网址无效")
    target = urlsplit(url)
    host = (target.hostname or "").rstrip(".").lower()
    if (
        target.scheme not in ("https", "http")
        or target.username is not None
        or not host
        or target.port not in (None, 80, 443)
        or "%" in host
        or host.endswith((".localhost", ".local", ".internal", ".lan", ".home.arpa"))
    ):
        raise ValueError("只允许无凭据的公开 HTTP(S) 网页")
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        if "." not in host or host.rsplit(".", 1)[-1].isdigit():
            raise ValueError("请使用公开域名")
    else:
        if not address.is_global or address.is_multicast:
            raise ValueError("不允许本机或内网地址")
    return target


async def check_approval(name, args, hostname, label, submit, approve):
    effect = args["effect"]
    # The model declares the intended effect. Guard obvious protected UI
    # controls locally too, independently of the user's phrasing.
    if effect == "ordinary":
        labels = {label.casefold(), submit.casefold()}
        if labels & {"发送邮件", "send email"}:
            effect = "send_email"
        elif labels & {
            "发送",
            "发送消息",
            "发布",
            "发帖",
            "send",
            "post",
            "send message",
        }:
            effect = "send_message"
        elif labels & {
            "删除文件",
            "保存文件",
            "覆盖文件",
            "delete file",
            "save file",
            "overwrite",
        }:
            effect = "file_change"
    if effect != "ordinary":
        if effect not in EFFECTS:
            raise ValueError("操作类型不明确")
        detail = f"{EFFECTS[effect]} · {hostname}"
        if label and label != EFFECTS[effect]:
            detail += " · " + label[:60]
        if name == "fill":
            detail += " · " + args["text"][:120]
        if not await approve(detail):
            return {"ok": False, "denied": True, "error": "未获确认，停止本轮操作"}


class Window:
    def __init__(self, headless=False):
        self.headless = headless
        self.pw = self.browser = self.context = self.page = None
        self.tabs = {}
        self.next_tab = 0
        self.next_ref = 0
        self.refs = {}
        self.public_hosts = set()
        self.startup = None

    async def route(self, route):
        try:
            target = public_url(route.request.url)
            host = target.hostname
            if host not in self.public_hosts:
                records = await asyncio.wait_for(
                    asyncio.get_running_loop().getaddrinfo(
                        host, target.port or 443, type=socket.SOCK_STREAM
                    ),
                    3,
                )
                if not records or not all(ipaddress.ip_address(r[4][0]).is_global for r in records):
                    raise ValueError()
                self.public_hosts.add(host)
        except (ValueError, OSError, UnicodeError):
            return await route.abort()
        await route.continue_()

    def register(self, page):
        self.next_tab += 1
        number = self.next_tab
        self.tabs[number] = page
        self.page = page
        page.on("close", lambda _: self.tabs.pop(number, None))
        page.on("dialog", lambda dialog: dialog.dismiss())
        page.on("download", lambda download: download.cancel())

    async def start_browser(self):
        self.tabs.clear()
        self.refs.clear()
        self.public_hosts.clear()
        self.page = self.context = None
        if self.pw is None:
            self.pw = await async_playwright().start()
        try:
            browser = await self.pw.chromium.launch(
                channel="chrome", headless=self.headless, chromium_sandbox=True, timeout=12000
            )
        except BrowserError as exc:
            raise ValueError("无法启动独立浏览器，请检查 Mac 是否已安装 Google Chrome") from exc
        try:
            context = await browser.new_context(
                accept_downloads=False, service_workers="block", locale="zh-CN", no_viewport=True
            )
            context.set_default_timeout(4000)
            context.set_default_navigation_timeout(12000)
            await context.route("**/*", self.route)
            await context.route_web_socket("**/*", lambda ws: ws.close())
            context.on("page", self.register)
        except BaseException:
            await browser.close()
            raise
        self.browser, self.context = browser, context

    async def page_for_action(self):
        # Cancelling the first navigation must leave a reusable, fully configured
        # browser. The shared task never performs the requested navigation.
        if self.browser is None or not self.browser.is_connected():
            if self.startup is None or self.startup.done():
                self.startup = asyncio.create_task(self.start_browser())
            await asyncio.shield(self.startup)
        if not self.page or self.page.is_closed():
            self.page = next(reversed(self.tabs.values()), None)
            if not self.page:
                self.page = await self.context.new_page()
        return self.page

    async def clear_refs(self):
        old, self.refs = self.refs, {}
        await asyncio.gather(*(entry[0].dispose() for entry in old.values()), return_exceptions=True)

    async def read(self, page):
        await self.clear_refs()
        if page.url == "about:blank":
            return {"title": "空白页", "url": page.url, "controls": []}
        target = public_url(page.url)
        # Do not disclose query strings, fragments, or tokens in locations.
        result = {
            "title": (await page.title())[:160],
            "url": f"{target.scheme}://{target.netloc}{target.path[:256]}",
        }
        snapshot = await page.evaluate_handle(SNAPSHOT)
        try:
            data = await snapshot.evaluate("s=>({text:s.text,controls:s.controls})")
            nodes = await snapshot.get_property("nodes")
            try:
                handles = await nodes.get_properties()
            finally:
                await nodes.dispose()
            for index, item in enumerate(data["controls"]):
                self.next_ref += 1
                item["ref"] = ref = f"e{self.next_ref}"
                self.refs[ref] = (handles[str(index)].as_element(), page, page.url, item)
            return {**result, **data}
        finally:
            await snapshot.dispose()

    async def interact(self, page, name, args, approve):
        entry = self.refs.get(args["ref"])
        if not entry or entry[1] != page or entry[2] != page.url:
            raise ValueError("控件编号已失效，请重新读取网页")
        node, _, url, item = entry
        if await node.evaluate(SENSITIVE):
            raise ValueError("敏感或失效的控件，不能操作")
        label = item["label"]
        enter = (name == "fill" and args.get("enter") is True) or (
            name == "press" and args.get("key") == "Enter"
        )
        target = await node.evaluate(TARGET, enter)
        if target["label"] != label:
            raise ValueError("控件已变化，请重新读取网页")
        denied = await check_approval(
            name, args, public_url(url).hostname, label, target["submit"], approve
        )
        if denied:
            return denied

        async def changed():
            return (
                page != self.page
                or page.url != url
                or await node.evaluate(SENSITIVE)
                or await node.evaluate(TARGET, enter) != target
            )

        if await changed():
            raise ValueError("页面已变化，请重新读取")
        if name == "click":
            await node.click(timeout=3000)
        elif name == "fill":
            text = args["text"]
            if not isinstance(text, str) or len(text) > 3000 or not isinstance(args["enter"], bool):
                raise ValueError("填写内容无效")
            await node.fill(text)
            if args["enter"]:
                if await changed():
                    raise ValueError("填入后页面变化，未按回车。请重新读取")
                await node.press("Enter")
        else:
            if args["key"] not in KEYS:
                raise ValueError("不支持的按键")
            await node.press(args["key"])

    async def run(self, name, args, approve):
        if name not in {"open", "read", "click", "fill", "press", "scroll", "history", "tabs"}:
            raise ValueError("没有此浏览器操作")
        if name == "open" and args["url"] != "about:blank":
            public_url(args["url"])
        if name == "tabs" and args["action"] == "list":
            return {
                "tabs": [
                    dict(tab=n, title=(await p.title())[:100], current=p == self.page)
                    for n, p in self.tabs.items()
                ]
            }
        page = await self.page_for_action()
        if name == "open":
            if args["new_tab"] and page.url != "about:blank":
                page = await self.context.new_page()
            await page.bring_to_front()
            await page.goto(args["url"], wait_until="domcontentloaded")
        elif name == "read":
            await asyncio.sleep(min(max(0, int(args["wait_ms"])), 3000) / 1000)
        elif name in ("click", "fill", "press"):
            denied = await self.interact(page, name, args, approve)
            if denied:
                return denied
        elif name == "scroll":
            await page.evaluate(
                "dir=>window.scrollBy(0,dir*innerHeight*0.85)", 1 if args["direction"] == "down" else -1
            )
        elif name == "history":
            go = page.go_back if args["direction"] == "back" else page.go_forward
            if await go(wait_until="domcontentloaded") is None:
                return {"ok": False, "error": "没有对应历史页"}
        elif name == "tabs":
            target = self.tabs.get(args["tab"]) if args["tab"] else page
            if not target:
                raise ValueError("标签已失效，请重新列出标签")
            if args["action"] == "close":
                await target.close()
                if not self.tabs:
                    await self.clear_refs()
                    return {"tabs": []}
                target = page if page != target else next(reversed(self.tabs.values()))
            elif args["action"] != "switch":
                raise ValueError("标签操作无效")
            self.page = target
            await target.bring_to_front()
        if name != "read":
            await asyncio.sleep(0.32)
        if not self.page or self.page.is_closed():
            raise ValueError("标签已关闭，请检查其他标签")
        return await self.read(self.page)

    async def close(self):
        if self.startup:
            await asyncio.gather(self.startup, return_exceptions=True)
        if self.browser:
            await self.browser.close()
        if self.pw:
            await self.pw.stop()


def emit(**data):
    print(json.dumps(data, ensure_ascii=False), flush=True)


class Driver:
    def __init__(self, window):
        self.window = window
        self.job = self.confirmation = self.key = None

    async def execute(self, request):
        seq, call = self.key

        async def approve(detail):
            self.confirmation = asyncio.get_running_loop().create_future()
            emit(seq=seq, id=call, approval=detail)
            try:
                return await asyncio.wait_for(self.confirmation, 38)
            except TimeoutError:
                return False
            finally:
                self.confirmation = None

        try:
            async with asyncio.timeout(60):
                data = await self.window.run(request["name"], request["args"], approve)
            result = {"ok": True, **data}
        except (KeyError, TypeError, ValueError) as e:
            result = dict(ok=False, error=str(e)[:140])
        except (BrowserError, TimeoutError):
            result = dict(
                ok=False, error="浏览器超时、页面跳转或控件失效。重新读取当前页，先核实是否已生效。"
            )
        except Exception as e:
            result = dict(ok=False, error=type(e).__name__)
        if self.key == (seq, call):
            emit(seq=seq, id=call, op="tool_result", result=result)

    async def stop(self):
        self.key = None
        if self.job:
            self.job.cancel()
            await asyncio.gather(self.job, return_exceptions=True)
            self.job = None

    async def listen(self):
        try:
            while line := await asyncio.to_thread(sys.stdin.buffer.readline):
                msg = json.loads(line)
                key = msg["seq"], msg["id"]
                if msg.get("op") == "run":
                    await self.stop()
                    self.key = key
                    self.job = asyncio.create_task(self.execute(msg))
                elif self.key == key:
                    if msg.get("op") == "abort":
                        await self.stop()
                    elif msg.get("op") == "decision" and self.confirmation and not self.confirmation.done():
                        self.confirmation.set_result(msg.get("allow") is True)
        finally:
            await self.stop()
            await self.window.close()


class SharedWindow:
    """User-initiated Chrome extension connection. No access to the Chrome profile."""

    def __init__(self, root=SUPPORT):
        self.path = root / "voice.sock"
        self.reader = self.writer = None
        self.serial = 0

    async def exchange(self, op, **values):
        if self.writer is None:
            try:
                self.reader, self.writer = await asyncio.open_unix_connection(str(self.path), limit=512_000)
            except OSError as exc:
                raise ValueError(
                    "请点击日常 Chrome 的 AntAct 扩展图标连接，再继续。不会切换到其他浏览器。"
                ) from exc
        self.serial += 1
        token = self.serial
        try:
            self.send(dict(id=token, op=op, **values))
            async with asyncio.timeout(17):
                while raw := await self.reader.readline():
                    reply = json.loads(raw)
                    if reply.get("id") == token:
                        if "error" in reply:
                            raise ValueError(reply["error"])
                        return reply["data"]
            raise ConnectionError()
        except (asyncio.CancelledError, TimeoutError):
            try:
                self.send(dict(id=token, op="abort"))
            except OSError:
                pass
            raise
        except OSError as exc:
            await self.close()
            raise ValueError("专用窗口已断开或已被占用。请检查扩展连接。") from exc

    def send(self, msg):
        self.writer.write(json.dumps(msg, ensure_ascii=False).encode() + b"\n")

    async def run(self, name, args, approve):
        if name not in {"open", "read", "click", "fill", "press", "scroll", "history", "tabs"}:
            raise ValueError("没有此浏览器操作")
        if name == "open" and args["url"] != "about:blank":
            public_url(args["url"])
        if name in {"click", "fill", "press"}:
            if name == "press" and args.get("key") not in KEYS:
                raise ValueError("不支持的按键")
            if name == "fill" and (
                not isinstance(args.get("text"), str)
                or len(args["text"]) > 3000
                or not isinstance(args.get("enter"), bool)
            ):
                raise ValueError("填写内容无效")
            # Don't hand over text to the page until the local prompt is resolved.
            target = await self.exchange(
                "prepare", name=name, args={k: v for k, v in args.items() if k != "text"}
            )
            denied = await check_approval(
                name, args, target["hostname"], target["label"], target["submit"], approve
            )
            if denied:
                return denied
            return await self.exchange("run", name=name, args=args, ticket=target["ticket"])
        return await self.exchange("run", name=name, args=args)

    async def close(self):
        if self.writer:
            self.writer.close()
            self.reader = self.writer = None


if __name__ == "__main__":
    asyncio.run(Driver(SharedWindow() if "--shared" in sys.argv else Window()).listen())
