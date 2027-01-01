#!/usr/bin/env python3
"""Offline model retry, MCP discovery and large output regressions."""
import json
import subprocess
import sys
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call, names, output_id, results


def failure(status, code, after=None):
    return dict(status=status, code=code, after=after)


OVERFLOW = failure(400, "context_length_exceeded")
UNAVAILABLE = failure(503, "server_error")
CURSOR = 'opaque "page"\\two'


def rpc(req, mode):
    method = req["method"]
    if method == "initialize":
        result = dict(protocolVersion="2025-06-18", capabilities={"tools": {}},
                      serverInfo=dict(name="fixture", version="1"))
    elif method == "tools/list":
        cursor = (req.get("params") or {}).get("cursor")
        page = 0 if cursor is None else 1 if cursor == CURSOR else int(cursor)
        allowed = "late" if page == 1 else f"early{page}"
        result = {"tools": [{"name": name, "inputSchema": {"type": "object"}}
                            for name in (allowed, "private" + str(page))]}
        if mode == "endless":
            result["nextCursor"] = str(page + 1)
        elif mode == "loop" or not page:
            result["nextCursor"] = CURSOR
    elif method == "tools/call":
        result = {"content": [{"type": "text", "text": "called " + req["params"]["name"]}]}
    else:
        return None
    return dict(jsonrpc="2.0", id=req["id"], result=result)


def fixture(log, mode):
    for line in sys.stdin:
        with open(log, "a") as f:
            f.write(line)
        reply = rpc(json.loads(line), mode)
        if reply is not None:
            print(json.dumps(reply), flush=True)


class Handler(agent_smoke.Model):
    def do_POST(self):
        if self.path == "/mcp":
            req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            self.server.rpc.append((req["method"], self.headers.get("Mcp-Session-Id")))
            response = rpc(req, "normal")
            self.respond(200 if response else 202, response, {"Mcp-Session-Id": "fixture-id"})
            return
        self.server.times.append(time.monotonic())
        script = self.server.script
        if not script or not isinstance(script[0], dict):
            return super().do_POST()
        self.server.requests.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        error = script.pop(0)
        headers = {} if error["after"] is None else {"Retry-After": str(error["after"])}
        self.respond(error["status"], {"error": {"code": error["code"]}}, headers)

    def respond(self, status, obj, headers):
        payload = json.dumps(obj).encode() if obj else b""
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(payload)))
        for k, v in headers.items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(payload)


