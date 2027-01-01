#!/usr/bin/env python3
"""Offline recovery checks against the real CLI, including a crash during a shell call."""
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

sys.dont_write_bytecode = True
from agent_smoke import Model, answer, batch, call


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="scoot-recovery-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.sessions = self.home / "state" / "sessions"
        self.cmd = [str(BINARY), "--scoot-home", str(self.home), "--no-stream"]
        self.options = dict(cwd=self.root, env={"HOME": tmp.name, "PATH": os.defpath},
                            text=True, stdin=subprocess.DEVNULL)
        self.model = ThreadingHTTPServer(("127.0.0.1", 0), Model)
        self.addCleanup(self.model.server_close)
        worker = threading.Thread(target=self.model.serve_forever, args=(0.05,), daemon=True)
        worker.start()
        self.addCleanup(worker.join)
        self.addCleanup(self.model.shutdown)
        self.configure(turns=1)

    def configure(self, turns):
        (self.home / "config.toml").write_text(
            f'[backend]\nbase_url="http://127.0.0.1:{self.model.server_port}/v1"\nmodel="mock"\n'
            f'[agent]\nmax_turns={turns}\n[skills]\nenabled=false\n'
            '[tools]\ncache_outputs=false\n[audit]\nto_file=false\n'
        )

    def cli(self, *args, script=(), success=True):
        self.model.requests, self.model.script = [], list(script)
        p = subprocess.run(self.cmd + list(args), capture_output=True, timeout=15, **self.options)
        self.assertGreaterEqual(p.returncode, 0, p)
        self.assertEqual(p.returncode == 0, success, p)
        self.assertEqual(len(self.model.requests), len(script), p)
        return p

    def receipts(self, pending):
        self.assertEqual(pending.stat().st_mode & 0o777, 0o600)
        self.assertIn(pending.stem, self.cli("recover", "list").stdout)
        text = self.cli("recover", "show", pending.stem).stdout
        for private in ("private-argument", "private-output", "private-goal"):
            self.assertNotIn(private, pending.read_text() + text)
        rows = [json.loads(line) for line in text.splitlines()]
        return {row["seq"]: row for row in rows}

    def test_completed_calls_survive_turn_limit_and_resume(self):
        self.cli("-e", "start", script=[answer("previous reply")])
        doc, = self.sessions.glob("*.jsonl")
        before = doc.read_bytes()
        (self.root / "fixture").write_text("private-output")
        calls = batch(call("bash", command="echo private-argument >> count; cat fixture"),
                      call("file_read", path="missing.txt"))
        failed = self.cli("--resume", doc.stem, "-e", "private-goal", script=[calls], success=False)
        self.assertIn("MaxTurnsExceeded", failed.stderr)
        pending = doc.with_suffix(".pending")
        rows = self.receipts(pending)
        self.assertEqual([(r["tool"], r["status"]) for r in rows.values()],
                         [("bash", "returned"), ("file_read", "error")])
        self.cli("--resume", doc.stem, "-e", "retry", success=False)
        self.cli("-c", "-e", "retry", success=False)
        self.assertEqual(doc.read_bytes(), before)
        self.cli("--recover", doc.stem, "-e", "verified", script=[answer("reconciled")])
        request, = self.model.requests
        self.assertFalse(request.get("tools"))
        self.assertIn("previous reply", str(request["messages"]))
        self.assertIn("returned", str(request["messages"]))
        self.assertNotIn("private-", str(request["messages"]))
        self.assertTrue(doc.read_bytes().startswith(before))
        self.assertEqual(json.loads(doc.read_text().splitlines()[-1])["content"], "reconciled")
        self.assertFalse(pending.exists())
        self.assertEqual((self.root / "count").read_text(), "private-argument\n")

    def test_interrupted_first_turn_is_unknown_and_never_replayed(self):
        self.model.requests = []
        self.model.script = [batch(call("bash", command="echo $$ > tool-pid; echo once >> count; exec sleep 30"))]
        count = self.root / "count"
        with subprocess.Popen(self.cmd + ["-e", "start"], start_new_session=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, **self.options) as p:
            try:
                deadline = time.monotonic() + 10
                while p.poll() is None and time.monotonic() < deadline:
                    if count.exists() and count.stat().st_size > 0:
                        break
                    time.sleep(0.02)
                self.assertTrue(count.exists(), "tool never started")
                pending, = self.sessions.glob("*.pending")
                self.assertEqual(self.receipts(pending)[1]["status"], "unknown")
                for args in (("recover", "ack", pending.stem), ("--recover", pending.stem, "-e", "verified")):
                    failure = self.cli(*args, success=False)
                    self.assertIn("RecoveryBusy", failure.stderr)
            finally:
                if p.poll() is None:
                    os.killpg(p.pid, signal.SIGKILL)
                # SIGKILL cannot be forwarded to the separate tool group.
                pid_file = self.root / "tool-pid"
                if pid_file.exists() and pid_file.read_text().strip().isdigit():
                    pid = int(pid_file.read_text())
                    try:
                        if pid > 1 and os.getpgid(pid) == pid and pid != os.getpgrp():
                            os.killpg(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                p.communicate(timeout=5)
        self.assertEqual(p.returncode, -signal.SIGKILL)
        self.assertFalse(list(self.sessions.glob("*.jsonl")))
        row, = self.receipts(pending).values()
        self.assertEqual((row["tool"], row["status"]), ("bash", "unknown"))
        args = ["--recover", pending.stem, "-e", "verified side effects"]
        self.cli(*args, script=[batch(call("bash", command="echo twice >> count"))], success=False)
        self.assertFalse(self.model.requests[0].get("tools"))
        self.assertTrue(pending.exists())
        self.assertFalse(list(self.sessions.glob("*.jsonl")))
        self.cli(*args, script=[answer("recorded")])
        self.assertIn("unknown", str(self.model.requests[0]["messages"]))
        self.assertEqual(count.read_text(), "once\n")
        self.assertTrue(pending.with_suffix(".jsonl").is_file())
        self.assertFalse(pending.exists())

    def test_save_failure_preserves_receipts_until_offline_ack(self):
        self.configure(turns=3)
        self.cli("-e", "start", script=[batch(call("bash", command="true")), answer("saved")])
        self.assertFalse(list(self.sessions.glob("*.pending")))
        doc, = self.sessions.glob("*.jsonl")
        before = doc.read_bytes()
        doc.chmod(0o400)
        try:
            p = self.cli("--resume", doc.stem, "--readonly", "-e", "read", success=False,
                         script=[batch(call("file_write", path="blocked", content="no")), answer("done")])
            self.assertEqual(p.returncode, 3, p)
            pending = doc.with_suffix(".pending")
            row, = self.receipts(pending).values()
            self.assertEqual(row["status"], "denied")
            self.assertFalse((self.root / "blocked").exists())
            self.cli("recover", "ack", doc.stem)
            self.assertFalse(pending.exists())
            self.assertEqual(doc.read_bytes(), before)
        finally:
            doc.chmod(0o600)

    def test_unsafe_or_malformed_receipts_do_not_reach_the_model(self):
        self.sessions.mkdir(parents=True)
        pending = self.sessions / "test.pending"
        target = self.root / "other"
        target.write_text("private-output")
        pending.symlink_to(target)
        self.cli("recover", "show", "test", success=False)
        self.cli("recover", "ack", "test", success=False)
        self.cli("recover", "ack", "../test", success=False)
        self.assertTrue(pending.is_symlink())
        pending.unlink()
        os.link(target, pending)
        self.cli("recover", "ack", "test", success=False)
        self.assertEqual(target.read_text(), "private-output")
        pending.unlink()
        for content in ("x" * (1024 * 1024 + 1), "{}\n"):
            pending.write_text(content)
            self.cli("--recover", "test", "-e", "verified", success=False)
            self.cli("recover", "show", "test", success=False)
            self.cli("recover", "ack", "test", success=False)
            self.assertTrue(pending.exists())
        pending.write_text('{"session_id":')
        self.cli("--recover", "test", "-e", "verified", success=False)
        self.cli("recover", "ack", "test")
        self.assertFalse(pending.exists())

    def test_recovery_requires_verification_and_preserves_log_on_save_error(self):
        self.cli("-e", "start", script=[answer("previous reply")])
        doc, = self.sessions.glob("*.jsonl")
        self.cli("--resume", doc.stem, "-e", "run", success=False,
                 script=[batch(call("bash", command="exit 7"))])
        pending = doc.with_suffix(".pending")
        self.assertEqual(self.receipts(pending)[1]["code"], 7)
        self.cli("--recover", doc.stem, success=False)
        self.cli("--recover", doc.stem, "--resume", doc.stem, "-e", "verify", success=False)
        before = doc.read_bytes(), pending.read_bytes()
        doc.chmod(0o400)
        try:
            p = self.cli("--recover", doc.stem, "-e", "verified", success=False, script=[answer("done")])
            self.assertEqual(p.returncode, 3, p)
            self.assertIn("recover show", p.stderr)
            self.assertEqual(before, (doc.read_bytes(), pending.read_bytes()))
        finally:
            doc.chmod(0o600)

    def test_occupied_journal_before_dispatch_prevents_side_effects(self):
        self.cli("-e", "start", script=[answer("previous reply")])
        doc, = self.sessions.glob("*.jsonl")
        before = doc.read_bytes()
        pending = doc.with_suffix(".pending")
        reply = Model.do_POST

        def concurrent_run(handler):
            pending.write_bytes(b"another writer")
            reply(handler)

        with patch.object(Model, "do_POST", concurrent_run):
            p = self.cli("--resume", doc.stem, "-e", "run", success=False,
                         script=[batch(call("file_write", path="blocked", content="no"))])
        self.assertIn("RecoveryRequired", p.stderr)
        self.assertFalse((self.root / "blocked").exists())
        self.assertEqual(pending.read_bytes(), b"another writer")
        self.assertEqual(doc.read_bytes(), before)

    def test_serve_progress_is_explicit_and_metadata_only(self):
        self.configure(turns=3)
        self.model.requests = []
        self.model.script = [batch(call("context_compact", summary="private-summary"),
                                   call("bash", command="echo private-output")),
                             answer("done"), answer("normal")]
        reqs = [{"method": "run", "params": {"goal": "private-goal", "events": True}},
                {"method": "run", "params": {"goal": "another"}}]
        options = self.options.copy()
        del options["stdin"]
        p = subprocess.run(self.cmd + ["serve"], capture_output=True, timeout=15, **options,
                           input="".join(json.dumps(r) + "\n" for r in reqs))
        self.assertEqual(p.returncode, 0, p)
        self.assertNotIn("private-", p.stdout)
        self.assertFalse(any(req["stream"] for req in self.model.requests))
        rows = [json.loads(line) for line in p.stdout.splitlines()]
        self.assertEqual([r.get("event") for r in rows],
                         ["usage", "tool_result", "tool_result", "compacted", "usage", "terminal", None, None], p)
        self.assertEqual(rows[2]["receipt"]["code"], 0)
        self.assertEqual(rows[2]["receipt"]["session_id"], rows[-2]["session_id"])
        self.assertEqual(rows[4]["total"], 742)
        self.assertEqual(rows[5], {"event": "terminal", "status": "success", "total": 742,
                                   "usage_complete": True, "cached_known": True})
        self.assertEqual([r["reply"] for r in rows[-2:]], ["done", "normal"])
        self.assertFalse(list(self.sessions.glob("*.pending")))


if __name__ == "__main__":
    BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
