#!/usr/bin/env python3
"""Offline CLI regressions for long session rows and bounded transcript recall."""
import json
import os
import re
import subprocess
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call, results


class HistoryTests(agent_smoke.LoopbackTest):
    def cli(self, *args):
        return subprocess.run(self.base + list(args), cwd=self.root, env=self.env,
                              input="", capture_output=True, text=True, timeout=20, check=True).stdout

    def test_continue_latest_long_reply_and_fork(self):
        self.submit(answer("earlier"), sid="old", goal="old-session")
        old = self.logs["old"]
        before = old.read_bytes()
        os.utime(old, (1, 1))  # Keep ordering deterministic on coarse filesystems.
        text = "x" * 1_100_000
        self.submit(answer(text), sid="new", goal="new-session")
        new = self.logs["new"]
        self.assertIn(new.stem, self.cli("sessions"))
        listed = subprocess.run(self.base + ["serve"], cwd=self.root, env=self.env, check=True,
                                text=True, capture_output=True, timeout=20,
                                input='{"method":"session.list"}\n')
        self.assertEqual(json.loads(listed.stdout), {"ok": True, "count": 2})
        shown = self.cli("session", "show", new.stem)
        self.assertEqual(json.loads(shown.splitlines()[-1])["content"], text)
        self.model.requests, self.model.script = [], [answer("continued")]
        self.cli("-c", "--no-stream", "-e", "follow up")
        self.assertEqual(len(self.model.requests), 1)
        self.assertEqual([m["content"] for m in self.model.requests[0]["messages"]
                          if m["role"] == "user"], ["new-session", "follow up"])
        self.assertEqual(old.read_bytes(), before)
        self.assertEqual(self.archive("new")[-1]["content"], "continued")
        branch = self.cli("session", "fork", new.stem).strip()
        self.assertEqual(self.cli("session", "show", branch), self.cli("session", "show", new.stem))

    def test_titles_are_valid_utf8(self):
        self.submit(answer("saved"), goal="a" + "中" * 55)
        self.assertIn("a" + "中" * 39 + "...", self.cli("sessions"))

    def recall(self, **args):
        self.submit(batch(call("recall", **args)), answer("done"), goal="find a record")
        return results(self.requests[-1])[-1]

    def test_middle_of_compacted_message_under_small_budget(self):
        # Include both multibyte boundaries and an unbroken line.
        target = "第50项=斑马"
        text = "大" * 1500 + target + "🐳" * 800
        self.submit(answer(text))
        self.config("[agent]\ncontext_budget_bytes=3000\nbudget_feedback=false\n")
        excerpt = self.recall(query="第50项")
        self.assertFalse(any(target in m["content"] for m in self.requests[0]["messages"]))
        self.assertIn(target, excerpt)
        self.assertIn("[3]", excerpt)
        self.assertLessEqual(len(excerpt.encode()), 1000)
        self.assertEqual(self.archive()[2]["content"], text)

    def test_long_goal_leaves_room_for_match_and_page_cursor(self):
        self.config(window=65536)
        self.submit(answer("a" * 5000 + "TARGET=ZEBRA" + "b" * 5000), goal="x" * 2050)
        self.submit(answer("TARGET=SECOND"), goal="more")
        self.config("[agent]\ncontext_budget_bytes=3000\nbudget_feedback=false\n")
        page = self.recall(query="TARGET", limit=1)
        self.assertIn("TARGET=ZEBRA", page)
        self.assertIn("offset=5", page)
        self.assertIn("TARGET=SECOND", self.recall(query="TARGET", offset=5))

    def test_multiline_archive_and_explicit_seq_keep_the_hit(self):
        text = ("prefix-" + "a" * 74 + "\n") * 180 + "TARGET_1254=ZEBRA\n" + ("b" * 82 + "\n") * 180
        self.submit(answer(text))
        self.config("[agent]\nbudget_feedback=false\n")
        for args in ({}, {"seq": 3, "context": 3}):
            excerpt = self.recall(query="TARGET_1254", **args)
            self.assertIn("TARGET_1254=ZEBRA", excerpt)
            self.assertLessEqual(len(excerpt.encode()), 8192)
            self.assertEqual(self.archive()[2]["content"], text)

    def test_page_cursor_uses_archive_sequence_without_repeating_its_own_results(self):
        self.config("[agent]\nbudget_feedback=false\n")
        for i in range(5):
            self.submit(answer(f"ticket {i}"))
        for start, expected, cursor in [(1, [3, 5], "7"), (7, [7, 9], "11"), (11, [11], None)]:
            page = self.recall(query="ticket", offset=start, limit=2)
            self.assertEqual([int(v) for v in re.findall(r"^\[(\d+)\]", page, re.M)], expected)
            match = re.search(r"offset=(\d+)", page)
            self.assertEqual(match[1] if match else None, cursor)
        self.assertEqual(self.recall(query="ticket", offset=12), "No matches in transcript.")


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
