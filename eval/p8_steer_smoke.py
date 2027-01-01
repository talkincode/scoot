#!/usr/bin/env python3
"""Offline checks for optional, batch-boundary steering on the serve protocol."""
import json
import select
import subprocess
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call
from p4_smoke import Handler, OVERFLOW, UNAVAILABLE

START = {"method": "run", "params": {"goal": "initial", "events": True, "steer": True}}
CONTINUE = {"method": "continue"}
CANCEL = {"method": "cancel"}
READ = batch(call("file_read", path="note"))
WRITE = batch(call("bash", command="echo once >> count"))


def note(text):
    return {"method": "steer", "params": {"text": text}}


def lines(*messages):
    return b"".join(json.dumps(m).encode() + b"\n" for m in messages)


class ServeTest(agent_smoke.LoopbackTest):
    handler = Handler

    def setUp(self):
        super().setUp()
        self.model.requests, self.model.script, self.model.times = [], [], []
        self.requests = self.model.requests
        (self.root / "note").write_text("evidence")

    def start(self, *script):
        self.model.script = list(script)
        p = subprocess.Popen(self.base + ["serve"], cwd=self.root, env=self.env, bufsize=0,
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.close, p)
        return p

    @staticmethod
    def close(p):
        if p.poll() is None:
            p.kill()
        if p.stdin and p.stdin.closed:
            p.stdin = None  # Python 3.12 tries to flush an already closed control pipe.
        p.communicate(timeout=5)

    def run_script(self, script, *commands):
        p = self.start(*script)
        out, err = p.communicate(lines(*commands), timeout=12)
        self.assertEqual(p.returncode, 0, err)
        return [json.loads(line) for line in out.splitlines()]

    def row(self, p):
        self.assertTrue(select.select([p.stdout], [], [], 5)[0], "no flushed response")
        return json.loads(p.stdout.readline())


