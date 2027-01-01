#!/usr/bin/env python3
"""Offline regressions for CLI and TUI session forks."""
import fcntl
import json
import os
import pty
import select
import struct
import subprocess
import sys
import termios
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call, output_id, results
from p3_smoke import ScriptedModel, users


class ForkTests(agent_smoke.LoopbackTest):
    handler = ScriptedModel

    def setUp(self):
        super().setUp()
        self.model.requests, self.model.script = [], []
        self.model.frames = self.model.pause = None

    def cli(self, *args, cwd=None, expected=0):
        p = subprocess.run(self.base + list(args), cwd=cwd or self.root, env=self.env,
                           input="", text=True, capture_output=True, timeout=10)
        self.assertEqual(p.returncode, expected, p)
        return p

    def fork(self, source, cwd=None):
        requests = len(self.model.requests)
        p = self.cli("session", "fork", source.stem, cwd=cwd)
        self.assertEqual(len(self.model.requests), requests)
        self.assertRegex(p.stdout, r"^fork-\d+-[a-f0-9]+\n\Z")
        branch = self.sessions / (p.stdout.strip() + ".jsonl")
        self.assertFalse(source.samefile(branch))
        self.assertEqual(branch.stat().st_mode & 0o777, 0o600)
        self.assertFalse(branch.with_suffix(".pending").exists())
        self.assertFalse(branch.with_suffix(".outputs").exists())
        return branch

    def test_fork_copies_tool_pairs_without_replay_or_output_cache(self):
        (self.root / "build.log").write_text("line\n" * 2000 + "private-middle\n" + "line\n" * 2000)
        self.submit(batch(call("bash", command="echo once >> count; cat build.log")), answer("完成"))
        token = output_id(results(self.requests[-1])[0])
        source = self.logs["a"]
        before = source.read_bytes()
        branch = self.logs["b"] = self.fork(source)
        self.assertEqual(self.archive("b"), self.archive())
        lookup = batch(call("recall", output_id=token, query="private-middle"))
        self.submit(lookup, answer("child"), sid="b", goal="branch only")
        self.assertIn("unavailable", results(self.requests[-1])[-1])
        self.assertEqual(source.read_bytes(), before)
        child = branch.read_bytes()
        self.submit(lookup, answer("parent"), goal="source only")
        self.assertIn("private-middle", results(self.requests[-1])[-1])
        self.assertEqual(users(self.archive()), ["first goal", "source only"])
        self.assertEqual(users(self.archive("b")), ["first goal", "branch only"])
        self.assertEqual(branch.read_bytes(), child)
        self.assertEqual((self.root / "count").read_text(), "once\n")

    def test_explicit_fork_binds_to_current_physical_directory(self):
        self.submit(answer("old"))
        other, alias = self.root / "新目录", self.root / "alias"
        other.mkdir()
        alias.symlink_to(other, target_is_directory=True)
        source = self.logs["a"]
        before = source.read_bytes()
        self.logs["b"] = self.fork(source, alias)
        expected = self.archive()
        expected[0]["cwd"] = str(other.resolve())
        self.assertEqual(self.archive("b"), expected)
        self.model.script = [answer("continued")]
        self.cli("-c", "-e", "here", cwd=other)
        self.assertEqual(users(self.model.requests[-1]["messages"]), ["first goal", "here"])
        self.assertEqual(users(self.archive("b")), ["first goal", "here"])
        self.assertEqual(source.read_bytes(), before)

    def test_busy_and_pending_sources_require_resolution(self):
        self.submit(answer("saved"))
        source = self.logs["a"]
        entered, release = threading.Event(), threading.Event()
        self.model.pause = entered, release
        with ThreadPoolExecutor(1) as pool:
            active = pool.submit(self.submit, answer("advanced"), goal="update")
            try:
                self.assertTrue(entered.wait(5))
                p = self.cli("session", "fork", source.stem, expected=1)
                self.assertIn("SessionBusy", p.stderr)
            finally:
                release.set()
            active.result()

        self.config("[agent]\nmax_turns=1\n")
        self.submit(batch(call("bash", command="echo once >> count")), error="MaxTurnsExceeded")
        pending = source.with_suffix(".pending")
        before = pending.read_bytes()
        p = self.cli("session", "fork", source.stem, expected=1)
        self.assertIn("RecoveryRequired", p.stderr)
        self.assertEqual(pending.read_bytes(), before)
        self.assertFalse(list(self.sessions.glob("fork-*")))
        self.model.script = [answer("reconciled")]
        self.cli("--recover", source.stem, "-e", "verified")
        self.assertFalse(pending.exists())
        branch = self.fork(source)
        self.assertEqual(branch.read_bytes(), source.read_bytes())
        self.assertEqual((self.root / "count").read_text(), "once\n")

    def test_invalid_sources_create_no_branch(self):
        self.sessions.mkdir(parents=True)
        doc = self.sessions / "bad.jsonl"
        for content in (b"", b"invalid\n", b'{"role":"assistant"}', b'{"role":"tool"}\n'):
            doc.write_bytes(content)
            p = self.cli("session", "fork", doc.stem, expected=1)
            self.assertIn("InvalidSessionLog", p.stderr)
            self.assertEqual(doc.read_bytes(), content)
        for sid, err in (("../escape", "InvalidSessionId"), ("missing", "SessionNotFound")):
            self.assertIn(err, self.cli("session", "fork", sid, expected=1).stderr)
        doc.write_text('{"role":"user","content":"legacy"}\n{"role":"assistant","content":"ok"}\n')
        (self.sessions / "link.jsonl").symlink_to(doc)
        self.cli("session", "fork", "link", expected=1)
        self.assertFalse(list(self.sessions.glob("fork-*")))
        branch = self.fork(doc)
        first = json.loads(branch.read_text().splitlines()[0])
        self.assertEqual(first, dict(role="user", content="legacy", cwd=str(self.root.resolve())))
        self.assertFalse(self.model.requests)

    def test_tui_rejects_stale_fork_then_switches_to_branch(self):
        self.submit(answer("saved"))
        source = self.logs["a"]
        other = self.root / "other"
        other.mkdir()
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 36, 140, 0, 0))
            ui = subprocess.Popen(self.base + ["--resume", source.stem, "tui"], cwd=other,
                                  env=dict(self.env, TERM="xterm-256color"), stdin=slave, stdout=slave, stderr=slave)
        finally:
            os.close(slave)

        def wait_for(marker, line=None):
            if line is not None:
                os.write(master, line.encode() + b"\r")
            deadline = time.monotonic() + 8
            screen = bytearray()
            while marker not in screen:
                left = deadline - time.monotonic()
                if left <= 0 or not select.select([master], [], [], left)[0]:
                    self.fail(f"TUI missing {marker!r}: {screen[-240:]!r}")
                screen.extend(os.read(master, 65536))

        try:
            wait_for(b"Resumed session")
            wait_for(b"Use /fork", "/fork extra")
            self.submit(answer("outside-reply"), goal="outside")
            before = source.read_bytes()
            wait_for(b"SessionReloadRequired", "/fork")
            self.assertFalse(list(self.sessions.glob("fork-*")))
            wait_for(b"outside-reply", "/resume " + source.stem)
            wait_for(b"Forked session", "/fork")
            branch, = self.sessions.glob("fork-*.jsonl")
            self.logs["b"] = branch
            self.assertEqual(self.archive("b")[0]["cwd"], str(other.resolve()))
            self.model.script = [answer("branch-reply")]
            wait_for(b"branch-reply", "child")
            wait_for(b"\x1b[?1049l", "/exit")
            self.assertEqual(ui.wait(timeout=5), 0)
        finally:
            if ui.poll() is None:
                ui.kill()
                ui.wait()
        self.assertEqual(source.read_bytes(), before)
        self.assertEqual(users(self.archive("b")), ["first goal", "outside", "child"])
        self.assertEqual(self.archive("b")[-1]["content"], "branch-reply")


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
