#!/usr/bin/env python3
"""Record a task-local Git diff and replay metadata without executing tools."""

import argparse
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path


def git(cwd, *args, stdout=subprocess.PIPE, allowed=(0,)):
    # Use plumbing that never stages files, runs clean filters or refreshes the
    # real index. Disable external helpers even in the caller's Git config.
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    # Preserve standard ignore rules, including users' core.excludesFile.
    env.update(GIT_NO_LAZY_FETCH="1", GIT_NO_REPLACE_OBJECTS="1", GIT_ATTR_NOSYSTEM="1")
    result = subprocess.run(["git", "--no-optional-locks", "-c", "core.fsmonitor=false",
                             "-c", "core.hooksPath=" + os.devnull, *args],
                            cwd=cwd, env=env, stdout=stdout)
    if result.returncode not in allowed:
        raise ValueError(f"Git {args[0]} failed")
    return result.stdout


def entries(data):
    files = {}
    for item in data.split(b"\0")[:-1]:
        meta, name = item.split(b"\t", 1)
        mode, kind, oid = meta.split()
        if kind not in (b"blob", b"commit"):  # ls-files gives mode, oid, stage
            if oid != b"0":
                raise ValueError("resolve index conflicts before recording")
            oid = kind
        if mode != b"160000":  # submodules have separate worktrees
            files[os.fsdecode(name)] = (mode, oid)
    return files


