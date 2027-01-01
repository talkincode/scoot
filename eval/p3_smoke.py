#!/usr/bin/env python3
"""Offline CLI checks for streamed tool calls, command deadlines and session ownership."""
import fcntl
import json
import os
import pty
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True
from agent_smoke import Model, answer, batch, call, results


class ScriptedModel(Model):
    def do_POST(self):
        # Pause exactly one request after the CLI has read its transcript.
        if self.server.pause:
            entered, release = self.server.pause
            self.server.pause = None
            entered.set()
            if not release.wait(10):
                return self.send_error(500, "Test did not release the request")
        if not self.server.frames:
            return super().do_POST()

        # Model normally fills in tool indexes. Preserve missing/reused ones here.
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.requests.append(req)
        frames, self.server.frames = self.server.frames, None
        payload = "".join(f"data: {json.dumps(frame)}\n\n" for frame in frames) + "data: [DONE]\n\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(payload.encode())))
        self.end_headers()
        self.wfile.write(payload.encode())


def frame(reason=None, **delta):
    return {"choices": [{"delta": delta, "finish_reason": reason}]}


def start_write(index, name):
    return {"index": index, "id": name, "type": "function",
            "function": {"name": "file_write", "arguments": '{"path":"' + name + '","content":"'}}


def finish_write(value, **fields):
    return {**fields, "function": {"arguments": value + '"}'}}


def users(messages):
    return [m["content"] for m in messages if m["role"] == "user"]


