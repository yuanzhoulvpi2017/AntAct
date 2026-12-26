"""AgentScope tools. Only browser commands travel back to the Mac."""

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

Effect = Literal["ordinary", "send_message", "send_email", "file_change"]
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
        if self.shared_chrome:
            note += (
                "当前使用 Chrome 扩展专用窗口，沿用用户的网站登录状态。只能操作本次扩展创建的标签。"
                "仅查看用户明确要求的内容。不要输出无关的账号信息。若扩展未连接，提示点击 Chrome 的 AntAct 图标后停止重试。"
            )
        else:
            note += "浏览器使用隔离的临时 Chrome 窗口，不沿用日常浏览器的登录。"
        return prompt + "\n本轮开始时的状态：" + note

    def __init__(self, send):
        self.control = None
        self.prior_state = "idle"
        self.reading = False
        self.send = send
        self.active = None
        self.available = False
        self.shared_chrome = False
        self.serial = 0
        self.waiting = {}
        self.lock = asyncio.Lock()
        self.denied = False

    def toolkit(self):
        allow = PermissionDecision(behavior=PermissionBehavior.ALLOW, message="Scoped session tools")
        tools = [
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
            self.pause_answer,
            self.cancel_task,
            self.listen_silently,
            self.resume_reading,
        ]
        return Toolkit(
            tools=[FunctionTool(fn, is_concurrency_safe=False, permission=allow) for fn in tools]
        )

    def begin(self, seq):
        self.active = seq
        self.control = None
        self.denied = False
        Reply.set(seq)

    def end(self):
        self.active = None
        for (seq, call), future in list(self.waiting.items()):
            if not future.done():
                future.cancel()
                self.send(dict(seq=seq, abort=call))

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

    async def _command(self, name, label, **args):
        seq = Reply.get()
        async with self.lock:
            if seq is None or self.active != seq or self.control:
                return "本轮已被打断。"
            if not self.available:
                return "浏览器未连接。请使用新版 Mac 浮窗，当前无法执行。"
            if self.denied:
                return "用户拒绝了本轮操作，停止调用。"
            self.serial += 1
            call = self.serial
            future = asyncio.get_running_loop().create_future()
            self.waiting[seq, call] = future
            self.send(dict(seq=seq, tool=label, browser=dict(id=call, name=name, args=args)))
            try:
                result = await asyncio.wait_for(future, timeout=66)
                self.denied = bool(result.get("denied"))
                return json.dumps(result, ensure_ascii=False)
            except TimeoutError:
                self.send(dict(seq=seq, abort=call))
                return "浏览器无回执。请重新读取当前页确认，不可重复提交。"
            finally:
                self.waiting.pop((seq, call), None)

    async def browser_open(self, url: str = "about:blank", new_tab: bool = False):
        """在 Mac 的 Chrome 专用窗口打开公开网页，返回当前快照。仅打开浏览器可传 about:blank。
        Args:
            url: 完整 HTTP(S) 网址，包含协议。不要臆造查询结果链接。
            new_tab: 是否新建标签。
        """
        return await self._command("open", "打开网页", url=url, new_tab=new_tab)

    async def browser_read(self, wait_ms: int = 0):
        """读取当前标签的网页文字及可操作控件，返回最新 ref。后续操作只能使用最新快照中的 ref。
        Args:
            wait_ms: 等待动态内容的毫秒数，0 到 3000。
        """
        return await self._command("read", "读取网页", wait_ms=wait_ms)

    async def browser_click(self, ref: str, effect: Effect):
        """点击最新快照中的可见控件，自动切换新弹出的标签。
        Args:
            ref: 目标控件编号。
            effect: 普通操作 ordinary，发送社交消息 send_message，发邮件 send_email，修改删除文件 file_change。
        """
        return await self._command("click", "点击控件", ref=ref, effect=effect)

    async def browser_fill(self, ref: str, text: str, effect: Effect, enter: bool = False):
        """在可见的普通输入框一次性填写文字，可同时按回车。禁止输入密码、密钥、验证码。
        Args:
            ref: 输入框编号。
            text: 要输入的完整文字。
            effect: 结合回车效果，选择 ordinary、send_message、send_email 或 file_change。
            enter: 是否在同一输入框按回车。搜索一般设为 true。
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
