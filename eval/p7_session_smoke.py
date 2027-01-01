#!/usr/bin/env python3
"""CLI regressions for validating tool batches before session reuse."""
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call


class SessionTests(agent_smoke.LoopbackTest):
    def cli(self, *args, script=(), error=None):
        self.model.requests, self.model.script = [], list(script)
        p = subprocess.run(self.base + ["--no-stream", *args], cwd=self.root, env=self.env,
                           input="", text=True, capture_output=True, timeout=15)
        self.assertEqual(p.returncode, 1 if error else 0, p)
        self.assertEqual(len(self.model.requests), len(script))
        if error:
            self.assertIn(error, p.stderr)
            self.assertFalse(p.stdout)
        return p.stdout.strip()

    def save_batch(self):
        self.submit(batch(call("bash", command="echo once >> count"),
                          call("file_read", path="missing")), answer("done"))
        return self.logs["a"]

    def damage(self, doc):
        rows = self.archive()
        rows[3]["tool_call_id"] = "wrong"
        data = "".join(json.dumps(m) + "\n" for m in rows).encode()
        doc.write_bytes(data)
        return data

    def test_no_replay_or_fork_from_bad_receipts(self):
        doc = self.save_batch()
        before = self.damage(doc)
        for args in (("session", "show", doc.stem), ("session", "fork", doc.stem),
                     ("--resume", doc.stem, "-e", "continue")):
            with self.subTest(command=args[0:2]):
                self.cli(*args, error="InvalidSessionLog")
        self.assertEqual(doc.read_bytes(), before)
        self.assertEqual(list(self.sessions.glob("*.jsonl")), [doc])
        self.assertFalse(list(self.sessions.glob("*.pending")))
        self.assertEqual((self.root / "count").read_text(), "once\n")

    def test_list_and_continue_skip_unpaired_history(self):
        self.submit(answer("old"), sid="old", goal="valid history")
        old = self.logs["old"]
        os.utime(old, (1, 1))
        doc = self.save_batch()
        before = self.damage(doc)
        listed = self.cli("sessions")
        self.assertNotIn(doc.stem, listed)
        self.assertIn(old.stem, listed)
        self.cli("-c", "-e", "continue", script=[answer("ok")])
        users = [m["content"] for m in self.model.requests[0]["messages"] if m["role"] == "user"]
        self.assertEqual(users, ["valid history", "continue"])
        self.assertEqual(doc.read_bytes(), before)

    def test_recover_keeps_receipts_and_invalid_transcript(self):
        doc = self.save_batch()
        self.config("[agent]\nmax_turns=1\n")
        self.submit(batch(call("file_read", path="count")), error="MaxTurnsExceeded")
        pending = doc.with_suffix(".pending")
        receipts = pending.read_bytes()
        before = self.damage(doc)
        self.cli("--recover", doc.stem, "-e", "verify", error="InvalidSessionLog")
        self.assertEqual(doc.read_bytes(), before)
        self.assertEqual(pending.read_bytes(), receipts)
        self.assertEqual((self.root / "count").read_text(), "once\n")

    def test_valid_batches_can_reuse_ids_without_replaying_tools(self):
        doc = self.save_batch()
        self.submit(batch(call("file_read", path="count")), answer("next"))
        self.assertIn(doc.stem, self.cli("sessions"))
        before = doc.read_bytes()
        branch = self.cli("session", "fork", doc.stem)
        self.cli("--resume", branch, "-e", "continue", script=[answer("ok")])
        ids = [m["tool_call_id"] for m in self.model.requests[0]["messages"] if m["role"] == "tool"]
        self.assertEqual(ids, ["c0", "c1", "c0"])
        self.assertEqual(doc.read_bytes(), before)
        self.assertEqual((self.root / "count").read_text(), "once\n")


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
