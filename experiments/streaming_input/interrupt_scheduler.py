"""Experimental vLLM 0.29.0 scheduler for single-step StreamingInput decoding."""

from vllm.v1.core.sched.scheduler import Scheduler
from vllm.v1.request import Request, RequestStatus

INTERRUPTED = "antact_new_input"


class InterruptScheduler(Scheduler):
    """End only the current output segment when another input is ready."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        if self.scheduler_config.async_scheduling or self.num_spec_tokens:
            raise ValueError(
                "InterruptScheduler requires synchronous, non-speculative decoding"
            )

    def _update_request_with_output(
        self, request: Request, new_token_ids: list[int], is_stale: bool = False
    ) -> tuple[list[int], bool]:
        # The engine reads stop_reason AFTER switching sessions. Clear it on
        # the next sample, not inside _update_request_as_session.
        if request.stop_reason == INTERRUPTED:
            request.stop_reason = None
        prior_hashes = len(request.block_hashes)
        tokens, stopped = super()._update_request_with_output(
            request, new_token_ids, is_stale=is_stale
        )
        queue = request.streaming_queue
        if (
            stopped
            or is_stale
            or not request.resumable
            or not queue
            or queue[0] is None  # end of input, let the last answer finish
            or request.status != RequestStatus.RUNNING
            or len(tokens) != 1
        ):
            return tokens, stopped

        # The sampled token isn't in KV yet. The native session handoff
        # discards it; do not expose it as a delta to the client either.
        # A sample that completed a block also created a provisional hash.
        # Let the native handoff hash the replacement input at that boundary.
        del request.block_hashes[prior_hashes:]
        request.status = RequestStatus.FINISHED_STOPPED
        request.stop_reason = INTERRUPTED
        return [], True