def capture(root, name, dest, algorithm):
    # A tracked directory may have become a symlink during the task. Never
    # follow it while reading deleted paths or snapshotting new files.
    parts = name.split("/")
    if any(p in ("", ".", "..", ".git") for p in parts):
        raise ValueError("unsafe Git path")
    directory = os.open(root, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for part in parts[:-1]:
            new = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
            os.close(directory)
            directory = new
        leaf = parts[-1]
        info = os.stat(leaf, dir_fd=directory, follow_symlinks=False)
        target = dest / name
        target.parent.mkdir(parents=True, exist_ok=True)
        if stat.S_ISLNK(info.st_mode):
            link = os.readlink(leaf, dir_fd=directory)
            target.symlink_to(link)
            data = os.fsencode(link)
            return b"120000", algorithm(b"blob %d\0" % len(data) + data).hexdigest().encode()
        if not stat.S_ISREG(info.st_mode):
            return None
        fd = os.open(leaf, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    except (FileNotFoundError, NotADirectoryError):
        return None
    finally:
        os.close(directory)
    with os.fdopen(fd, "rb") as src, target.open("xb") as dst:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise ValueError("file type changed during capture")
        digest = algorithm(b"blob %d\0" % info.st_size)
        while chunk := src.read(1 << 20):
            digest.update(chunk)
            dst.write(chunk)
        executable = info.st_mode & stat.S_IXUSR
        os.fchmod(dst.fileno(), 0o700 if executable else 0o600)
    return (b"100755" if executable else b"100644"), digest.hexdigest().encode()


def snapshot(root, dest, previous=()):
    dest.mkdir()
    head = git(root, "rev-parse", "--quiet", "--verify", "HEAD", allowed=(0, 1)).strip()
    base = entries(git(root, "ls-tree", "-rz", head)) if head else {}
    index = entries(git(root, "ls-files", "--stage", "-z"))
    others = git(root, "ls-files", "--others", "--exclude-standard", "-z").split(b"\0")
    paths = set(previous) | base.keys() | index.keys()
    paths.update(os.fsdecode(n) for n in others if n and not n.endswith(b"/"))
    algorithm = hashlib.sha256 if git(root, "rev-parse", "--show-object-format").strip() == b"sha256" else hashlib.sha1
    files = {}
    for name in sorted(paths):
        value = capture(root, name, dest, algorithm)
        if value is not None:
            files[name] = value
    return head.decode() or None, base, index, files


def change(old, new):
    if old == new:
        return " "
    return "A" if old is None else "D" if new is None else "M"


# Never retain a reply, prompt text, call ID or arbitrary provider field.
TOOLS = set("bash file_read file_write file_edit grep glob outline http_request skill recall context_status "
            "context_pin context_compact mcp_search mcp_describe mcp_call".split())
NUMBERS = {"turn", "prompt", "completion", "cached", "total", "used_bytes", "wait_ms",
           "seq", "bytes", "code", "total_tokens", "compactions"}
FLAGS = {"usage_complete", "cached_known", "may_write"}


def metadata(raw):
    if len(raw) > 4096 or not raw.startswith(b"{"):
        return None
    try:
        item = json.loads(raw)
    except (ValueError, RecursionError):
        return None
    kind = item.get("event") if isinstance(item, dict) else None
    if isinstance(item, dict) and ("ok" in item or "reply" in item):
        return None
    if kind == "steer":
        turn = item.get("turn")
        return {"event": "steer", "turn": turn} if type(turn) is int else None
    if kind not in ("usage", "retry", "compacted", "tool_result", "terminal"):
        return None
    row = {"event": kind}
    if kind == "tool_result":
        item = item.get("receipt")
        if not isinstance(item, dict):
            return None
        tool = item.get("tool")
        row["tool"] = tool if isinstance(tool, str) and tool in TOOLS else "other"
    if item.get("status") in ("success", "error", "returned", "denied", "unknown"):
        row["status"] = item["status"]
    if item.get("reason") in ("rate_limit", "server_error", "context_length_exceeded",
                              "stream_options", "length", "blank"):
        row["reason"] = item["reason"]
    for key, value in item.items():
        if (key in NUMBERS and type(value) is int) or (key in FLAGS and type(value) is bool):
            row[key] = value
    return row


def run(command, serve_events, emit):
    try:
        task = subprocess.Popen(command, stdout=subprocess.PIPE if serve_events else None)
    except OSError as exc:
        print(f"Cannot run task ({exc.strerror})", file=sys.stderr)
        return 127
    try:
        with task as child:
            if serve_events:
                for line in child.stdout:
                    sys.stdout.buffer.write(line)
                    sys.stdout.buffer.flush()
                    if event := metadata(line):
                        emit(**event)
            code = child.wait()
            return code if code >= 0 else 128 - code
    except KeyboardInterrupt:
        return 130


def record(bundle, command, serve_events):
    root = Path(os.fsdecode(git(None, "rev-parse", "--show-toplevel")[:-1])).resolve()
    if bundle == root or root in bundle.parents:
        raise ValueError("choose a new review directory outside the worktree")
    bundle.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(dir=bundle) as tmp, \
            (bundle / "events.jsonl").open("x") as log, (bundle / "changes.diff").open("xb") as patch:
        os.fchmod(log.fileno(), 0o600)
        os.fchmod(patch.fileno(), 0o600)
        head, base, index, before = snapshot(root, Path(tmp) / "a")
        start = time.monotonic()

        def emit(**fields):
            fields["elapsed_ms"] = int((time.monotonic() - start) * 1000)
            print(json.dumps(fields), file=log, flush=True)

        emit(event="start", head=head)
        existing = {}
        for name in sorted(base.keys() | index.keys() | before.keys()):
            x = change(base.get(name), index.get(name))
            y = change(index.get(name), before.get(name))
            if x + y != "  ":
                existing[name] = "??" if x == " " and y == "A" else x + y
                emit(event="existing", path=name, state=existing[name])
        code = run(command, serve_events, emit)
        new_head, _, _, after = snapshot(root, Path(tmp) / "b", before)
        count = 0
        for name in sorted(before.keys() | after.keys()):
            delta = change(before.get(name), after.get(name))
            if delta != " ":
                emit(event="change", path=name, state=delta, before=existing.get(name, "  "))
                count += 1
        git(tmp, "diff", "--no-index", "--no-ext-diff", "--no-textconv", "--no-color",
            "--no-renames", "--no-prefix", "--", "a", "b", stdout=patch, allowed=(0, 1))
        emit(event="finish", head=new_head, exit_code=code, changed=count)
        return code


def show(bundle, filename):
    fd = os.open(bundle / filename, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as src:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("expected a regular review file")
        if sys.stdout.isatty():
            for line in src:
                sys.stdout.write("".join(c if c.isprintable() or c in "\n\t" else repr(c)[1:-1]
                                         for c in line.decode("utf-8", "backslashreplace")))
        else:
            shutil.copyfileobj(src, sys.stdout.buffer)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    sub = cli.add_subparsers(dest="action", required=True)
    capture_cmd = sub.add_parser("record", help="record DIR -- command [args] in a Git worktree")
    capture_cmd.add_argument("--serve-events", action="store_true", help="forward JSONL and record safe serve metadata")
    capture_cmd.add_argument("directory", type=Path, help="new private directory outside the worktree")
    capture_cmd.add_argument("command", nargs=argparse.REMAINDER)
    sub.add_parser("diff", help="print the saved task diff").add_argument("directory", type=Path)
    sub.add_parser("replay", help="print saved metadata as JSONL").add_argument("directory", type=Path)
    args = cli.parse_args()
    directory = args.directory.absolute()
    if directory.is_symlink():
        cli.error("choose a directory without a symlink at the leaf")
    bundle = directory.parent.resolve(strict=True) / directory.name
    if args.action == "record":
        if not args.command:
            cli.error("supply a command to run")
        return record(bundle, args.command, args.serve_events)
    show(bundle, "changes.diff" if args.action == "diff" else "events.jsonl")


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError) as error:
        sys.exit(f"Review failed ({error})")
