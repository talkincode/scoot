#!/usr/bin/env python3
"""Offline task-budget regressions against the CLI and serve runtime."""
import json
import subprocess
import sys
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
import p4_smoke
from agent_smoke import answer, batch, call, results


class Handler(p4_smoke.Handler):
    def do_POST(self):
        if self.path == "/mcp" and not self.server.rpc:
            self.server.rpc.append(("slow", None))
            time.sleep(3)
            return
        scenario = self.server.script[0] if self.server.script else None
        if scenario in ("slow", "missing", "partial", "underreported"):
            req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            self.server.requests.append(req)
            self.server.script.pop(0)
            if scenario == "slow":
                time.sleep(3)
                return
            msg, reason = write()
            response = {"choices": [{"message": msg, "finish_reason": reason}]}
            if scenario == "partial":
                response["usage"] = {"prompt_tokens": 1}
            elif scenario == "underreported":
                response["usage"] = {"prompt_tokens": 400, "completion_tokens": 1, "total_tokens": 1}
            body = json.dumps(response).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            super().do_POST()


def write():
    return batch(call("file_write", path="unexpected", content="blocked"))


class BudgetTests(agent_smoke.LoopbackTest):
    handler = Handler

    def setUp(self):
        super().setUp()
        self.model.times, self.model.rpc = [], []

    def test_stricter_output_cap_and_provider_spelling(self):
        for field in ("max_tokens", "max_completion_tokens"):
            self.config(f"[backend.extra_body]\n{field}=64\n[agent]\nmax_total_tokens=800\n")
            self.submit(answer("ok"))
            req = self.requests[0]
            self.assertEqual(req[field], 64)
            self.assertEqual({"max_tokens", "max_completion_tokens"} & req.keys(), {field})

    def test_cumulative_cap_blocks_batch_before_dispatch(self):
        self.config("[agent]\nmax_total_tokens=742\n")
        self.submit(batch(call("context_status")), write(), stream=True, error="TaskTokenBudgetExceeded")
        self.assertFalse((self.root / "unexpected").exists())
        self.assertEqual([req["max_tokens"] for req in self.requests], [742, 371])
        self.assertIn("task_tokens=371/742", results(self.requests[1])[0])
        self.assertEqual(len(list(self.sessions.glob("*.pending"))), 1)

    def test_exact_final_and_continuation(self):
        self.config("[agent]\nmax_total_tokens=742\n")
        self.assertIn("finished", self.submit(answer("fin", "length"), answer("ished")))
        self.submit(answer(""), answer("over", "length"), error="TaskTokenBudgetExceeded")
        self.config("[agent]\nmax_total_tokens=741\n")
        self.submit(answer("first", "length"), answer("last"), error="TaskTokenBudgetExceeded")

    def test_missing_or_incomplete_usage_stops_before_any_action(self):
        self.config("[agent]\nmax_total_tokens=371\n")
        for mode in ("missing", "partial", "underreported"):
            self.submit(mode, error="TaskTokenBudgetExceeded" if mode == "underreported" else "TaskUsageUnavailable")
            self.assertFalse((self.root / "unexpected").exists())
            self.assertFalse(list(self.sessions.glob("*.pending")))

    def test_serve_reset_and_report_failed_consumption(self):
        self.config("[agent]\nmax_total_tokens=371\n")
        self.model.requests, self.model.script = [], [write(), answer("ok")]
        row = '{"method":"run","params":{"events":true,"goal":"probe"}}\n'
        p = subprocess.run(self.base + ["serve"], cwd=self.root, env=self.env, text=True,
                           capture_output=True, timeout=15, input=row * 2)
        self.assertEqual(p.returncode, 0, p.stderr)
        usage, failed, failure, second, done, success = map(json.loads, p.stdout.splitlines())
        self.assertEqual(usage, second)
        self.assertEqual((failed["event"], failed["status"], failed["total"]), ("terminal", "error", 371))
        self.assertEqual((done["event"], done["status"], done["total"]), ("terminal", "success", 371))
        self.assertTrue(failed["usage_complete"] and done["usage_complete"])
        self.assertEqual((usage["event"], usage["total"], usage["cached"]), ("usage", 371, 123))
        self.assertTrue(failure["session_id"])
        self.assertEqual(failure, {"ok": False, "error": "TaskTokenBudgetExceeded",
                                   "session_id": failure["session_id"], "recovery_required": False})
        self.assertTrue(success["ok"])
        self.assertFalse((self.root / "unexpected").exists())

    def test_backend_deadline_and_disabled_defaults(self):
        self.config("[agent]\ntask_timeout_ms=600\n")
        started = time.monotonic()
        self.submit("slow", error="TaskTimeout")
        self.assertLess(time.monotonic() - started, 2.5)
        self.config()
        self.submit(answer("ok"))
        self.assertNotIn("max_tokens", self.requests[0])

    def test_mcp_discovery_can_retry_in_next_serve_task(self):
        self.config('[agent]\ntask_timeout_ms=900\n[mcp]\neager_limit=0\n'
                    '[[mcp.servers]]\nname="web"\ntransport="http"\n'
                    f'url="http://127.0.0.1:{self.model.server_port}/mcp"\n')
        search = batch(call("mcp_search", server="web"))
        self.model.requests, self.model.script = [], [search, search, answer("done")]
        prompt = '{"method":"run","params":{"goal":"search"}}\n'
        p = subprocess.run(self.base + ["serve"], cwd=self.root, env=self.env, text=True,
                           capture_output=True, timeout=10, input=prompt * 2, check=True)
        first, second = map(json.loads, p.stdout.splitlines())
        self.assertEqual(first.get("error"), "TaskTimeout")
        self.assertTrue(second["ok"])
        self.assertIn("mcp__web__late", results(self.model.requests[-1])[0])

    def test_new_turn_does_not_restart_the_task_clock(self):
        self.config("[agent]\ntask_timeout_ms=1600\n")
        first = batch(call("bash", command="sleep 1"))
        second = batch(call("bash", command="sleep 1"),
                       call("file_write", path="unexpected", content="blocked"))
        self.submit(first, second, error="TaskTimeout")
        self.assertFalse((self.root / "unexpected").exists())

    def test_shell_timeout_stops_next_tool_and_preserves_receipt(self):
        self.config("[agent]\ntask_timeout_ms=900\n[tools]\ntimeout_ms=0\n")
        started = time.monotonic()
        self.submit(batch(call("bash", command="sleep 4"),
                          call("file_write", path="unexpected", content="blocked")), error="TaskTimeout")
        self.assertLess(time.monotonic() - started, 3.5)
        self.assertFalse((self.root / "unexpected").exists())
        journal, = self.sessions.glob("*.pending")
        self.assertIn('"status":"error"', journal.read_text())
        self.assertNotIn("file_write", journal.read_text())


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
