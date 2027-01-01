#!/usr/bin/env python3
"""Compare full and minimal on identical, independently graded local file tasks."""
import argparse
import http.client
import json
import os
import subprocess
import tempfile
import threading
import time
from contextlib import suppress
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit


@dataclass(frozen=True)
class Case:
    name: str
    goal: str
    files: dict
    expected: str
    target: str = ""

    def accepts(self, cwd, reply):
        expected = self.files.copy()
        if self.target:
            expected[self.target] = self.expected
        elif reply.strip() != self.expected:
            return False
        return {f.name: f.read_bytes() for f in cwd.iterdir()} == {
            name: data.encode() for name, data in expected.items()
        }


CASES = (
    Case("lookup", "Look up the staging route in routes.ini. Reply only with its value.",
         {"routes.ini": "dev=r-982\nstaging=r-137\nprod=r-819\n"}, "r-137"),
    Case("edit", "In workers.ini change only the staging workers to 7. Preserve all other bytes.",
         {"workers.ini": "[prod]\nworkers=3\n# test pool\n[staging]\nworkers=3\n"},
         "[prod]\nworkers=3\n# test pool\n[staging]\nworkers=7\n", "workers.ini"),
    Case("join", "Read east.csv and west.csv. Write the IDs marked ready in BOTH files to "
         "ready.txt, sorted ascending, one per line with a final newline.",
         {"east.csv": "id,state\nD,ready\nB,ready\nA,ready\nC,hold\n",
          "west.csv": "id,state\nA,ready\nC,ready\nB,hold\nD,ready\n"}, "A\nD\n", "ready.txt"),
)
PROFILES = ("full", "minimal")


def local_url(value):
    url = urlsplit(value)
    if (url.scheme != "http" or url.hostname not in ("localhost", "127.0.0.1", "::1")
            or url.username is not None or url.query or url.fragment or url.port == 0):
        raise ValueError("expected a loopback HTTP base URL without credentials, query or fragment")
    return ("::1" if url.hostname == "::1" else "127.0.0.1", url.port or 80,
            url.path.rstrip("/") + "/chat/completions")


def unique_keys(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("ambiguous JSON")
    return obj


def check_call(case, call):
    fn = call["function"]
    name = fn["name"]
    args = json.loads(fn["arguments"], object_pairs_hook=unique_keys)
    if name in ("file_edit", "file_write"):
        allowed = {case.target} if case.target else set()
    elif name in ("file_read", "outline", "grep", "glob"):
        allowed = set(case.files) | ({case.target} if case.target else set())
        if name in ("grep", "glob"):
            allowed.add(".")
    else:
        raise ValueError("not a fixture tool")
    key = "root" if name == "glob" else "path"
    path = args.get(key, ".")
    if path.startswith("./"):
        path = path[2:] or "."
    if path not in allowed:
        raise ValueError("outside fixture")
    # Normalize only for counting repeats. Preserve the model's actual arguments.
    args[key] = path
    return name, json.dumps(args, sort_keys=True)


class Gate(BaseHTTPRequestHandler):
    """Keep both real tool schemas intact. Never dispatch an unapproved batch."""

    def log_message(self, *_):
        pass

    def do_POST(self):
        server = self.server
        server.requests += 1
        host, port, path = server.endpoint
        conn = http.client.HTTPConnection(host, port, timeout=server.timeout)
        try:
            body = self.rfile.read(int(self.headers["Content-Length"]))
            conn.request("POST", path, body, {"Content-Type": "application/json"})
            response = conn.getresponse()
            if response.status != 200:
                raise ValueError("upstream failure")
            data = json.loads(response.read(8 * 1024 * 1024), object_pairs_hook=unique_keys)
            choice = data["choices"][0]
            calls = choice["message"].get("tool_calls") or []
            try:
                signatures = [check_call(server.case, call) for call in calls]
            except (AttributeError, KeyError, TypeError, ValueError):
                # Preserve usage for rejected proposals, including mixed batches.
                server.failure = "blocked"
                choice.update(message={"role": "assistant", "content": "blocked"}, finish_reason="stop")
            else:
                server.signatures.extend(signatures)
            server.coverage.append(coverage(data.get("usage") or {}))
            payload = json.dumps(data, allow_nan=False).encode()
        except (OSError, http.client.HTTPException, AttributeError, IndexError, KeyError,
                TypeError, ValueError, RecursionError):
            server.failure = "backend"
            with suppress(ConnectionError):
                self.send_error(400)
            return
        finally:
            conn.close()
        with suppress(ConnectionError):
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)


def coverage(usage):
    # Missing fields default to zero in serve. Only count explicitly reported values.
    prompt = usage.get("prompt_tokens", usage.get("input_tokens"))
    completion = usage.get("completion_tokens", usage.get("output_tokens"))
    cached = (usage.get("prompt_tokens_details") or {}).get("cached_tokens")
    total = usage.get("total_tokens")
    fields = set()
    if type(prompt) is int and prompt >= 0:
        fields.add("prompt")
        if type(cached) is int and 0 <= cached <= prompt:
            fields.add("cached")
    if type(completion) is int and completion >= 0:
        fields.add("completion")
    if (type(total) is int and total > 0) or {"prompt", "completion"} <= fields:
        fields.add("total")
    return fields


