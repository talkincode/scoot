#!/usr/bin/env python3
"""Opt-in host identity, questions, progress and request-only budget feedback."""
import json
import sys
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
import agent_smoke
from agent_smoke import answer, batch, call, names, results
from p4_smoke import failure
from p8_steer_smoke import ServeTest, START, CONTINUE, CANCEL, READ, WRITE, note, lines
from p8_tui_smoke import TerminalTest


def run(**kwargs):
    return {"method": "run", "params": {"goal": "initial", **kwargs}}


def control(method, row, **kwargs):
    return {"method": method, "params": {"id": row["id"], **kwargs}}


ASK = batch(call("request_user_input", question="Which region?"))
LIST = {"method": "session.list"}


class IdentityTests(ServeTest):
    def test_default_single_line_and_opt_in_start(self):
        bad = failure(400, "rejected")
        rows = self.run_script([bad, bad, answer("done")], run(), run(session=True), run(session=True))
        self.assertEqual(rows[0], {"ok": False, "error": "BackendError"})
        self.assertEqual(rows[1], {"event": "session", "session_id": rows[2]["session_id"]})
        self.assertFalse(rows[2]["recovery_required"])
        self.assertEqual(rows[3], {"event": "session", "session_id": rows[4]["session_id"]})
        self.assertTrue(rows[4]["ok"])
        self.assertNotEqual(rows[2]["session_id"], rows[4]["session_id"])
        self.assertFalse(list(self.sessions.glob("*.pending")))

    def test_distinct_cancellations_without_events(self):
        req = run(steer=True)
        rows = self.run_script([WRITE, WRITE], req, CANCEL, req, CANCEL, LIST)
        pending = {path.stem for path in self.sessions.glob("*.pending")}
        self.assertEqual(len(pending), 2)
        self.assertEqual({rows[i]["session_id"] for i in (1, 3)}, pending)
        for i in (1, 3):
            self.assertTrue(rows[i]["recovery_required"])
            self.assertEqual(rows[i]["error"], "Cancelled")
        self.assertEqual(rows[4], {"ok": True, "count": 0})
        self.assertNotIn("echo once", str(rows))
        self.assertEqual((self.root / "count").read_text(), "once\nonce\n")

    def test_id_flushed_before_first_tool_receipt(self):
        self.config("[tools]\ntimeout_ms=3000\n")
        p = self.start(batch(call("bash", command="touch started; while [ ! -f release ]; do sleep .05; done")))
        p.stdin.write(lines(run(session=True, steer=True)))
        start = self.row(p)
        self.assertEqual(start["event"], "session")
        end = time.monotonic() + 2.5
        while not (self.root / "started").exists():
            self.assertLess(time.monotonic(), end)
            time.sleep(.02)
        pending = self.sessions / (start["session_id"] + ".pending")
        self.assertIn("unknown", pending.read_text())
        (self.root / "release").touch()
        self.assertEqual(self.row(p)["event"], "steer")
        p.stdin.write(lines(CANCEL))
        self.assertEqual(self.row(p), dict(ok=False, error="Cancelled", session_id=pending.stem,
                                           recovery_required=True))

    def test_failed_save_checks_actual_journal(self):
        p = self.start(READ, answer("unsaved"))
        p.stdin.write(lines(run(session=True, steer=True)))
        sid = self.row(p)["session_id"]
        self.assertEqual(self.row(p)["event"], "steer")
        (self.sessions / (sid + ".jsonl")).mkdir()
        p.stdin.write(lines(CONTINUE))
        row = self.row(p)
        self.assertEqual(row["session_id"], sid)
        self.assertFalse(row["ok"])
        self.assertIn(row["error"], ("InvalidSessionLog", "SessionReloadRequired"))
        self.assertTrue(row["recovery_required"])
        self.assertTrue((self.sessions / (sid + ".pending")).is_file())


