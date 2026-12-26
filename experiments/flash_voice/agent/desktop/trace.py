"""Opt-in live diagnostics. Only fixed labels, durations and counts leave this module."""

import json
import os
import time
from functools import wraps

from agentscope.event import ModelCallEndEvent
from agentscope.middleware import MiddlewareBase


class DesktopTrace(MiddlewareBase):
    def __init__(self, view):
        self.view = view
        self.path = os.environ.get("ANTACT_PROBE_TOOLS")
        self.stage = "local"

    def _write(self, **event):
        if not self.path:
            return
        try:
            with open(self.path, "a", encoding="utf-8") as output:
                print(json.dumps(event), file=output)
        except OSError:
            pass

    def instrument(self, fn):
        # Opt-in test trace. Only fixed tool names and counters are retained.
        if not self.path:
            return fn

        @wraps(fn)
        async def logged(*args, **kwargs):
            self.stage = "local"
            start = time.monotonic()
            frame = self.view.number
            try:
                return await fn(*args, **kwargs)
            finally:
                self._write(
                    tool=fn.__name__,
                    stage=self.stage,
                    frame=frame,
                    next_frame=self.view.number,
                    duration_ms=round((time.monotonic() - start) * 1000),
                )

        return logged

    async def on_reasoning(self, agent, input_kwargs, next_handler):
        # Metadata only. Keep model output, arguments and screenshots out of the trace.
        start = time.monotonic()
        async for event in next_handler():
            if isinstance(event, ModelCallEndEvent) and self.path:
                self._write(
                    event="model",
                    frame=self.view.number,
                    reason=str(event.finished_reason),
                    output_tokens=event.output_tokens,
                    duration_ms=round((time.monotonic() - start) * 1000),
                )
            yield event
