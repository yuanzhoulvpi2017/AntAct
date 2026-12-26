"""Pointing benchmark on a rendered window. No desktop input or real screenshots."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parent
with tempfile.TemporaryDirectory() as folder:
    image = Path(folder) / "fixture.png"
    targets = json.loads(subprocess.check_output(["swift", str(root / "Fixture.swift"), str(image)]))
    reply = subprocess.check_output(
        ["bash", str(root / "run.sh"), "--point", str(image), *sorted(targets)], text=True
    )
    rows = [json.loads(line) for line in reply.splitlines() if line.startswith("{")]
    if sorted(r["target"] for r in rows) != sorted(targets):
        raise RuntimeError("Incomplete vision output")
    hits = 0
    for row in rows:
        x, y, w, h = targets[row["target"]]
        row["hit"] = bool("x" in row and x <= row["x"] * 0.9 < x + w and y <= row["y"] * 0.54 < y + h)
        hits += int(row["hit"])
        print(json.dumps(row, ensure_ascii=False))
    print(f"Points inside target: {hits}/{len(rows)}", file=sys.stderr)