class InteractionTests(ServeTest):
    def test_default_hidden_and_batch_isolation(self):
        rows = self.run_script([ASK, answer("done")], run())
        self.assertEqual(len(rows), 1)
        self.assertNotIn("request_user_input", names(self.requests[0]))
        self.assertIn("questions disabled", results(self.requests[-1])[-1])
        mix = batch(call("file_write", path="stray", content="x"),
                    call("request_user_input", question="Proceed?"))
        rows = self.run_script([mix], run(questions=True))
        self.assertEqual(rows[0]["error"], "UnexpectedToolCall")
        self.assertFalse(rows[0]["recovery_required"])
        self.assertFalse((self.root / "stray").exists())

    def test_correlated_answer_skip_and_distinct_steer(self):
        p = self.start(ASK, ASK, READ, answer("done"))
        p.stdin.write(lines(run(questions=True, steer=True)))
        first = self.row(p)
        self.assertEqual(first, {"event": "question", "id": first["id"], "question": "Which region?"})
        self.assertIn("request_user_input", names(self.requests[0]))
        p.stdin.write(lines(control("answer", first, text="/mode yolo 华南")))
        second = self.row(p)
        self.assertEqual(second["event"], "question")
        self.assertNotEqual(first["id"], second["id"])
        self.assertIn("/mode yolo 华南", results(self.requests[1])[-1])
        p.stdin.write(lines(control("skip", second)))
        self.assertEqual(self.row(p), {"event": "steer", "turn": 3})
        self.assertIn("[Skipped]", results(self.requests[2])[-1])
        p.stdin.write(lines(note("literal")))
        done = self.row(p)
        self.assertTrue(done["ok"])
        self.assertEqual(len(self.requests), 4)
        self.assertEqual(self.requests[-1]["messages"][-1], {"role": "user", "content": "literal"})
        self.assertFalse(list(self.sessions.glob("*.pending")))

    def test_metadata_excludes_answer_and_redacts_question(self):
        ask = batch(call("request_user_input", question="value: redact-this-token"))
        p = self.start(ask, answer("ok"))
        p.stdin.write(lines(run(events=True, questions=True)))
        self.assertEqual(self.row(p)["event"], "usage")
        event = self.row(p)
        self.assertIn("REDACTED", event["question"])
        p.stdin.write(lines(control("answer", event, text="private-value redact-this-token")))
        tail = [self.row(p) for _ in range(4)]
        self.assertEqual([r.get("event") for r in tail], ["tool_result", "usage", "terminal", None])
        self.assertNotIn("private-value", str(tail))
        tool = results(self.requests[-1])[-1]
        self.assertIn("private-value", tool)
        self.assertNotIn("redact-this-token", tool)

    def test_invalid_answer_eof_and_cancel_do_not_continue(self):
        for method, text in (("cancel", None), ("continue", None), ("approve", None), ("answer", ""),
                             ("answer", "a" * 4097), ("answer", "\0"), ("stale", "x"), ("eof", None)):
            with self.subTest(method=method, size=len(text or "")):
                self.requests.clear()
                p = self.start(ASK, WRITE)
                p.stdin.write(lines(run(questions=True)))
                q = self.row(p)
                if method == "stale":
                    q["id"] = "previous"
                    method = "answer"
                if method == "eof":
                    p.stdin.close()
                else:
                    p.stdin.write(lines(control(method, q, text=text)))
                err = self.row(p)
                self.assertEqual(err["error"], "Cancelled" if method in ("cancel", "eof") else "InvalidAnswer")
                self.assertTrue(err["recovery_required"])
                self.assertEqual(len(self.requests), 1)
                self.assertFalse((self.root / "count").exists())
                if method != "eof":
                    p.stdin.close()
                self.assertEqual(p.wait(timeout=5), 0)

    def test_question_deadline_bounds_partial_response(self):
        self.config("[agent]\ntask_timeout_ms=1500\n")
        p = self.start(ASK)
        p.stdin.write(lines(run(questions=True)))
        q = self.row(p)
        p.stdin.write(lines(control("answer", q, text="unfinished"))[:-1])
        row = self.row(p)
        self.assertEqual(row["error"], "TaskTimeout")
        self.assertTrue(row["recovery_required"])
        self.assertEqual(p.wait(timeout=5), 0)
        self.assertEqual(len(self.requests), 1)

    def test_progress_bounded_without_extra_calls(self):
        rows = self.run_script([READ] * 21 + [answer("ok")], run(progress=True))
        self.assertEqual([r["turn"] for r in rows[:-1]], [5, 10, 15])
        self.assertTrue(rows[-1]["ok"])
        for row in rows[:-1]:
            self.assertEqual(set(row), {"event", "turn", "elapsed_ms", "tool_results"})
            self.assertEqual(row["tool_results"], row["turn"])
            self.assertEqual(row["event"], "progress")
        self.assertEqual(len(self.requests), 22)

    def test_visible_content_resets_progress_and_default_silent(self):
        spoke = batch(call("file_read", path="note"))
        spoke[0]["content"] = "working"
        script = [READ] * 4 + [spoke] + [READ] * 4 + [answer("ok")]
        rows = self.run_script(script + [READ] * 5 + [answer("next")], run(progress=True), run())
        self.assertEqual([r["reply"] for r in rows], ["ok", "next"])

    def test_budget_is_stable_and_never_enters_archive(self):
        self.config("[agent]\nmax_total_tokens=8000\ntask_timeout_ms=10000\n")
        rows = self.run_script([READ, READ, READ, answer("ok")], START, CONTINUE, note("MORE"), CONTINUE)
        msgs = [r["messages"] for r in self.requests]
        for turn, (prev, cur) in enumerate(zip(msgs, msgs[1:]), 2):
            self.assertEqual(cur[:len(prev)], prev)
            tools = [m["content"] for m in cur if m["role"] == "tool"]
            self.assertIn(f"[scoot] turn={turn}/", tools[-1])
            self.assertTrue(all(t.count("[scoot] turn=") == 1 for t in tools))
        self.assertEqual([m["content"] for m in msgs[-1] if m["role"] == "user"], ["initial", "MORE"])
        archived = (self.sessions / (rows[-1]["session_id"] + ".jsonl")).read_text()
        self.assertNotIn("[scoot] turn=", archived)

    def test_changed_pins_cannot_move_feedback_to_user_text(self):
        pin = lambda seq: call("context_pin", seq=seq)
        script = [batch(pin(2)), READ, batch(call("context_compact", summary="first handoff")),
                  READ, batch(pin(0), pin(2)), answer("done")]
        rows = self.run_script(script, START, note("first"), CONTINUE, note("second"), CONTINUE, CONTINUE)
        self.assertTrue(rows[-1]["ok"], rows)
        for req in self.requests:
            for msg in req["messages"]:
                if msg["role"] != "tool":
                    self.assertNotIn("[scoot] turn=", msg["content"] or "")
        self.assertEqual([m["content"] for m in self.requests[-1]["messages"] if m["role"] == "user"],
                         ["initial", "first", "second"])

    def test_budget_opt_out_and_explicit_status(self):
        self.config("[agent]\nbudget_feedback=false\n")
        rows = self.run_script([READ, batch(call("context_status")), answer("ok")], START, note("extra"), CONTINUE)
        self.assertTrue(rows[-1]["ok"])
        self.assertNotIn("[scoot]", str(self.requests[1]))
        self.assertEqual(str(self.requests[2]).count("[scoot] turn="), 1)


