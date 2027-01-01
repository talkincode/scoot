#!/usr/bin/env python3
"""Offline regression tests for the A/B runner and task accounting."""
import argparse
import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.dont_write_bytecode = True
import agent_smoke
import profile_ab as ab
from agent_smoke import answer, batch, call, names


class ProfileTest(agent_smoke.LoopbackTest):
    def setUp(self):
        self.model.requests, self.model.script = [], []
        self.base_url = f"http://127.0.0.1:{self.model.server_port}/v1"

    def test_paired_runs_and_grading(self):
        lookup = call("file_read", path="routes.ini")
        edit = call("file_edit", path="workers.ini", old="[staging]\nworkers=3", new="[staging]\nworkers=7")
        read = batch(call("file_read", path="east.csv"), call("file_read", path="west.csv"))
        self.model.script = [
            batch(lookup), batch(call("file_read", path="./routes.ini")), answer("r-137"),
            answer("r-137"),  # Correct guess without a tool result.
            batch(edit), answer("done"),
            batch(call("file_write", path="workers.ini", content="workers=7")), answer("done"),
            read, batch(call("file_write", path="ready.txt", content="A\nD\n")), answer("done"),
            read, batch(call("file_write", path="ready.txt", content="A\n")), answer("done"),
        ]
        report = subprocess.check_output([
            sys.executable, ab.__file__, "--bin", BINARY, "--base-url", self.base_url, "--model", "mock",
            "--timeout", "5"], timeout=32)
        self.assertFalse(self.model.script)
        self.assertNotIn(b"routes.ini", report)
        self.assertNotIn(b"r-137", report)
        parsed = json.loads(report)
        tasks, summary = parsed["tasks"], parsed["summary"]
        self.assertEqual([r["passed"] for r in tasks], [True, False, True, False, True, False])
        self.assertEqual([r["profile"] for r in tasks], ["full", "minimal", "minimal", "full", "full", "minimal"])
        first = [req for req in self.model.requests if len(req["messages"]) == 2]
        self.assertEqual(len(first), 6)
        for i in range(0, len(first), 2):
            self.assertEqual(first[i]["messages"][-1], first[i + 1]["messages"][-1])
            for j in (i, i + 1):
                self.assertEqual(first[j]["model"], "mock")
                self.assertEqual("grep" in names(first[j]), tasks[j]["profile"] == "full")
                self.assertIn("bash", names(first[j]))
        full, minimal = summary
        self.assertEqual((full["passed"], minimal["passed"]), (2, 1))
        self.assertEqual((full["operations"], full["repeats"]), (6, 1))
        self.assertEqual(full["total"], 8 * 371)
        self.assertEqual(full["cached"], 8 * 123)
        self.assertEqual(full["uncached_per_success"], 8 * (321 - 123) / 2)
        self.assertEqual(minimal["uncached_per_success"], 6 * (321 - 123))
        self.assertGreater(full["seconds_per_success"], 0)

    def test_binary_pairs_keep_builds_separate(self):
        self.model.script = [batch(call("file_read", path="routes.ini")), answer("r-137")] * 4
        report = json.loads(subprocess.check_output([
            sys.executable, ab.__file__, "--bin", BINARY, "--baseline-bin", BINARY,
            "--base-url", self.base_url, "--model", "mock", "--case", "lookup"], timeout=30))
        self.assertEqual([r["build"] for r in report["tasks"]], ["baseline", "candidate", "candidate", "baseline"])
        self.assertEqual(len(report["summary"]), 4)
        self.assertTrue(all(r["passed"] == 1 for r in report["summary"]))

    def test_reject_entire_batch_but_count_usage(self):
        duplicate = {"name": "file_read", "arguments": '{"path":"../private","path":"routes.ini"}'}
        for other in (duplicate, call("bash", command="true"), call("file_read", path="../private"),
                      call("http_request", url="http://127.0.0.1/"), call("file_write", path="routes.ini")):
            self.model.script = [batch(call("file_read", path="routes.ini"), other)]
            result = ab.attempt(BINARY, ab.local_url(self.base_url), 5, "mock", "full", ab.CASES[0], 1)
            self.assertEqual(result["failure"], "blocked")
            self.assertEqual(result["operations"], 0)
            self.assertEqual(result["uncached"], 198)

    def test_matrix_uses_actual_prompts_and_tools_across_turns(self):
        copy = ab.extra_cases(1)[0]
        source = next(iter(copy.files))
        self.model.script = [
            batch(call("file_read", path=source)),
            batch(call("file_write", path=copy.target, content=copy.expected)), answer("done"),
        ] * 8
        report = subprocess.check_output([
            sys.executable, ab.__file__, "--bin", BINARY, "--base-url", self.base_url, "--model", "mock",
            "--matrix", "--feedback", "both", "--case", "copy", "--timeout", "5"], timeout=48)
        self.assertNotIn(source.encode(), report)
        parsed = json.loads(report)
        rows = parsed["tasks"]
        self.assertEqual(len(rows), 8)
        self.assertEqual(len(parsed["summary"]), 8)
        self.assertEqual({(r["profile"], r["prompt_profile"], r["feedback"]) for r in rows},
                         {(t, p, f) for t in ab.PROFILES for p in ab.PROFILES for f in ("visible", "hidden")})
        self.assertTrue(all(r["passed"] for r in rows), rows)
        self.assertEqual(len(self.model.requests), 24)
        prompts, tools = {}, {}
        for i, row in enumerate(rows):
            if row["profile"] == row["prompt_profile"]:
                req = self.model.requests[3 * i]
                prompts[row["profile"]] = req["messages"][0]
                tools[row["profile"]] = req["tools"]
        self.assertNotEqual(prompts["full"], prompts["minimal"])
        self.assertNotEqual(tools["full"], tools["minimal"])
        for i, req in enumerate(self.model.requests):
            row = rows[i // 3]
            self.assertEqual(req["messages"][0], prompts[row["prompt_profile"]])
            self.assertEqual(req["tools"], tools[row["profile"]])
            if i % 3:
                read = agent_smoke.results(req)[0]
                self.assertIn(copy.expected.splitlines()[0], read)
                self.assertEqual("[final newline=no]" in read, row["feedback"] == "visible")

    def test_hidden_feedback_preserves_content_and_handles_reused_ids(self):
        header = "x (lines 1-1 of 1) [final newline=yes]:\n"
        body = "1: [final newline=yes]:\n"
        read = batch(call("file_read", path="x"))[0]
        write = batch(call("file_write", path="x", content=""))[0]
        result = dict(role="tool", content=header + body, tool_call_id="c0")
        history = [read, result.copy(), write, result.copy()]
        ab.hide_feedback(history)
        self.assertEqual(history[1]["content"], "x (lines 1-1 of 1):\n" + body)
        self.assertEqual(history[3], result)

    def test_fresh_files_cross_directory_and_long_chain(self):
        copy, cross, chain = ab.extra_cases(1)
        self.assertEqual(ab.extra_cases(1), (copy, cross, chain))
        self.assertNotEqual(copy.files, ab.extra_cases(2)[0].files)
        self.assertFalse(copy.expected.endswith("\n"))
        self.assertTrue(ab.extra_cases(2)[0].expected.endswith("\n"))
        for case in (cross, chain):
            self.model.script = [batch(call("file_read", path=name)) for name in case.files] + [
                batch(call("file_write", path=case.target, content=case.expected)), answer("done")]
            result = ab.attempt(BINARY, ab.local_url(self.base_url), 5, "mock", "minimal", case, 1)
            self.assertTrue(result["passed"], result)
            self.assertEqual(result["operations"], len(case.files) + 1)
        self.model.script = [batch(call("file_write", path=copy.target, content=copy.expected + "\n")),
                             answer("done")]
        self.assertEqual(ab.attempt(BINARY, ab.local_url(self.base_url), 5, "mock", "full", copy, 1)
                         ["failure"], "acceptance")
        self.model.script = [batch(call("file_write", path="out/../bad", content="wrong"))]
        self.assertEqual(ab.attempt(BINARY, ab.local_url(self.base_url), 5, "mock", "full", cross, 1)
                         ["failure"], "blocked")

    def test_cache_alias_and_explicit_unknowns(self):
        base = dict(prompt_tokens=100, completion_tokens=10, prompt_cache_hit_tokens=90)
        event = dict(event="usage", prompt=100, completion=10, cached=90, total=110, cached_known=True)
        self.assertEqual(ab.account([event], 1, [ab.coverage(base)], [])["uncached"], 10)
        zero = dict(base, prompt_tokens_details={"cached_tokens": 0}, prompt_cache_hit_tokens=999)
        self.assertEqual(ab.account([dict(event, cached=0)], 1, [ab.coverage(zero)], [])["uncached"], 100)
        for bad in (-1, None, True, 101, 1.5, "1"):
            self.assertNotIn("cached", ab.coverage(dict(base, prompt_tokens_details={"cached_tokens": bad})))
            self.assertNotIn("cached", ab.coverage(dict(base, prompt_cache_hit_tokens=bad)))
        self.assertNotIn("cached", ab.coverage({"prompt_cache_hit_tokens": 0}))
        self.assertNotIn("cached", ab.coverage(dict(base, prompt_tokens_details=[])))
        events = [dict(event, cached_known=False), dict(event="terminal", usage_complete=False)]
        row = ab.account(events, 1, [ab.coverage(base)], [])
        self.assertIsNone(row["uncached"])
        self.assertIsNone(row["total"])
        self.assertEqual(row["observed_total"], 110)

    def test_missing_usage_in_one_of_two_responses(self):
        original = self.handler.do_POST

        def partial(handler):
            if handler.server.requests:
                return original(handler)
            handler.server.requests.append(json.loads(handler.rfile.read(int(handler.headers["Content-Length"]))))
            message, reason = batch(call("file_read", path="routes.ini"))
            payload = json.dumps({"choices": [{"message": message, "finish_reason": reason}]}).encode()
            handler.send_response(200)
            handler.send_header("Content-Length", str(len(payload)))
            handler.end_headers()
            handler.wfile.write(payload)

        self.model.script = [answer("r-137")]
        with patch.object(self.handler, "do_POST", partial):
            row = ab.attempt(BINARY, ab.local_url(self.base_url), 5, "mock", "full", ab.CASES[0], 1)
        self.assertTrue(row["passed"])
        self.assertEqual((row["requests"], row["usage_events"], row["observed_total"]), (2, 1, 371))
        self.assertIsNone(row["total"])
        self.assertIsNone(row["uncached"])

    def test_partial_usage_and_zero_passes(self):
        event = dict(event="usage", prompt=50, completion=2, cached=0, total=52)
        fields = ab.coverage(dict(prompt_tokens=50, completion_tokens=2))
        a = ab.account([event], 1, [fields], [])
        self.assertIsNone(a["uncached"])
        self.assertEqual(a["prompt"], 50)
        b = ab.account([event], 2, [fields, ab.coverage({})], [])
        self.assertEqual(b["observed_total"], 52)
        self.assertIsNone(b["total"])
        self.assertIsNone(ab.account([], 1, [ab.coverage({})], [])["prompt"])
        total_only = ab.account([event], 1, [ab.coverage({"total_tokens": 52})], [])
        self.assertEqual(total_only["total"], 52)
        self.assertIsNone(total_only["completion"])
        rows = [dict(model=model, profile="full", seconds=1, passed=False, **metrics)
                for model, metrics in [("one", a), ("two", b)]]
        first, second = ab.summarize(rows)
        self.assertEqual(first["pass_rate"], 0)
        self.assertIsNone(first["seconds_per_success"])
        self.assertIsNone(second["uncached_per_success"])
        self.assertIsNone(second["total"])

    def test_loopback_only(self):
        for url in ("http://example.org/v1", "http://127.0.0.1@example.org", "http://user@localhost",
                    "http://127.0.0.1/v1?token=private", "https://localhost"):
            with self.assertRaises(ValueError):
                ab.local_url(url)
        self.assertEqual(ab.local_url("http://localhost:8900/v1/"),
                         ("127.0.0.1", 8900, "/v1/chat/completions"))


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--bin", type=Path, default=Path("zig-out/bin/scoot"))
    BINARY = parser.parse_args().bin.resolve()
    unittest.main(argv=[sys.argv[0]], verbosity=2)
