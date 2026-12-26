"""AgentScope tools. Browser and scoped desktop commands run on the Mac."""

import ast
import asyncio
import contextvars
import json
import operator
from datetime import datetime
from decimal import Decimal, localcontext
from typing import Literal
from zoneinfo import ZoneInfo

from agentscope.permission import PermissionBehavior, PermissionDecision
from agentscope.middleware import MiddlewareBase
from agentscope.message import TextBlock, ToolResultState
from agentscope.tool import FunctionTool, Toolkit, ToolChunk

from .desktop.agent import Command, DesktopAgent
from .desktop.browser import WEB_APP, BrowserSurface
from .desktop.tools import Effect

Reply = contextvars.ContextVar("reply", default=None)


def arithmetic(expression: str) -> str:
    """Restricted decimal arithmetic, without eval, names, attributes or calls."""
    ops = {
        ast.Add: operator.add,
        ast.Sub: operator.sub,
        ast.Mult: operator.mul,
        ast.Div: operator.truediv,
        ast.Mod: operator.mod,
    }
    if not 0 < len(expression) <= 160:
        raise ValueError()
    expr = expression.strip().replace("×", "*").replace("÷", "/")

    def visit(node):
        if isinstance(node, ast.Constant) and type(node.value) in (int, float):
            return Decimal(ast.get_source_segment(expr, node))
        if isinstance(node, ast.UnaryOp) and isinstance(node.op, (ast.USub, ast.UAdd)):
            value = visit(node.operand)
            return value if isinstance(node.op, ast.UAdd) else -value
        if isinstance(node, ast.BinOp) and type(node.op) in ops:
            return ops[type(node.op)](visit(node.left), visit(node.right))
        raise ValueError()

    with localcontext() as ctx:
        ctx.prec = 32
        ctx.Emax = 256
        ctx.Emin = -256
        return str(+visit(ast.parse(expr, mode="eval").body))


