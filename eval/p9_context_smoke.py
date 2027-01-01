#!/usr/bin/env python3
"""Skill snapshots and local context pressure on real Scoot conversations."""
import json
import subprocess
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
import p8_tui_smoke as ui
from agent_smoke import answer, batch, call, names, results

LEGACY_HEADER = ('## Available Skills\nWhen a task matches one of these skills, call the '
                 '\u0060skill\u0060 tool with \u0060{"name":"<skill name>"}\u0060 to read its SKILL.md instructions first.\n')
LOAD = batch(call("skill", name="testskill"))


def skill(root, label, flag=""):
    path = root / ".agents/skills/testskill/SKILL.md"
    path.parent.mkdir(exist_ok=True, parents=True)
    path.write_text(f"---\nname: testskill\ndescription: DESC-{label}\n{flag}---\nBODY-{label}\n")
    (root / "AGENTS.md").write_text("GUIDE-" + label)


def trust(c, *paths):
    entries = json.dumps([str(p.resolve()) for p in paths])
    cfg = c.home / "config.toml"
    cfg.write_text(cfg.read_text().replace("enabled=false",
                                           f"trusted_project_dirs={entries}\nproject_instructions_dirs={entries}"))


class ContextTests(agent_smoke.LoopbackTest):
    def cmd(self, cwd, *args):
        return subprocess.run(self.base + list(args), cwd=cwd, env=self.env, input="", text=True,
                              capture_output=True, check=True, timeout=15).stdout.strip()

    def test_scope_on_resume_and_fork_legacy_archive_unchanged(self):
        d = self.root / "B"
        skill(self.root, "A")
        skill(d, "B")
        trust(self, self.root, d)
        self.submit(answer("done"))
        self.assertIn("DESC-A", str(self.requests[0]["messages"]))
        self.assertNotIn("DESC-A", str(self.archive()))
        # Pre-P9 transcripts had a generated system list. Leave real system instructions alone.
        history = self.archive()
        history[1:1] = [{"role": "system", "content": LEGACY_HEADER + "- testskill: DESC-A\n"},
                        {"role": "system", "content": "## Available Skills\ncustom text"}]
        self.logs["a"].write_text("".join(json.dumps(row) + "\n" for row in history))
        fork = self.cmd(d, "session", "fork", self.logs["a"].stem)
        for sid in [fork, self.logs["a"].stem]:
            self.model.requests, self.model.script = [], [LOAD, answer("done")]
            self.cmd(d, "--no-stream", "--resume", sid, "-e", "check")
            before, after = self.model.requests
            prompt = str(before["messages"])
            self.assertIn("custom text", prompt)
            self.assertIn("GUIDE-B", prompt)
            self.assertIn("DESC-B", prompt)
            self.assertNotIn("DESC-A", str(after["messages"]))
            self.assertIn("BODY-B", results(after)[-1])
            self.assertIn("DESC-A", (self.sessions / (sid + ".jsonl")).read_text())
        # Revoking only this directory also removes the old generated list.
        self.config()
        trust(self, self.root)
        self.model.requests, self.model.script = [], [answer("revoked")]
        self.cmd(d, "--no-stream", "--resume", fork, "-e", "revoked")
        self.assertNotIn("skill", names(self.model.requests[0]))
        self.assertNotIn("DESC-A", str(self.model.requests[0]["messages"][:3]))
        self.config()  # all automatic discovery disabled
        self.assertIn("Discovered 0 skills", self.cmd(d, "skills"))
        self.model.requests, self.model.script = [], [answer("done")]
        self.cmd(d, "--no-stream", "--resume", fork, "-e", "again")
        req, = self.model.requests
        self.assertNotIn("skill", names(req))
        self.assertNotIn("DESC-A", str(req["messages"][:3]))

    def test_do_not_advertise_or_auto_activate_manual_skills(self):
        trust(self, self.root)
        for flag in ("true", "yes", "1", "True", "true # manual", '"true" # manual'):
            skill(self.root, flag, f"disable-model-invocation: {flag}\n")
            self.submit(LOAD, answer("ok"), sid=flag)
            self.assertNotIn("skill", names(self.requests[0]))
            self.assertNotIn("DESC-", str(self.requests[0]))
            self.assertNotIn("BODY-", str(results(self.requests[1])))
            self.assertIn("testskill (manual)", self.cmd(self.root, "skills"))

    def test_old_goal_preview_under_hard_local_budget(self):
        self.config("[agent]\ncontext_budget_bytes=3000\n")
        goal, followup = "first:" + "中" * 667, "followup:" + "y" * 500
        self.submit(answer("ok"), goal=goal)
        self.submit(answer("done"), goal=followup)
        users = [m["content"] for m in self.requests[-1]["messages"] if m["role"] == "user"]
        self.assertEqual(users[-1], followup)
        self.assertLessEqual(len(users[0].encode()), 1024)
        self.assertIn("truncated", users[0])
        self.assertEqual(self.archive()[1]["content"], goal)
        self.submit(sid="other", goal="y" * 3100, error="ContextBudgetExceeded")
        self.submit(goal="y" * 2700, error="ContextBudgetExceeded")

    def test_pinned_first_goal_is_not_shortened(self):
        self.config("[agent]\ncontext_budget_bytes=6000\n")
        self.submit(batch(call("context_pin", seq=2)), answer("ok"), goal="z" * 2000)
        self.config("[agent]\ncontext_budget_bytes=3000\n")
        self.submit(goal="new" * 180, error="ContextBudgetExceeded")


class SkillUI(ui.TerminalTest):
    def test_refresh_on_tui_resume_fork_and_compaction(self):
        skill(self.root, "old")
        trust(self, self.root)
        self.submit(answer("old-session"))
        sid = self.logs["a"].stem
        history = self.archive()
        history.insert(1, {"role": "system", "content": LEGACY_HEADER + "- testskill: DESC-old\n"})
        self.logs["a"].write_text("".join(json.dumps(row) + "\n" for row in history))
        self.start(batch(call("context_compact", summary="handoff")), LOAD, answer("compact-ok"),
                   answer("fork-ok"))
        skill(self.root, "current")
        self.wait("old-session", f"/resume {sid}\r".encode())
        self.wait("compact-ok", b"check\r")
        for req in self.model.requests:
            content = str(req["messages"])
            self.assertNotIn("DESC-old", content)
            self.assertIn("DESC-current", content)
        self.assertIn("BODY-current", results(self.model.requests[-1])[-1])
        self.wait("Forked", b"/fork\r")
        skill(self.root, "manual", "disable-model-invocation: true\n")
        self.wait("fork-ok", b"check again\r")
        self.assertNotIn("skill", names(self.model.requests[-1]))
        self.assertNotIn("DESC-old", str(self.model.requests[-1]["messages"]))
        self.exit()

    def test_deliberate_selection_only_for_this_request(self):
        skill(self.root, "private", "disable-model-invocation: true\n")
        trust(self, self.root)
        self.start(LOAD, answer("skill-done"), answer("new-turn"), answer("refreshed"))
        self.wait("Unknown skill", b"/skill missing\r")
        self.assertFalse(self.model.requests)
        self.wait("skill-done", b"/skill testskill check file\r")
        self.assertIn("DESC-private", str(self.model.requests[0]["messages"]))
        self.assertIn("BODY-private", results(self.model.requests[1])[-1])
        self.wait("new-turn", b"next\r")
        self.assertNotIn("skill", names(self.model.requests[-1]))
        skill(self.root, "fresh")
        self.wait("refreshed", b"next again\r")
        self.assertIn("DESC-fresh", str(self.model.requests[-1]["messages"]))
        self.exit()


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
