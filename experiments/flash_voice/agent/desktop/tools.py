"""Window-scoped tools. Each tool describes its own arguments, independent of the task."""

import json
from typing import Literal

from agentscope.permission import PermissionBehavior, PermissionDecision
from agentscope.tool import FunctionTool, Toolkit

from .paths import PathError, compile_strokes
from .trace import DesktopTrace

Effect = Literal["ordinary", "send_message", "send_email", "file_change"]


class DesktopTools:
    def __init__(self, step, view, *, browser=None):
        self.dispatch = step
        self.browser = browser
        self.view = view
        self.plan = None
        self.serial = 0
        self.checklist = ()
        self.observation = None
        self.trace = DesktopTrace(view)
        self.invalid_paths = 0

    async def _step(self, name, label, **args):
        if args.get("frame", self.view.number) != self.view.number:
            self.trace.stage = "stale-frame"
            return f"截图已失效，请按最新 frame={self.view.number} 重新定位。"
        geometry = self.view.geometry
        try:
            if "x" in args:
                if self.browser:
                    args["pixels"] = (args["x"], args["y"])
                args["x"], args["y"] = geometry.point(args["x"], args["y"])
            if name == "draw":
                args["left"], args["top"] = geometry.point(args["left"], args["top"])
                args["right"], args["bottom"] = geometry.point(args["right"], args["bottom"])
        except ValueError as error:
            self.trace.stage = "invalid-coordinates"
            return str(error)
        self.trace.stage = "dispatch-check"
        return await self.dispatch(name, label, **args)

    def toolkit(self):
        allow = PermissionDecision(behavior=PermissionBehavior.ALLOW, message="Window-scoped actions")
        actions = [
            self.desktop_read,
            self.focus_region,
            self.zoom_region,
            self.mouse_click,
            self.mouse_scroll,
            self.type_text,
            self.press_return,
            self.draw_strokes,
            self.plan_steps,
            self.locate_target,
            self.plan_motion,
            self.follow_motion,
            self.drag_window,
        ]
        if self.browser:
            actions = [fn for fn in actions if fn.__name__ in self.browser.tools]
        return Toolkit(
            tools=[
                FunctionTool(self.trace.instrument(fn), is_concurrency_safe=False, permission=allow)
                for fn in actions
            ]
        )

    async def plan_steps(self, steps: list[str]):
        """为连续操作记录中间目标，返回编号清单供逐步核对。无输入动作，不生成坐标、不自动执行。
        Args:
            steps: 按顺序列出 2 至 16 个短目标，最后一项是用户要求的可见结果。每次委派只记录一次。
        """
        if self.checklist:
            return "已有计划，先核对界面选择下一步。"
        if not 2 <= len(steps) <= 16 or not all(0 < len(step.strip()) <= 80 for step in steps):
            return "请给出 2 至 16 项可见的中间目标，每项 1 至 80 字。"
        self.checklist = tuple(f"{i}. {step.strip()}" for i, step in enumerate(steps, 1))
        return "计划已记录，尚未操作。每次只做一个尚未满足的步骤。" + " / ".join(self.checklist)

    async def locate_target(self, frame: int, left: int, top: int, right: int, bottom: int):
        """仅计算最新截图中目标可见部分的中心和放大建议，不点击。
        Args:
            frame: 最新截图编号。
            left: 左边界像素。
            top: 上边界像素。
            right: 右边界像素。
            bottom: 下边界像素。
        """
        if frame != self.view.number:
            return "截图已失效，请重新定位。"
        try:
            return json.dumps(dict(frame=frame, **self.view.geometry.center(left, top, right, bottom)))
        except ValueError as error:
            return str(error)

    async def plan_motion(
        self, frame: int, x: int, y: int, end_x: int, end_y: int, avoid: list[list[int]] | None = None
    ):
        """规划图内起点至终点的鼠标移动路线，自动绕开浮窗。仅返回预览和计划编号。
        Args:
            frame: 最新截图编号。
            x: 起点横坐标像素。
            y: 起点纵坐标像素。
            end_x: 终点横坐标像素。
            end_y: 终点纵坐标像素。
            avoid: 可选的额外避让矩形列表，每项为左、上、右、下四个像素边界。
        """
        self.plan = None
        if frame != self.view.number:
            return "截图已失效，请重新定位。"
        try:
            path, length = self.view.geometry.route((x, y), (end_x, end_y), avoid or [])
        except ValueError as error:
            return str(error)
        self.serial += 1
        self.plan = (frame, self.serial, path)
        return json.dumps(dict(frame=frame, plan=self.serial, pixels=path, length_pixels=length))

    async def follow_motion(self, frame: int, plan: int):
        """移动鼠标到已规划路线的起点，沿路线悬停到终点。不按下、不点击，返回新图。
        Args:
            frame: 规划时使用的最新截图编号。
            plan: plan_motion 返回的计划编号，仅一次有效。
        """
        if not self.plan or (frame, plan) != self.plan[:2] or frame != self.view.number:
            return "路线已失效，请在最新图上重新规划。"
        path = self.plan[2]
        self.plan = None
        return await self._step(
            "move", "沿路线移动", frame=frame, route=[self.view.geometry.point(*point) for point in path]
        )

    async def drag_window(self, frame: int, x: int, y: int, dx: int, dy: int):
        """在主窗口顶部标题栏的空白间隙按住并拖动整个窗口，避开按钮和图标。优先核对本图提供的标题栏候选空隙坐标，在局部图可直接拖动。
        Args:
            frame: 最新全图或标题栏局部图编号。
            x: 起点横坐标，截图像素。
            y: 起点纵坐标，截图像素。
            dx: 移动的屏幕点数，向右为正，向左为负。
            dy: 移动的屏幕点数，向下为正，向上为负。
        """
        if self.view.popup:
            return "请先返回主窗口全图。"
        return await self._step("drag_window", "拖动窗口", frame=frame, x=x, y=y, dx=dx, dy=dy)

    async def desktop_read(self, observation: str, return_to_window: bool = False):
        """仅用于退出局部放大、返回主窗口或等待正在加载的界面。
        Args:
            observation: 只写与目标有关的可见事实，哪些控件已选中、当前模式和已满足的条件。看不清就说明未知。不要记录私人内容。
            return_to_window: 在浮动面板里返回主窗口时传 true，只会收起已核实可关闭的菜单。
        """
        prior = self.view.number
        local = self.view.zoomed or self.view.popup
        if return_to_window:
            result = await self._step("read", "返回主窗口", returnToWindow=True)
        else:
            result = await self._step("read", "重新截图")
        if local and self.view.number != prior:
            self.observation = (prior, observation.strip()[:160])
        return result

    async def focus_region(self, frame: int, bounds: list[int]):
        """只看主窗口中的一个工作区域，操作和放大后仍保留该区域。用于包含多个面板、侧栏或干扰项的窗口。不会点击。
        Args:
            frame: 最新主窗口截图编号。
            bounds: 从主窗口全图选取的 [左,上,右,下] 四个像素边界。传空列表恢复全图。
        """
        if self.view.popup or (bounds and (self.view.zoomed or self.view.focused)):
            return "请先返回主窗口全图。"
        if not bounds and not self.view.focused:
            return "当前未固定区域。"
        edges = []
        if bounds:
            if len(bounds) != 4:
                return "请给出四个像素边界。"
            left, top, right, bottom = bounds
            g = self.view.geometry
            if not (
                0 <= left < right <= g.width
                and 0 <= top < bottom <= g.height
                and min(right - left, bottom - top) >= 48
            ):
                return "区域需位于当前图内，宽高均不少于 48 像素。"
            edges = [round(1000 * n / span) for n, span in zip(bounds, (g.width, g.height) * 2)]
        return await self._step("focus", "固定工作区域" if edges else "恢复全图", frame=frame, edges=edges)

    async def zoom_region(self, frame: int, x: int, y: int, factor: int = 2):
        """从原图裁切并放大，返回新 frame 和参考点在局部图的实际像素。直接在局部图操作。累计最多 32 倍。
        Args:
            frame: 当前全图或局部图的最新编号。
            x: 想看清的区域中心，从当前图片左边向右的像素数。
            y: 想看清的区域中心，从当前图片上边向下的像素数。
            factor: 相对当前图片再放大 2 到 8 倍的整数。
        """
        return await self._step("zoom", "局部放大", frame=frame, x=x, y=y, factor=factor)

    async def mouse_click(self, target: str, expected: str, frame: int, x: int, y: int, effect: Effect):
        """单击最新图中的目标中心。遇到工具栏图标、密集按钮或疑似误点，先用 zoom_region 放大并在局部图核对。
        Args:
            target: 本次唯一要点击的控件标识或可见特征，不能写整项任务。
            expected: 这一次点击后应看到的具体中间状态，若已达到请直接选下一步。
            frame: 最新截图编号。
            x: 从图左边向右的像素数。
            y: 从图上边向下的像素数。
            effect: 普通 ordinary，发消息 send_message，发邮件 send_email，修改或删除文件 file_change。
        """
        if not target.strip() or not expected.strip():
            return "请指定本次目标和单次点击后预期可见的变化。"
        return await self._step(
            "click",
            "移动并点击",
            frame=frame,
            x=x,
            y=y,
            effect=effect,
            prediction=(target[:80], expected[:120]),
        )

    async def mouse_scroll(self, frame: int, x: int, y: int, lines: int):
        """鼠标移到可滚动的列表内，滚动一次并重新截图。内容到头时不要反复滚动。
        Args:
            frame: 最新截图编号。
            x: 列表内的位置，从图左边向右的像素数。
            y: 列表内的位置，从图上边向下的像素数。
            lines: 向下滚动 1 到 8 行，向上为 -1 到 -8。只用于可滚动区域。
        """
        return await self._step("scroll", "滚动列表", frame=frame, x=x, y=y, lines=lines)

    async def draw_strokes(
        self,
        frame: int,
        left: int,
        top: int,
        right: int,
        bottom: int,
        strokes: list[str],
        effect: Literal["ordinary", "file_change"],
    ):
        """自由画笔已启用且区域空白时直接调用，按路径连续拖动鼠标，每条路径独立抬笔。按短边居中取正方形，内部坐标 0 到 100。
        Args:
            frame: 最新截图编号。
            left: 绘图区左边界，当前截图像素。
            top: 绘图区上边界，当前截图像素。
            right: 绘图区右边界，当前截图像素。
            bottom: 绘图区下边界，当前截图像素。
            strokes: 1 到 24 条路径。复杂轨迹分小批提交，首批先用少量路径核对落点。M x y 起点，L x y 直线，Q cx cy x y 二次曲线，C ax ay bx by x y 三次曲线，Z 闭合，独立椭圆 O x y rx ry。
            effect: 按本次委派的实际操作标记。已确认本次新建的空白画布用 ordinary，修改原有文档或文件用 file_change。不确定时先核实。
        """
        self.trace.stage = "invalid-arguments"
        if effect not in ("ordinary", "file_change"):
            return "绘画只支持 ordinary 或 file_change。"
        if not (0 <= left < right and 0 <= top < bottom):
            return "绘图区边界不正确，未落笔。请在最新截图内选取完整区域。"
        try:
            paths = compile_strokes(strokes)
        except PathError as exc:
            self.trace.stage = "invalid-path-" + exc.code
            self.invalid_paths += 1
            advice = (
                "先只提交一条有效的简单路径，再按新图分批补充剩余部分。"
                if self.invalid_paths >= 2
                else "请按编号修正，不要重复无效参数。"
            )
            return f"本批全部未落笔。{exc}。{advice}"
        self.invalid_paths = 0
        return await self._step(
            "draw",
            f"绘制 {len(paths)} 笔",
            frame=frame,
            left=left,
            top=top,
            right=right,
            bottom=bottom,
            paths=paths,
            effect=effect,
        )

    async def type_text(self, frame: int, text: str, effect: Effect, replace: bool = False):
        """向聚焦的普通输入框输入单行文字，不会自动回车。
        Args:
            frame: 能看见目标输入框已聚焦的最新截图编号。
            text: 输入原文，最多 512 个 UTF-16 单元。
            effect: 普通 ordinary，发消息 send_message，发邮件 send_email，修改文件 file_change。
            replace: true 替换整个字段，false 仅在光标处输入。
        """
        return await self._step("type", "输入文字", frame=frame, text=text, effect=effect, replace=replace)

    async def press_return(self, frame: int, effect: Effect):
        """在刚填写并核实的单行输入框内按一次回车。
        Args:
            frame: 已核实输入文字的最新截图编号。
            effect: 普通 ordinary，发消息 send_message，发邮件 send_email，修改文件 file_change。
        """
        return await self._step("return", "按回车", frame=frame, effect=effect)
