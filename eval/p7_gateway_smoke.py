#!/usr/bin/env python3
"""Exercise bounded SSE, request fallback and opt-in run accounting offline."""
import json
import subprocess
import sys
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call, results


def reject(status=400, **fields):
    return dict(status=status, body={"error": fields})


UNSUPPORTED = reject(param="stream_options", code="unsupported_parameter")
WRITE = batch(call("file_write", path="note", content="private-value"))


def reply(usage=None, completion=None):
    message, reason = completion or answer("ok")
    return dict(body={"choices": [{"message": message, "finish_reason": reason}], "usage": usage})


class Gateway(agent_smoke.Model):
    def do_POST(self):
        if not self.server.script or not isinstance(self.server.script[0], dict):
            return super().do_POST()
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.requests.append(req)
        item = self.server.script.pop(0)
        time.sleep(item.get("delay", 0))
        stream = "sse" in item
        payload = (item["sse"] if stream else json.dumps(item["body"])).encode()
        try:
            self.send_response(item.get("status", 200))
            self.send_header("Content-Type", "text/event-stream" if stream else "application/json")
            self.send_header("Content-Length", str(len(payload)))
            if "after" in item:
                self.send_header("Retry-After", str(item["after"]))
            self.end_headers()
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            pass  # Expected on timeout or early rejection of a large event.


