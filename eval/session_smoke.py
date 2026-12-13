#!/usr/bin/env python3
"""Offline one-shot CLI regression test. Uses only a loopback model and temporary homes."""
import json
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.requests.append(body["messages"])
        reply = {"role": "assistant", "content": "reply-" + str(len(self.server.requests))}
        data = json.dumps({"choices": [{"message": reply, "finish_reason": "stop"}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def check(binary, root, server):
    def run(home, message, *args):
        home.mkdir(exist_ok=True)
        (home / "config.toml").write_text(
            f'[backend]\nbase_url = "http://127.0.0.1:{server.server_port}/v1"\nmodel = "local"\n'
            '[skills]\nenabled = false\n[audit]\nto_file = false\n'
        )
        return subprocess.run(
            [binary, "--scoot-home", home, "--readonly", "--no-stream", *args],
            input=message, cwd=root, env={"HOME": str(root)}, text=True, capture_output=True, timeout=10,
        )

    a, b = root / "A", root / "B"
    docs = []
    for home, marker in [(a, "橙色-64"), (b, "蓝色-72")]:
        result = run(home, marker)
        assert result.returncode == 0, result.stderr
        doc, = (home / "state/sessions").glob("*.jsonl")
        assert doc.stat().st_mode & 0o777 == 0o600
        docs.append(doc)

    for home, doc, marker in zip([a, b], docs, ["橙色-64", "蓝色-72"]):
        # An open descriptor must continue to see the original file across replacement.
        before = doc.read_bytes()
        with doc.open("rb") as old:
            result = run(home, "再问", "--resume", doc.stem)
            assert result.returncode == 0, result.stderr
            assert old.read() == before and doc.read_bytes().startswith(before)
        users = [m["content"] for m in server.requests[-1] if m["role"] == "user"]
        assert users == [marker, "再问"], users
        assert json.loads(doc.read_bytes().splitlines()[-1])["content"] == result.stdout.strip()

    doc = docs[0]
    before = doc.read_bytes()
    doc.chmod(0o400)
    try:
        result = run(a, "fail to save", "--resume", doc.stem)
        assert result.returncode == 3 and "SessionSaveFailed" in result.stderr, result
        assert result.stdout == "reply-5\n" and doc.read_bytes() == before
    finally:
        doc.chmod(0o600)
    assert [doc] == list(doc.parent.iterdir())

    for invalid in [b"", b" \n", before[:-1], before[:-4] + b"\n", before.rsplit(b"\n", 2)[0] + b"\n"]:
        doc.write_bytes(invalid)
        result = run(a, "do not send", "--resume", doc.stem)
        assert result.returncode == 1 and "InvalidSessionLog" in result.stderr, result
        assert not result.stdout and doc.read_bytes() == invalid
    doc.unlink()
    result = run(a, "do not send", "--resume", doc.stem)
    assert result.returncode == 1 and "SessionNotFound" in result.stderr, result
    assert not doc.exists()
    result = run(a, "x" * (512 * 1024 + 1))
    assert result.returncode == 2 and "StreamTooLong" in result.stderr, result
    assert len(server.requests) == 5, "invalid input reached model"


if __name__ == "__main__":
    executable = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    with HTTPServer(("127.0.0.1", 0), Model) as model, tempfile.TemporaryDirectory() as folder:
        model.requests = []
        server_thread = threading.Thread(target=model.serve_forever, daemon=True)
        server_thread.start()
        try:
            check(executable, Path(folder), model)
        finally:
            model.shutdown()
            server_thread.join()
    print("session smoke passed: isolated resume, atomic save, failure and truncation handling")
