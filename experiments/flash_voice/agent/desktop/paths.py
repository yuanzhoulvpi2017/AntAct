"""Turn a compact line drawing into independent mouse paths. No script or SVG execution."""

import math
import re

_TOKEN = re.compile(r"[MLQCOZmlqcoz]|[0-9]+(?:\.[0-9]+)?|[\s,]+")
_ARITY = {"M": 2, "L": 2, "Q": 4, "C": 6, "O": 4, "Z": 0}


class PathError(ValueError):
    """The code is safe to trace. Details go only to the proposing worker."""

    def __init__(self, code, detail):
        self.code = code
        super().__init__(detail)


def _stroke(source):
    tokens = _TOKEN.findall(source)
    if "".join(tokens) != source:
        raise PathError("syntax", "只能使用 M、L、Q、C、Z 或 O 及其坐标")
    tokens = [t for t in tokens if not t.isspace() and "," not in t]
    # O is already closed. A trailing Z does not add another segment.
    if len(tokens) == 6 and tokens[0].upper() == "O" and tokens[-1].upper() == "Z":
        tokens.pop()
    points = []
    i = 0
    while i < len(tokens):
        cmd = tokens[i].upper()
        i += 1
        count = _ARITY.get(cmd)
        if count is None:
            raise PathError("syntax", "每段坐标前都要写命令。直线段用 L x y")
        args = tokens[i : i + count]
        given = next((j for j, arg in enumerate(args) if arg.upper() in _ARITY), len(args))
        if given != count:
            raise PathError("arity", f"{cmd} 需要 {count} 个数，实际 {given} 个")
        nums = [float(n) for n in args]
        if not all(0 <= n <= 100 for n in nums):
            raise PathError("range", "绘图坐标需在 0 到 100 之间")
        i += count
        if cmd == "O":
            if points or i != len(tokens):
                raise PathError("separate", "椭圆必须独立成笔")
            x, y, a, b = nums
            if not (0 < a <= min(x, 100 - x) and 0 < b <= min(y, 100 - y)):
                raise PathError("ellipse", "椭圆半径必须大于零，中心到每个边界需留出相应半径")
            for k in range(48):
                angle = math.tau * k / 48
                points.append((x + a * math.cos(angle), y + b * math.sin(angle)))
            points.append(points[0])
        elif cmd == "M" and not points:
            points.append(tuple(nums))
        elif not points or cmd == "M":
            raise PathError("start", "每笔只用一个起点 M，不同笔画分开放")
        elif cmd == "Z":
            if i != len(tokens):
                raise PathError("separate", "闭合后请另起一笔")
            points.append(points[0])
        elif cmd == "L":
            points.append(tuple(nums))
        else:
            # Sample a quadratic or cubic Bézier in the local drawing square.
            controls = [points[-1], *zip(nums[::2], nums[1::2])]
            for step in range(1, 25):
                t = step / 24
                curve = controls
                while len(curve) > 1:
                    curve = [
                        ((1 - t) * x + t * u, (1 - t) * y + t * v) for (x, y), (u, v) in zip(curve, curve[1:])
                    ]
                points.append(curve[0])
        if len(points) > 512:
            raise PathError("length", "单笔太长，请拆分曲线")
    path = []
    for x, y in points:
        p = [round(x * 10), round(y * 10)]
        if not path or p != path[-1]:
            path.append(p)
    if len(path) < 2:
        raise PathError("short", "每笔至少需要两个不同的点")
    return path


def compile_strokes(strokes):
    if (
        not isinstance(strokes, list)
        or not 1 <= len(strokes) <= 24
        or not all(isinstance(s, str) for s in strokes)
        or sum(map(len, strokes)) > 4096
    ):
        raise PathError("batch", "每批限 1 到 24 笔，最多 4096 个字符")
    paths, errors = [], []
    for number, source in enumerate(strokes, 1):
        try:
            paths.append(_stroke(source))
        except PathError as error:
            errors.append((number, error))
    if errors:
        details = "。".join(f"第 {n} 条路径：{error}" for n, error in errors[:6])
        raise PathError(errors[0][1].code, f"共 {len(errors)} 条无效。{details}")
    if sum(map(len, paths)) > 2048:
        raise PathError("length", "曲线过多，请分批绘制")
    return paths