class P3Tests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="scoot-p3-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.sessions = self.home / "state" / "sessions"
        self.model = ThreadingHTTPServer(("127.0.0.1", 0), ScriptedModel)
        self.addCleanup(self.model.server_close)
        self.model.requests, self.model.script = [], [answer("ok")] * 6
        self.model.frames = self.model.pause = None
        worker = threading.Thread(target=self.model.serve_forever, args=(0.05,), daemon=True)
        worker.start()
        self.addCleanup(worker.join)
        self.addCleanup(self.model.shutdown)
        (self.home / "config.toml").write_text(
            f'[backend]\nbase_url="http://127.0.0.1:{self.model.server_port}/v1"\nmodel="mock"\n'
            '[skills]\nenabled=false\n[tools]\ntimeout_ms=250\n[audit]\nto_file=false\n'
        )

    def cli(self, goal, *options, cwd=None, stream=False, expected=0):
        args = [str(BINARY), "--scoot-home", str(self.home), *options]
        if not stream:
            args.append("--no-stream")
        p = subprocess.run(args + ["-e", goal], cwd=cwd or self.root, input="", capture_output=True,
                           env={"HOME": str(self.root), "PATH": os.defpath, "TEST_TOKEN": "private-test-value"},
                           text=True, timeout=15)
        self.assertEqual(p.returncode, expected, p)
        return p

    def test_stream_reused_index_never_crosses_write_targets(self):
        self.model.frames = [
            frame(tool_calls=[start_write(0, "A"), start_write(1, "B")]),
            frame("tool_calls", tool_calls=[finish_write("from-A", id="A"),
                                            finish_write("from-B", id="B", index=0)]),
        ]
        self.cli("write", stream=True)
        for name in ("A", "B"):
            self.assertEqual((self.root / name).read_text(), "from-" + name)
        replies = [m["tool_call_id"] for m in self.model.requests[-1]["messages"] if m["role"] == "tool"]
        self.assertCountEqual(replies, ["A", "B"])

    def assert_rejected(self, *frames):
        self.model.frames = frames
        self.cli("write", stream=True, expected=1)
        self.assertEqual(len(self.model.requests), 1)
        for name in ("ready", "A", "B"):
            self.assertFalse((self.root / name).exists())
        self.assertFalse(list(self.sessions.glob("*.pending")))

    def test_stream_ambiguous_continuation_rejects_entire_batch(self):
        # Blindly appending the anonymous tail to B makes all three calls valid JSON.
        ready = start_write(0, "ready")
        ready["function"]["arguments"] += 'first"}'
        self.assert_rejected(
            frame(tool_calls=[ready, start_write(1, "A"), start_write(2, "B")]),
            frame("tool_calls", tool_calls=[finish_write("unknown"), finish_write("known", index=1)]),
        )

    def test_stream_reused_index_requires_id_on_subsequent_fragment(self):
        self.assert_rejected(
            frame(tool_calls=[start_write(0, "A"), start_write(1, "B")]),
            frame(tool_calls=[{"index": 0, "id": "B", "function": {"arguments": "from-"}}]),
            frame("tool_calls", tool_calls=[finish_write("ambiguous", index=0),
                                            finish_write("B", id="B", index=1)]),
        )

    def test_stream_rejects_duplicate_id_on_distinct_calls(self):
        a, b = start_write(0, "A"), start_write(1, "B")
        b["id"] = a["id"]
        for item in (a, b):
            item["function"]["arguments"] += 'body"}'
        self.assert_rejected(frame("tool_calls", tool_calls=[a, b]))

    def test_stream_null_keepalive(self):
        self.model.frames = [frame(content="ke"), None, frame("stop", content="pt")]
        self.assertEqual(self.cli("answer", stream=True).stdout.strip(), "kept")
        self.assertEqual(len(self.model.requests), 1)

    def test_timeout_terminates_descendants_and_keeps_partial_output(self):
        command = "printf 'before-deadline %s\\n' \"$TEST_TOKEN\"; (sleep 1; echo late > marker) & wait"
        self.model.script = [batch(call("bash", command=command)), answer("done")]
        self.cli("start", "--yolo")
        # Wait through the child's full lifetime even if the CLI returned early.
        time.sleep(1.1)
        self.assertFalse((self.root / "marker").exists())
        output, = results(self.model.requests[-1])
        self.assertIn("before-deadline [REDACTED]", output)
        self.assertNotIn("private-test-value", output)
        self.assertIn("timed out", output.lower())

    def test_timeout_still_applies_after_pipe_eof(self):
        command = "exec >/dev/null 2>&1; sleep 1; echo late > marker"
        self.model.script = [batch(call("bash", command=command)), answer("done")]
        self.cli("start", "--yolo")
        output, = results(self.model.requests[-1])
        self.assertIn("timed out", output.lower())
        self.assertFalse((self.root / "marker").exists())

    def test_termination_cleans_up_tool_group_and_leaves_pending_receipt(self):
        cfg = self.home / "config.toml"
        cfg.write_text(cfg.read_text().replace("timeout_ms=250", "timeout_ms=5000"))
        cmd = "trap '' TERM; (touch ready; sleep 1; echo late > marker) & wait"
        self.model.script = [batch(call("bash", command=cmd))]
        args = [str(BINARY), "--scoot-home", str(self.home), "--no-stream", "--yolo", "-e", "start"]
        with subprocess.Popen(args, cwd=self.root, start_new_session=True, stdin=subprocess.DEVNULL,
                              env={"HOME": str(self.root), "PATH": os.defpath},
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
            try:
                deadline = time.monotonic() + 5
                while not (self.root / "ready").exists():
                    self.assertIsNone(p.poll())
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(0.01)
                p.terminate()
                self.assertEqual(p.wait(timeout=3), -signal.SIGTERM)
            finally:
                if p.poll() is None:
                    p.kill()
        time.sleep(1.1)
        self.assertFalse((self.root / "marker").exists())
        self.assertEqual(len(list(self.sessions.glob("*.pending"))), 1)
        self.assertFalse(list(self.sessions.glob("*.jsonl")))

    def test_text_turn_holds_session_until_publication(self):
        self.cli("initial")
        doc, = self.sessions.glob("*.jsonl")
        before = doc.read_bytes()
        entered, release = threading.Event(), threading.Event()
        self.model.pause = (entered, release)
        with ThreadPoolExecutor(1) as pool:
            first = pool.submit(self.cli, "winner", "--resume", doc.stem)
            try:
                self.assertTrue(entered.wait(5), "first turn never reached the backend")
                for opts in (("--resume", doc.stem), ("-c",)):
                    busy = self.cli("contender", *opts, expected=1)
                    self.assertIn("SessionBusy", busy.stderr)
                self.assertEqual(doc.read_bytes(), before)
            finally:
                release.set()
            first.result()
        self.assertEqual(len(self.model.requests), 2)
        self.cli("after", "--resume", doc.stem)
        self.assertEqual(users(self.model.requests[-1]["messages"]), ["initial", "winner", "after"])

    def test_continue_only_uses_current_directory(self):
        a, b = self.root / "work A", self.root / "work B"
        a.mkdir()
        b.mkdir()
        self.cli("a", cwd=a)
        doc, = self.sessions.glob("*.jsonl")
        self.cli("b", cwd=b)
        os.utime(doc, (1, 1))  # Make B unambiguously newer regardless of clock granularity.
        self.cli("again", "-c", cwd=a)
        self.assertFalse(any("cwd" in msg for msg in self.model.requests[-1]["messages"]))
        self.assertEqual(users(self.model.requests[-1]["messages"]), ["a", "again"])
        self.cli("explicit", "--resume", doc.stem, cwd=b)
        self.assertEqual(users(self.model.requests[-1]["messages"]), ["a", "again", "explicit"])
        self.cli("from-b", "-c", cwd=b)
        self.assertEqual(users(self.model.requests[-1]["messages"]), ["b", "from-b"])
        self.cli("from-a", "-c", cwd=a)
        self.assertEqual(users(self.model.requests[-1]["messages"]), ["a", "again", "explicit", "from-a"])

    def test_continue_via_alias_after_reader_buffer_refill(self):
        project = self.root / "project"
        project.mkdir()
        alias = self.root / "link"
        alias.symlink_to(project, target_is_directory=True)
        self.cli("original", cwd=project)
        doc, = self.sessions.glob("*.jsonl")
        # Cross the 1 MiB read buffer after the first row supplied cwd.
        with doc.open("a") as out:
            for _ in range(280):
                print(json.dumps({"role": "user", "content": "old"}), file=out)
                print(json.dumps({"role": "assistant", "content": "x" * 4096}), file=out)
        self.cli("via alias", "-c", cwd=alias)
        self.assertEqual(list(self.sessions.glob("*.jsonl")), [doc])
        self.assertEqual(users(self.model.requests[-1]["messages"])[-2:], ["old", "via alias"])

    def test_idle_tui_rejects_stale_turn_and_clear_starts_local_session(self):
        other = self.root / "other"
        other.mkdir()
        self.cli("original")
        doc, = self.sessions.glob("*.jsonl")
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 36, 140, 0, 0))
        cmd = [str(BINARY), "--scoot-home", str(self.home), "--resume", doc.stem, "tui"]
        env = {"HOME": str(self.root), "PATH": os.defpath, "TERM": "xterm-256color"}
        try:
            ui = subprocess.Popen(cmd, cwd=other, env=env, stdin=slave, stdout=slave, stderr=slave)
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
            self.cli("outside", "--resume", doc.stem)  # Idle UI must not own the lock.
            before = doc.read_bytes()
            wait_for(b"SessionReloadRequired", "stale")
            self.assertEqual(len(self.model.requests), 2)
            wait_for(b"outside", "/resume " + doc.stem)
            wait_for(b"Started a fresh conversation", "/clear")
            self.model.script = [answer("fresh-reply"), answer("ok")]
            wait_for(b"fresh-reply", "new")
            wait_for(b"\x1b[?1049l", "/exit")
            self.assertEqual(ui.wait(timeout=5), 0)
        finally:
            if ui.poll() is None:
                ui.kill()
                ui.wait()
        self.assertEqual(before, doc.read_bytes())
        self.cli("local", "-c", cwd=other)
        self.assertEqual(users(self.model.requests[-1]["messages"]), ["new", "local"])

    def test_project_skill_trust_preserves_user_skills(self):
        trusted, other = self.root / "project", self.root / "project-other"
        for path, name in ((trusted / ".agents", "local-allowed"), (other / ".agents", "local-denied"),
                           (self.home, "user-skill")):
            skill = path / "skills" / name
            skill.mkdir(parents=True)
            (skill / "SKILL.md").write_text(f"---\nname: {name}\ndescription: test\n---\n")
        cfg = self.home / "config.toml"
        allowed = json.dumps([str(trusted.resolve())])
        cfg.write_text(cfg.read_text().replace("enabled=false", f"trusted_project_dirs={allowed}"))
        for cwd in (trusted, other):
            self.cli("skills", cwd=cwd)
            messages = json.dumps(self.model.requests[-1]["messages"])
            self.assertIn("user-skill", messages)
            self.assertNotIn("local-denied", messages)
            self.assertEqual("local-allowed" in messages, cwd == trusted)

    def test_unscoped_history_requires_explicit_resume(self):
        self.sessions.mkdir(parents=True)
        doc = self.sessions / "legacy.jsonl"
        doc.write_text('{"role":"user","content":"old"}\n{"role":"assistant","content":"ok"}\n')
        self.cli("new", "-c")
        self.assertEqual(users(self.model.requests[-1]["messages"]), ["new"])
        self.cli("explicit", "--resume", doc.stem)
        self.assertEqual(users(self.model.requests[-1]["messages"]), ["old", "explicit"])


if __name__ == "__main__":
    BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
