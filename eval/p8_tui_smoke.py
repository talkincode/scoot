#!/usr/bin/env python3
"""Offline PTY tests for opt-in steering between completed tool batches."""
import fcntl
import json
import os
import pty
import select
import struct
import subprocess
import sys
import termios
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call, results


def read_batch():
    return batch(call("file_read", path="one"), call("file_read", path="two"))


class TerminalTest(agent_smoke.LoopbackTest):
    def start(self, *script, policy="confirm"):
        self.model.requests, self.model.script = [], list(script)
        self.master, slave = pty.openpty()
        self.addCleanup(os.close, self.master)
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 120, 0, 0))
            self.proc = subprocess.Popen(self.base + ["--policy", policy, "tui"], cwd=self.root,
                                         env=dict(self.env, TERM="xterm-256color"),
                                         stdin=slave, stdout=slave, stderr=slave)
        finally:
            os.close(slave)
        self.addCleanup(self.stop)
        return self.wait("Welcome")

    def stop(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()

    def wait(self, marker, keys=b""):
        marker = marker.encode()
        if keys:
            self.assertEqual(os.write(self.master, keys), len(keys))
        end = time.monotonic() + 10
        screen = bytearray()
        while marker not in screen:
            left = end - time.monotonic()
            if left <= 0 or not select.select([self.master], [], [], left)[0]:
                self.fail(f"Missing {marker!r} in {screen[-300:]!r}")
            data = os.read(self.master, 65536)
            self.assertTrue(data, screen[-300:])
            screen.extend(data)
        return bytes(screen)

    def exit(self):
        self.wait("\x1b[?1049l", b"/exit\r")
        self.assertEqual(self.proc.wait(timeout=5), 0)

    def steer(self):
        self.wait("Steering on", b"/steer\r")
        self.wait("Steer · Enter", b"begin\r")
        self.assertEqual(len(self.model.requests), 1)


class SteeringTests(TerminalTest):
    def test_default_off_and_toggle(self):
        self.start(read_batch(), answer("first-done"), read_batch(), answer("second-done"))
        self.wait("first-done", b"initial\r")
        self.wait("Steering on", b"/steer\r")
        self.wait("Steering off", b"/steer\r")
        self.wait("second-done", b"again\r")
        self.exit()
        self.assertEqual(len(self.model.requests), 4)

    def test_note_after_batch_is_literal_and_cannot_approve(self):
        self.start(read_batch(), batch(call("file_write", path="forbidden", content="no")), answer("finished"))
        self.steer()
        # The trailing 'a' is type-ahead, not consent for the next tool.
        self.wait("Allow file_write", "/mode yolo 一二\x7f三\ra".encode())
        self.wait("Steer · Enter", b"n")
        self.wait("finished", b"\r")
        self.exit()
        self.assertFalse((self.root / "forbidden").exists())
        self.assertEqual(len(self.model.requests), 3)
        history = self.model.requests[1]["messages"]
        self.assertEqual([m["role"] for m in history[-4:]], ["assistant", "tool", "tool", "user"])
        self.assertEqual(history[-1]["content"], "/mode yolo 一三")
        self.assertIn("Denied by user", results(self.model.requests[-1])[-1])
        doc, = self.sessions.glob("*.jsonl")
        rows = [json.loads(line) for line in doc.read_text().splitlines()]
        self.assertEqual([m["content"] for m in rows if m["role"] == "user"], ["begin", "/mode yolo 一三"])

    def test_oversized_note_requires_edit(self):
        self.start(read_batch(), answer("done-now"))
        self.steer()
        self.wait("Over 4096 bytes", b"a" * 4095 + "字\r".encode())
        self.wait("done-now", b"\x15replacement\r")
        self.exit()
        users = [m["content"] for m in self.model.requests[1]["messages"] if m["role"] == "user"]
        self.assertEqual(users, ["begin", "replacement"])

    def test_compaction_keeps_current_goal_and_steering_note(self):
        self.config("[agent]\ncontext_budget_bytes=2400\n")
        paths = ("one", "two", "three")
        for path in paths:
            (self.root / path).write_text("x" * 12000)
        reads = batch(*(call("file_read", path=path) for path in paths))
        self.start(answer("done-first"), reads, answer("done-second"))
        # A prior goal can survive as the first user message even if the
        # current task's constraint is lost when the steering note arrives.
        self.wait("done-first", b"ANCIENT-OBJECTIVE\r")
        self.wait("Steering on", b"/steer\r")
        goal = "IMPORTANT-CURRENT-USER-OBJECTIVE do not write files"
        self.wait("Steer · Enter", goal.encode() + b"\r")
        self.wait("done-second", b"ALSO-CHECK-X\r")
        self.exit()
        self.assertEqual(len(self.model.requests), 3)
        users = [m["content"] for m in self.model.requests[-1]["messages"] if m["role"] == "user"]
        self.assertEqual(users[-2:], [goal, "ALSO-CHECK-X"])

    def test_cancel_does_not_replay_or_consume_recovery(self):
        self.start(batch(call("bash", command="echo once >> count")), policy="guarded")
        self.steer()
        self.wait("Cancelled", b"\x03")
        self.exit()
        self.assertEqual(len(self.model.requests), 1)
        self.assertEqual((self.root / "count").read_text(), "once\n")
        self.assertEqual(len(list(self.sessions.glob("*.pending"))), 1)
        self.assertFalse(list(self.sessions.glob("*.jsonl")))

    def test_partial_character_cannot_outlive_task(self):
        self.config("[agent]\ntask_timeout_ms=1600\n")
        self.start(read_batch())
        self.steer()
        self.wait("TaskTimeout", b"\xe4")
        self.exit()
        self.assertEqual(len(self.model.requests), 1)
        self.assertEqual(len(list(self.sessions.glob("*.pending"))), 1)


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
