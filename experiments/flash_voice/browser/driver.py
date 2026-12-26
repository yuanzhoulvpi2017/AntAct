"""Private Playwright window on the Mac. The only input is a small JSONL protocol."""

import asyncio
import base64
from io import BytesIO
import ipaddress
import json
import secrets
from pathlib import Path
import socket
import sys
from urllib.parse import urlsplit

from PIL import Image
from playwright.async_api import async_playwright, Error as BrowserError
from playwright.async_api import TimeoutError as BrowserTimeout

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

# One closure per latest document snapshot. Playwright retains a JSHandle;
# the extension keeps its closure in the isolated world. Neither exposes
# coordinates, arbitrary JavaScript or a debugger command to the main model.
VISUAL = r"""({target, sensitive}) => {
  const url = location.href;
  let frame, bounds, original, hit, prepared, expires;
  const stale = {error:"页面或点击位置已变化，请重新读取，未补点。"};
  const blocked = {error:"此区域含敏感控件、嵌入内容或不可操作，已停止补点。"};
  const visible = node => {
    const r = node.getBoundingClientRect();
    return r.width && r.height && r.bottom>0 && r.right>0 && r.left<innerWidth && r.top<innerHeight &&
      node.checkVisibility({visibilityProperty:true, opacityProperty:true});
  };
  const size = () => [innerWidth,innerHeight,scrollX,scrollY,devicePixelRatio].join(",");
  return (op, args, entry) => {
    if (location.href !== url || document.hidden || visualViewport.scale !== 1) return stale;
    if (op === "start") {
      frame = null;
      original = null;
      if (args.ref) {
        if (!entry || entry.url !== url || sensitive(entry.node) || !visible(entry.node) ||
            target(entry.node,false).label !== entry.label) return stale;
        original = entry;
      }
      frame = crypto.getRandomValues(new Uint32Array(1))[0] + 1;
      expires = performance.now() + 90000;
      bounds = size();
    } else if (!frame || frame !== args.frame || bounds !== size() || performance.now() > expires) return stale;
    if ([...document.querySelectorAll("input,textarea,[autocomplete]")].some(n => sensitive(n) && visible(n)))
      return blocked;
    if (op === "start" || op === "verify") {
      const state = {frame,width:innerWidth,height:innerHeight};
      if (original) {
        const r = original.node.getBoundingClientRect();
        state.box = [r.left,r.top,r.right,r.bottom].map(Math.round);
      }
      return state;
    }
    const {x,y} = args;
    if (!Number.isInteger(x) || !Number.isInteger(y) || x<0 || y<0 ||
        x>=document.documentElement.clientWidth || y>=document.documentElement.clientHeight) return stale;
    const node = document.elementFromPoint(x,y);
    if (!node || node === document.body || node === document.documentElement || !visible(node) ||
        node.closest("iframe,frame,object,embed,:disabled,[aria-disabled=true],[inert],[download]")) return blocked;
    if (original && (!original.node.contains(node) || sensitive(original.node) ||
                     target(original.node,false).label !== original.label)) return stale;
    const el = node.closest("button,a[href],label,input,textarea,select,[role=button],[role=link]") || node;
    const link = node.closest("a[href]");
    if (sensitive(el) || (el.control && sensitive(el.control)) ||
        (link && (!["http:","https:"].includes(link.protocol) || (link.target && link.target !== "_self"))))
      return blocked;
    const current = target(el,false);
    if (original) current.submit = original.label;
    const key = JSON.stringify([x,y,current]);
    if (op === "prepare") {
      hit = node;
      prepared = key;
      return {hostname:location.hostname, label:current.label, submit:current.submit};
    }
    if (op !== "commit" || node !== hit || key !== prepared) return stale;
    frame = hit = original = prepared = null;
    return {};
  };
}"""


def visual_args(args, *, scroll=False):
    if not all(type(args.get(k)) is int for k in ("x", "y", "frame")):
        raise ValueError("缺少有效的网页截图坐标")
    if scroll:
        if type(args.get("lines")) is not int or not 1 <= abs(args["lines"]) <= 8:
            raise ValueError("滚动行数无效")
    elif not isinstance(args.get("label"), str) or not 0 < len(args["label"]) <= 96:
        raise ValueError("缺少补点目标")


