#!/usr/bin/env python3
"""Compare full and minimal on identical, independently graded local file tasks."""
import argparse
import http.client
import json
import os
import random
import re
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
    turns: int = 8

    def accepts(self, cwd, reply):
        expected = self.files.copy()
        if self.target:
            expected[self.target] = self.expected
        elif reply.strip() != self.expected:
            return False
        return {f.relative_to(cwd).as_posix(): f.read_bytes()
                for f in cwd.rglob("*") if f.is_file()} == {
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


def extra_cases(trial):
    # Generate fresh fixture names and answers for each trial. All models and
    # experimental conditions in that trial see exactly the same input bytes.
    rng = random.Random(trial)
    source = f"source-{rng.randrange(100000)}.txt"
    data = f"alpha-{rng.randrange(100000)}\nomega-{rng.randrange(100000)}" + ("\n" if trial % 2 == 0 else "")
    key = rng.choice(("mint", "pine", "sage"))
    routes = {k: f"r-{rng.randrange(100000)}" for k in ("mint", "pine", "sage")}
    chain = [f"step-{n}.txt" for n in rng.sample(range(100000), 10)]
    codes = [str(rng.randrange(100, 1000)) for _ in chain]
    steps = {name: f"code={code}\nnext={nxt}\n"
             for name, code, nxt in zip(chain, codes, chain[1:] + ["END"])}
    return (
        Case("copy", f"Copy {source} to copy.txt byte for byte, preserving the end of the file.",
             {source: data}, data, "copy.txt"),
        Case("cross", "Read input/active.txt. Find that key in config/routes.ini and write only "
             "its value followed by a newline to out/route.txt.",
             {"input/active.txt": key + "\n", "config/routes.ini": "".join(
                 f"{k}={v}\n" for k, v in routes.items())}, routes[key] + "\n", "out/route.txt"),
        Case("long", f"Start at {chain[0]}. Follow the next file links until END. Write the ten "
             "codes in traversal order to codes.txt, one per line with a final newline.",
             steps, "\n".join(codes) + "\n", "codes.txt", turns=16),
    )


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
            allowed |= {str(Path(f).parent) for f in allowed}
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


def hide_feedback(messages):
    # Call IDs may be reused in later batches. Never rewrite numbered file
    # contents, another tool's result, the user's goal or budget feedback.
    reads = set()
    for msg in messages:
        if msg["role"] == "assistant":
            reads = {c["id"] for c in msg.get("tool_calls") or [] if c["function"]["name"] == "file_read"}
        elif msg["role"] == "tool" and msg["tool_call_id"] in reads:
            header, sep, rest = msg["content"].partition("\n")
            header = re.sub(r" \[final newline=(?:yes|no)\]:$", ":", header)
            msg["content"] = header + sep + rest


def adapt_request(server, body):
    if server.prompts is None and server.feedback == "visible":
        return body
    request = json.loads(body)
    messages = request["messages"]
    if server.prompts is not None:
        # Observe both unmodified profiles first. Only the prompt is swapped.
        # The binary still advertises and enforces its own selected tools.
        system = messages[0]
        actual = system["content"]
        if system["role"] != "system" or actual != server.prompts.setdefault(server.profile, actual):
            raise ValueError("unexpected system prompt")
        system["content"] = server.prompts[server.prompt_profile]
    if server.feedback == "hidden":
        hide_feedback(messages)
    return json.dumps(request, separators=(",", ":"), ensure_ascii=False).encode()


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
            conn.request("POST", path, adapt_request(server, body), {"Content-Type": "application/json"})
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
    # Only count explicitly reported, valid fields. A malformed nested value
    # must not fall back to a conflicting cache hit count.
    if not isinstance(usage, dict):
        return set()
    prompt = usage.get("prompt_tokens", usage.get("input_tokens"))
    completion = usage.get("completion_tokens", usage.get("output_tokens"))
    details = usage.get("prompt_tokens_details", {})
    cached = (details.get("cached_tokens", usage.get("prompt_cache_hit_tokens"))
              if isinstance(details, dict) else None)
    total = usage.get("total_tokens")
    fields = set()
    if type(prompt) is int and 0 <= prompt < 2**64:
        fields.add("prompt")
        if type(cached) is int and 0 <= cached <= prompt:
            fields.add("cached")
    if type(completion) is int and 0 <= completion < 2**64:
        fields.add("completion")
    if (type(total) is int and 0 < total < 2**64) or {"prompt", "completion"} <= fields:
        fields.add("total")
    return fields


def account(events, requests, fields, signatures):
    usage = [e for e in events if e.get("event") == "usage"]
    tools = [e["receipt"] for e in events if e.get("event") == "tool_result"]
    complete = requests > 0 and len(usage) == requests == len(fields)
    known = set.intersection(*fields) if complete else set()
    if any(e.get("cached_known") is False for e in usage):
        known.discard("cached")
    if any(e.get("usage_complete") is False for e in events):
        known.discard("total")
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


def attempt(binary, endpoint, timeout, model, profile, case, trial, *,
            prompt_profile=None, prompts=None, feedback="visible"):
    with tempfile.TemporaryDirectory(prefix="scoot-ab-") as tmp, \
            ThreadingHTTPServer(("127.0.0.1", 0), Gate) as server:
        server.endpoint, server.timeout, server.case = endpoint, timeout, case
        server.profile, server.prompt_profile = profile, prompt_profile or profile
        server.prompts, server.feedback = prompts, feedback
        server.requests, server.failure, server.coverage, server.signatures = 0, None, [], []
        cwd, home = Path(tmp) / "work", Path(tmp) / "home"
        cwd.mkdir()
        home.mkdir()
        for name, text in case.files.items():
            (cwd / name).parent.mkdir(parents=True, exist_ok=True)
            (cwd / name).write_bytes(text.encode())
        (home / "config.json").write_text(json.dumps({
            "backend": {"base_url": f"http://127.0.0.1:{server.server_port}/v1",
                        "model": model, "temperature": 0},
            "skills": {"enabled": False}, "agent": {"max_turns": case.turns},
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
        return dict(model=model, profile=profile, prompt_profile=server.prompt_profile, feedback=feedback,
                    case=case.name, trial=trial, passed=not failure,
                    failure=failure, seconds=round(elapsed, 4), **metrics)


def summarize(rows):
    groups = {}
    for row in rows:
        key = (row["model"], row["profile"], row.get("prompt_profile", row["profile"]),
               row.get("feedback", "visible"), row.get("build"))
        groups.setdefault(key, []).append(row)
    for (model, profile, prompt_profile, feedback, build), tasks in groups.items():
        passed = sum(r["passed"] for r in tasks)
        result = dict(model=model, profile=profile, prompt_profile=prompt_profile, feedback=feedback,
                      attempts=len(tasks), passed=passed,
                      pass_rate=passed / len(tasks))
        for key in ("seconds", "requests", "usage_events", "prompt", "completion", "total", "cached",
                    "uncached", "operations", "repeats", "tool_errors", "compactions"):
            values = [r[key] for r in tasks]
            result[key] = sum(values) if None not in values else None
        for key in ("uncached", "seconds", "repeats"):
            result[key + "_per_success"] = result[key] / passed if passed and result[key] is not None else None
        if build:
            result["build"] = build
        yield result


def conditions(prompts, feedback, order):
    # First capture both native prompts. Reverse the order of the matched
    # and swapped pairs on alternate cases once both prompts are available.
    a, b = PROFILES if order % 2 else PROFILES[::-1]
    pairs = [(a, a), (b, b)]
    if prompts is not None:
        pairs += [(a, b), (b, a)]
        if len(prompts) == 2 and order % 2 == 0:
            pairs = pairs[2:] + pairs[:2]
    modes = ("visible", "hidden") if feedback == "both" else (feedback,)
    for profile, prompt in pairs:
        for mode in modes if order % 2 else reversed(modes):
            yield profile, prompt, mode


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--bin", type=Path, default=Path("zig-out/bin/scoot"))
    cli.add_argument("--baseline-bin", type=Path,
                     help="pair each condition with another binary, alternating which runs first")
    cli.add_argument("--base-url", default="http://127.0.0.1:8900/v1", type=local_url)
    cli.add_argument("--model", action="append", required=True, help="repeat to compare models")
    cli.add_argument("--timeout", type=int, default=150, help="wall seconds per attempt")
    cli.add_argument("--trials", type=int, default=1)
    cli.add_argument("--matrix", action="store_true",
                     help="cross both system prompts with both tool profiles and include three more cases")
    cli.add_argument("--feedback", choices=("visible", "hidden", "both"), default="visible",
                     help="show or hide the final newline marker in file_read results, or run both")
    cli.add_argument("--case", action="append", choices=[c.name for c in CASES + extra_cases(1)],
                     help="run only these fixtures, repeatable")
    args = cli.parse_args()
    if args.trials < 1 or args.timeout < 1:
        cli.error("trials and timeout must be positive")
    rows = []
    for model in args.model:
        prompts = {} if args.matrix else None
        for trial in range(1, args.trials + 1):
            cases = CASES + extra_cases(trial) if args.matrix or args.case else CASES
            for i, case in enumerate(cases):
                if args.case and case.name not in args.case:
                    continue
                for j, (profile, prompt, mode) in enumerate(conditions(prompts, args.feedback, i + trial)):
                    builds = [("candidate", args.bin)]
                    if args.baseline_bin:
                        builds.append(("baseline", args.baseline_bin))
                        if (i + j + trial) % 2:
                            builds.reverse()
                    for build, binary in builds:
                        row = attempt(binary.resolve(), args.base_url, args.timeout, model,
                                      profile, case, trial, prompt_profile=prompt,
                                      prompts=prompts, feedback=mode)
                        if args.baseline_bin:
                            row["build"] = build
                        rows.append(row)
    print(json.dumps(dict(tasks=rows, summary=list(summarize(rows))), indent=2))


if __name__ == "__main__":
    main()