class GatewayTests(agent_smoke.LoopbackTest):
    handler = Gateway

    def serve(self, *script, events=True):
        self.model.requests, self.model.script = [], list(script)
        params = {"goal": "private-goal"}
        if events:
            params["events"] = True
        proc = subprocess.run(self.base + ["serve"], cwd=self.root, env=self.env, text=True, check=True,
                              input=json.dumps({"method": "run", "params": params}) + "\n",
                              capture_output=True, timeout=15)
        rows = [json.loads(line) for line in proc.stdout.splitlines()]
        self.assertEqual(len(self.model.requests), len(script), proc)
        self.assertNotIn("private-", json.dumps(rows[:-1]))
        if events:
            self.assertEqual([r.get("event") for r in rows].count("terminal"), 1)
            self.assertEqual(rows[-2]["event"], "terminal")
            self.assertEqual(rows[-2]["status"], "success" if rows[-1]["ok"] else "error")
        else:
            self.assertEqual(len(rows), 1)
        return rows

    def test_multiline_crlf_and_adjacent_legacy_frames(self):
        data = (': hi\r\ndata: null\r\n\r\ndata: {"choices":[\r\n: keepalive\r\n'
                'data: {"delta":{"content":"answer"},"finish_reason":null}]}\r\n\r\n'
                'data: {"choices":[{"delta":{"content":"!"},"finish_reason":"stop"}]}\n'
                'data: {"choices":[],\ndata: "usage":{"total_tokens":10}}\n\ndata: [DONE]\n')
        self.assertEqual(self.submit(dict(sse=data), stream=True), "answer!")

    def test_oversized_event_and_split_error_cannot_write(self):
        half = " " * (4 * 1024 * 1024)
        doc = json.dumps(reply(completion=WRITE)["body"])
        self.submit(dict(sse="data: {" + half + "\ndata: " + half + doc[1:] + "\n\n"),
                    stream=True, error="SseEventTooLarge")
        self.submit(dict(sse='data: {"error":{},\ndata: ' + doc[1:] + "\n\n"),
                    stream=True, error="IncompleteStream")
        self.assertFalse((self.root / "note").exists())

    def test_omit_only_rejected_parameter_and_keep_mode_after_tools(self):
        self.submit(UNSUPPORTED, WRITE, answer("done"), stream=True)
        first, retry, follow = self.requests
        self.assertEqual(first.pop("stream_options"), {"include_usage": True})
        self.assertEqual(first, retry)
        self.assertTrue(follow["stream"])
        self.assertNotIn("stream_options", follow)
        self.assertEqual((self.root / "note").read_text(), "private-value")

    def test_no_guessing_no_second_fallback_no_replay(self):
        for err in (reject(message="invalid stream_options value"),
                    reject(param="other", code="unsupported_parameter"),
                    reject(code="unsupported_parameter"), reject(param="stream_options"),
                    reject(401, param="stream_options", code="unsupported_parameter"),
                    reject(422, message="quota", param="stream_options", code="unknown_parameter")):
            self.submit(err, error="Unauthorized" if err["status"] == 401 else "BackendError", stream=True)
        self.submit(UNSUPPORTED, error="BackendError")
        self.submit(dict(UNSUPPORTED, after=60), stream=True, error="BackendError")
        self.submit(reject(param=None, code=None, message="Unrecognized request argument supplied: stream_options"),
                    answer("ok"), stream=True)
        self.submit(UNSUPPORTED, UNSUPPORTED, error="BackendError", stream=True)
        self.submit(answer("part", "length"), UNSUPPORTED, stream=True, error="BackendError")
        self.submit(batch(call("bash", command="echo once >> count")), UNSUPPORTED,
                    stream=True, error="BackendError")
        self.assertEqual((self.root / "count").read_text(), "once\n")

    def test_budget_switches_to_json_and_still_requires_usage(self):
        self.config("[agent]\nmax_total_tokens=800\n")
        self.submit(UNSUPPORTED, reply(completion=WRITE), stream=True, error="TaskUsageUnavailable")
        self.assertFalse((self.root / "note").exists())
        self.submit(reject(422, message="Unsupported parameter: 'stream_options'"),
                    WRITE, answer("done"), stream=True)
        self.assertEqual([r["stream"] for r in self.requests], [True, False, False])
        self.assertEqual([r["max_tokens"] for r in self.requests], [800, 800, 429])
        for req in self.requests[1:]:
            self.assertNotIn("stream_options", req)

    def test_fallback_shares_backend_timeout(self):
        cfg = self.home / "config.toml"
        cfg.write_text(cfg.read_text().replace("[backend]", "[backend]\ntimeout_ms=900"))
        self.submit(dict(UNSUPPORTED, delay=0.55), dict(reply(), delay=0.55),
                    stream=True, error="BackendError")

    def test_cache_alias_precedence_and_invalid_counts(self):
        for value, expected in ((0, 0), (70, 70), (101, None), (-1, None), ("10", None),
                                (None, None), (True, None), (1.5, None)):
            usage = dict(prompt_tokens=100, completion_tokens=10, prompt_cache_hit_tokens=90,
                         prompt_tokens_details={"cached_tokens": value})
            row, end, _ = self.serve(reply(usage))
            self.assertEqual((row["cached"], row["cached_known"]), (expected or 0, expected is not None))
            self.assertEqual(end["cached_known"], row["cached_known"])
            self.assertTrue(end["usage_complete"])
        for extra, expected in (({}, None), ({"prompt_cache_hit_tokens": 90}, 90),
                                ({"prompt_cache_hit_tokens": 101}, None)):
            usage = dict(prompt_tokens=100, completion_tokens=10, **extra)
            row, end, _ = self.serve(reply(usage))
            self.assertEqual((row["cached"], row["cached_known"]), (expected or 0, expected is not None))
            self.assertEqual(end["total"], 110)

    def test_missing_and_partial_usage_are_not_zero_cost(self):
        for usage in (None, {"prompt_tokens": 14}, {"completion_tokens": 10}):
            rows = self.serve(reply(usage, WRITE), answer("ok"))
            self.assertFalse(rows[-2]["usage_complete"])
            self.assertFalse(rows[-2]["cached_known"])
            self.assertTrue(rows[-1]["ok"])
        rows = self.serve(WRITE, reject(code="bad_request"))
        self.assertEqual(rows[-2]["total"], 371)
        self.assertFalse(rows[-2]["usage_complete"])
        self.assertFalse(rows[-1]["ok"])

    def test_cli_distinguishes_partial_cost_from_a_complete_total(self):
        self.model.requests, self.model.script = [], [reply(completion=answer("")), answer("done")]
        proc = subprocess.run(self.base + ["--usage", "--no-stream", "-e", "check"], cwd=self.root,
                              env=self.env, input="", capture_output=True, text=True, timeout=10, check=True)
        for token in ("requests=2", "total=371", "cached=?", "usage_complete=false"):
            self.assertIn(token, proc.stderr)

    def test_retry_metadata_and_legacy_single_response(self):
        busy = reject(429, message="private-error")
        rows = self.serve(busy, reject(503, message="private-error"), answer(""), answer("done"))
        retries = [r for r in rows if r.get("event") == "retry"]
        self.assertEqual([(r["reason"], r["wait_ms"]) for r in retries],
                         [("rate_limit", 200), ("server_error", 400), ("blank", 0)])
        self.assertEqual(rows[-2]["total"], 742)
        self.assertTrue(rows[-2]["usage_complete"])
        self.assertEqual(self.serve(busy, answer("ok"), events=False)[0]["reply"], "ok")
        self.assertFalse(self.serve(reject(code="private-error"), events=False)[0]["ok"])

    def test_newline_feedback_only_at_eof(self):
        self.config("[agent]\nbudget_feedback=false\n")
        for text, flag in (("A\nD", "no"), ("A\nD\n", "yes"), ("A\r\nD\r\n", "yes")):
            path = self.root / "input"
            path.write_bytes(text.encode())
            self.submit(batch(call("file_read", path="input", limit=1),
                              call("file_read", path="input", offset=2)), answer("ok"))
            first, last = results(self.requests[-1])[-2:]
            self.assertNotIn("final newline", first)
            self.assertIn(f"[final newline={flag}]", last)
            self.assertEqual(path.read_bytes(), text.encode())


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
