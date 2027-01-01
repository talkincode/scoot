#!/usr/bin/env python3
"""Offline regressions for HTTP 200 errors, incomplete JSON and mixed choices."""
import json
import subprocess
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call
from p3_smoke import ScriptedModel, finish_write, frame, start_write


class Gateway(ScriptedModel):
    def do_POST(self):
        # A gateway may answer a stream request with a single JSON document.
        if self.server.document is None:
            return super().do_POST()
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.requests.append(req)
        body = json.dumps(self.server.document).encode()
        self.server.document = None
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def write_choice(path="A"):
    msg, reason = batch(call("file_write", path=path, content="private-argument"))
    msg["content"] = "private-message"
    msg["tool_calls"][0]["id"] = path
    return {"message": msg, "finish_reason": reason}


def candidate(index, event):
    event["choices"][0]["index"] = index
    return event


class ProtocolTests(agent_smoke.LoopbackTest):
    handler = Gateway

    def invoke(self, reply, *, stream=True, expected=1, requests=1):
        self.model.requests, self.model.script = [], [answer("done")]
        self.model.pause = None
        self.model.frames = reply if isinstance(reply, list) else None
        self.model.document = reply if isinstance(reply, dict) else None
        cmd = self.base + ([] if stream else ["--no-stream"]) + ["-e", "probe"]
        p = subprocess.run(cmd, cwd=self.root, env=self.env, input="", capture_output=True,
                           text=True, timeout=15)
        self.assertEqual(p.returncode, expected, p)
        self.assertEqual(len(self.model.requests), requests, p)
        if requests:
            self.assertEqual(self.model.requests[0]["stream"], stream)
        if expected:
            self.assertNotIn("private-", p.stdout + p.stderr)
            for name in ("A", "B"):
                self.assertFalse((self.root / name).exists())
            self.assertFalse(list(self.sessions.glob("*.jsonl")))
            self.assertFalse(list(self.sessions.glob("*.pending")))
        return p

    def test_json_body_error_and_unfinished_replies(self):
        choice = write_choice()
        invalid = [
            {"choices": [choice], "error": {"message": "private-error"}},
            {"choices": [{"message": choice["message"]}]},
            {"choices": [{"message": answer("private-text")[0], "finish_reason": None}]},
        ]
        for reason in (None, "", 1, "unknown"):
            invalid.append({"choices": [{**choice, "finish_reason": reason}]})
        for stream in (False, True):
            for i, doc in enumerate(invalid):
                with self.subTest(stream=stream, case=i):
                    self.invoke(doc, stream=stream)

    def test_json_choice_identity(self):
        a, b = write_choice(), write_choice("B")
        for choices in ([a, b], [dict(a, index=1)], [dict(a, index="0")]):
            for stream in (False, True):
                with self.subTest(index=choices[0].get("index"), stream=stream):
                    self.invoke({"choices": choices}, stream=stream)

    def test_sse_never_splices_tool_arguments_between_choices(self):
        # Each choice has its own tool index 0. Together the pieces form a valid write.
        self.invoke([
            candidate(0, frame(tool_calls=[start_write(0, "A")])),
            candidate(1, frame("tool_calls", tool_calls=[finish_write("private-value", index=0)])),
        ])

    def test_sse_rejects_multiple_or_nonzero_choices_before_dispatch(self):
        a, b = start_write(0, "A"), start_write(0, "B")
        for item in (a, b):
            item["function"]["arguments"] += 'private-value"}'
        first = candidate(0, frame("tool_calls", tool_calls=[a]))
        second = candidate(1, frame("tool_calls", tool_calls=[b]))
        invalid = [
            [second],
            [candidate("0", frame("tool_calls", tool_calls=[a]))],
            [first, second],
            [{"choices": first["choices"] + second["choices"]}],
            [candidate(0, frame("stop", content="no changes")), second],
        ]
        for i, frames in enumerate(invalid):
            with self.subTest(case=i):
                self.invoke(frames)

    def test_sse_final_choice_cannot_be_extended_or_overwritten(self):
        write = start_write(0, "A")
        write["function"]["arguments"] += 'private-value"}'
        invalid = [
            [frame("stop", content="done"), frame(content="private-extra")],
            [frame("stop", content="done"), frame("tool_calls", tool_calls=[write])],
            [frame("length", tool_calls=[write]), frame("stop")],
        ]
        for i, frames in enumerate(invalid):
            with self.subTest(case=i):
                self.invoke(frames)

    def test_multiple_requested_choices_fail_before_network(self):
        self.config("[backend.extra_body]\nn=2\n")
        self.invoke({"choices": [write_choice()]}, requests=0)

    def test_single_json_choice_without_index_allows_stream_fallback(self):
        self.config("[backend.extra_body]\nn=1\n")
        p = self.invoke({"choices": [write_choice()], "error": None}, expected=0, requests=2)
        self.assertIn("done", p.stdout)
        self.assertEqual((self.root / "A").read_text(), "private-argument")

    def test_legacy_done_only_stream_still_completes(self):
        p = self.invoke([frame(content="legacy")], expected=0)
        self.assertEqual(p.stdout.strip(), "legacy")

    def test_sse_usage_tail_and_parallel_calls_belong_to_one_choice(self):
        self.config("[agent]\nmax_total_tokens=500\n")
        frames = [
            candidate(0, frame(tool_calls=[start_write(0, "A"), start_write(1, "B")])),
            frame("tool_calls", tool_calls=[finish_write("alpha", index=0), finish_write("beta", index=1)]),
            {"choices": [], "usage": {"prompt_tokens": 90, "completion_tokens": 10}},
        ]
        self.invoke(frames, expected=0, requests=2)
        self.assertEqual(self.model.requests[1]["max_tokens"], 400)
        self.assertEqual((self.root / "A").read_text(), "alpha")
        self.assertEqual((self.root / "B").read_text(), "beta")


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