class TerminalQuestions(TerminalTest):
    def test_questions_do_not_authorize_or_execute_commands(self):
        write = batch(call("file_write", path="unexpected", content="wrong"))
        self.start(ASK, write, answer("finished"))
        self.wait("Questions on", b"/questions\r")
        self.wait("Answer · Enter", b"go\r")
        self.wait("Allow file_write", b"/mode yolo\ra")
        self.wait("finished", b"n")
        self.exit()
        self.assertFalse((self.root / "unexpected").exists())
        self.assertIn("/mode yolo", results(self.model.requests[1])[-1])

    def test_esc_skips_and_progress_opt_in(self):
        self.start(ASK, *([READ] * 5), answer("ok-finished"))
        self.wait("Questions on", b"/questions\r")
        self.wait("Progress on", b"/progress\r")
        self.wait("Answer · Enter", b"go\r")
        screen = self.wait("ok-finished", b"\x1b")
        self.exit()
        self.assertIn(b"5 tool results", screen)
        self.assertIn("[Skipped]", results(self.model.requests[1])[-1])


if __name__ == "__main__":
    agent_smoke.BINARY = Path(sys.argv.pop(1) if len(sys.argv) > 1 else "zig-out/bin/scoot").resolve()
    unittest.main(verbosity=2)