def account(events, requests, fields, signatures):
    usage = [e for e in events if e.get("event") == "usage"]
    tools = [e["receipt"] for e in events if e.get("event") == "tool_result"]
    complete = requests > 0 and len(usage) == requests == len(fields)
    known = set.intersection(*fields) if complete else set()
    prompt = sum(e["prompt"] for e in usage) if "prompt" in known else None
    cached = sum(e["cached"] for e in usage) if "cached" in known else None
    # Each event's total already includes earlier turns.
    observed = usage[-1]["total"] if usage else None
    matched = [t["tool"] for t in tools] == [name for name, _ in signatures]
    return dict(requests=requests, usage_events=len(usage), observed_total=observed,
                total=observed if "total" in known else None, prompt=prompt, cached=cached,
                completion=sum(e["completion"] for e in usage) if "completion" in known else None,
                uncached=prompt - cached if cached is not None else None,
                operations=len(tools), repeats=len(tools) - len(set(signatures)) if matched else None,
                tool_errors=sum(t["status"] != "returned" for t in tools),
                compactions=sum(e.get("event") == "compacted" for e in events))


def attempt(binary, endpoint, timeout, model, profile, case, trial):
    with tempfile.TemporaryDirectory(prefix="scoot-ab-") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), Gate) as server:
        server.endpoint, server.timeout, server.case = endpoint, timeout, case
        server.requests, server.failure, server.coverage, server.signatures = 0, None, [], []
        cwd, home = Path(tmp) / "work", Path(tmp) / "home"
        cwd.mkdir()
        home.mkdir()
        for name, text in case.files.items():
            (cwd / name).write_bytes(text.encode())
        (home / "config.json").write_text(json.dumps({
            "backend": {"base_url": f"http://127.0.0.1:{server.server_port}/v1",
                        "model": model, "temperature": 0},
            "skills": {"enabled": False}, "agent": {"max_turns": 8},
            "tools": {"policy": "guarded", "confine_writes": True, "block_internal_http": True},
        }))
        goal = case.goal + " Use only native file or search tools with relative paths. No shell or network."
        request = {"method": "run", "params": {"events": True, "goal": goal}}
        cmd = [binary, "--scoot-home", home, "--tool-profile", profile, "serve"]
        worker = threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True)
        worker.start()
        start = time.monotonic()
        try:
            proc = subprocess.run(cmd, cwd=cwd, env={"HOME": str(home), "PATH": os.defpath},
                                  input=(json.dumps(request) + "\n").encode(), capture_output=True,
                                  timeout=timeout)
            output, failure = proc.stdout, server.failure or ("process" if proc.returncode else None)
        except subprocess.TimeoutExpired as exc:
            output, failure = exc.stdout or b"", "timeout"
        finally:
            elapsed = time.monotonic() - start
            server.shutdown()
            worker.join()
        events = []
        for row in output.split(b"\n")[:-1]:
            try:
                events.append(json.loads(row))
            except ValueError:
                failure = failure or "serve"
                break
        metrics = account(events, server.requests, server.coverage, server.signatures)
        final = events[-1] if events else {}
        if not failure and not final.get("ok"):
            failure = final.get("error", "serve")
        used_tool = metrics["operations"] > metrics["tool_errors"]
        if not failure and (not used_tool or not case.accepts(cwd, final["reply"])):
            failure = "acceptance"
        return dict(model=model, profile=profile, case=case.name, trial=trial, passed=not failure,
                    failure=failure, seconds=round(elapsed, 4), **metrics)


def summarize(rows):
    groups = {}
    for row in rows:
        groups.setdefault((row["model"], row["profile"]), []).append(row)
    for (model, profile), tasks in groups.items():
        passed = sum(r["passed"] for r in tasks)
        result = dict(model=model, profile=profile, attempts=len(tasks), passed=passed,
                      pass_rate=passed / len(tasks))
        for key in ("seconds", "requests", "usage_events", "prompt", "completion", "total", "cached",
                    "uncached", "operations", "repeats", "tool_errors", "compactions"):
            values = [r[key] for r in tasks]
            result[key] = sum(values) if None not in values else None
        for key in ("uncached", "seconds", "repeats"):
            result[key + "_per_success"] = result[key] / passed if passed and result[key] is not None else None
        yield result


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--bin", type=Path, default=Path("zig-out/bin/scoot"))
    cli.add_argument("--base-url", default="http://127.0.0.1:8900/v1", type=local_url)
    cli.add_argument("--model", action="append", required=True, help="repeat to compare models")
    cli.add_argument("--timeout", type=int, default=150, help="wall seconds per attempt")
    cli.add_argument("--trials", type=int, default=1)
    args = cli.parse_args()
    if args.trials < 1 or args.timeout < 1:
        cli.error("trials and timeout must be positive")
    rows = []
    for model in args.model:
        for trial in range(1, args.trials + 1):
            for i, case in enumerate(CASES):
                for profile in PROFILES if (i + trial) % 2 else reversed(PROFILES):
                    rows.append(attempt(args.bin.resolve(), args.base_url, args.timeout,
                                        model, profile, case, trial))
    print(json.dumps(dict(tasks=rows, summary=list(summarize(rows))), indent=2))


if __name__ == "__main__":
    main()
