#!/usr/bin/env python3
"""Offline tests for read-only review bundles, using disposable Git repositories."""
import json
import os
import select
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


REVIEW = Path(__file__).resolve().parents[1] / "scripts" / "scoot_review.py"


class ReviewTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="scoot-review-test-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.bundle = self.root / "review"
        self.env = dict(HOME=str(self.root), PATH=os.environ["PATH"],
                        GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
        self.git("init", "-q")
        self.git("config", "user.name", "Scoot Fixture")
        self.git("config", "user.email", "test@example.invalid")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.repo, env=self.env)

    def invoke(self, *args, cwd=None, status=0, stdin=b""):
        proc = subprocess.run([sys.executable, REVIEW, *args], cwd=cwd or self.repo, env=self.env,
                              input=stdin, capture_output=True, timeout=20)
        self.assertEqual(proc.returncode, status, proc)
        return proc.stdout

    def replay(self):
        return [json.loads(row) for row in self.invoke("replay", self.bundle, cwd=self.root).splitlines()]

    def test_baseline_index_and_task_diff_are_separate(self):
        for name in ("edit.txt", "staged.txt", "gone", "old"):
            (self.repo / name).write_text("original\n")
        (self.repo / ".gitignore").write_text("ignored\n")
        self.git("add", ".")
        self.git("commit", "-qm", "base")
        for name in ("edit.txt", "staged.txt"):
            (self.repo / name).write_text("staged\n")
        self.git("add", ".")
        (self.repo / "edit.txt").write_text("local edit\n")
        (self.repo / "old").unlink()
        (self.repo / "private").write_text("unchanged-private-data\n")
        (self.repo / "ignored").write_text("ignored-private-data\n")
        (self.repo / "draft").write_text("before\n")
        index = self.repo / ".git" / "index"
        saved = (index.read_bytes(), self.git("rev-parse", "HEAD"))
        self.invoke("record", self.bundle, "--", sys.executable, "-c", r"""
from pathlib import Path
Path("edit.txt").write_text("task edit\n")
Path("gone").unlink()
Path("draft").write_text("after\n")
Path("new\nfile").write_text("added\n")
Path("ignored").write_text("ignored-after\n")
Path("object").write_bytes(b"\x00binary-data")
""")
        self.assertEqual(saved, (index.read_bytes(), self.git("rev-parse", "HEAD")))
        self.assertEqual((self.repo / "edit.txt").read_text(), "task edit\n")
        self.assertEqual(stat.S_IMODE(self.bundle.stat().st_mode), 0o700)
        self.assertEqual(sorted(f.name for f in self.bundle.iterdir()), ["changes.diff", "events.jsonl"])
        self.assertTrue(all(stat.S_IMODE(f.stat().st_mode) == 0o600 for f in self.bundle.iterdir()))
        patch = self.invoke("diff", self.bundle, cwd=self.root)
        self.assertIn(b"-local edit\n+task edit\n", patch)
        self.assertIn(b"-before\n+after\n", patch)
        self.assertIn(b"Binary files", patch)
        for private in (b"staged", b"private-data", b"ignored", b"binary-data"):
            self.assertNotIn(private, patch)
        rows = self.replay()
        self.assertEqual(rows[0]["event"], "start")
        prior = {row["path"]: row["state"] for row in rows if row["event"] == "existing"}
        self.assertEqual(prior, {"edit.txt": "MM", "old": " D", "staged.txt": "M ",
                                 "draft": "??", "private": "??"})
        changed = {r["path"]: (r["state"], r["before"]) for r in rows if r["event"] == "change"}
        self.assertEqual(changed, {"draft": ("M", "??"), "edit.txt": ("M", "MM"),
                                   "gone": ("D", "  "), "new\nfile": ("A", "  "), "object": ("A", "  ")})
        self.assertEqual((rows[-1]["event"], rows[-1]["changed"]), ("finish", 5))
        self.assertNotIn("task edit", str(rows))

    def test_serve_events_are_filtered_and_failures_never_replay(self):
        events = [
            dict(event="usage", turn=1, prompt=100, cached_known=False, output="private-output"),
            dict(event="retry", reason="server_error", wait_ms=200),
            dict(event="tool_result", receipt=dict(turn=1, tool="file_write", status="returned",
                                                   call_id="private-id", arguments="private-args")),
            dict(event="tool_result", receipt=dict(tool="private-tool", status="private-status")),
            dict(event="terminal", status="error", total=110, usage_complete=False),
            dict(ok=False, error="private-body"),
            dict(reply="private-reply"),
        ]
        stream = b"".join(json.dumps(row).encode() + b"\n" for row in events)
        forwarded = self.invoke("record", "--serve-events", self.bundle, "--", sys.executable, "-c", r"""
import sys
from pathlib import Path
with Path("count").open("a") as f:
    f.write("once\n")
sys.stdout.buffer.write(sys.stdin.buffer.read())
sys.exit(7)
""", "private-command", stdin=stream, status=7)
        self.assertEqual(forwarded, stream)
        rows = self.replay()
        self.assertEqual([row["event"] for row in rows],
                         ["start", "usage", "retry", "tool_result", "tool_result", "terminal", "change", "finish"])
        self.assertEqual(rows[3]["tool"], "file_write")
        self.assertEqual(rows[4]["tool"], "other")
        self.assertEqual(rows[-1]["exit_code"], 7)
        self.assertNotIn("private-", str(rows))
        self.assertEqual(self.replay(), rows)
        self.assertIn(b"+once", self.invoke("diff", self.bundle))
        self.assertEqual((self.repo / "count").read_text(), "once\n")

    def test_steer_checkpoint_is_forwarded_before_host_input(self):
        code = r"""
import json,sys
print('{"event":"steer","turn":1}', flush=True)
assert sys.stdin.readline().strip() == "private-instruction"
print("private-text")
print('{"ok":true,"reply":"private-reply"}')
"""
        cmd = [sys.executable, REVIEW, "record", "--serve-events", self.bundle,
               "--", sys.executable, "-c", code]
        with subprocess.Popen(cmd, cwd=self.repo, env=self.env, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                self.assertTrue(select.select([proc.stdout], [], [], 10)[0])
                self.assertEqual(json.loads(proc.stdout.readline()), {"event": "steer", "turn": 1})
                out, err = proc.communicate(b"private-instruction\n", timeout=10)
            finally:
                if proc.poll() is None:
                    proc.kill()
            self.assertEqual(proc.returncode, 0, err)
        self.assertIn(b"private-text", out)
        self.assertIn(b"private-reply", out)
        rows = self.replay()
        self.assertEqual([row["event"] for row in rows], ["start", "steer", "finish"])
        self.assertEqual(rows[1]["turn"], 1)
        self.assertNotIn("private-", str(rows))

    def test_no_filters_hooks_or_traversal(self):
        target = self.root / "outside"
        target.mkdir()
        (target / "note").write_text("outside-secret\n")
        folder = self.repo / "nested"
        folder.mkdir()
        (folder / "note").write_text("inside\n")
        (self.repo / ".gitattributes").write_text("* filter=custom diff=custom\n")
        self.git("add", ".")
        self.git("config", "filter.custom.clean", "touch FILTER; cat")
        self.git("config", "diff.custom.textconv", "touch TEXTCONV")
        self.git("config", "core.fsmonitor", "touch MONITOR")
        self.invoke("record", self.bundle, "--", sys.executable, "-c", """
from pathlib import Path
p = Path("nested")
(p / "note").unlink()
p.rmdir()
p.symlink_to("../outside")
""")
        patch = self.invoke("diff", self.bundle)
        self.assertIn(b"-inside", patch)
        self.assertNotIn(b"outside-secret", patch)
        self.assertEqual((target / "note").read_text(), "outside-secret\n")
        for token in ("FILTER", "TEXTCONV", "MONITOR"):
            self.assertFalse((self.repo / token).exists())
        # A stored patch cannot be substituted with a symlink to another file.
        path = self.bundle / "changes.diff"
        path.unlink()
        path.symlink_to(target / "note")
        self.assertEqual(self.invoke("diff", self.bundle, status=1), b"")

    def test_fresh_destination_required_outside_repo(self):
        self.bundle.mkdir()
        alias = self.root / "alias"
        alias.symlink_to(self.repo)
        for dest in (self.bundle, self.repo / "review", alias / "review"):
            self.invoke("record", dest, "--", sys.executable, "-c",
                        'open("ran", "w").close()', status=1)
        self.assertFalse((self.repo / "ran").exists())
        self.assertFalse((self.repo / "review").exists())
        self.assertFalse(list(self.bundle.iterdir()))


if __name__ == "__main__":
    unittest.main(verbosity=2)
