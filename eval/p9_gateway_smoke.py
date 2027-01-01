#!/usr/bin/env python3
"""Offline checks for refusal, empty SSE frames and bounded context recovery."""
import json
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call
from p7_gateway_smoke import Gateway, reject, reply


def sse(*frames):
    return {"sse": "".join("data: " + json.dumps(x) + "\n\n" for x in frames) + "data: [DONE]\n\n"}


def delta(**kwargs):
    return {"choices": [{"delta": kwargs}]}


def writes():
    return batch(*(call("file_write", path=path, content="change") for path in ("one", "two")))


class Protocol(agent_smoke.LoopbackTest):
    handler = Gateway

    def test_refusal_blocks_whole_batch_in_json_and_stream(self):
        for refusal in ("no", {"type": "refusal"}, ["no"], True, {}):
            m, reason = writes()
            m["refusal"] = refusal
            for stream, body in ((False, (m, reason)), (True, reply(completion=(m, reason))), (True, (m, reason))):
                with self.subTest(stream=stream, refusal=refusal):
                    self.submit(body, stream=stream, error="ResponseRefused")
        self.assertFalse(any((self.root / name).exists() for name in ("one", "two")))
        self.assertFalse(list(self.sessions.glob("*.pending")))

    def test_refusal_as_typed_part_or_choice(self):
        message, reason = writes()
        for index, tool in enumerate(message["tool_calls"]):
            tool["index"] = index
        parts = [{"type": "text", "text": "no"}, {"type": "refusal", "refusal": "blocked"}]
        self.submit((dict(message, content=parts), reason), error="ResponseRefused")
        for frame in [delta(content=parts), {"choices": [{"delta": {}, "refusal": {"type": "refusal"}}]}]:
            self.submit(sse(delta(tool_calls=message["tool_calls"]), frame), stream=True, error="ResponseRefused")
        self.assertFalse(any((self.root / name).exists() for name in ("one", "two")))

    def test_late_refusal_and_invalid_empty_frames_cannot_dispatch(self):
        message, _ = writes()
        for index, tool in enumerate(message["tool_calls"]):
            tool["index"] = index
        for frame, error in [(delta(refusal={"type": "refusal"}), "ResponseRefused"),
                             ({"choices": None, "error": {"code": "bad"}}, "IncompleteStream"),
                             ({"choices": [None, None]}, "AmbiguousChoice"),
                             ({"choices": None, "tool_calls": message["tool_calls"]}, "MalformedResponse"),
                             ({"choices": None, "function_call": {}}, "MalformedResponse"),
                             ({"choices": [None], "finish_reason": "length"}, "MalformedResponse")]:
            self.submit(sse(delta(tool_calls=message["tool_calls"]), frame), stream=True, error=error)
        self.assertFalse(any((self.root / name).exists() for name in ("one", "two")))

    def test_empty_frames_preserve_content_and_usage_only_trailer(self):
        for empty in (None, [None], []):
            self.config("[agent]\nmax_total_tokens=1000\n")
            frames = sse(delta(content="one ", refusal=None), {"choices": empty},
                         delta(content="two", refusal=""),
                         {"choices": [{"delta": {}, "finish_reason": "stop"}]},
                         {"choices": empty, "usage": {"prompt_tokens": 4, "completion_tokens": 5, "total_tokens": 9}})
            self.assertEqual(self.submit(frames, stream=True), "one two")
        for val in ("", None):
            self.assertEqual(self.submit(answer("ok", refusal=val)), "ok")

    def test_overflow_aliases_only_in_structured_errors_and_once(self):
        for field in ("code", "type"):
            for code in ("context_window_exceeded", "model_context_window_exceeded"):
                err = reject(**{field: code})
                self.submit(batch(call("bash", command="echo once >> count; head -c 14000 /dev/zero | tr '\\0' x")),
                            err, answer("ok"), sid=field + code)
                self.assertLess(len(json.dumps(self.requests[2])), len(json.dumps(self.requests[1])))
        self.assertEqual((self.root / "count").read_text().splitlines(), ["once"] * 4)
        for bad in (reject(message="context_window_exceeded"), reject(413, code="request_too_large"),
                    reject(400, type="context_window_exceeded", message="quota")):
            self.submit(bad, error="BackendError", goal="x" * 1600)
        err = reject(422, type="context_window_exceeded")
        self.submit(batch(call("bash", command="head -c 14000 /dev/zero | tr '\\0' x")),
                    err, err, error="BackendError", sid="retry")


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
