"""Tab-scoped transport for the ordinary Desktop worker and its mouse tools."""

WEB_APP = "当前网页"


class BrowserSurface:
    def __init__(self, request, *, ref="", effect=None, scroll=False):
        self.request = request
        self.ref = ref
        # A browser_click fallback has one click and inherits the parent's
        # declared effect. A delegated computer task may have multiple steps.
        self.effect = effect
        self.allow_scroll = scroll and effect is None
        self.scope = None
        self.snapshot = None
        self.spent = False
        self.box = None
        self.can_scroll = False
        self.zoom = 1
        self.region = None

    @property
    def tools(self):
        names = {"desktop_read", "zoom_region", "locate_target", "plan_steps"}
        if not self.spent:
            names.add("mouse_click")
            if self.can_scroll:
                names.add("mouse_scroll")
        return names

    async def capture(self, crop=None):
        options = dict(ref=self.ref)
        if self.scope is not None:
            options["scope"] = self.scope
        if crop:
            options["crop"] = crop
        result = await self.request("browser", "visual_view", "桌面助手 · " + (
            "放大网页" if crop else "查看网页"), **options)
        if result.get("ok"):
            result["webpage"] = True
            if self.scope is not None and result.get("scope") != self.scope:
                return dict(ok=False, error="专用标签已切换，停止操作。")
            self.scope = result.get("scope")
            self.can_scroll = self.allow_scroll and result.get("canScroll") is True
            self.region = result.get("region", [0, 0, result["width"], result["height"]])
            self.zoom = result.get("zoom", 1)
            self.box = result.get("box") if not crop else None
        return result

    def point(self, view, args):
        left, top, right, bottom = self.region
        # Preserve exact image pixels for large screens. Progress checks use
        # the same normalized coordinates as native desktop tasks.
        w, h = view.geometry.width, view.geometry.height
        x, y = args.get("pixels", (args["x"] * w // 1000, args["y"] * h // 1000))
        return left + x * (right - left) // w, top + y * (bottom - top) // h

    async def step(self, view, name, args, prediction):
        if name == "read":
            return await self.capture()
        if name not in ("zoom", "click", "scroll"):
            return dict(ok=False, error="当前网页不能执行此操作。")
        x, y = self.point(view, args)
        if name == "zoom":
            factor = args["factor"]
            if not 2 <= factor <= 8 or self.zoom * factor > 32:
                return dict(ok=False, error="放大倍率超出范围。")
            return await self.capture([x, y, self.zoom * factor])
        if self.spent or (name == "scroll" and not self.can_scroll):
            return dict(ok=False, error="此次委派不允许继续输入。")
        point = dict(frame=view.number, x=x, y=y)
        if name == "click":
            label = prediction[0]
            effect = self.effect if self.effect not in (None, "ordinary") else args["effect"]
            point.update(label=label, effect=effect)
            self.spent = self.effect is not None or effect != "ordinary"
            receipt = f"已向网页发出单击「{label}」，请核对页面结果。"
        else:
            point["lines"] = args["lines"]
            receipt = "已滚动网页。"
        self.snapshot = None
        result = await self.request("browser", "visual_" + name,
                                    "桌面助手 · " + ("单击网页" if name == "click" else "滚动网页"), **point)
        if not result.get("ok"):
            return result
        if result.get("confirmed"):
            self.spent = True
        self.ref = ""
        self.snapshot = {k: result[k] for k in ("title", "url", "controls", "text") if k in result}
        # The input has already happened, even if the next view cannot be
        # obtained (e.g. navigation to a login form). Never replay it.
        updated = await self.capture()
        if not updated.get("ok"):
            return dict(ok=True, receipt=receipt, post_error=updated.get("error") or "无法核实新页面。")
        return {**updated, "receipt": receipt}