def viewport_image(data, crop):
    """Keep the original full frame in the driver for hit verification."""
    if crop is None:
        return data
    x, y, factor = crop
    w, h = data["width"], data["height"]
    if (not all(type(v) is int for v in crop) or not 2 <= factor <= 32
            or not 0 <= x < w or not 0 <= y < h):
        raise ValueError("网页放大范围无效")
    cw, ch = max(1, w // factor), max(1, h // factor)
    left, top = min(w - cw, max(0, x - cw // 2)), min(h - ch, max(0, y - ch // 2))
    region = [left, top, left + cw, top + ch]
    with Image.open(BytesIO(base64.b64decode(data["jpeg"]))) as source:
        if source.size != (w, h):
            raise ValueError("网页截图尺寸变化，请重新读取")
        image = source.crop(region).resize((w, h), Image.Resampling.LANCZOS)
        buffer = BytesIO()
        image.save(buffer, "JPEG", quality=82)
    if buffer.tell() > 1_400_000:
        raise ValueError("放大图过大，请缩小窗口")
    return {**data, "jpeg": base64.b64encode(buffer.getvalue()).decode(), "region": region,
            "zoom": factor, "focusPixel": [(x-left)*w//cw, (y-top)*h//ch],
            "viewport": [round(n*1000/span) for n, span in zip(region, (w, h, w, h))]}


def same_region(before, after, x, y):
    """Let unrelated clocks and animations change, but require a stable hit area."""
    with Image.open(BytesIO(before)) as first, Image.open(BytesIO(after)) as second:
        if first.size != second.size:
            return False
        box = (x - 48, y - 32, x + 48, y + 32)
        return first.crop(box).tobytes() == second.crop(box).tobytes()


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
        if name == "visual_click":
            labels.add(args["label"].casefold())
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
        self.visual = self.capture = None
        self.visual_page = None
        self.identity = secrets.token_hex(8)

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
        handles = [entry[0] for entry in old.values()]
        if self.visual:
            handles.append(self.visual)
        self.visual = self.capture = None
        await asyncio.gather(*(node.dispose() for node in handles), return_exceptions=True)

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
            self.visual_page = page
            self.visual = await snapshot.evaluate_handle(
                f"() => ({VISUAL})({{target:{TARGET},sensitive:{SENSITIVE}}})"
            )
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
        if name == "click" and args.get("try_visual") is True:
            # A failed trial has not sent a click. Never repeat an actual
            # mouse event after a navigation timeout or ambiguous response.
            try:
                await node.click(trial=True, timeout=1800)
            except BrowserTimeout:
                if (page == self.page and page.url == url and not await node.evaluate(SENSITIVE)
                        and await node.is_visible() and await node.is_enabled()
                        and await node.evaluate(TARGET, enter) == target):
                    return dict(ok=False, unclicked=True, label=label, error="控件无法直接点击，尚未点击。")
                raise ValueError("控件不可用或已变化，请重新读取") from None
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

    async def visual_check(self, page, op, args):
        if page != self.page or page != self.visual_page or not self.visual:
            raise ValueError("请先读取当前网页")
        public_url(page.url)
        entry = self.refs.get(args.get("ref"))
        ref = dict(node=entry[0], url=entry[2], label=entry[3]["label"]) if entry else None
        data = await self.visual.evaluate("(fn,a) => fn(...a)", [op, args, ref])
        if "error" in data:
            raise ValueError(data["error"])
        return data

    @staticmethod
    async def screenshot(page):
        return await page.screenshot(type="jpeg", quality=68, scale="css", timeout=3000)

    def expire_capture(self, frame):
        if self.capture and self.capture[0] == frame:
            self.capture = None

    async def visual_input(self, page, args, approve, *, scroll):
        capture, self.capture = self.capture, None
        visual_args(args, scroll=scroll)
        if not capture or capture[0] != args["frame"]:
            raise ValueError("截图已失效，请重新读取")
        target = await self.visual_check(page, "prepare", args)
        if not scroll:
            denied = await check_approval("visual_click", args, target["hostname"],
                                          target["label"] or args["label"], target["submit"], approve)
            if denied:
                return denied
        await self.visual_check(page, "verify", args)
        if not same_region(capture[1], await self.screenshot(page), args["x"], args["y"]):
            raise ValueError("画面已变化，未补点，请重新读取")
        await self.visual_check(page, "commit", args)
        if scroll:
            await page.mouse.move(args["x"], args["y"])
            await page.mouse.wheel(0, args["lines"] * 40)
        else:
            await page.mouse.click(args["x"], args["y"])

    async def run(self, name, args, approve):
        if name not in {"open", "read", "click", "fill", "press", "scroll", "history", "tabs",
                        "visual_view", "visual_click", "visual_scroll"}:
            raise ValueError("没有此浏览器操作")
        if name not in ("visual_click", "visual_scroll"):
            self.capture = None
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
        if name == "visual_view":
            scope = self.identity + "-" + str(next((n for n, p in self.tabs.items() if p == page), None))
            if args.get("scope", scope) != scope:
                raise ValueError("专用标签已切换，停止操作。")
            state = await self.visual_check(page, "start", args)
            jpeg = await self.screenshot(page)
            await self.visual_check(page, "verify", state)
            if len(jpeg) > 1_400_000:
                raise ValueError("网页截图过大，请缩小窗口")
            self.capture = (state["frame"], jpeg)
            asyncio.get_running_loop().call_later(90, self.expire_capture, state["frame"])
            return viewport_image({**state, "jpeg": base64.b64encode(jpeg).decode(),
                                   "scope": scope, "canScroll": True}, args.get("crop"))
        if name in ("visual_click", "visual_scroll"):
            denied = await self.visual_input(page, args, approve, scroll=name == "visual_scroll")
            if denied:
                return denied
        elif name == "open":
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
        prompted = False

        async def approve(detail):
            nonlocal prompted
            prompted = True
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
            if prompted and request["name"] == "visual_click" and result["ok"]:
                result["confirmed"] = True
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
        self.identity = secrets.token_hex(8)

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
        if name == "visual_view":
            try:
                # Extension 1.1 also supports tab listing, screenshot and click.
                # Keep the binding internal to this bridge, across all frames.
                tabs = await self.exchange("run", name="tabs", args={"action": "list"})
                tab = next((t["tab"] for t in tabs["tabs"] if t["current"]), None)
                scope = self.identity + "-" + str(tab)
                if not tab or args.get("scope", scope) != scope:
                    raise ValueError("专用标签已切换，停止操作。")
                options = dict(ref=args.get("ref", ""), tab=tab, initial="scope" not in args)
                data = await self.exchange("run", name=name, args=options)
                # 1.1 cannot settle the first rendered frame in the worker.
                # Discard transient glyph rendering locally before inference.
                if options["initial"] and "canScroll" not in data:
                    for _ in range(2):
                        await asyncio.sleep(0.12)
                        newer = await self.exchange("run", name=name, args=options)
                        stable = data["jpeg"] == newer["jpeg"]
                        data = newer
                        if stable:
                            break
                return viewport_image({**data, "scope": scope}, args.get("crop"))
            except ValueError as exc:
                if str(exc) == "未知请求。":
                    raise ValueError("请在浏览器设置中更新扩展，在 Chrome 重新加载并连接。") from None
                raise
        if name == "visual_scroll":
            visual_args(args, scroll=True)
            return await self.exchange("run", name=name, args=args)
        if name == "visual_click":
            visual_args(args)
        if name not in {"open", "read", "click", "fill", "press", "scroll", "history", "tabs", "visual_click"}:
            raise ValueError("没有此浏览器操作")
        if name == "open" and args["url"] != "about:blank":
            public_url(args["url"])
        if name in {"click", "fill", "press", "visual_click"}:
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
            if target.get("unclicked"):
                return target
            denied = await check_approval(
                name, args, target["hostname"], target["label"] or args.get("label", ""), target["submit"], approve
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