class SteeringTests(ServeTest):
    def test_live_input_follows_the_whole_batch_and_survives_resume(self):
        p = self.start(batch(call("bash", command="echo once >> count"), call("file_read", path="note")),
                       answer("done"), answer("next"))
        p.stdin.write(lines(START))
        events = [self.row(p) for _ in range(4)]
        self.assertEqual([e["event"] for e in events], ["usage", "tool_result", "tool_result", "steer"])
        self.assertEqual(events[-1], {"event": "steer", "turn": 1})
        self.assertEqual(len(self.requests), 1)
        self.assertEqual((self.root / "count").read_text(), "once\n")
        p.stdin.write(lines(note("追加 private-note")))
        final = [self.row(p) for _ in range(3)]
        self.assertTrue(final[-1]["ok"])
        self.assertNotIn("private-note", json.dumps(final))
        msgs = self.requests[1]["messages"]
        self.assertEqual([m["role"] for m in msgs[-4:]], ["assistant", "tool", "tool", "user"])
        self.assertEqual(msgs[-1]["content"], "追加 private-note")
        self.assertIn("evidence", msgs[-2]["content"])
        sid = final[-1]["session_id"]
        archived = [json.loads(x) for x in (self.sessions / (sid + ".jsonl")).read_text().splitlines()]
        self.assertEqual([m["content"] for m in archived if m["role"] == "user"], ["initial", "追加 private-note"])
        subprocess.run(self.base + ["--resume", sid, "--no-stream", "-e", "continue"],
                       cwd=self.root, env=self.env, check=True, input=b"", capture_output=True, timeout=10)
        self.assertEqual(self.requests[2]["messages"][-3]["content"], "追加 private-note")
        self.assertEqual((self.root / "count").read_text(), "once\n")

    def test_opt_in_only_and_pipelined_controls(self):
        normal = {"method": "run", "params": {"goal": "normal"}}
        steer = {"method": "run", "params": {"goal": "with notes", "steer": True}}
        rows = self.run_script([READ, answer("one"), READ, READ, answer("two"), answer("three")],
                               normal, steer, CONTINUE, note("  "), normal)
        self.assertEqual([r.get("event", r.get("reply")) for r in rows],
                         ["one", "steer", "steer", "two", "three"])
        self.assertEqual([m["content"] for m in self.requests[4]["messages"] if m["role"] == "user"],
                         ["with notes"])

    def test_retries_and_continuations_do_not_ask_twice(self):
        rows = self.run_script([READ, UNAVAILABLE, answer("one", "length"), answer("two")],
                               START, note("extra"))
        self.assertTrue(rows[-1]["ok"])
        self.assertEqual([e.get("event") for e in rows].count("steer"), 1)
        for request in self.requests[1:]:
            self.assertEqual([m["content"] for m in request["messages"]].count("extra"), 1)

    def test_compaction_keeps_newest_tool_batch_and_note(self):
        self.config(window=32768)
        task = batch(call("bash", command="echo once >> count; echo evidence; head -c 12000 /dev/zero | tr '\\0' x"))
        rows = self.run_script([task, OVERFLOW, answer("done")], START, note("now verify"))
        self.assertTrue(rows[-1]["ok"], rows)
        messages = self.requests[2]["messages"]
        self.assertEqual([m["role"] for m in messages[-3:]], ["assistant", "tool", "user"])
        self.assertEqual(messages[-1]["content"], "now verify")
        self.assertIn("evidence", messages[-2]["content"])
        self.assertEqual((self.root / "count").read_text(), "once\n")

    def test_compaction_retains_earlier_constraints_in_the_same_task(self):
        self.config("[agent]\ncontext_budget_bytes=2400\n")
        paths = ("one", "two", "three")
        for path in paths:
            (self.root / path).write_text("x" * 12000)
        reads = batch(*(call("file_read", path=path) for path in paths))
        rows = self.run_script([READ, reads, answer("done")], START, note("do not write"), note("check again"))
        self.assertTrue(rows[-1]["ok"], rows)
        self.assertIn("compacted", [r.get("event") for r in rows])
        self.assertEqual([m["content"] for m in self.requests[2]["messages"] if m["role"] == "user"],
                         ["initial", "do not write", "check again"])

    def test_cancel_keeps_receipts_and_next_run_is_independent(self):
        rows = self.run_script([WRITE, answer("fresh")], START, CANCEL,
                               {"method": "run", "params": {"goal": "new"}})
        pending, = self.sessions.glob("*.pending")
        self.assertEqual(rows[-2], {"ok": False, "error": "Cancelled",
                                    "session_id": pending.stem, "recovery_required": True})
        self.assertEqual(rows[-1]["reply"], "fresh")
        self.assertEqual(len(self.requests), 2)
        self.assertEqual(len(list(self.sessions.glob("*.pending"))), 1)
        self.assertEqual((self.root / "count").read_text(), "once\n")

    def test_malformed_or_closed_control_stream_stops(self):
        for control in (note("x" * 4097), note("bad\x00value"), note(7), {"method": "approve"}, None):
            with self.subTest(control=type(control)):
                self.requests.clear()
                rows = self.run_script([READ], START, *([] if control is None else [control]))
                self.assertEqual(rows[-1].get("error"), "Cancelled" if control is None else "InvalidSteering")
                self.assertEqual(len(self.requests), 1)

    def test_no_prompt_after_last_allowed_turn_or_exhausted_tokens(self):
        for config, err in (("max_turns=1", "MaxTurnsExceeded"), ("max_total_tokens=371", "TaskTokenBudgetExceeded")):
            self.config("[agent]\n" + config + "\n")
            rows = self.run_script([READ], START)
            self.assertEqual(rows[-1]["error"], err)
            self.assertNotIn("steer", [e.get("event") for e in rows])

    def test_unterminated_control_is_never_a_new_request(self):
        p = self.start(READ, answer("stray"))
        stray = {"method": "run", "params": {"goal": "stray"}}
        out, err = p.communicate(lines(START, stray)[:-1], timeout=10)
        self.assertEqual(p.returncode, 0, err)
        rows = [json.loads(line) for line in out.splitlines()]
        self.assertEqual(rows[-1]["error"], "Cancelled")
        self.assertEqual(len(self.requests), 1)

    def test_deadline_includes_incomplete_control_line(self):
        self.config("[agent]\ntask_timeout_ms=1200\n")
        p = self.start(READ)
        p.stdin.write(lines(START))
        self.assertEqual([self.row(p)["event"] for _ in range(3)], ["usage", "tool_result", "steer"])
        p.stdin.write(b'{"method":"ste')
        self.assertEqual(self.row(p)["status"], "error")
        self.assertEqual(self.row(p)["error"], "TaskTimeout")
        self.assertEqual(len(self.requests), 1)


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
