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
from unittest.mock import patch


REVIEW = Path(__file__).resolve().parents[1] / "scripts" / "scoot_review.py"

sys.dont_write_bytecode = True
sys.path.insert(0, str(REVIEW.parent))
import scoot_review as review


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

    def test_default_skips_sparse_files_and_never_invents_a_deletion(self):
        with (self.repo / "big").open("wb") as stream:
            stream.truncate(12 << 20)
        self.git("add", "big")
        self.invoke("record", self.bundle, "--", sys.executable, "-c", """
from pathlib import Path
assert not list(Path("../review").glob("*/a/big"))
Path("big").write_text("now small")
Path("covered").write_text("hello")
""")
        patch = self.invoke("diff", self.bundle)
        self.assertNotIn(b"big", patch)
        self.assertIn(b"+hello", patch)
        rows = self.replay()
        omitted, = (r for r in rows if r["event"] == "omitted")
        self.assertEqual((omitted["side"], omitted["path"], omitted["reason"]), ("before", "big", "file_limit"))
        self.assertFalse(any(r.get("path") == "big" and r["event"] != "omitted" for r in rows))
        self.assertFalse(rows[-1]["complete"])
        self.assertEqual(rows[-1]["changed"], 1)

    def test_growing_file_drops_both_sides_and_respects_exit(self):
        (self.repo / "before").write_text("small")
        self.git("add", "before")
        self.invoke("record", "--max-file-bytes", "5", self.bundle, "--", sys.executable, "-c", """
from pathlib import Path
Path("before").write_text("larger")
Path("new").write_text("aaaaaa")
with Path("once").open("a") as f:
    f.write("once")
raise SystemExit(7)
""", status=7)
        self.assertEqual((self.repo / "once").read_text(), "once")
        rows = self.replay()
        self.assertEqual([(r["path"], r["side"]) for r in rows if r["event"] == "omitted"],
                         [("before", "after"), ("new", "after")])
        self.assertEqual([r["path"] for r in rows if r["event"] == "change"], ["once"])
        self.assertEqual(rows[-1]["exit_code"], 7)
        patch = self.invoke("diff", self.bundle)
        self.assertNotIn(b"before", patch)
        self.assertNotIn(b"aaaaaa", patch)
        self.assertNotIn(b"small", patch)
        self.assertIn(b"+once", patch)

    def test_shared_total_includes_both_snapshots_and_symlinks(self):
        (self.repo / "a").write_text("abc")
        (self.repo / "b").symlink_to("abc")
        self.invoke("record", "--max-total-bytes", "9", self.bundle, "--", sys.executable, "-c",
                    'from pathlib import Path; Path("a").write_text("XYZ")')
        rows = self.replay()
        self.assertEqual(rows[-1]["snapshot_bytes"], 9)
        self.assertEqual(rows[-1]["omitted"], 1)
        self.assertEqual([(r["path"], r["reason"]) for r in rows if r["event"] == "omitted"],
                         [("b", "total_limit")])
        patch = self.invoke("diff", self.bundle)
        self.assertNotIn(b"b/b", patch)
        self.assertNotIn(b"a/b", patch)
        self.assertIn(b"+XYZ", patch)

    def test_free_space_reserve_preserves_task_and_protects_both_sides(self):
        (self.repo / "a").write_text("one")
        self.invoke("record", "--min-free-bytes", str(1 << 62), self.bundle, "--", sys.executable, "-c",
                    'from pathlib import Path; Path("a").unlink(); Path("b").write_text("two")')
        self.assertEqual((self.repo / "b").read_text(), "two")
        self.assertEqual(self.invoke("diff", self.bundle), b"")
        rows = self.replay()
        self.assertEqual([(r["path"], r["side"], r["reason"]) for r in rows if r["event"] == "omitted"],
                         [("a", "before", "free_space"), ("b", "after", "free_space")])
        self.assertEqual((rows[-1]["changed"], rows[-1]["snapshot_bytes"]), (0, 0))

    def test_exact_limit_and_negative_settings(self):
        (self.repo / "a").write_text("1234")
        for flag in ("--max-file-bytes", "--max-total-bytes", "--min-free-bytes"):
            self.invoke("record", flag, "-1", self.bundle, "--", sys.executable, "-c",
                        'open("ran", "w").close()', status=2)
        self.assertFalse((self.repo / "ran").exists())
        self.assertFalse(self.bundle.exists())
        self.invoke("record", "--max-file-bytes", "4", "--max-total-bytes", "8",
                    self.bundle, "--", sys.executable, "-c", "pass")
        self.assertTrue(self.replay()[-1]["complete"])

    def test_growth_during_copy_is_omitted_and_partial_copy_removed(self):
        budget = review.Budget(max_file_bytes=4)
        path = self.repo / "a"
        path.write_text("1234")
        check = budget.space

        def grow(dest, size):
            check(dest, size)
            if budget.reserved:
                path.write_text("12345")

        with patch.object(budget, "space", grow):
            dest = self.root / "snapshot"
            _, _, _, result = review.snapshot(self.repo, dest, budget, "before")
        self.assertEqual(result, {})
        self.assertFalse((dest / "a").exists())
        self.assertEqual(budget.omitted, {"a": ("before", "changed_during_capture")})

    def test_incomplete_patch_never_publishes_partial_output(self):
        for folder, data in (("a", "old"), ("b", "new")):
            (self.root / folder).mkdir()
            (self.root / folder / "x").write_text(data)
        with (self.root / "patch").open("xb", buffering=0) as stream:
            with self.assertRaises(review.Omitted):
                review.git(self.root, "diff", "--no-index", "a", "b", patch=stream,
                           budget=review.Budget(min_free_bytes=1 << 62), allowed=(0, 1))
        self.assertEqual((self.root / "patch").read_bytes(), b"")

    def test_question_progress_metadata_only(self):
        events = [{"event": "question", "id": "private-id", "question": "private-text"},
                  {"event": "progress", "turn": 8, "tool_results": 10, "detail": "private-report"},
                  {"event": "session", "session_id": "private-id"}]
        stream = b"".join(json.dumps(row).encode() + b"\n" for row in events)
        forwarded = self.invoke("record", "--serve-events", self.bundle, "--", sys.executable,
                                "-c", "import sys; sys.stdout.write(sys.stdin.read())", stdin=stream)
        self.assertEqual(forwarded, stream)
        rows = self.replay()
        self.assertEqual([r["event"] for r in rows], ["start", "question", "progress", "finish"])
        self.assertEqual(rows[2]["tool_results"], 10)
        self.assertNotIn("private-", str(rows))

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
