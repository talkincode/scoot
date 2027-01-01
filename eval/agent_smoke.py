#!/usr/bin/env python3
"""Offline CLI regression tests with scripted Chat Completions and a real stdio MCP fixture."""
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def answer(text, reason="stop", **fields):
    return {"role": "assistant", "content": text, **fields}, reason


def call(name, /, **args):
    return {"name": name, "arguments": json.dumps(args, ensure_ascii=False)}


def batch(*functions, reason="tool_calls"):
    return answer("", reason, tool_calls=[
        {"id": f"c{i}", "type": "function", "function": fn}
        for i, fn in enumerate(functions)
    ])


def results(request):
    return [m["content"] for m in request["messages"] if m["role"] == "tool"]


def names(request):
    return {t["function"]["name"] for t in request.get("tools", [])}


def output_id(text):
    return re.search(r"\[recall output_id=([a-f0-9]+)\]", text)[1]


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.requests.append(req)
        if not self.server.script:
            self.send_error(500, "Unexpected request")
            return
        msg, reason = self.server.script.pop(0)
        usage = {"prompt_tokens": 321, "completion_tokens": 50, "total_tokens": 371,
                 "prompt_tokens_details": {"cached_tokens": 123}}
        if req["stream"]:
            for index, item in enumerate(msg.get("tool_calls", [])):
                item["index"] = index
            rows = [{"choices": [{"delta": msg, "finish_reason": None}]}]
            if reason == "stream_error":
                rows.append({"error": {"message": "backend interrupted"}})
            elif reason != "disconnect":
                rows.append({"choices": [{"delta": {}, "finish_reason": reason}]})
                rows.append({"choices": [], "usage": usage})
            payload = "".join(f"data: {json.dumps(row)}\n\n" for row in rows)
            if reason != "disconnect":
                payload += "data: [DONE]\n\n"
            mime = "text/event-stream"
        else:
            payload = json.dumps({"choices": [{"message": msg, "finish_reason": reason}], "usage": usage})
            mime = "application/json"
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(payload.encode())))
        self.end_headers()
        self.wfile.write(payload.encode())


class LoopbackTest(unittest.TestCase):
    handler = Model

    @classmethod
    def setUpClass(cls):
        cls.model = ThreadingHTTPServer(("127.0.0.1", 0), cls.handler)
        cls.worker = threading.Thread(target=cls.model.serve_forever, args=(0.05,), daemon=True)
        cls.worker.start()

    @classmethod
    def tearDownClass(cls):
        cls.model.shutdown()
        cls.worker.join()
        cls.model.server_close()

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="scoot-agent-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.env = {"HOME": str(self.root), "PATH": os.defpath, "SERVICE_TOKEN": "redact-this-token"}
        self.base = [str(BINARY), "--scoot-home", str(self.home)]
        self.sessions = self.home / "state" / "sessions"
        self.logs = {}
        self.config()

    def config(self, extra="", window=8192):
        (self.home / "config.toml").write_text(
            f'[backend]\nbase_url="http://127.0.0.1:{self.model.server_port}/v1"\n'
            f'model="mock"\ncontext_window={window}\n[skills]\nenabled=false\n' + extra
        )

    def submit(self, *script, sid="a", goal="first goal", stream=False, readonly=False, error=None):
        self.model.requests, self.model.script = [], list(script)
        cmd = self.base.copy()
        if not stream:
            cmd.append("--no-stream")
        if readonly:
            cmd.append("--readonly")
        if sid in self.logs:
            cmd.extend(["--resume", self.logs[sid].stem])
        cmd.extend(["-e", goal])
        p = subprocess.run(cmd, cwd=self.root, env=self.env, input="", capture_output=True,
                           text=True, timeout=15)
        self.assertEqual(p.returncode, 1 if error else 0, p.stderr)
        if error:
            self.assertIn(error, p.stderr)
        self.assertEqual(len(self.model.requests), len(script), p.stderr)
        self.requests = self.model.requests
        # Map test labels to the IDs assigned by the CLI on first success.
        created = set(self.sessions.glob("*.jsonl")) - set(self.logs.values())
        if not error and sid not in self.logs:
            self.assertEqual(len(created), 1)
            self.logs[sid] = created.pop()
        self.assertFalse(created, "unexpected new transcript")
        return p.stdout.strip()

    def archive(self, sid="a"):
        return [json.loads(s) for s in self.logs[sid].read_text().splitlines()]