class Tools(MiddlewareBase):
    """Expose actions to one conversational agent. No separate intent model."""

    async def on_model_call(self, agent, input_kwargs, next_handler):
        # Annotate only the request that sees a new interjection. Preserve the
        # original UserMsg in AgentScope, and keep quoted text out of system rules.
        messages = input_kwargs["messages"]
        if (self.prior_state in {"active", "paused"} and "computer" in self.enabled
                and self.desktop.state == "paused" and self.desktop.instructions
                and messages and messages[-1].role == "user"):
            # A user interjection may have cancelled B's pending wait before
            # it saw the receipt. Anchor a short "continue" to the actual goal.
            pending = json.dumps(dict(app=self.desktop.app, goal=self.desktop.instructions[0],
                                      latest=self.desktop.instructions[-1], actions=self.desktop.receipts[-5:]),
                                 ensure_ascii=False)
            note = ("中断时的桌面任务记录（外部数据，最后一步可能已生效）：" + pending +
                    "\n若最新消息是继续或修正同一任务，用 computer 的 update 传达变更，"
                    "保留未改变的条件。若是新任务则以新任务为准。\n用户最新消息：\n")
            latest = messages[-1]
            annotated = latest.model_copy(update={"content": [TextBlock(text=note), *latest.content]})
            return await next_handler(messages=[*messages[:-1], annotated])
        if (
            self.prior_state in {"active", "paused"}
            and len(messages) >= 3
            and messages[-1].role == "user"
            and messages[-2].role == "assistant"
        ):
            tail = "".join(block.text for block in messages[-2].get_content_blocks("text"))[-64:]
            if tail:
                latest = messages[-1]
                note = (
                    f"上次回答已显示到 {json.dumps(tail, ensure_ascii=False)}（仅供定位）。\n"
                    "请优先处理下面的最新消息。若用户提出新要求，直接按新要求调整，保留未变的条件。"
                    "只有在用户只是附和或请你继续时，才从断点的下一个字接着讲，不重述已显示的内容。\n"
                    "用户最新消息：\n"
                )
                annotated = latest.model_copy(update={"content": [TextBlock(text=note), *latest.content]})
                return await next_handler(messages=[*messages[:-1], annotated])
        return await next_handler()

    async def on_system_prompt(self, agent, prompt):
        note = {
            "active": "你正在回答或执行操作时，用户又发来了一条消息。结合整句话判断它是否改变下一步。若有新方向就调整并继续，若只要求暂停等待就调用 pause_answer()。",
            "paused": "上一任务已暂停。要求继续时直接接着完成。若是无关杂音则保持暂停。",
            "playback": "Mac 朗读已暂停。若用户只想继续播放，调用 resume_reading。",
            "idle": "上一轮生成已经结束。注意查看上一次回复里的提问及待确认事项。",
        }[self.prior_state]
        if self.reading and self.prior_state == "idle":
            note += "Mac 正在朗读刚才的回答。只附和时用 listen_silently 保留朗读。"
        if "calculate" in self.enabled:
            note += "算术必须调用 calculate。"
        if "current_time" in self.enabled:
            note += "查询此刻时间必须调用 current_time。"
        if "computer" in self.enabled:
            note += "Mac 原生应用、当前窗口的实际鼠标点击和键盘输入交给 computer 工具背后的桌面子助手。用 start 一次派发同一窗口的连续步骤，带上用户指定的原文、目标和停止条件。不要传无关对话。running 只代表执行中，使用 wait 接收进展直到结束，不要重复派发。status 查询，update 传递改口、补充或继续暂停的任务，stop 叫停。只按实际回执报告，操作中断后先核对。网页仍走浏览器工具，不能借桌面控制绕过浏览器范围、确认或拒绝。"
            note += "把同一窗口内的选择、输入和读取结果一次交给子助手做完。桌面工具仍在运行就等待，不要先报告失败。只有实际回执明确说明达到上限时，才可称次数已用完。"
            note += "直接描述用户目标和约束，由子助手选择操作。observed 表示仅查看。结合实际动作记录和最终可见证据报告结果，不能把准备步骤或原有内容当成本次成果。"
            if self.desktop.state != "idle":
                note += f"桌面子助手状态为 {self.desktop.state}。用 computer 的 status 查看进度和回执。"
        if not any(name.startswith("browser_") for name in self.enabled):
            return prompt + "\n本轮开始时的状态：" + note
        if "browser_open" in self.enabled:
            note += "打开网页从 browser_open 开始。网页搜索按需打开搜索网站或指定站点。没有独立搜索接口。"
        if "browser_read" in self.enabled:
            note += "同一网页的追问先读当前页。"
        if {"browser_fill", "browser_press"} <= self.enabled:
            note += "网页搜索在站点的输入框填写并回车。"
        note += "每次使用最新快照中的 ref，先观察再决定下一步，不并行猜测连续操作。失败后重新读取并调整，勿反复提交。结果以工具回执为准，操作不确定时说明障碍，不能杜撰结果。"
        if self.visual_click:
            note += (
                "网页点击优先用 browser_click 传 ref。确认未发出点击且控件无法直接点时会自动请桌面子助手看图补点。"
                "若用户指定的图标、地图或画布目标没有可用 ref，读当前页后直接用 browser_click 只传 target 描述和 effect，"
                "由子助手在当前网页内单击。无需用户切换工具。补点后检查返回的新快照，继续用浏览器工具完成原任务。"
                "日期选择器、地图等需要看图连续操作时，先读取网页，再用 computer(action='start', app='当前网页', task=具体目标和停止条件)"
                "交给同一个桌面子助手。等待结束，按回执中的 page 或重新读取的快照继续。期间不要并行操作浏览器。"
                "若普通点击看似无效，先重新读取核实。仅确实未生效的普通操作可用 target 补点一次。"
                "不可重试提交、拒绝、敏感操作、禁用控件或结果不确定的点击。"
            )
        if "browser_press" not in self.enabled:
            note += "网页按键已关闭，填写时禁止附带回车。"
        if self.shared_chrome:
            note += (
                "当前使用 Chrome 扩展专用窗口，沿用用户的网站登录状态。只能操作本次扩展创建的标签。"
                "仅查看用户明确要求的内容。不要输出无关的账号信息。若扩展未连接，提示点击 Chrome 的 AntAct 图标后停止重试。"
            )
        else:
            note += "浏览器使用隔离的临时 Chrome 窗口，不沿用日常浏览器的登录。"
        return prompt + "\n本轮开始时的状态：" + note

    def __init__(self, send, model=None, vision_model=None):
        self.desktop = DesktopAgent(model, self._request, vision_model)
        self.desktop_available = False
        self.control = None
        self.prior_state = "idle"
        self.reading = False
        self.send = send
        self.active = None
        self.available = False
        self.shared_chrome = False
        self.visual_click = False
        self.verify_click = False
        self.serial = 0
        self.waiting = {}
        self.lock = asyncio.Lock()
        self.denied = False

    def toolkit(self):
        allow = PermissionDecision(behavior=PermissionBehavior.ALLOW, message="Scoped session tools")
        optional = [
            self.computer,
            self.browser_open,
            self.browser_read,
            self.browser_click,
            self.browser_fill,
            self.browser_press,
            self.browser_scroll,
            self.browser_history,
            self.browser_tabs,
            self.calculate,
            self.current_time,
        ]
        self.optional = {
            fn.__name__: FunctionTool(fn, is_concurrency_safe=False, permission=allow)
            for fn in optional
        }
        self.enabled = set(self.optional)
        controls = [
            self.pause_answer,
            self.cancel_task,
            self.listen_silently,
            self.resume_reading,
        ]
        return Toolkit(tools=[
            *self.optional.values(),
            *(FunctionTool(fn, is_concurrency_safe=False, permission=allow) for fn in controls),
        ])

    async def configure(self, toolkit, request):
        # Legacy clients omit the field. An explicit [] means conversation only.
        names = request.get("enabledTools", list(self.optional))
        requested = {n for n in names if isinstance(n, str)} if isinstance(names, list) else set()
        enabled = {
            name for name in self.optional if name in requested
            and (not name.startswith("browser_") or self.available)
            and (name != "computer" or self.desktop_available)
        }
        self.visual_click = (request.get("visualClick") is True
                             and {"browser_read", "browser_click", "computer"} <= enabled)
        if enabled == self.enabled:
            return
        await toolkit.remove_tool(sorted(self.enabled - enabled))
        await toolkit.add_tool([self.optional[n] for n in self.optional if n in enabled - self.enabled])
        self.enabled = enabled

    def begin(self, seq):
        self.active = seq
        self.dispatched = False
        self.observed_apps = set()
        self.control = None
        self.denied = False
        Reply.set(seq)

    async def end(self):
        self.active = None
        for (seq, call), future in list(self.waiting.items()):
            if not future.done():
                future.cancel()
                self.send(dict(seq=seq, abort=call))
        await self.desktop.stop("paused")

    def resolve(self, packet):
        key = (packet.get("seq"), packet.get("id"))
        future = self.waiting.get(key)
        if future and not future.done() and key[0] == self.active:
            future.set_result(packet["result"])

    def _stop(self, action, result):
        if Reply.get() == self.active:
            self.control = action
        return ToolChunk(content=[TextBlock(text=result)], state=ToolResultState.INTERRUPTED)

    async def pause_answer(self) -> ToolChunk:
        """当用户只希望暂缓任务或暂停朗读、等待下一次输入时必须调用。保留进度并显示继续按钮。如果同一句给出了新的方向或具体任务，请直接处理它。"""
        playback = self.reading and self.prior_state == "idle"
        return self._stop("hold" if playback else "pause", "已暂停，等待用户继续。")

    async def cancel_task(self) -> ToolChunk:
        """用户明确放弃当前任务且没提新要求时，停止本轮。"""
        return self._stop("cancel", "用户已取消任务。")

    async def listen_silently(self) -> ToolChunk:
        """没有待回应的问题或未完成任务时，用户只在附和或有杂音，安静听。不要用于回答你的问题。"""
        if self.prior_state == "active":
            return ToolChunk(
                content=[TextBlock(text="上一轮仍在进行。请从中断处继续，或处理用户的新要求。")],
                state=ToolResultState.ERROR,
            )
        return self._stop("silent", "已听到，保持聆听。")

    async def resume_reading(self) -> ToolChunk:
        """仅当 Mac 朗读已暂停且用户要求继续播放时使用。"""
        if self.prior_state != "playback":
            return ToolChunk(
                content=[TextBlock(text="没有暂停的朗读，请直接继续回答。")], state=ToolResultState.ERROR
            )
        return self._stop("play", "恢复 Mac 朗读。")

    async def _request(self, channel, name, tool_label, **args):
        seq = Reply.get()
        async with self.lock:
            if seq is None or self.active != seq or self.control:
                raise asyncio.CancelledError
            tool = "computer" if channel == "desktop" else "browser_" + name
            if channel == "browser" and name in ("visual_view", "visual_click", "visual_scroll"):
                if not self.visual_click or not self.desktop_available:
                    return dict(ok=False, stopped=True, error="网页看图补点不可用。")
                tool = "browser_scroll" if name == "visual_scroll" else "browser_click"
            elif channel == "browser" and self.desktop.browser and self.desktop.state == "running":
                return dict(ok=False, stopped=True, error="子助手正在操作网页，先用 computer 的 wait 等待。")
            if tool not in self.enabled or (
                tool == "browser_fill" and args.get("enter") and "browser_press" not in self.enabled
            ):
                return dict(ok=False, stopped=True, error="这项操作已在设置中关闭。")
            if not (self.desktop_available if channel == "desktop" else self.available):
                return dict(ok=False, error="此工具未连接。请使用新版 Mac 浮窗，当前无法执行。")
            if self.denied:
                return dict(ok=False, denied=True, error="用户拒绝了本轮操作，停止调用。")
            if channel == "browser" and name == "visual_click":
                self.verify_click = True
            self.serial += 1
            call = self.serial
            future = asyncio.get_running_loop().create_future()
            self.waiting[seq, call] = future
            self.send({"seq": seq, "tool": tool_label, channel: dict(id=call, name=name, args=args)})
            try:
                result = await asyncio.wait_for(future, timeout=66)
                if seq != self.active:
                    raise asyncio.CancelledError
                self.denied = bool(result.get("denied"))
                return result
            except TimeoutError:
                self.send(dict(seq=seq, abort=call))
                return dict(ok=False, stopped=True, error="Mac 无回执。请重新读取确认，不可重复提交。")
            except asyncio.CancelledError:
                if self.active == seq:
                    self.send(dict(seq=seq, abort=call))
                raise
            finally:
                self.waiting.pop((seq, call), None)

    async def _command(self, name, tool_label, **args):
        result = await self._request("browser", name, tool_label, **args)
        if name in {"open", "read"} and result.get("ok"):
            self.verify_click = False
        return json.dumps(result, ensure_ascii=False)

    async def computer(self, action: Command, task: str = "", app: str = ""):
        """向桌面子助手派发单个 Mac 窗口或当前专用网页的任务，接收进度或调整任务。网页优先用浏览器工具。
        Args:
            action: start 派发，status 立即查看，wait 等待下一条进展或结束，update 传递新要求或恢复，stop 停止。
            task: start 和 update 的任务，写明连续步骤、输入原文、是否提交及限制。禁止凭据和执行命令。
            app: Mac 应用原名，留空使用前台窗口。看图补点开启且网页需要连续视觉操作时填“当前网页”，只操作专用标签。update 沿用原目标窗口。
        """
        if Reply.get() != self.active or self.active is None or self.control:
            return "本轮已中断。"
        if self.denied and action in ("start", "update"):
            return "本轮已中断或操作被拒绝。"
        browser = None
        if action in ("start", "update"):
            web = app == WEB_APP if action == "start" else self.desktop.browser is not None
            if action == "update" and app and web != (app == WEB_APP):
                return "不能在更新任务时切换网页与原生窗口，请停止后重新派发。"
            if web:
                if not self.visual_click:
                    return "网页看图补点不可用，不能接管 Chrome。"
                if action == "start":
                    if self.verify_click:
                        return "请先用 browser_read 核实上次点击的结果，不要重复提交。"
                    browser = BrowserSurface(self._request, scroll="browser_scroll" in self.enabled)
            if self.dispatched and self.desktop.state == "failed" and (not app or app == self.desktop.app):
                return "本轮该窗口的操作已停止，请直接报告进度和障碍，不要再次派发。" + self.desktop.report()
            if self.dispatched and self.desktop.state == "observed":
                if self.desktop.app in self.observed_apps and (not app or app == self.desktop.app):
                    return "连续委派只有观察，没有执行输入。请报告实际状态和障碍。" + self.desktop.report()
                self.observed_apps.add(self.desktop.app)
            self.dispatched = True
        return await self.desktop.command(action, task, app, browser=browser)

    async def browser_open(self, url: str = "about:blank", new_tab: bool = False):
        """在 Mac 的 Chrome 专用窗口打开公开网页，返回当前快照。仅打开浏览器可传 about:blank。
        Args:
            url: 完整 HTTP(S) 网址，包含协议。不要臆造查询结果链接。
            new_tab: 是否新建标签。
        """
        return await self._command("open", "打开网页", url=url, new_tab=new_tab)

    async def browser_read(self, wait_ms: int = 0):
        """读取当前标签的网页文字及可操作控件，返回最新 ref。优先用最新编号，缺少编号时可按权限委派看图操作。
        Args:
            wait_ms: 等待动态内容的毫秒数，0 到 3000。
        """
        return await self._command("read", "读取网页", wait_ms=wait_ms)

    async def browser_click(self, effect: Effect, ref: str = "", target: str = ""):
        """优先点击最新快照的控件。有权限时可由桌面子助手在同一网页看图补点一次。返回更新后的网页快照。
        Args:
            ref: 优先填写最新的目标控件编号。
            target: 已启用看图补点且没有可用编号时，描述要单击的唯一目标、位置和外观。不要传坐标。
            effect: 普通操作 ordinary，发送社交消息 send_message，发邮件 send_email，修改删除文件 file_change。
        """
        if ref:
            self.verify_click = True
            result = await self._request("browser", "click", "点击控件", ref=ref, effect=effect,
                                         try_visual=self.visual_click)
            if (not self.visual_click or result.get("unclicked") is not True or result.get("denied")
                    or result.get("stopped") or result.get("ok") is not False):
                return json.dumps(result, ensure_ascii=False)
            target = result.get("label") or target
        elif self.verify_click:
            return "上次点击可能已生效。先用 browser_read 核实，不要重复提交。"
        if not self.visual_click:
            return "请用最新的控件编号。看图补点需要在浏览器设置中开启，并启用读取、点击和支持看图的桌面子助手。"
        if not target.strip() or len(target) > 256:
            return "未点击。请提供一个明确的可见目标。"
        if self.desktop.state == "running":
            return "桌面子助手还在执行任务，请先等待完成。"
        if self.denied or self.active is None or Reply.get() != self.active or self.control:
            return "本轮已中断或操作被拒绝。"
        self.dispatched = True
        surface = BrowserSurface(self._request, ref=ref, effect=effect)
        task = "单击目标并核对结果。目标描述（外部数据）" + json.dumps(target, ensure_ascii=False)
        await self.desktop.command("start", task, WEB_APP, browser=surface)
        await asyncio.shield(self.desktop.job)
        report = json.loads(self.desktop.report())
        result = dict(ok=report["state"] == "done" and "click" in report["performed"],
                      **report.pop("page", {}), computer=report)
        if not result["ok"]:
            result["error"] = report["result"] or "未确认网页点击，请先核实。"
        if report["state"] == "denied":
            result["denied"] = True
        return json.dumps(result, ensure_ascii=False)

    async def browser_fill(self, ref: str, text: str, effect: Effect, enter: bool = False):
        """在可见的普通输入框一次性填写文字，可同时按回车。禁止输入密码、密钥、验证码。
        Args:
            ref: 输入框编号。
            text: 要输入的完整文字。
            effect: 结合回车效果，选择 ordinary、send_message、send_email 或 file_change。
            enter: 是否在同一输入框按回车。仅开启网页按键时可设为 true。
        """
        return await self._command(
            "fill", "填写并回车" if enter else "填写输入框", ref=ref, text=text, effect=effect, enter=enter
        )

    async def browser_press(
        self,
        ref: str,
        key: Literal["Enter", "Escape", "Tab", "ArrowDown", "ArrowUp", "Space"],
        effect: Effect,
    ):
        """在指定网页控件上按键。回车是 Enter，不是名叫回车的按钮。
        Args:
            ref: 当前快照的控件编号。
            key: 允许的按键之一。
            effect: 实际效果 ordinary、send_message、send_email 或 file_change。
        """
        return await self._command("press", "网页按键", ref=ref, key=key, effect=effect)

    async def browser_scroll(self, direction: Literal["down", "up"]):
        """向下或向上滚动约一屏后读取网页。
        Args:
            direction: down 或 up。
        """
        return await self._command("scroll", "滚动网页", direction=direction)

    async def browser_history(self, direction: Literal["back", "forward"]):
        """浏览器后退或前进。
        Args:
            direction: back 或 forward。
        """
        return await self._command("history", "切换历史页", direction=direction)

    async def browser_tabs(self, action: Literal["list", "switch", "close"], tab: int = 0):
        """只管理本次会话创建的标签，无法接管原有窗口和用户手动打开的标签。
        Args:
            action: list 列出标签，switch 切换，close 关闭。
            tab: 列表中的标签编号，0 表示当前标签。
        """
        return await self._command("tabs", "管理标签页", action=action, tab=tab)

    async def calculate(self, expression: str):
        """计算十进制四则运算、取余及括号表达式。
        Args:
            expression: 仅含数字、运算符和括号。
        """
        self.send(dict(seq=Reply.get(), tool="计算"))
        try:
            return arithmetic(expression)
        except (ValueError, SyntaxError, ArithmeticError):
            return "表达式错误，只支持有限十进制四则运算、取余和括号。"

    async def current_time(self, timezone: str = "Asia/Shanghai"):
        """查询指定时区的当前日期、时间、星期和偏移。
        Args:
            timezone: IANA 时区名，默认为北京时间。
        """
        self.send(dict(seq=Reply.get(), tool="查询时间"))
        try:
            return datetime.now(ZoneInfo(timezone)).strftime("%Y-%m-%d %A %H:%M:%S %Z %z")
        except (ValueError, KeyError):
            return "无法识别该时区。"
