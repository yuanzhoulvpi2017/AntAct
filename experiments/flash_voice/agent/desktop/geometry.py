"""Geometry in image pixels. Only the Mac transport uses per-mille coordinates."""

from dataclasses import dataclass
from heapq import heappop, heappush
from math import dist


def intersects(a, b, rect):
    """Closed line segment vs closed axis-aligned rectangle."""
    lo, hi = 0.0, 1.0
    for i in (0, 1):
        delta = b[i] - a[i]
        if delta == 0:
            if not rect[i] <= a[i] <= rect[i + 2]:
                return False
            continue
        p, q = (rect[i] - a[i]) / delta, (rect[i + 2] - a[i]) / delta
        lo, hi = max(lo, min(p, q)), min(hi, max(p, q))
        if lo > hi:
            return False
    return True


@dataclass(frozen=True)
class Geometry:
    width: int
    height: int
    covered: tuple = ()

    @classmethod
    def from_frame(cls, result):
        w, h = result["width"], result["height"]
        boxes = tuple(
            (x * w // 1000, y * h // 1000, (r * w + 999) // 1000, (b * h + 999) // 1000)
            for x, y, r, b in result.get("covered", [])
        )
        return cls(w, h, boxes)

    def point(self, x, y):
        if not (type(x) is type(y) is int and 0 <= x < self.width and 0 <= y < self.height):
            raise ValueError(f"坐标超出当前图，像素范围 x=0…{self.width - 1}，y=0…{self.height - 1}。")
        return min(999, round(x * 1000 / self.width)), min(999, round(y * 1000 / self.height))

    def center(self, left, top, right, bottom):
        """Split the target at occluders and prefer the largest visible patch."""
        self.point(left, top)
        self.point(right, bottom)
        if left >= right or top >= bottom:
            raise ValueError("目标边界顺序不正确。")
        regions = [(left, top, right, bottom)]
        for left_edge, t, r, b in self.covered:
            pieces = []
            for x, y, u, v in regions:
                if left_edge > u or r < x or t > v or b < y:
                    pieces.append((x, y, u, v))
                    continue
                pieces.extend(
                    [
                        (x, y, left_edge - 1, v),
                        (r + 1, y, u, v),
                        (max(left_edge, x), y, min(r, u), t - 1),
                        (max(left_edge, x), b + 1, min(r, u), v),
                    ]
                )
            regions = [p for p in pieces if p[2] > p[0] and p[3] > p[1]]
        if not regions:
            raise ValueError("目标被遮挡，未找到可用落点。")
        x, y, u, v = max(regions, key=lambda p: (p[2] - p[0]) * (p[3] - p[1]))
        return dict(
            x=(x + u) // 2, y=(y + v) // 2, visible=[x, y, u, v], zoom_recommended=min(u - x, v - y) < 28
        )

    def route(self, start, end, avoid):
        """Find the shortest clear polyline through obstacle corners, in pixels."""
        self.point(*start)
        self.point(*end)
        if start == end or len(avoid) + len(self.covered) > 18:
            raise ValueError("请提供不同的起终点，避让区域总数最多 18 个。")
        for box in avoid:
            if len(box) != 4 or box[0] >= box[2] or box[1] >= box[3]:
                raise ValueError("避让区域需为左、上、右、下四个像素边界。")
            self.point(*box[:2])
            self.point(*box[2:])
        boxes = [(x - 3, y - 3, r + 3, b + 3) for x, y, r, b in (*self.covered, *avoid)]
        vertices = {end}
        for x, y, r, b in boxes:
            for a in (x - 1, r + 1):
                for c in (y - 1, b + 1):
                    if 0 <= a < self.width and 0 <= c < self.height:
                        vertices.add((a, c))
        queue, visited = [(0.0, start, [start])], set()
        while queue:
            length, point, path = heappop(queue)
            if point in visited:
                continue
            if point == end:
                return path, round(length)
            visited.add(point)
            for candidate in vertices - visited:
                if not any(intersects(point, candidate, box) for box in boxes):
                    heappush(queue, (length + dist(point, candidate), candidate, path + [candidate]))
        raise ValueError("在当前截图内找不到安全路线，请调整目标或避让范围。")