class AgentTests(LoopbackTest):
    def test_continue_only_text_and_commit_once(self):
        for stream in (True, False):
            sid = str(stream)
            out = self.submit(answer("一半", "length"), answer("完成", "max_tokens"), answer("了"),
                              stream=stream, sid=sid)
            self.assertEqual(out, "一半完成了")
            second, third = self.requests[1:]
            self.assertFalse(names(second))
            self.assertEqual(second["messages"][-2], {"role": "assistant", "content": "一半"})
            self.assertEqual(third["messages"][-2]["content"], "一半完成")
            self.assertEqual([m["content"] for m in self.archive(sid)[1:]], ["first goal", out])

    def test_retry_empty_without_replaying_side_effects(self):
        self.submit(batch(call("bash", command="echo once >> count")), answer(""), answer("ok"))
        self.assertEqual((self.root / "count").read_text(), "once\n")
        self.assertEqual(self.archive()[-1]["content"], "ok")
        self.assertEqual(len(self.archive()), 5)
        before = self.archive()
        self.submit(*[answer("")] * 3, error="EmptyReply")
        self.submit(*[answer("partial", "length")] * 3, error="IncompleteReply")
        self.submit(answer("", refusal="cannot answer"), error="ResponseRefused")
        self.submit(answer("blocked", "content_filter"), error="ResponseRefused", stream=True)
        self.assertEqual(self.archive(), before)
        self.config("[agent]\nmax_turns=1\n")
        self.submit(answer("x", "length"), error="IncompleteReply")
        self.assertEqual(self.archive(), before)

    def test_cut_or_interrupted_batches_never_execute(self):
        write = call("file_write", path="unexpected", content="do not run")
        for stream in (True, False):
            self.submit(batch(write, reason="length"), stream=stream, error="IncompleteReply")
            self.submit(answer("partial", "length"), batch(write), stream=stream, error="IncompleteReply")
        for reason in ("disconnect", "stream_error"):
            self.submit(batch(write, reason=reason), stream=True, error="BackendError")
        self.assertFalse((self.root / "unexpected").exists())

    def test_broken_second_call_blocks_entire_batch(self):
        write = call("file_write", path="unexpected", content="do not run")
        broken = {"name": "bash", "arguments": '{"command": "never finished'}
        for stream in (True, False):
            self.submit(batch(write, broken), stream=stream, error="IncompleteReply")
            self.submit(batch(write, {"arguments": "{}"}), stream=stream, error="BackendError")
        self.assertFalse((self.root / "unexpected").exists())

    def test_log_recall_across_restart_and_small_window(self):
        lines = [f"{n} fixture data " * 5 for n in range(1, 1001)]
        lines[499] = "failure at 第五百行 " + self.env["SERVICE_TOKEN"]
        (self.root / "build.log").write_text("\n".join(lines))
        self.config("[agent]\ncontext_budget_bytes=5000\n")
        self.submit(batch(call("bash", command="echo built >> count; cat build.log")), answer("ok"))
        preview = results(self.requests[-1])[-1]
        self.assertNotIn("第五百行", preview)
        token = output_id(preview)
        self.assertNotIn("[scoot]", self.archive()[3]["content"])
        self.assertIn("turn=2/32", preview)
        for field in ("history=", "context~", "last_input=321", "cached=123", "elapsed="):
            self.assertIn(field, preview)
        lookup = batch(call("recall", output_id=token, query="failure", context=1))
        self.submit(lookup, answer("ok"), goal="find error")
        found = results(self.requests[-1])[-1]
        self.assertIn("500: failure at 第五百行", found)
        self.assertIn("499:", found)
        self.assertIn("501:", found)
        self.assertNotIn(self.env["SERVICE_TOKEN"], found)
        self.submit(batch(call("recall", output_id=token, offset=500, limit=1)), answer("ok"))
        self.assertIn("500: failure", results(self.requests[-1])[-1])
        self.submit(batch(call("recall", output_id=token, offset=1, limit=1),
                          call("recall", output_id=token, offset=1000, limit=1)), answer("ok"))
        first, last = results(self.requests[-1])[-2:]
        self.assertIn("1: 1 fixture data", first)
        self.assertIn("1000: 1000 fixture data", last)
        self.assertEqual((self.root / "count").read_text(), "built\n")
        self.submit(lookup, answer("ok"), sid="other")
        self.assertIn("unavailable", results(self.requests[-1])[-1])
        for path in self.home.rglob("*"):
            if path.is_file():
                self.assertNotIn(self.env["SERVICE_TOKEN"].encode(), path.read_bytes())

    def test_private_cache_opt_out_and_small_model(self):
        self.config("[tools]\ncache_outputs=false\n", window=2048)
        (self.root / "long.txt").write_text("long data\n" * 1500)
        self.submit(batch(call("file_read", path="long.txt")), answer("ok"))
        preview = results(self.requests[-1])[-1]
        self.assertIn("full output unavailable", preview)
        self.assertIn("/2048tok", preview)
        self.assertFalse(list(self.sessions.glob("*.outputs")))

    def test_manual_summary_pins_and_archive(self):
        self.config("[agent]\nbudget_feedback=false\n")
        self.submit(answer("pinned fact"))
        self.submit(answer("obsolete text"), goal="another task")
        self.submit(batch(call("context_pin", seq=3), call("context_compact", summary="a concise handoff")),
                    answer("done"), goal="keep this constraint", readonly=True)
        request = self.requests[-1]
        self.assertLessEqual({"context_status", "context_pin", "context_compact"}, names(request))
        self.assertNotIn("obsolete text", str(request))
        for fact in ("first goal", "pinned fact", "keep this constraint", "a concise handoff"):
            self.assertIn(fact, str(request["messages"]))
        self.assertNotIn("[scoot]", str(request))
        self.assertIn("obsolete text", str(self.archive()))
        self.submit(batch(call("recall", seq=5)), batch(call("context_status")), answer("ok"))
        self.assertNotIn("obsolete text", str(self.requests[0]))
        self.assertIn("pinned fact", str(self.requests[0]))
        self.assertIn("obsolete text", results(self.requests[1])[-1])
        self.assertIn("turn=2/32", results(self.requests[2])[-1])

    def test_minimal_profile_and_full_override(self):
        self.submit(answer("full"))
        full = self.requests[0]
        self.config('[agent]\ntool_profile="minimal"\n')
        self.submit(batch(call("grep", pattern="x"), call("glob", pattern="*"),
                          call("outline", path="file"), call("http_request", url="invalid")),
                    answer("ok"))
        small = self.requests[0]
        self.assertEqual(names(full) - names(small), {"grep", "glob", "outline", "http_request"})
        self.assertLessEqual({"bash", "file_read", "file_write", "file_edit", "recall",
                              "context_status", "context_pin", "context_compact"}, names(small))
        self.assertTrue(all("disabled by minimal" in msg for msg in results(self.requests[-1])))
        self.assertLess(len(small["messages"][0]["content"]), len(full["messages"][0]["content"]))
        self.assertEqual(self.archive()[0]["content"], full["messages"][0]["content"])
        self.base.extend(["--tool-profile", "full"])
        self.submit(answer("restored"))
        self.assertEqual(names(self.requests[0]), names(full))
        self.assertEqual(self.requests[0]["messages"][0], full["messages"][0])

    def test_minimal_profile_respects_readonly_and_mcp(self):
        self.mcp(1)
        self.base.extend(["--tool-profile", "minimal"])
        self.submit(answer("ok"))
        self.assertIn("mcp__demo0__add", names(self.requests[0]))
        (self.root / "input.txt").write_text("found this\n")
        self.submit(batch(call("grep", pattern="found", path="input.txt"),
                          call("bash", command="touch unexpected")), answer("ok"), readonly=True)
        tools = names(self.requests[0])
        self.assertLessEqual({"grep", "glob", "file_read"}, tools)
        self.assertFalse({"bash", "file_write", "file_edit", "outline", "http_request"} & tools)
        self.assertFalse(any(t.startswith("mcp") for t in tools))
        found, denied = results(self.requests[-1])
        self.assertIn("found this", found)
        self.assertIn("[Denied]", denied)
        self.assertFalse((self.root / "unexpected").exists())

    def test_serve_forwards_profile_and_readonly(self):
        self.model.requests, self.model.script = [], [answer("ok")]
        p = subprocess.run(self.base + ["--tool-profile", "minimal", "--readonly", "serve"],
                           cwd=self.root, env=self.env, text=True, capture_output=True, timeout=15,
                           input='{"method":"run","params":{"goal":"probe"}}\n')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertTrue(json.loads(p.stdout)["ok"])
        tools = names(self.model.requests[0])
        self.assertIn("grep", tools)
        self.assertFalse({"outline", "file_write", "bash"} & tools)

    def test_invalid_tool_profile(self):
        for args in (["--tool-profile"], ["--tool-profile", "invalid"]):
            p = subprocess.run(self.base + args, cwd=self.root, env=self.env, capture_output=True,
                               text=True, timeout=5)
            self.assertEqual(p.returncode, 2)
            self.assertIn("full or minimal", p.stdout + p.stderr)
        self.config('[agent]\ntool_profile="invalid"\n')
        self.submit(error="agent.tool_profile")

    def mcp(self, count, inline_limit=8, window=8192):
        fixture = Path(__file__).resolve().with_name("mcp_fixture.py")
        self.config(f"[mcp]\ninline_limit={inline_limit}\n" + "".join(
            f'[[mcp.servers]]\nname="demo{i}"\ncommand={json.dumps(sys.executable)}\n'
            f'args=[{json.dumps(str(fixture))}]\nallowed_tools=["add","echo"]\n'
            for i in range(count)
        ), window=window)

    def test_catalog_threshold_allowlist_and_reuse(self):
        self.mcp(1, inline_limit=2)
        add = "mcp__demo0__add"
        self.submit(answer("ok"))
        self.assertIn(add, names(self.requests[0]))
        self.assertNotIn("mcp_search", names(self.requests[0]))
        self.mcp(5)
        self.submit(batch(call("mcp_search", query="DEMO0 add")),
                    batch(call("mcp_describe", name=add)),
                    batch(call(add, a=23, b=19)),
                    batch(call("mcp_call", name=add, arguments={"a": 1, "b": 2})),
                    batch(call("mcp_call", name="mcp__demo0__check_vault_env", arguments={})),
                    answer("done"))
        for i, req in enumerate(self.requests):
            self.assertLessEqual({"mcp_search", "mcp_describe", "mcp_call"}, names(req))
            self.assertEqual({n for n in names(req) if n.startswith("mcp__")}, {add} if i == 2 else set())
        tool = next(t["function"] for t in self.requests[2]["tools"] if t["function"]["name"] == add)
        self.assertEqual(tool["parameters"]["required"], ["a", "b"])
        search, receipt, first, second, denied = results(self.requests[-1])
        self.assertIn(add, search)
        self.assertNotIn("demo1", search)
        self.assertNotIn("echo", search)
        self.assertNotIn("check_vault_env", search)
        self.assertIn(add, receipt)
        self.assertIn("sum=42 persistent_call=1", first)
        self.assertIn("sum=3 persistent_call=2", second)
        self.assertIn("[Denied]", denied)

    def test_mcp_extra_descriptions_use_preview(self):
        self.mcp(1, inline_limit=0)
        self.submit(batch(call("mcp_describe", name="mcp__demo0__echo"),
                          call("mcp_describe", name="mcp__demo0__add")), answer("ok"))
        self.assertIn("mcp__demo0__echo", names(self.requests[-1]))
        self.assertNotIn("mcp__demo0__add", names(self.requests[-1]))
        self.assertIn('"required"', results(self.requests[-1])[-1])

    def test_mcp_single_line_output_recall(self):
        self.mcp(1, inline_limit=0, window=32768)
        payload = "x" * 18000 + "failure in middle" + "文" * 6000
        self.submit(batch(call("mcp_call", name="mcp__demo0__echo", arguments={"text": payload})), answer("ok"))
        preview = results(self.requests[-1])[-1]
        self.assertNotIn("failure in middle", preview)
        self.submit(batch(call("recall", output_id=output_id(preview), query="failure")), answer("ok"))
        found = results(self.requests[-1])[-1]
        self.assertIn("failure in middle", found)
        self.assertLess(len(found.encode()), 4000)

    def test_catalog_respects_readonly(self):
        self.mcp(1, inline_limit=0)
        add = "mcp__demo0__add"
        invoke = batch(call("mcp_call", arguments={"a": 23, "b": 19}, name=add))
        self.submit(invoke, answer("denied"), readonly=True)
        self.assertFalse(any(n.startswith("mcp") for n in names(self.requests[0])))
        self.assertIn("[Denied]", results(self.requests[-1])[-1])


if __name__ == "__main__":
    BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
