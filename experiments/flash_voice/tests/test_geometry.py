"""Coordinate conversion, clipping, route planning and frame lifetime."""

import json
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock

from agent.desktop.geometry import Geometry, intersects
from agent.desktop.progress import Progress, Stalled
from agent.desktop.tools import DesktopTools
from agent.desktop.vision import WindowView


class GeometryTest(unittest.IsolatedAsyncioTestCase):
    def test_convert_and_clip(self):
        g = Geometry.from_frame(dict(width=1440, height=900, covered=[[0, 0, 500, 500]]))
        self.assertEqual(g.point(720, 450), (500, 500))
        self.assertEqual(g.point(309, 57), (215, 63))
        self.assertEqual(g.center(600, 100, 900, 300)["x"], 810)
        with self.assertRaises(ValueError):
            g.center(2, 4, 80, 90)
        for point in [(1440, 0), (False, 1), (-2, 0), (0, 900)]:
            with self.assertRaises(ValueError):
                g.point(*point)

    def test_route(self):
        g = Geometry(320, 200)
        box = [120, 50, 200, 160]
        path, length = g.route((40, 100), (280, 100), [box])
        self.assertGreater(length, 240)
        self.assertEqual(path[0], (40, 100))
        self.assertEqual(path[-1], (280, 100))
        self.assertFalse(any(intersects(a, b, box) for a, b in zip(path, path[1:])))
        self.assertEqual(g.route((40, 100), (280, 100), [])[1], 240)
        for boxes in ([[120, 0, 200, 199]], [[20, 30, 50, 150]], [[0, 0, 400, 400]], [[20, 30, 10, 50]]):
            with self.assertRaises(ValueError):
                g.route((40, 100), (280, 100), boxes)

    async def test_planning_does_not_dispatch(self):
        view = SimpleNamespace(geometry=Geometry(460, 922), number=5, popup=False, zoomed=False)
        dispatch = AsyncMock(return_value="ok")
        tools = DesktopTools(dispatch, view)
        self.assertIn("尚未操作", await tools.plan_steps(["准备", "执行", "核对"]))
        self.assertIn("已有计划", await tools.plan_steps(["新的步骤", "完成"]))
        self.assertEqual(tools.checklist[-1], "3. 核对")
        center = json.loads(await tools.locate_target(5, 250, 700, 330, 780))
        self.assertEqual((center["x"], center["y"]), (290, 740))
        route = json.loads(await tools.plan_motion(5, 60, 740, 290, 520, [[120, 580, 235, 680]]))
        dispatch.assert_not_called()
        self.assertEqual(await tools.follow_motion(5, route["plan"]), "ok")
        self.assertEqual(dispatch.await_args.kwargs["route"][-1], (630, 564))
        self.assertIn("失效", await tools.follow_motion(5, route["plan"]))
        new = json.loads(await tools.plan_motion(5, 40, 510, 44, 680))
        view.number = 6
        self.assertIn("失效", await tools.follow_motion(5, new["plan"]))
        self.assertEqual(dispatch.await_count, 1)

    async def test_new_view_uses_crop_pixels(self):
        view = SimpleNamespace(geometry=Geometry(1440, 810), number=1, popup=False, zoomed=False)
        dispatch = AsyncMock()
        tools = DesktopTools(dispatch, view)
        await tools.zoom_region(1, 360, 81)
        self.assertEqual(dispatch.await_args.kwargs["x"], 250)
        view.number, view.zoomed, view.geometry = 2, True, Geometry(800, 360)
        self.assertIn("失效", await tools.mouse_click("按钮", "选中", 1, 360, 81, "ordinary"))
        await tools.drag_window(2, 80, 18, 50, -20)
        self.assertEqual(dispatch.await_args.kwargs, dict(frame=2, x=100, y=50, dx=50, dy=-20))
        view.popup = True
        self.assertIn("主窗口", await tools.drag_window(2, 80, 10, 50, -20))
        await tools.mouse_click("按钮", "选中", 2, 400, 90, "ordinary")
        self.assertEqual(
            dispatch.await_args.kwargs,
            dict(frame=2, x=500, y=250, effect="ordinary", prediction=("按钮", "选中")),
        )
        self.assertEqual(dispatch.await_count, 3)

    def test_view_reports_focus_in_clipped_crop(self):
        view = WindowView(SimpleNamespace(model="test"))
        view.accept(
            dict(
                frame=19,
                jpeg="/9j//9k=",
                zoom=3,
                width=462,
                height=924,
                focusPixel=[231, 133],
                viewport=[523, 0, 859, 335],
            )
        )
        self.assertIn("x=231, y=133", view.frame.content[0].text)
        x, y = Progress.point(view, dict(x=500, y=144))
        self.assertAlmostEqual(x, 691)
        self.assertAlmostEqual(y, 48.24)

    def test_cycle_across_zoom_and_read(self):
        progress = Progress()
        view = SimpleNamespace(
            viewport=[0, 0, 1000, 1000], last_full="a", popup=False, zoomed=False, dismissible=False
        )
        a, b = dict(x=400, y=450), dict(x=630, y=800)

        def clicked(point, jpg):
            self.assertIsNone(progress.before(view, "click", point))
            progress.after(view, "click", point, dict(jpeg=jpg, unchanged=False))

        clicked(a, "a")
        clicked(b, "b")
        progress.after(view, "zoom", dict(**a, factor=2), {})
        view.zoomed, view.viewport = True, [150, 200, 650, 700]
        clicked(dict(x=500, y=500), "a")
        view.zoomed, view.viewport = False, [0, 0, 1000, 1000]
        clicked(b, "b")
        self.assertIn("循环", progress.before(view, "click", a))
        with self.assertRaises(Stalled):
            progress.before(view, "click", a)
        progress = Progress()
        for i, point in enumerate([a, b, a, b, a, b]):
            clicked(point, str(i))

    def test_rejected_drag_cannot_be_repeated_blindly(self):
        view = SimpleNamespace(viewport=[0, 0, 1000, 1000], popup=False, zoomed=False, dismissible=False)
        p = Progress()
        point = dict(x=620, y=60)
        p.after(view, "drag_window", point, dict(executed=False, receipt="未按下"))
        self.assertIn("未按下", p.before(view, "drag_window", point))
        self.assertIsNone(p.before(view, "drag_window", dict(x=770, y=42)))
        with self.assertRaises(Stalled):
            p.before(view, "drag_window", point)

    def test_dismissed_menu_is_not_reopened_after_magnification(self):
        p = Progress()
        view = SimpleNamespace(
            viewport=[0, 0, 1000, 1000], last_full="a", popup=False, zoomed=False, dismissible=False
        )
        p.after(view, "click", dict(x=400, y=450), dict(popup=True, canDismiss=True, jpeg="b"))
        view.popup = view.dismissible = True
        p.after(view, "read", dict(returnToWindow=True), dict(popup=False, jpeg="a", unchanged=False))
        view.popup = view.dismissible = False
        view.zoomed, view.viewport = True, [150, 200, 650, 700]
        self.assertIn("重新打开", p.before(view, "click", dict(x=500, y=500)))
        self.assertIsNone(p.before(view, "click", dict(x=620, y=500)))

    async def test_focus_region_select_release_and_stale_frame(self):
        view = SimpleNamespace(
            number=12, geometry=Geometry(1600, 800), zoomed=False, popup=False, focused=False
        )
        dispatch = AsyncMock(return_value="ok")
        tools = DesktopTools(dispatch, view)
        await tools.focus_region(11, [400, 40, 1600, 800])
        for bad in ([10, 20], [0, 0, 1601, 800], [50, 50, 70, 120], [500, 100, 300, 700], []):
            await tools.focus_region(12, bad)
        dispatch.assert_not_called()
        await tools.focus_region(12, [400, 40, 1600, 800])
        self.assertEqual(dispatch.await_args.kwargs, dict(frame=12, edges=[250, 50, 1000, 1000]))
        view.focused, view.number, view.geometry = True, 13, Geometry(1200, 760)
        await tools.focus_region(13, [0, 0, 850, 700])
        self.assertEqual(dispatch.await_count, 1)
        await tools.focus_region(13, [])
        self.assertEqual(dispatch.await_args.kwargs, dict(frame=13, edges=[]))
        self.assertEqual(dispatch.await_count, 2)
