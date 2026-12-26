"""Limit repeated observations and input without a corresponding UI change."""


class Stalled(Exception):
    """A bounded retry failed to produce a new observation."""


class Progress:
    def __init__(self):
        self.looks = self.unchanged = self.blocked = self.stalls = 0
        self.last_zoom = self.last_click = None
        self.recent_clicks = []
        self.misses = 0
        self.rejected = None
        self.menu_returns = 0
        self.reorient = False
        self.opener = self.dismissed = None
        self.feedback = ""

    def hidden(self, view):
        hidden = set()
        if not view.zoomed and not view.dismissible and (self.unchanged >= 2 or self.looks >= 7):
            hidden.add("desktop_read")
        if self.looks >= 6 or self.unchanged >= 2:
            hidden.add("zoom_region")
        if self.reorient and not view.zoomed and not view.popup:
            hidden.update(("desktop_read", "zoom_region"))
        if view.popup or (self.looks >= 5 and not getattr(view, "focused", False)):
            hidden.add("focus_region")
        if view.dismissible:
            hidden.update(("draw_strokes", "type_text", "press_return"))
        return hidden

    @staticmethod
    def point(view, args):
        # Compare clicks in the original window even across different crops.
        x, y, r, b = view.viewport
        return (x + args["x"] * (r - x) / 1000, y + args["y"] * (b - y) / 1000)

    @staticmethod
    def near(a, b, tolerance=12):
        return max(abs(x - y) for x, y in zip(a, b)) < tolerance

    def cycling(self):
        for period in (2, 3, 4):
            if len(self.recent_clicks) < period * 2:
                continue
            prev = self.recent_clicks[-period * 2 : -period]
            last = self.recent_clicks[-period:]
            if all(self.near(a, b) and old == new for (a, old), (b, new) in zip(prev, last)):
                return True
        return False

    def before(self, view, name, args):
        hidden = self.hidden(view)
        repeated = False
        if name == "zoom" and not view.zoomed and self.last_zoom:
            x, y, factor = self.last_zoom
            repeated = args["factor"] == factor and max(abs(args["x"] - x), abs(args["y"] - y)) < 30
        if (
            repeated
            or (name == "read" and "desktop_read" in hidden)
            or (name == "focus" and "focus_region" in hidden)
            or (name == "zoom" and "zoom_region" in hidden)
        ):
            self.blocked += 1
            if self.blocked >= 2:
                raise Stalled("连续观察没有进展，已停止重复截图。")
            self.reorient = True
            self.feedback = "已有当前视图，未重复截图。请换一个位置或操作，无法继续时说明障碍。"
            return self.feedback
        if self.rejected and name == self.rejected[0] and "x" in args:
            if self.near(self.point(view, args), self.rejected[1]):
                self.blocked += 1
                if self.blocked >= 2:
                    raise Stalled("目标落点连续被拒绝，未执行输入。")
                return "该落点无法执行，未重复操作。" + self.rejected[2]
        if name == "click":
            point = self.point(view, args)
            if self.dismissed and not view.popup and self.near(point, self.dismissed, 10):
                self.blocked += 1
                if self.blocked >= 2:
                    raise Stalled("未重复打开刚收起的菜单。")
                self.feedback = "该落点会重新打开刚才的菜单，未点击。若选项已就绪，请直接进行下一项实际操作。"
                return self.feedback
            nearby = sum(self.near(point, p) for p, _ in self.recent_clicks[-6:])
            loop = self.cycling() and nearby >= 2
            same_miss = self.last_click and self.near(point, self.last_click, 4 if view.zoomed else 22)
            if loop or same_miss or (not view.zoomed and nearby >= 3):
                self.blocked += 1
                if self.blocked >= 2:
                    raise Stalled("反复尝试同一落点，已停止。")
                self.feedback = "未重复点击。请先调用 zoom_region 放大目标附近，从局部图重新定位，再操作。"
                if loop:
                    self.feedback = "动作与画面出现循环，请保留正确的中间结果，不要重新开始。" + self.feedback
                return self.feedback
        return None

    def correction_zoom(self, view, args):
        """On a refused click offer a single cached crop, never a second input."""
        if view.popup or view.zoomed or self.blocked != 1 or "zoom_region" in self.hidden(view):
            return None
        return dict(frame=view.number, x=args["x"], y=args["y"], factor=4)

    def after(self, view, name, args, result):
        self.feedback = ""
        self.reorient = False
        if result.get("executed") is False:
            self.misses += 1
            if self.misses >= 3:
                raise Stalled("多次无法确认目标，已停止，最后一步未执行。")
            self.feedback = result.get("receipt") or "动作未执行，请重新定位。"
            if name == "drag_window":
                self.rejected = name, self.point(view, args), self.feedback
            return
        if name in ("focus", "zoom"):
            if name == "focus":
                self.last_zoom = None
            elif not view.zoomed:
                self.last_zoom = args["x"], args["y"], args["factor"]
            self.looks += 1
            return
        if name != "read":
            self.misses = 0
            self.rejected = None
            self.dismissed = None
        if name == "click" and view.popup == bool(result.get("popup")):
            event = self.point(view, args), hash(result.get("jpeg"))
            self.recent_clicks = self.recent_clicks[-7:] + [event]
        elif name != "read":
            self.recent_clicks.clear()
        unchanged = result.get("unchanged", result.get("jpeg") == view.last_full)
        if name == "read" and unchanged:
            self.looks += 1
            self.unchanged += 1
            self.feedback = "画面未变化，请根据当前状态选择下一步或说明障碍。"
        elif name == "click" and unchanged:
            self.stalls += 1
            if self.stalls >= 4:
                raise Stalled("连续点击后画面没有变化，已停止。")
            self.last_click = self.point(view, args)
            self.feedback = (
                "点击后画面未变化，请用 zoom_region 放大目标附近，核实焦点和遮挡，按局部图重新选点。"
            )
        else:
            self.looks = self.unchanged = self.blocked = self.stalls = 0
            self.last_zoom = self.last_click = None
        if name == "click" and not view.popup and result.get("canDismiss"):
            self.opener = self.point(view, args)
        if view.dismissible and not result.get("canDismiss"):
            self.menu_returns += 1
            self.feedback = "已离开菜单，请按新全图重新定位。"
            if name == "read" and self.opener:
                self.dismissed = self.opener
                self.feedback += "上次点击打开了该菜单。若菜单内容不符，请放大核对相邻图标，换一个目标。"
            self.opener = None
        elif result.get("canDismiss") and (self.menu_returns >= 2 or self.unchanged >= 2):
            raise Stalled("菜单反复出现或无法收起，已停止。")
        elif not view.dismissible and not result.get("canDismiss") and name not in ("read", "zoom"):
            self.menu_returns = 0
