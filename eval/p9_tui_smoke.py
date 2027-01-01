#!/usr/bin/env python3
"""Exercise raw terminal input with live processes, loopback HTTP and stdio MCP."""
import json
import os
import select
import sys
import threading
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call, results
from p8_tui_smoke import TerminalTest, read_batch

BEGIN, END = b"\x1b[200~", b"\x1b[201~"
WRITE = call("file_write", path="second", content="unexpected")


class Model(agent_smoke.Model):
    def do_POST(self):
        mode = self.server.mode
        if mode == "model" or mode == "retry":
            self.rfile.read(int(self.headers["Content-Length"]))
            self.server.mode = None
            if mode == "retry":
                self.send_response(429)
                self.send_header("Retry-After", "4")
                self.send_header("Content-Length", "0")
                self.end_headers()
            self.server.started.set()
            self.server.release.wait(10)
        else:
            super().do_POST()

    def do_GET(self):
        self.server.started.set()
        self.server.release.wait(10)


class TerminalTests(TerminalTest):
    handler = Model

    def setUp(self):
        super().setUp()
        self.model.mode = None
        self.model.started = threading.Event()
        self.model.release = threading.Event()
        self.addCleanup(self.model.release.set)

    def until(self, seen, timeout=6):
        end = time.monotonic() + timeout
        while not seen():
            self.assertLess(time.monotonic(), end, "blocked before cancellation")
            if select.select([self.master], [], [], .03)[0]:
                self.assertTrue(os.read(self.master, 65536))

    def interrupt(self):
        started = time.monotonic()
        self.wait("Cancelled", b"\x03")
        self.assertLess(time.monotonic() - started, 2.5)
        self.assertIsNone(self.proc.poll())

    def cancel_bash(self, steer):
        self.start(batch(call("bash", command="touch started; sleep 0.7; touch finished"), WRITE),
                   answer("unwanted"), policy="guarded")
        if steer:
            self.wait("Steering on", b"/steer\r")
        os.write(self.master, b"go\r")
        self.until((self.root / "started").exists)
        self.interrupt()
        self.exit()
        time.sleep(.8)
        self.assertFalse((self.root / "finished").exists())
        self.assertFalse((self.root / "second").exists())
        self.assertEqual(len(self.model.requests), 1)
        pending, = self.sessions.glob("*.pending")
        self.assertIn("unknown", pending.read_text())
        self.assertFalse(list(self.sessions.glob("*.jsonl")))

    def test_bash_process_group(self):
        self.cancel_bash(False)

    def test_bash_process_group_with_steering(self):
        self.cancel_bash(True)

    def cancel_model(self, mode):
        self.model.mode = mode
        self.start(answer("still-alive"))
        os.write(self.master, b"obsolete\r")
        self.until(self.model.started.is_set)
        if mode == "retry":
            time.sleep(.12)
        self.interrupt()
        self.wait("still-alive", b"fresh\r")
        self.exit()
        self.assertEqual(len(self.model.requests), 1)
        self.assertNotIn("obsolete", str(self.model.requests[0]))
        self.assertFalse(list(self.sessions.glob("*.pending")))

    def test_stalled_model(self):
        self.cancel_model("model")

    def test_retry_after(self):
        self.cancel_model("retry")

    def test_stalled_http_tool(self):
        url = f"http://127.0.0.1:{self.model.server_port}/hang"
        self.start(batch(call("http_request", method="GET", url=url), WRITE), policy="guarded")
        os.write(self.master, b"fetch\r")
        self.until(self.model.started.is_set)
        self.interrupt()
        self.exit()
        self.assertFalse((self.root / "second").exists())
        self.assertEqual(len(list(self.sessions.glob("*.pending"))), 1)

    def test_stdio_mcp_reconnects_after_cancellation(self):
        fixture = self.root / "mcp.py"
        fixture.write_text(Path(__file__).with_name("mcp_fixture.py").read_text().replace(
            "call_count += 1", """call_count += 1
            if not os.path.isfile("started"):
                with open("started", "w") as f:
                    f.write(str(os.getpid()))
                import time
                time.sleep(15)"""))
        self.config(f'[[mcp.servers]]\nname="demo"\ncommand={json.dumps(sys.executable)}\n'
                    f'args=[{json.dumps(str(fixture))}]\nallowed_tools=["add"]\n')
        add = call("mcp__demo__add", a=4, b=5)
        self.start(batch(add, WRITE), batch(add), answer("second-ok"), policy="guarded")
        os.write(self.master, b"first\r")
        self.until((self.root / "started").exists)
        self.interrupt()
        self.assertFalse((self.root / "second").exists())
        with self.assertRaises(ProcessLookupError):
            os.kill(int((self.root / "started").read_text()), 0)
        self.wait("Cleared", b"/clear\r")
        self.wait("second-ok", b"new\r")
        self.exit()
        self.assertIn("sum=9", results(self.model.requests[-1])[-1])
        self.assertEqual(len(list(self.sessions.glob("*.pending"))), 1)

    def paste(self, steering):
        screen = self.start(*([read_batch()] if steering else []), answer("done-paste"))
        self.assertIn(b"\x1b[?2004h", screen)
        if steering:
            self.steer()
        os.write(self.master, BEGIN[:4])
        time.sleep(.06)
        self.wait("four", BEGIN[4:] + "一\rtwo\r\n三\nfour".encode() + END)
        self.assertEqual(len(self.model.requests), int(steering))
        self.wait("done-paste", b"\r")
        self.assertEqual(len(self.model.requests), int(steering) + 1)
        self.assertEqual(self.model.requests[-1]["messages"][-1]["content"], "一\ntwo\n三\nfour")
        self.assertIn(b"\x1b[?2004l", self.wait("\x1b[?1049l", b"/exit\r"))
        self.assertEqual(self.proc.wait(timeout=5), 0)

    def test_paste(self):
        self.paste(False)

    def test_paste_into_steering(self):
        self.paste(True)

    def test_paste_cannot_grant_permission_even_across_prompt(self):
        self.start(batch(WRITE), answer("denied-ok"))
        self.wait("Allow file_write", b"begin\rya\r" + BEGIN + b"a")
        self.wait("denied-ok", b"y\r" + END + BEGIN + b"YES\ra\n" + END + b"n")
        self.exit()
        self.assertFalse((self.root / "second").exists())
        self.assertIn("Denied by user", results(self.model.requests[-1])[-1])

    def test_typeahead_waits_for_tool_boundary(self):
        self.start(batch(call("bash", command="touch started; sleep .3; touch done")),
                   answer("queued-ok"), policy="guarded")
        self.wait("Steering on", b"/steer\r")
        os.write(self.master, b"initial\r")
        self.until((self.root / "started").exists)
        self.wait("queued-ok", BEGIN + b"extra\r\nline" + END + b"\r")
        self.exit()
        self.assertTrue((self.root / "done").exists())
        self.assertEqual(self.model.requests[-1]["messages"][-1], {"role": "user", "content": "extra\nline"})

    def test_oversized_paste_is_atomic(self):
        self.start(answer("safe-replacement"))
        self.wait("Invalid paste", BEGIN + b"a" * (1 << 20) + b"b\r" + END + b"\r")
        self.assertFalse(self.model.requests)
        self.wait("safe-replacement", b"\x15small\r")
        self.exit()
        self.assertEqual(self.model.requests[0]["messages"][-1]["content"], "small")

    def test_opening_marker_expires_without_running_pasted_command(self):
        self.config("[agent]\ntask_timeout_ms=1400\n")
        self.start(read_batch())
        self.steer()
        self.wait("TaskTimeout", BEGIN[:4])
        self.wait("Cleared", BEGIN[4:] + b"/exit\r" + END + b"/clear\r")
        self.exit()
        self.assertEqual(len(self.model.requests), 1)

    def test_cancel_approval_aborts_batch(self):
        self.start(batch(WRITE, call("file_read", path="one")), answer("unused"))
        self.wait("Allow file_write", b"begin\r")
        self.interrupt()
        self.exit()
        self.assertFalse((self.root / "second").exists())
        self.assertEqual(len(self.model.requests), 1)
        self.assertFalse(list(self.sessions.glob("*.pending")))

    def test_paste_over_limit(self):
        self.start(read_batch(), answer("replaced-ok"))
        self.steer()
        self.wait("Over 4096 bytes", BEGIN + b"a" * 4095 + "字\r".encode() + END + b"\r")
        self.wait("replaced-ok", b"\x15replacement\r")
        self.exit()
        self.assertEqual(self.model.requests[-1]["messages"][-1]["content"], "replacement")

    def test_partial_end_marker_expires_without_sending_remainder(self):
        self.config("[agent]\ntask_timeout_ms=1600\n")
        self.start(read_batch())
        self.steer()
        self.wait("TaskTimeout", BEGIN + b"ignore\r" + END[:3])
        self.wait("Cleared", END[3:] + b"/clear\r")
        self.exit()
        self.assertEqual(len(self.model.requests), 1)

    def test_failed_command_shows_safe_tail(self):
        (self.root / "log").write_text("stage one\n" + "a" * 800 + "\nredact-this-token\n"
                                      + "界" * 180 + "\x1b[35m断言 52 failed\x1b[0m\n")
        self.start(batch(call("bash", command="cat log; exit 7")), answer("done-failed"), policy="guarded")
        screen = self.wait("done-failed", b"run\r").decode()
        self.exit()
        for label in ("exit_code=7", "truncated", "断言 52 failed", "REDACTED"):
            self.assertIn(label, screen[-5500:])
        self.assertNotIn("redact-this-token", screen)
        self.assertNotIn("\x1b[35m断言", screen)

    def test_command_timeout(self):
        self.config("[tools]\ntimeout_ms=200\n")
        self.start(batch(call("bash", command="echo before-delay; sleep 3")), answer("done-limit"),
                   policy="guarded")
        screen = self.wait("done-limit", b"run\r")
        self.exit()
        self.assertIn(b"timed out", screen)
        self.assertIn(b"before-delay", screen)


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
