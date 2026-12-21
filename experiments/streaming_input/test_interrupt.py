"""Exercise the actual vLLM request lifecycle without allocating GPU weights."""

import unittest
from collections import deque
from unittest.mock import Mock

from vllm import SamplingParams
from vllm.v1.request import Request, RequestStatus, StreamingUpdate
from interrupt_scheduler import INTERRUPTED, InterruptScheduler


class TestInterrupt(unittest.TestCase):
    def setUp(self):
        self.scheduler = object.__new__(InterruptScheduler)
        self.scheduler.max_model_len = 128
        self.scheduler.log_stats = False
        self.scheduler._enqueue_waiting_request = Mock()
        self.req = Request(
            "test", [1, 2], SamplingParams(stop_token_ids=[99]), None, resumable=True
        )
        self.req.status = RequestStatus.RUNNING
        self.req.streaming_queue = deque()
        self.update = StreamingUpdate.from_request(
            Request("test", [7, 8], SamplingParams(), None, resumable=True)
        )

    def sample(self, token):
        self.req.num_computed_tokens = self.req.num_tokens
        return self.scheduler._update_request_with_output(self.req, [token])

    def test_handoff(self):
        req = self.req
        self.assertEqual(self.sample(3), ([3], False))
        req.streaming_queue.extend([self.update, None])
        # Toy hash block of four. The sampled 4 must not survive into the
        # next prompt, its cached hash, or the output stream.
        req._block_hasher = (
            lambda r: [tuple(r.all_token_ids[:4])] if not r.block_hashes else []
        )
        self.assertEqual(self.sample(4), ([], True))
        self.assertEqual(req.stop_reason, INTERRUPTED)
        self.assertFalse(self.scheduler._handle_stopped_request(req))
        self.scheduler._enqueue_waiting_request.assert_called_once_with(req)
        self.assertEqual(req.prompt_token_ids, [1, 2, 3, 7, 8])
        self.assertEqual(req.num_computed_tokens, 3)
        self.assertEqual(req.block_hashes, [(1, 2, 3, 7)])
        req.status = RequestStatus.RUNNING
        self.assertEqual(self.sample(9), ([9], False))
        self.assertIsNone(req.stop_reason)

    def test_stop_token_wins(self):
        self.req.streaming_queue.append(self.update)
        self.assertEqual(self.sample(99), ([99], True))
        self.assertEqual(self.req.stop_reason, 99)

    def test_ordinary_request(self):
        self.req.resumable = False
        self.req.streaming_queue = None
        self.assertEqual(self.sample(5), ([5], False))

    def test_end_of_input_is_not_interrupt(self):
        self.req.streaming_queue.append(None)
        self.assertEqual(self.sample(6), ([6], False))


if __name__ == "__main__":
    unittest.main()
