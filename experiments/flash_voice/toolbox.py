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
from agentscope.tool import FunctionTool, Toolkit, ToolChoice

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
    """Restrict the first model call only when the intent model requests a tool."""

    async def on_model_call(self, agent, input_kwargs, next_handler):
        if self.required and not input_kwargs.get("tool_choice"):
            mode, self.required = self.required, None
            if mode == "browser":
                names = [
                    s["function"]["name"]
                    for s in input_kwargs["tools"]
                    if s["function"]["name"].startswith("browser_")
                ]
                choice = ToolChoice(mode="required", tools=names)
            else:
                choice = ToolChoice(mode=mode)
            return await next_handler(tool_choice=choice)
        return await next_handler()

    def __init__(self, send):
        self.required = None
        self.send = send
        self.active = None
        self.available = False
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
        ]
        return Toolkit(
            tools=[FunctionTool(fn, is_concurrency_safe=False, permission=allow) for fn in tools]
        )

    def begin(self, seq):
        self.active = seq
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

    async def _command(self, name, label, **args):
        seq = Reply.get()
        async with self.lock:
            if seq is None or self.active != seq:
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
        """在 Mac 的独立 Chrome 窗口打开公开网页，返回当前快照。仅打开浏览器可传 about:blank。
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
        """管理本会话创建的标签，无法操作用户日常浏览器。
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