class P4Tests(agent_smoke.LoopbackTest):
    handler = Handler

    def setUp(self):
        super().setUp()
        self.model.times, self.model.rpc = [], []

    def servers(self, count=1, mode="normal", extra=""):
        self.config(extra + "".join(
            f'[[mcp.servers]]\nname="srv{i}"\ncommand={json.dumps(sys.executable)}\n'
            f'args={json.dumps([str(Path(__file__).resolve()), "--fixture", str(self.root / str(i)), mode])}\n'
            'allowed_tools=["late"]\n' for i in range(count)
        ))

    def methods(self, index=0):
        return [json.loads(s)["method"] for s in (self.root / str(index)).read_text().splitlines()]

    def test_readonly_never_connects(self):
        self.servers()
        self.submit(batch(call("mcp_search", server="srv0")), answer("ok"), readonly=True)
        self.assertNotIn("mcp_search", names(self.requests[0]))
        self.assertIn("[Denied]", results(self.requests[1])[0])
        self.servers(extra='[tools]\npolicy="readonly"\n')
        self.submit(answer("ok"))
        self.servers()
        self.model.script = [answer("ok")]
        payload = json.dumps({"method": "run", "params": {"goal": "hello"}}) + "\n"
        p = subprocess.run(self.base + ["--readonly", "serve"], cwd=self.root, env=self.env, text=True,
                           input=payload, capture_output=True, check=True, timeout=10)
        self.assertIn("ok", p.stdout)
        self.assertFalse((self.root / "0").exists())

    def test_scheduled_guarded_job_starts_readonly(self):
        self.servers(extra='[[schedule.jobs]]\nid="once"\ngoal="task"\nevery_sec=60\nmode="guarded"\n')
        self.model.script, self.model.requests = [answer("ok")], []
        p = subprocess.run(self.base + ["--ticks", "1", "schedule", "run"], cwd=self.root,
                           env=self.env, text=True, input="", capture_output=True, check=True, timeout=10)
        self.assertIn("[job once] ok", p.stdout)
        self.assertFalse((self.root / "0").exists())
        self.assertFalse(any(n.startswith("mcp") for n in names(self.model.requests[0])))

    def test_mcp_second_page_allowed_without_exposing_siblings(self):
        self.servers()
        self.submit(batch(call("mcp__srv0__late")), answer("done"))
        self.assertEqual({n for n in names(self.requests[0]) if n.startswith("mcp")}, {"mcp__srv0__late"})
        self.assertIn("called late", results(self.requests[-1])[0])
        self.assertEqual(self.methods().count("tools/list"), 2)

    def test_http_mcp_keeps_session_across_pages(self):
        self.config('[[mcp.servers]]\nname="web"\ntransport="http"\n'
                    f'url="http://127.0.0.1:{self.model.server_port}/mcp"\nallowed_tools=["late"]\n')
        self.submit(batch(call("mcp__web__late")), answer("done"))
        self.assertIn("mcp__web__late", names(self.requests[0]))
        self.assertEqual(self.model.rpc, [("initialize", None)] + [(m, "fixture-id") for m in
                         ("notifications/initialized", "tools/list", "tools/list", "tools/call")])

    def test_bounded_catalog_is_atomic(self):
        for mode, pages, err in (("loop", 2, "McpRepeatedCursor"), ("endless", 16, "McpCatalogTooLarge")):
            self.servers(mode=mode, extra="[mcp]\neager_limit=0\n")
            p = subprocess.run(self.base + ["mcp"], cwd=self.root, env=self.env, text=True,
                               input="", capture_output=True, check=True, timeout=10)
            self.assertIn(err, p.stdout)
            self.assertNotIn("mcp__srv0__", p.stdout)
            self.assertEqual(self.methods().count("tools/list"), pages)
            (self.root / "0").unlink()

    def test_lazy_mcp_connects_only_requested_server_once(self):
        self.servers(6)
        search = batch(call("mcp_search", server="srv3"))
        self.submit(batch(call("mcp_search")), batch(call("mcp_search", server="missing")), search, search,
                    batch(call("mcp_describe", name="mcp__srv3__late")), batch(call("mcp__srv3__late")),
                    batch(call("mcp_call", name="mcp__srv3__private1", arguments={})), answer("ok"))
        first = self.requests[0]
        self.assertEqual({n for n in names(first) if n.startswith("mcp")}, {"mcp_search"})
        self.assertIn("srv3", json.dumps(first["tools"]))
        self.assertNotIn("mcp__srv3__", json.dumps(first["tools"]))
        replies = results(self.requests[-1])
        self.assertIn("srv5", replies[0])
        self.assertIn("mcp__srv3__late", replies[2])
        self.assertNotIn("private1", replies[2])
        self.assertIn("mcp__srv3__late", names(self.requests[5]))
        self.assertIn("called late", replies[5])
        self.assertIn("[Denied]", replies[6])
        self.assertEqual(self.methods(3), ["initialize", "notifications/initialized", "tools/list",
                                          "tools/list", "tools/call"])
        for index in (0, 1, 2, 4, 5):
            self.assertFalse((self.root / str(index)).exists())

    def test_context_retry_shrinks_view_only(self):
        self.config(window=32768)
        goal = "history-" + "原" * 5000
        self.submit(answer("old"), goal=goal)
        original = self.archive()
        self.submit(OVERFLOW, answer("ok"), goal="latest", stream=True)
        old, new = self.requests
        self.assertLess(len(json.dumps(new)), len(json.dumps(old)))
        self.assertEqual(new["messages"][-1]["content"], "latest")
        self.assertEqual(new["tools"], old["tools"])
        self.assertEqual(self.archive()[:-2], original)
        self.submit(OVERFLOW, OVERFLOW, error="BackendError")
        self.assertEqual(self.archive()[:-2], original)

    def test_context_retry_keeps_tool_pair_and_never_replays(self):
        self.submit(answer("old"), goal="history-" + "x" * 14000)
        self.submit(batch(call("bash", command="echo once >> count; echo evidence")), OVERFLOW,
                    UNAVAILABLE, answer("done"), goal="current")
        self.assertEqual(self.requests[2], self.requests[3])
        self.assertIn("evidence", results(self.requests[2])[-1])
        messages = self.requests[2]["messages"]
        self.assertEqual(messages[-1]["tool_call_id"], messages[-2]["tool_calls"][0]["id"])
        self.assertEqual((self.root / "count").read_text(), "once\n")

    def test_overflow_reserves_receipts_before_dropping_old_replies(self):
        self.config(window=32768)
        self.submit(answer("A" * 2000))
        self.submit(batch(call("bash", command="echo evidence")), OVERFLOW, answer("ok"), goal="x" * 6000)
        self.assertIn("evidence", results(self.requests[-1])[0])
        self.assertNotIn("A" * 2000, json.dumps(self.requests[-1]))

    def test_summary_cannot_evict_latest_batch_on_overflow(self):
        self.submit(batch(call("bash", command="echo once >> count"),
                          call("context_compact", summary="result")), OVERFLOW,
                    error="BackendError", goal="x" * 6000)
        self.assertEqual((self.root / "count").read_text(), "once\n")
        self.assertEqual(len(list(self.sessions.glob("*.pending"))), 1)

    def test_terminal_errors_and_irreducible_overflow(self):
        for err in (OVERFLOW, failure(401, "authentication_error"), failure(413, "payload_too_large"),
                    failure(429, "insufficient_quota"), failure(503, "billing_error"), failure(429, "limit", 60)):
            with self.subTest(err=err):
                self.submit(err, error="Unauthorized" if err["status"] == 401 else "BackendError")
        self.submit(answer("already streamed", "stream_error"), stream=True, error="BackendError")

    def test_retry_after_and_transient_limit(self):
        self.submit(failure(429, "rate_limit_exceeded", 1), answer("ok"), stream=True)
        self.assertGreaterEqual(self.model.times[1] - self.model.times[0], 0.98)
        self.assertEqual(*self.requests)
        self.submit(UNAVAILABLE, UNAVAILABLE, UNAVAILABLE, error="BackendError")

    def test_serve_shares_retry_limit_across_compaction(self):
        self.config(window=32768)
        self.model.requests = []
        self.model.script = [batch(call("bash", command="echo once >> count; head -c 12000 /dev/zero | tr '\\0' x")),
                             UNAVAILABLE, UNAVAILABLE, OVERFLOW, UNAVAILABLE, answer("unexpected")]
        p = subprocess.run(self.base + ["serve"], cwd=self.root, env=self.env, text=True, capture_output=True,
                           input='{"method":"run","params":{"goal":"test"}}\n', check=True, timeout=10)
        self.assertIn("BackendError", p.stdout)
        self.assertEqual(len(self.model.requests), 5)
        self.assertLess(len(json.dumps(self.model.requests[4])), len(json.dumps(self.model.requests[3])))
        self.assertEqual((self.root / "count").read_text(), "once\n")
        self.assertEqual(len(list(self.sessions.glob("*.pending"))), 1)

    def test_backoff_fits_deadline(self):
        cfg = self.home / "config.toml"
        cfg.write_text(cfg.read_text().replace("[backend]", "[backend]\ntimeout_ms=150"))
        self.submit(UNAVAILABLE, error="BackendError")
        self.submit(failure(429, "rate_limit_exceeded", 1), error="BackendError")

    def large_output(self, lines):
        return batch(call("bash", command=(
            'echo HEAD "$SERVICE_TOKEN"; '
            f"awk 'BEGIN{{for(i=0;i<{lines};i++) print (i=={lines//2} ? \"UNIQUE-\" \"MIDDLE\" : \"{'x'*64}\")}}'; "
            'echo TAIL "$SERVICE_TOKEN"; exit 7')))

    def test_large_output_preserves_redacted_preview_and_recall(self):
        self.submit(self.large_output(20000), answer("ok"))
        text = results(self.requests[-1])[0]
        for expected in ("exit_code=7", "HEAD [REDACTED]", "TAIL [REDACTED]", "omitted"):
            self.assertIn(expected, text)
        self.assertNotIn("UNIQUE-MIDDLE", text)
        self.submit(batch(call("recall", output_id=output_id(text), query="UNIQUE-MIDDLE")), answer("ok"))
        self.assertIn("UNIQUE-MIDDLE", results(self.requests[-1])[-1])
        for path in self.home.rglob("*"):
            if path.is_file():
                self.assertNotIn(self.env["SERVICE_TOKEN"].encode(), path.read_bytes())

    def test_capture_gap_and_cache_disabled(self):
        self.submit(self.large_output(50000), answer("ok"))
        text = results(self.requests[-1])[0]
        self.assertIn("bytes omitted from capture", text)
        self.assertIn("HEAD [REDACTED]", text)
        self.assertIn("TAIL [REDACTED]", text)
        self.submit(batch(call("recall", output_id=output_id(text), query="omitted middle")), answer("ok"))
        self.assertIn("omitted middle", results(self.requests[-1])[-1])
        self.config("[tools]\ncache_outputs=false\n")
        self.submit(self.large_output(20000), answer("ok"), sid="off")
        self.assertNotIn("output_id=", results(self.requests[-1])[0])
        self.assertFalse(self.logs["off"].with_suffix(".outputs").exists())
        self.assertNotIn("UNIQUE-MIDDLE", self.logs["off"].read_text())


if __name__ == "__main__":
    if sys.argv[1:2] == ["--fixture"]:
        fixture(*sys.argv[2:])
    else:
        agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
        unittest.main(verbosity=2)
