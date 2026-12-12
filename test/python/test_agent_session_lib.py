import hashlib
import importlib.util
import json
import os
import subprocess
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
LIB_FILE = ROOT / "lib/python/agent_session_lib.py"


def load_module():
    spec = importlib.util.spec_from_file_location("agent_session_lib", LIB_FILE)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


session = load_module()


class ElispStringTests(unittest.TestCase):
    def test_escapes_quotes_backslashes_and_newlines(self):
        value = 'a "quoted" \\ path\nsecond line'
        encoded = session.elisp_string(value)
        self.assertEqual(json.loads(encoded), value)
        self.assertTrue(encoded.startswith('"') and encoded.endswith('"'))


class MarkerDeliveredTests(unittest.TestCase):
    def write(self, directory, records):
        transcript = Path(directory) / "t.jsonl"
        transcript.write_text(
            "".join(json.dumps(r) + "\n" for r in records), encoding="utf-8"
        )
        return transcript

    @staticmethod
    def claude_user(text):
        return {"type": "user", "message": {"role": "user", "content": text}}

    @staticmethod
    def codex_user(text):
        return {
            "type": "response_item",
            "payload": {
                "type": "message",
                "role": "user",
                "content": [{"type": "input_text", "text": text}],
            },
        }

    def test_missing_transcript_is_not_delivered(self):
        self.assertFalse(session._marker_delivered("/nonexistent/t.jsonl", 0, "M"))

    def test_marker_bearing_user_message_past_offset_is_delivered(self):
        with tempfile.TemporaryDirectory() as directory:
            first = self.claude_user("earlier prompt")
            transcript = self.write(directory, [first])
            offset = transcript.stat().st_size
            with transcript.open("a", encoding="utf-8") as stream:
                stream.write(json.dumps(self.claude_user("ORCHESTRATOR RULING x")) + "\n")
            self.assertTrue(
                session._marker_delivered(str(transcript), offset, "ORCHESTRATOR RULING")
            )
            self.assertTrue(
                session._marker_delivered(str(transcript), 0, "earlier prompt")
            )

    def test_growth_without_the_marker_is_not_delivered(self):
        with tempfile.TemporaryDirectory() as directory:
            transcript = self.write(directory, [self.claude_user("earlier prompt")])
            offset = transcript.stat().st_size
            bookkeeping = [
                {"type": "attachment", "attachment": {"type": "agent_listing_delta"}},
                {"type": "system", "subtype": "compact_boundary"},
                {"type": "assistant", "message": {"role": "assistant",
                                                  "content": [{"type": "text", "text": "MARKER"}]}},
            ]
            with transcript.open("a", encoding="utf-8") as stream:
                for record in bookkeeping:
                    stream.write(json.dumps(record) + "\n")
            self.assertGreater(transcript.stat().st_size, offset)
            self.assertFalse(session._marker_delivered(str(transcript), offset, "MARKER"))

    def test_marker_before_the_offset_does_not_count(self):
        with tempfile.TemporaryDirectory() as directory:
            transcript = self.write(directory, [self.claude_user("MARKER old")])
            offset = transcript.stat().st_size
            self.assertFalse(session._marker_delivered(str(transcript), offset, "MARKER"))

    def test_codex_user_shape_is_recognized(self):
        with tempfile.TemporaryDirectory() as directory:
            transcript = self.write(directory, [self.codex_user("body\nREVIEW: go")])
            self.assertTrue(session._marker_delivered(str(transcript), 0, "REVIEW: go"))

    def test_prompt_queued_by_a_busy_session_is_delivered(self):
        text = "[header id MARKER]\nbody"
        sha = hashlib.sha256(text.encode("utf-8")).hexdigest()
        queued = [
            {"type": "queue-operation", "operation": "enqueue", "content": text},
            {"type": "attachment",
             "attachment": {"type": "queued_command", "prompt": text}},
        ]
        for record in queued:
            with tempfile.TemporaryDirectory() as directory:
                transcript = self.write(directory, [record])
                self.assertTrue(session._marker_delivered(
                    str(transcript), 0, "MARKER", expected_prompt_sha256=sha))
                self.assertFalse(session._marker_delivered(
                    str(transcript), 0, "MARKER", expected_prompt_sha256="0" * 64))

    def test_other_queue_and_attachment_records_are_not_delivered(self):
        records = [
            {"type": "queue-operation", "operation": "remove", "content": "MARKER"},
            {"type": "queue-operation", "operation": "dequeue"},
            {"type": "attachment",
             "attachment": {"type": "hook_success", "prompt": "MARKER"}},
            {"type": "attachment", "attachment": "MARKER"},
        ]
        with tempfile.TemporaryDirectory() as directory:
            transcript = self.write(directory, records)
            self.assertFalse(session._marker_delivered(str(transcript), 0, "MARKER"))


class TranscriptOffsetTests(unittest.TestCase):
    def test_missing_transcript_reports_zero(self):
        state = {"reviewer": {"transcript": "/nonexistent/t.jsonl"}}
        self.assertEqual(session._transcript_offset(state, "reviewer"), 0)

    def test_existing_transcript_reports_size(self):
        with tempfile.TemporaryDirectory() as directory:
            transcript = Path(directory) / "t.jsonl"
            transcript.write_text("payload\n", encoding="utf-8")
            state = {"reviewer": {"transcript": str(transcript)}}
            self.assertEqual(
                session._transcript_offset(state, "reviewer"),
                transcript.stat().st_size,
            )


class UserMarkerOffsetTests(unittest.TestCase):
    def write_transcript(self, directory, records):
        transcript = Path(directory) / "codex.jsonl"
        transcript.write_text(
            "".join(json.dumps(record) + "\n" for record in records),
            encoding="utf-8",
        )
        return transcript

    def user_record(self, text):
        return {
            "type": "response_item",
            "payload": {
                "type": "message",
                "role": "user",
                "content": [{"type": "input_text", "text": text}],
            },
        }

    def test_returns_byte_offset_of_marker_bearing_user_message(self):
        with tempfile.TemporaryDirectory() as directory:
            first = self.user_record("unrelated prompt")
            second = self.user_record("body\nREVIEW COMPLETE: plan")
            transcript = self.write_transcript(directory, [first, second])
            expected = len(json.dumps(first)) + 1
            self.assertEqual(
                session._user_marker_offset(transcript, "REVIEW COMPLETE: plan"),
                expected,
            )

    def test_missing_marker_and_missing_file_return_none(self):
        with tempfile.TemporaryDirectory() as directory:
            transcript = self.write_transcript(
                directory, [self.user_record("nothing here")]
            )
            self.assertIsNone(session._user_marker_offset(transcript, "MARKER"))
        self.assertIsNone(
            session._user_marker_offset("/nonexistent/t.jsonl", "MARKER")
        )

    def test_undecodable_lines_are_skipped_without_losing_offsets(self):
        with tempfile.TemporaryDirectory() as directory:
            transcript = Path(directory) / "codex.jsonl"
            garbage = b"not json at all\n"
            record = json.dumps(self.user_record("MARKER")).encode() + b"\n"
            transcript.write_bytes(garbage + record)
            self.assertEqual(
                session._user_marker_offset(transcript, "MARKER"), len(garbage)
            )


class TranscriptMessageTests(unittest.TestCase):
    def test_reads_claude_codex_and_task_complete_shapes(self):
        records = [
            {
                "timestamp": "2026-08-24T10:00:00Z",
                "message": {"role": "user", "content": "a user prompt"},
            },
            {
                "timestamp": "2026-08-24T10:01:00Z",
                "message": {
                    "role": "assistant",
                    "content": [{"type": "text", "text": "claude reply"}],
                },
            },
            {
                "timestamp": "2026-08-24T10:02:00Z",
                "type": "response_item",
                "payload": {
                    "type": "message",
                    "content": [{"type": "output_text", "text": "codex reply"}],
                },
            },
            {
                "timestamp": "2026-08-24T10:03:00Z",
                "type": "event_msg",
                "payload": {
                    "type": "task_complete",
                    "last_agent_message": "final answer",
                },
            },
        ]
        with tempfile.TemporaryDirectory() as directory:
            transcript = Path(directory) / "t.jsonl"
            transcript.write_text(
                "".join(json.dumps(record) + "\n" for record in records),
                encoding="utf-8",
            )
            messages = session.transcript_messages(transcript)

        self.assertEqual(
            [(m["kind"], m["text"]) for m in messages],
            [
                ("assistant", "claude reply"),
                ("message", "codex reply"),
                ("complete", "final answer"),
            ],
        )

    def test_offset_bounds_the_read_and_stale_offset_returns_nothing(self):
        record = {
            "timestamp": "2026-08-24T10:00:00Z",
            "message": {"role": "assistant", "content": "bounded"},
        }
        with tempfile.TemporaryDirectory() as directory:
            transcript = Path(directory) / "t.jsonl"
            line = json.dumps(record) + "\n"
            transcript.write_text(line * 2, encoding="utf-8")
            self.assertEqual(
                len(session.transcript_messages(transcript, offset=len(line))), 1
            )
            self.assertEqual(
                session.transcript_messages(transcript, offset=len(line) * 2 + 1),
                [],
            )


class EmacsBoundaryTests(unittest.TestCase):
    def test_run_emacs_json_round_trips_through_private_temp_file(self):
        def emulate_emacs(expr):
            marker = '(let ((out '
            start = expr.index(marker) + len(marker)
            end = expr.index('))', start)
            path = Path(json.loads(expr[start:end]))
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            path.write_text('{"state":"busy"}', encoding="utf-8")
            return "nil"

        with mock.patch.object(session, "run_emacs_eval", side_effect=emulate_emacs):
            self.assertEqual(session.run_emacs_json("'x"), {"state": "busy"})

    def test_buffer_backend_reports_detected_symbol_or_none(self):
        with mock.patch.object(session, "run_emacs_eval", return_value="codex"):
            self.assertEqual(session.buffer_backend("*codex:x*"), "codex")
        with mock.patch.object(session, "run_emacs_eval", return_value="none"):
            self.assertIsNone(session.buffer_backend("*scratch*"))

    def test_submit_function_rejects_unknown_backend(self):
        with self.assertRaises(SystemExit):
            session._submit_function("gemini")
        self.assertEqual(session._submit_function("claude-code"), "agent-submit")
        self.assertEqual(session._submit_function("codex"), "agent-submit")


class CorrelatedEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="agent-evidence-test-", dir="/tmp")
        self.addCleanup(self.scratch.cleanup)
        self.path = Path(self.scratch.name) / "synthetic.jsonl"
        self.prompt = "Review synthetic artifact A\nRECEIPT: unique-attempt"
        self.sha = hashlib.sha256(self.prompt.encode()).hexdigest()

    def write(self, *records):
        self.path.write_text("".join(json.dumps(obj) + "\n" for obj in records))

    def user(self, text=None):
        return MarkerDeliveredTests.claude_user(self.prompt if text is None else text)

    def assistant(self, text="PHASE COMPLETE: spec", stop_reason=None, extra=None):
        content = [{"type": "text", "text": text}]
        if extra:
            content.append(extra)
        return {"type": "assistant", "message": {
            "role": "assistant", "stop_reason": stop_reason, "content": content}}

    def codex(self, kind="message", **values):
        return {"type": "response_item", "payload": {"type": kind, **values}}

    def terminal(self):
        return session.latest_transcript_return(self.path, expected_prompt_sha256=self.sha)

    def test_same_marker_different_prompt_cannot_acknowledge(self):
        self.write(self.user(self.prompt.replace("artifact A", "artifact B")))
        self.assertFalse(session._marker_delivered(
            str(self.path), 0, "RECEIPT:", expected_prompt_sha256=self.sha))
        self.assertIsNone(session._user_marker_offset(
            self.path, "RECEIPT:", expected_prompt_sha256=self.sha))

    def test_exact_full_prompt_receipt_supports_both_schemas(self):
        for record in (self.user(), MarkerDeliveredTests.codex_user(self.prompt)):
            with self.subTest(record=record["type"]):
                self.write(record)
                self.assertTrue(session._marker_delivered(
                    str(self.path), 0, "RECEIPT:", expected_prompt_sha256=self.sha))
                self.assertEqual(session._user_marker_offset(
                    self.path, "RECEIPT:", expected_prompt_sha256=self.sha), 0)

    def test_claude_null_stop_reason_text_is_a_terminal_candidate(self):
        self.write(self.user(), self.assistant())
        self.assertEqual(self.terminal()["text"], "PHASE COMPLETE: spec")

    def test_harness_injected_user_records_do_not_end_the_prompt_turn(self):
        teammate = ("Another Claude session sent a message:\n"
                    "<teammate-message teammate_id=\"conn-asana\">done</teammate-message>")
        task = "<task-notification>\n<task-id>b1</task-id>\n</task-notification>"
        reminder = "<system-reminder>\n[SYSTEM NOTIFICATION - NOT USER INPUT]\n</system-reminder>"
        compaction = ("This session is being continued from a previous conversation that "
                      "ran out of context. The summary below covers the earlier portion.")
        for wakeup in (teammate, task, reminder, compaction):
            with self.subTest(wakeup=wakeup[:20]):
                self.write(self.user(), self.assistant("waiting", stop_reason="end_turn"),
                           self.user(wakeup), self.assistant(stop_reason="end_turn"))
                self.assertEqual(self.terminal()["text"], "PHASE COMPLETE: spec")
        # An explicit non-human origin is injected even without a known wrapper.
        origin_record = dict(self.user("plain text"), origin={"kind": "system"})
        self.write(self.user(), origin_record, self.assistant(stop_reason="end_turn"))
        self.assertEqual(self.terminal()["text"], "PHASE COMPLETE: spec")
        # A human-origin record is a real prompt even when it looks like a wrapper.
        human_record = dict(self.user(teammate), origin={"kind": "human"})
        self.write(self.user(), human_record, self.assistant(stop_reason="end_turn"))
        self.assertIsNone(self.terminal())
        # An ordinary later prompt still ends the turn.
        self.write(self.user(), self.user("unrelated follow-up"),
                   self.assistant(stop_reason="end_turn"))
        self.assertIsNone(self.terminal())

    # A synthetic Codex review turn, in the shape codex-cli 0.177.3 records:
    # context Codex writes itself, the prompt, work, and a marked final answer.

    MARKER = "REVIEW COMPLETE: synthetic-run"
    CONTEXT = "# AGENTS.md instructions for /synthetic\n\n<INSTRUCTIONS>fixture</INSTRUCTIONS>"
    ENVIRONMENT = "<environment_context><cwd>/synthetic</cwd></environment_context>"

    @staticmethod
    def codex_labelled(kinds, *texts, turn="turn-1"):
        """A Codex user-role message whose parts Codex labelled with KINDS."""
        return {"type": "response_item", "payload": {
            "type": "message", "role": "user",
            "content": [{"type": "input_text", "text": text} for text in texts],
            "internal_chat_message_metadata_passthrough": {
                "turn_id": turn, "content_item_kinds": list(kinds)}}}

    @staticmethod
    def codex_event(kind, turn="turn-1", **values):
        return {"type": "event_msg", "payload": {"type": kind, "turn_id": turn, **values}}

    def codex_work(self, call):
        return [self.codex("reasoning", summary=[]),
                self.codex("custom_tool_call", name="exec", call_id=call, input="fixture"),
                self.codex("custom_tool_call_output", call_id=call, output="fixture"),
                self.codex_event("token_count")]

    def codex_completion(self, turn="turn-1"):
        final = "Two synthetic findings.\n\n" + self.MARKER
        return [self.codex(role="assistant", phase="final_answer",
                           content=[{"type": "output_text", "text": final}]),
                self.codex_event("token_count", turn),
                self.codex_event("task_complete", turn, last_agent_message=final)]

    def codex_review_turn(self, *mid_turn):
        """The records of one review turn, with MID_TURN between two tool calls."""
        return [
            {"type": "session_meta", "payload": {"id": "fixture-id", "cwd": "/synthetic"}},
            self.codex_event("task_started"),
            self.codex(role="developer",
                       content=[{"type": "input_text", "text": "base instructions"}]),
            self.codex_labelled(
                ["agents_md.instructions", "environments.environment_context"],
                self.CONTEXT, self.ENVIRONMENT),
            {"type": "world_state", "payload": {"full": True, "state": {}}},
            {"type": "turn_context", "payload": {"turn_id": "turn-1", "cwd": "/synthetic"}},
            self.codex_labelled(["user.text"], self.prompt),
            self.codex_event("item_completed", item={
                "type": "UserMessage", "content": [{"type": "text", "text": self.prompt}]}),
            self.codex(role="assistant", phase="commentary",
                       content=[{"type": "output_text", "text": "Reading the plan."}]),
            *self.codex_work("call-1"),
            *mid_turn,
            *self.codex_work("call-2"),
            *self.codex_completion(),
        ]

    def codex_context_update(self):
        """What Codex writes when its context changes while a turn runs."""
        return [self.codex_labelled(["agents_md.instructions"], self.CONTEXT + " changed"),
                {"type": "world_state", "payload": {
                    "full": False, "state": {"agents_md": {"text": "fixture changed"}}}}]

    def test_codex_context_injected_mid_turn_does_not_end_the_prompt_turn(self):
        self.write(*self.codex_review_turn())
        self.assertEqual(self.terminal()["kind"], "complete")
        # The reported case: the instruction files changed while the review ran.
        self.write(*self.codex_review_turn(*self.codex_context_update()))
        returned = self.terminal()
        self.assertEqual(returned["kind"], "complete")
        self.assertEqual(returned["text"].splitlines()[-1], self.MARKER)
        # The final answer itself is the candidate before the turn's completion event.
        self.write(*self.codex_review_turn(*self.codex_context_update())[:-2])
        returned = self.terminal()
        self.assertEqual(returned["kind"], "message")
        self.assertEqual(returned["text"].splitlines()[-1], self.MARKER)
        # Either recognized kind, alone or together, is context.
        for kinds, texts in (
                (["environments.environment_context"], [self.ENVIRONMENT]),
                (["agents_md.instructions", "environments.environment_context"],
                 [self.CONTEXT, self.ENVIRONMENT])):
            with self.subTest(kinds=kinds):
                self.write(*self.codex_review_turn(self.codex_labelled(kinds, *texts)))
                self.assertEqual(self.terminal()["kind"], "complete")
        # Context written between the final answer and the completion keeps the return.
        records = self.codex_review_turn()
        self.write(*records[:-1], *self.codex_context_update(), records[-1])
        self.assertEqual(self.terminal()["kind"], "complete")

    def test_codex_user_message_mid_turn_still_ends_the_prompt_turn(self):
        # Only the kinds Codex records make a message context; its text never does.
        refusing = {
            "a later prompt": self.codex_labelled(["user.text"], "unrelated follow-up"),
            "context text labelled as a prompt": self.codex_labelled(["user.text"], self.CONTEXT),
            "context text with no kinds recorded": MarkerDeliveredTests.codex_user(self.CONTEXT),
            "an unrecognized kind": self.codex_labelled(["unknown.kind"], self.CONTEXT),
            "a prompt beside context": self.codex_labelled(
                ["agents_md.instructions", "user.text"], self.CONTEXT, "follow-up"),
            "fewer kinds than parts": self.codex_labelled(
                ["agents_md.instructions"], self.CONTEXT, "follow-up"),
            "more kinds than parts": self.codex_labelled(
                ["agents_md.instructions", "environments.environment_context"], self.CONTEXT),
            "a kind that is not a string": self.codex_labelled([None], self.CONTEXT),
        }
        for name, record in refusing.items():
            with self.subTest(name):
                self.write(*self.codex_review_turn(record))
                self.assertIsNone(self.terminal())
                # Context that follows a user message does not give the turn back.
                self.write(*self.codex_review_turn(record, *self.codex_context_update()))
                self.assertIsNone(self.terminal())

    def test_codex_later_user_turn_after_injected_context_still_refuses(self):
        later = [self.codex_event("task_started", "turn-2"),
                 *self.codex_context_update(),
                 self.codex_labelled(["user.text"], "unrelated follow-up", turn="turn-2"),
                 *self.codex_completion("turn-2")]
        self.write(*self.codex_review_turn(*self.codex_context_update()), *later)
        self.assertIsNone(self.terminal())
        # Without the later prompt, context at the next turn's start changes nothing.
        self.write(*self.codex_review_turn(), *later[:3])
        self.assertEqual(self.terminal()["kind"], "complete")

    def test_codex_context_bearing_the_marker_is_not_a_delivery_receipt(self):
        context = self.codex_labelled(["agents_md.instructions"],
                                      "instructions quoting RECEIPT: unique-attempt")
        self.write(context)
        self.assertFalse(session._marker_delivered(str(self.path), 0, "RECEIPT:"))
        self.assertIsNone(session._user_marker_offset(self.path, "RECEIPT:"))
        self.write(context, self.codex_labelled(["user.text"], self.prompt))
        self.assertTrue(session._marker_delivered(
            str(self.path), 0, "RECEIPT:", expected_prompt_sha256=self.sha))
        self.assertEqual(
            session._user_marker_offset(self.path, "RECEIPT:", expected_prompt_sha256=self.sha),
            len(json.dumps(context)) + 1)

    def test_codex_context_message_requires_one_recognized_kind_per_text_part(self):
        kinds = session.CODEX_USER_CONTEXT_KINDS
        payload = self.codex_labelled(["agents_md.instructions"], self.CONTEXT)["payload"]
        self.assertTrue(session.codex_context_message(payload, kinds))
        self.assertFalse(session.codex_context_message(payload, {"another.kind"}))
        malformed = (
            {"content": "not a list"}, {"content": []},
            {"content": [{"type": "output_text", "text": self.CONTEXT}]},
            {"content": [{"type": "input_text", "text": None}]},
            {"content": ["not a part"]},
            {"internal_chat_message_metadata_passthrough": None},
            {"internal_chat_message_metadata_passthrough": {}},
            {"internal_chat_message_metadata_passthrough": {
                "content_item_kinds": "agents_md.instructions"}},
            {"internal_chat_message_metadata_passthrough": {"content_item_kinds": []}},
        )
        for change in malformed:
            with self.subTest(change=change):
                self.assertFalse(session.codex_context_message({**payload, **change}, kinds))

    def test_claude_tool_use_text_is_output_but_not_a_return(self):
        self.write(self.user(), self.assistant(stop_reason="tool_use", extra={
            "type": "tool_use", "id": "toolu_fixture", "name": "Read", "input": {}}))
        self.assertTrue(session.transcript_has_output(self.path))
        self.assertIsNone(self.terminal())

    def test_explicit_claude_terminal_thinking_and_text_returns_only_visible_text(self):
        for reason in ("end_turn", "stop_sequence"):
            for block in ({"type": "thinking", "thinking": "private fixture reasoning"},
                          {"type": "redacted_thinking", "data": "opaque"}):
                with self.subTest(reason=reason, block=block["type"]):
                    self.write(self.user(), self.assistant(stop_reason=reason, extra=block))
                    self.assertEqual(self.terminal()["text"], "PHASE COMPLETE: spec")

    def test_thinking_only_and_null_stop_mixed_blocks_are_not_terminal(self):
        self.write(self.user(), self.assistant(extra={"type": "thinking", "thinking": "fixture"}))
        self.assertIsNone(self.terminal())
        self.write(self.user(), {"type": "assistant", "message": {
            "role": "assistant", "stop_reason": "end_turn", "content": [
                {"type": "thinking", "thinking": "fixture"}]}})
        self.assertIsNone(self.terminal())
        self.assertTrue(session.transcript_has_output(self.path))

    def test_explicit_end_turn_never_overrides_tool_use_block(self):
        self.write(self.user(), self.assistant(stop_reason="end_turn", extra={
            "type": "tool_use", "id": "fixture", "name": "Read", "input": {}}))
        self.assertIsNone(self.terminal())

    def test_explicit_nonterminal_stop_reasons_are_not_returns(self):
        for reason in ("tool_use", "max_tokens", "pause_turn"):
            with self.subTest(reason=reason):
                self.write(self.user(), self.assistant(stop_reason=reason))
                self.assertIsNone(self.terminal())

    def test_tool_only_codex_output_blocks_restart(self):
        self.write(self.user(), self.codex("function_call", name="exec_command",
                                          arguments="{}", call_id="fixture"))
        self.assertTrue(session.transcript_has_output(self.path))
        self.assertIsNone(self.terminal())

    def test_codex_final_phase_and_channel_are_required_when_recorded(self):
        for values, accepted in (({"phase": "final_answer"}, True),
                                 ({"channel": "final"}, True),
                                 ({}, True), ({"phase": "commentary"}, False),
                                 ({"channel": "analysis"}, False)):
            with self.subTest(values=values):
                self.write(self.user(), self.codex(role="assistant", **values,
                           content=[{"type": "output_text", "text": "COMPLETE"}]))
                self.assertEqual(self.terminal() is not None, accepted)

    def test_codex_nonassistant_output_text_cannot_finish(self):
        self.write(self.user(), self.codex(role="user", phase="final_answer",
                   content=[{"type": "output_text", "text": "COMPLETE"}]))
        self.assertIsNone(self.terminal())

    def test_later_activity_invalidates_earlier_final_candidate(self):
        later = [self.codex("reasoning", summary=[]),
                 self.codex("function_call_output", output="fixture"),
                 self.assistant("thinking", stop_reason="tool_use"),
                 {"type": "user", "message": {"role": "user", "content": [
                     {"type": "tool_result", "tool_use_id": "fixture", "content": "result"}]}}]
        for record in later:
            with self.subTest(record=record):
                self.write(self.user(), self.assistant(), record)
                self.assertIsNone(self.terminal())

    def test_later_unrelated_user_and_matching_final_cannot_finish_old_turn(self):
        self.write(self.user(), self.assistant(), self.user("unrelated user task"),
                   self.assistant())
        self.assertIsNone(self.terminal())

    def test_codex_user_event_resets_turn_correlation(self):
        self.write(self.user(), self.assistant(), {"type": "event_msg", "payload": {
            "type": "user_message", "message": "unrelated user task"}},
            {"type": "event_msg", "payload": {
                "type": "task_complete", "last_agent_message": "PHASE COMPLETE: spec"}})
        self.assertIsNone(self.terminal())

    def test_task_complete_is_terminal_for_matching_prompt(self):
        self.write(self.user(), self.codex("reasoning", summary=[]),
                   {"type": "event_msg", "payload": {
                       "type": "task_complete", "last_agent_message": "COMPLETE"}})
        self.assertEqual(self.terminal()["kind"], "complete")

    def test_lost_unreadable_truncated_or_malformed_evidence_refuses(self):
        for function in (session.transcript_has_output, session.latest_transcript_return):
            with self.subTest(function=function.__name__):
                with self.assertRaises(session.EmacsClientError):
                    function(self.path)
                with mock.patch.object(Path, "open", side_effect=PermissionError):
                    with self.assertRaises(session.EmacsClientError):
                        function(self.path)
                for content, offset in ((b"", 1), (b"{}", 0), (b"no-json\n", 0),
                                        (b"[]\n", 0), (b"{}\n", 1), (b"\xff\n", 0)):
                    self.path.write_bytes(content)
                    with self.assertRaises(session.EmacsClientError):
                        function(self.path, offset=offset)
                self.path.unlink()

    def test_empty_complete_transcript_can_prove_no_output(self):
        self.write(self.user(), {"type": "system", "subtype": "compact_boundary"})
        self.assertFalse(session.transcript_has_output(self.path))
        self.assertIsNone(self.terminal())

    def startup(self, backend="codex"):
        return session.transcript_is_startup_only(self.path, backend=backend,
            expected_session_id="fixture-id", expected_directory=self.scratch.name)

    def metadata(self, **changes):
        return {"type": "session_meta", "payload": {
            "id": "fixture-id", "cwd": self.scratch.name, **changes}}

    def test_startup_accepts_empty_or_exact_codex_metadata(self):
        self.write()
        self.assertTrue(self.startup())
        self.assertTrue(self.startup("claude-code"))
        self.write(self.metadata(cwd=str(Path(self.scratch.name).resolve())))
        self.assertTrue(self.startup())

    def test_startup_rejects_wrong_identity_directory_backend_and_unknown_history(self):
        for record in (self.metadata(id="other"), self.metadata(cwd="/other"),
                       self.metadata(cwd="relative"), self.metadata(id=None),
                       self.user(), self.assistant(), {"type": "turn_context", "payload": {}},
                       {"type": "system", "subtype": "init"},
                       self.codex("function_call", name="Read")):
            with self.subTest(record=record):
                self.write(self.metadata(), record)
                self.assertFalse(self.startup())
        self.write(self.metadata())
        self.assertFalse(self.startup("claude-code"))

    def test_startup_refuses_missing_and_invalid_evidence(self):
        with self.assertRaises(session.EmacsClientError):
            self.startup()
        self.path.write_bytes(b'{"type":"session_meta"}')
        with self.assertRaises(session.EmacsClientError):
            self.startup()


class GuardedDispatchTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="agent-dispatch-test-", dir="/tmp")
        self.addCleanup(self.scratch.cleanup)
        # No test reads the user's real anger lock.
        state = mock.patch.dict(os.environ, {"XDG_STATE_HOME": self.scratch.name + "/state"})
        state.start()
        self.addCleanup(state.stop)
        self.path = Path(self.scratch.name) / "synthetic.jsonl"
        self.path.write_bytes(b"")
        self.identity = {"buffer": "*fixture*", "backend": "codex",
                         "directory": str(Path(self.scratch.name).resolve()),
                         "transcript": str(self.path.resolve()), "session_id": "fixture-id",
                         "state": "awaiting-input"}

    def submit(self, **kwargs):
        args = {"transcript": str(self.path), "transcript_offset": 0,
                "delivery_marker": "RECEIPT", "expected_identity": self.identity}
        args.update(kwargs)
        return session.submit_to_agent("*fixture*", "codex", "body\nRECEIPT", **args)

    def test_actor_identity_is_a_single_canonical_sample(self):
        with mock.patch.object(session, "run_emacs_json", return_value=self.identity.copy()) as rpc:
            self.assertEqual(session.actor_identity("*fixture*"), self.identity)
            self.assertEqual(rpc.call_count, 1)
            self.assertIn("agent-session-display-state", rpc.call_args.args[0])
            self.assertIn("codex-session-identity", rpc.call_args.args[0])

    def test_submit_checks_exact_receipt_and_returns_canonical_path(self):
        with mock.patch.object(session, "run_emacs_eval", return_value="submitted") as rpc, \
             mock.patch.object(session, "actor_identity", return_value=self.identity), \
             mock.patch.object(session, "_wait_for_delivery", return_value=True) as wait:
            self.assertEqual(self.submit(), str(self.path.resolve()))
            self.assertIn("agent-claude-submit-retries 0", rpc.call_args.args[0])
            self.assertIn("actor identity or lifecycle changed", rpc.call_args.args[0])
            self.assertEqual(wait.call_args.kwargs["expected_prompt_sha256"],
                             hashlib.sha256(b"body\nRECEIPT").hexdigest())

    def test_fresh_session_adopts_only_same_identity_transcript(self):
        fresh = {**self.identity, "transcript": None}
        with mock.patch.object(session, "run_emacs_eval", return_value="submitted"), \
             mock.patch.object(session, "actor_identity", return_value=self.identity), \
             mock.patch.object(session, "_wait_for_delivery", return_value=True):
            self.assertEqual(self.submit(transcript=None, expected_identity=fresh),
                             str(self.path.resolve()))

    def test_fresh_session_without_id_never_dispatches(self):
        with mock.patch.object(session, "run_emacs_eval") as rpc:
            with self.assertRaises(session.EmacsClientError):
                self.submit(transcript=None, expected_identity={**self.identity, "session_id": None})
            rpc.assert_not_called()

    def test_identity_change_during_delivery_leaves_outcome_pending(self):
        with mock.patch.object(session, "run_emacs_eval", return_value="submitted"), \
             mock.patch.object(session, "actor_identity", return_value={**self.identity, "session_id": "other"}), \
             mock.patch.object(session, "_wait_for_delivery") as wait:
            with self.assertRaises(session.EmacsClientError):
                self.submit()
            wait.assert_not_called()

    def test_new_transcript_path_is_pinned_during_receipt_wait(self):
        fresh = {**self.identity, "transcript": None}
        with mock.patch.object(session, "run_emacs_eval", return_value="submitted"), \
             mock.patch.object(session, "actor_identity", side_effect=[self.identity,
                 {**self.identity, "transcript": str(self.path) + "-other"}]), \
             mock.patch.object(session, "_wait_for_delivery", return_value=True):
            with self.assertRaises(session.EmacsClientError):
                self.submit(transcript=None, expected_identity=fresh)

    def test_one_pass_never_retries_ambiguous_delivery(self):
        with mock.patch.object(session, "run_emacs_eval", return_value="submitted"), \
             mock.patch.object(session, "actor_identity", return_value=self.identity), \
             mock.patch.object(session, "_wait_for_delivery", return_value=False), \
             mock.patch.object(session, "send_return_to_agent") as retry:
            with self.assertRaises(session.EmacsClientError):
                self.submit(one_pass=True)
            retry.assert_not_called()

    def test_hashed_claude_composer_retry_refuses_without_rpc(self):
        with mock.patch.object(session, "run_emacs_eval") as rpc:
            self.assertFalse(session.pending_prompt_contains("*fixture*", "claude-code", "RECEIPT",
                                                             expected_prompt_sha256="a" * 64))
            with self.assertRaises(session.EmacsClientError):
                session.send_return_to_agent("*fixture*", "claude-code", expected_prompt_sha256="a" * 64)
            rpc.assert_not_called()

    def native_eval(self, expr):
        binary = os.environ.get("EMACS_TEST_BINARY", "/opt/homebrew/bin/emacs")
        if not Path(binary).is_file():
            self.skipTest("a standalone Emacs test binary is unavailable")
        return subprocess.run([binary, "-Q", "--batch", "--eval", expr],
                              text=True, capture_output=True, timeout=15, check=True).stdout

    def native_prelude(self):
        return f'''
          (defvar fixture-dispatched 0)
          (defvar fixture-returns 0)
          (defvar fixture-input "original")
          (defvar fixture-session-id "fixture-id")
          (defvar agent-claude-submit-retries 3)
          (defun agent--detect-backend (&rest _) 'codex)
          (defun agent-session-display-state (&rest _) 'waiting)
          (defun codex-session-identity (&rest _) (list :session-id fixture-session-id))
          (defun codex--find-session-transcript (&rest _) {session.elisp_string(str(self.path.resolve()))})
          (defun codex-prompt-input (&rest _) fixture-input)
          (defun agent-send-return (target) (setq fixture-returns (1+ fixture-returns)) target)
          (defun agent-submit (_prompt target)
            (setq fixture-dispatched (1+ fixture-dispatched))
            (run-at-time 0.01 nil (lambda (remaining)
              (when (> remaining 0) (setq fixture-returns (1+ fixture-returns))))
              agent-claude-submit-retries)
            target)
          (with-current-buffer (get-buffer-create "*fixture*")
            (setq default-directory {session.elisp_string(self.identity["directory"] + "/")}))
        '''

    def test_native_guarded_submit_disables_backend_delayed_returns(self):
        def rpc(expr):
            output = self.native_eval(f"(progn {self.native_prelude()} {expr} "
                                      '(sleep-for 0.05) (princ (format "|%s|%s" fixture-dispatched fixture-returns)))')
            self.assertEqual(output, "submitted|1|0")
            return "submitted"
        with mock.patch.object(session, "run_emacs_eval", side_effect=rpc), \
             mock.patch.object(session, "actor_identity", return_value=self.identity), \
             mock.patch.object(session, "_wait_for_delivery", return_value=True):
            self.submit(one_pass=True)

    def test_native_same_rpc_guard_refuses_actor_switch_before_dispatch(self):
        def rpc(expr):
            output = self.native_eval(f"(progn {self.native_prelude()} "
                '(setq fixture-session-id "other") '
                f'(condition-case nil {expr} (error (princ "refused"))) '
                '(princ (format "|%s" fixture-dispatched)))')
            self.assertEqual(output, "refused|0")
            raise session.EmacsClientError("fixture identity switched")
        with mock.patch.object(session, "run_emacs_eval", side_effect=rpc):
            with self.assertRaises(session.EmacsClientError):
                self.submit()

    def test_refusal_raises_and_waits_for_nothing(self):
        with mock.patch.object(session, "run_emacs_eval",
                               return_value="refused: input box holds unsent text") as rpc, \
             mock.patch.object(session, "_wait_for_delivery") as wait:
            with self.assertRaises(session.DeliveryRefused) as raised:
                self.submit(refuse_unsafe_input=True)
            self.assertEqual(str(raised.exception), "input box holds unsent text")
            expr = rpc.call_args.args[0]
            self.assertLess(expr.index("agent-send-refusal"), expr.index("(agent-submit"))
            wait.assert_not_called()

    def test_input_guard_is_asked_for_only_on_request(self):
        with mock.patch.object(session, "run_emacs_eval", return_value="submitted") as rpc, \
             mock.patch.object(session, "actor_identity", return_value=self.identity), \
             mock.patch.object(session, "_wait_for_delivery", return_value=True):
            self.submit()
            self.assertNotIn("agent-send-refusal", rpc.call_args.args[0])
            self.submit(refuse_unsafe_input=True)
            self.assertIn("agent-send-refusal", rpc.call_args.args[0])

    def test_native_refusal_dispatches_nothing(self):
        def rpc(expr):
            output = self.native_eval(f"(progn {self.native_prelude()} "
                '(defun agent-send-refusal (buffer) '
                '(and (equal (buffer-name buffer) "*fixture*") "a dialog is open")) '
                f'(princ {expr}) '
                '(princ (format "|%s" fixture-dispatched)))')
            self.assertEqual(output, "refused: a dialog is open|0")
            return output.split("|")[0]
        with mock.patch.object(session, "run_emacs_eval", side_effect=rpc):
            with self.assertRaises(session.DeliveryRefused):
                self.submit(refuse_unsafe_input=True)

    def test_native_return_rechecks_full_composer_hash_before_dispatch(self):
        def rpc(expr):
            output = self.native_eval(f"(progn {self.native_prelude()} "
                '(setq fixture-input "edited composer") '
                f'(condition-case nil {expr} (error (princ "refused"))) '
                '(princ (format "|%s" fixture-returns)))')
            self.assertEqual(output, "refused|0")
            raise session.EmacsClientError("fixture composer changed")
        with mock.patch.object(session, "run_emacs_eval", side_effect=rpc):
            with self.assertRaises(session.EmacsClientError):
                session.send_return_to_agent("*fixture*", "codex", expected_identity=self.identity,
                    expected_prompt_sha256=hashlib.sha256(b"original").hexdigest())


class FakeClock:
    """Stand in for the library's `time' module: sleeping only moves the clock."""

    def __init__(self, now=1_000_000.0):
        self.now = now
        self.slept = []

    def time(self):
        return self.now

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.slept.append(seconds)
        self.now += seconds


class AngerLockTests(unittest.TestCase):
    """The lock's files are fixtures under a private XDG_STATE_HOME."""

    SESSION = "fixture-id"
    PROMPT = "body\nRECEIPT"

    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="agent-anger-lock-test-", dir="/tmp")
        self.addCleanup(self.scratch.cleanup)
        root = Path(self.scratch.name).resolve()
        state = mock.patch.dict(os.environ, {"XDG_STATE_HOME": str(root / "state")})
        state.start()
        self.addCleanup(state.stop)
        self.lock_dir = root / "state" / "anger-lock"
        self.lock_dir.mkdir(parents=True)
        self.transcript = root / "synthetic.jsonl"
        self.transcript.write_bytes(b"")
        self.identity = {"buffer": "*fixture*", "backend": "codex", "directory": str(root),
                         "transcript": str(self.transcript), "session_id": self.SESSION,
                         "state": "awaiting-input"}

    def lock_for(self, seconds, now=None):
        (self.lock_dir / "locked-until").write_text(
            f"{(time.time() if now is None else now) + seconds}\n", encoding="utf-8")

    def log(self, **entry):
        entry = {"t": time.time(), "agent": "codex", "session": self.SESSION,
                 "angry": False, "seconds": 1.4, "locked": True, **entry}
        with (self.lock_dir / "log.jsonl").open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(entry) + "\n")

    def append(self, *records):
        with self.transcript.open("a", encoding="utf-8") as stream:
            for record in records:
                stream.write(json.dumps(record) + "\n")

    @staticmethod
    def stamp(when):
        return datetime.fromtimestamp(when, timezone.utc).isoformat(
            timespec="milliseconds").replace("+00:00", "Z")

    def codex_blocked_turn(self, when=None, *, turn="turn-1", extra=()):
        """The records codex-cli 0.173.0 wrote for a prompt its hook blocked."""
        when = time.time() if when is None else when
        context = {"type": "response_item", "payload": {
            "type": "message", "role": "user",
            "content": [{"type": "input_text", "text": "# AGENTS.md instructions"}]}}
        developer = {"type": "response_item", "payload": {
            "type": "message", "role": "developer",
            "content": [{"type": "input_text", "text": "base instructions"}]}}
        return [
            {"timestamp": self.stamp(when - 0.9), "type": "event_msg",
             "payload": {"type": "task_started", "turn_id": turn, "started_at": int(when)}},
            {"timestamp": self.stamp(when - 0.1), "type": "response_item",
             "payload": {"type": "additional_tools", "role": "developer", "tools": []}},
            {"timestamp": self.stamp(when - 0.1), **developer},
            {"timestamp": self.stamp(when - 0.1), **context},
            {"timestamp": self.stamp(when - 0.1), "type": "world_state",
             "payload": {"full": True, "state": {}}},
            {"timestamp": self.stamp(when - 0.1), "type": "turn_context",
             "payload": {"turn_id": turn, "cwd": "/tmp"}},
            {"timestamp": self.stamp(when - 0.1), "type": "event_msg",
             "payload": {"type": "thread_settings_applied", "thread_id": self.SESSION,
                         "thread_settings": {"cwd": "/tmp"}}},
            *extra,
            {"timestamp": self.stamp(when + 1.5), "type": "event_msg",
             "payload": {"type": "task_complete", "turn_id": turn, "last_agent_message": None,
                         "started_at": int(when), "completed_at": int(when) + 1,
                         "duration_ms": 2400}},
        ]

    def claude_notice(self, when=None):
        """The record Claude Code 2.1.333 wrote for a prompt its hook blocked."""
        when = time.time() if when is None else when
        return {"type": "system", "subtype": "informational", "level": "warning",
                "timestamp": self.stamp(when + 1.4), "preventContinuation": True,
                "promptSubmitEnding": {"ending": {"kind": "blocked_by_hook", "reason": "locked"},
                                       "promptKept": False},
                "content": "UserPromptSubmit operation blocked by hook"}

    def blocked(self, *, backend="codex", since=None, **kwargs):
        return session.anger_lock_blocked(
            self.SESSION, backend, str(self.transcript), 0, "RECEIPT",
            since=time.time() - 5 if since is None else since, **kwargs)

    def submit(self, backend="codex", **kwargs):
        identity = {**self.identity, "backend": backend}
        args = {"transcript": str(self.transcript), "transcript_offset": 0,
                "delivery_marker": "RECEIPT", "expected_identity": identity}
        args.update(kwargs)
        return session.submit_to_agent("*fixture*", backend, self.PROMPT, **args)

    # The lock file, read as the hook reads it.

    def test_no_lock_file_an_expired_lock_and_garbage_mean_no_lock(self):
        self.assertEqual(session.anger_lock_remaining(), 0.0)
        self.lock_for(-3)
        self.assertEqual(session.anger_lock_remaining(), 0.0)
        (self.lock_dir / "locked-until").write_text("not a time\n", encoding="utf-8")
        self.assertEqual(session.anger_lock_remaining(), 0.0)
        self.assertLess(session.wait_for_anger_lock(), 0.5)

    def test_active_lock_reports_its_remaining_seconds(self):
        self.lock_for(40)
        self.assertTrue(39 < session.anger_lock_remaining() <= 40)

    def test_lock_directory_follows_the_hook(self):
        with mock.patch.dict(os.environ, {"HOME": "/fixture/home"}):
            os.environ.pop("XDG_STATE_HOME")
            self.assertEqual(session.anger_lock_dir(),
                             Path("/fixture/home/.local/state/anger-lock"))

    # Before dispatch: wait for the lock, never send into it, never change it.

    def test_wait_sleeps_until_the_lock_expires_and_leaves_it_untouched(self):
        clock = FakeClock()
        self.lock_for(5, now=clock.now)
        before = (self.lock_dir / "locked-until").read_bytes()
        with mock.patch.object(session, "time", clock):
            self.assertAlmostEqual(session.wait_for_anger_lock(), 5.0, places=3)
            self.assertEqual(session.anger_lock_remaining(), 0.0)
        self.assertAlmostEqual(sum(clock.slept), 5.0, places=3)
        self.assertEqual((self.lock_dir / "locked-until").read_bytes(), before)

    def test_wait_follows_a_lock_that_is_set_again(self):
        clock = FakeClock()
        self.lock_for(2, now=clock.now)
        real_sleep = clock.sleep

        def sleep_then_relock(seconds):
            real_sleep(seconds)
            if len(clock.slept) == 1:
                self.lock_for(3, now=clock.now)
        clock.sleep = sleep_then_relock
        with mock.patch.object(session, "time", clock):
            self.assertAlmostEqual(session.wait_for_anger_lock(), 5.0, places=3)

    def test_lock_outlasting_the_wait_fails_at_once_without_sleeping(self):
        clock = FakeClock()
        self.lock_for(session.ANGER_LOCK_WAIT_SECONDS + 240, now=clock.now)
        with mock.patch.object(session, "time", clock):
            with self.assertRaises(session.AngerLockBlocked) as raised:
                session.wait_for_anger_lock()
        self.assertFalse(raised.exception.dispatched)
        self.assertIn("anger lock is active for another 300 s; nothing was sent",
                      str(raised.exception))
        self.assertEqual(clock.slept, [])

    def test_submit_waits_for_the_lock_and_then_sends(self):
        clock = FakeClock()
        self.lock_for(5, now=clock.now)
        sent = []

        def rpc(expr):
            # The dispatch happens only once the lock has expired.
            sent.append((clock.now, session.anger_lock_remaining()))
            return "submitted"
        started = clock.now
        with mock.patch.object(session, "time", clock), \
             mock.patch.object(session, "run_emacs_eval", side_effect=rpc), \
             mock.patch.object(session, "actor_identity", return_value=self.identity), \
             mock.patch.object(session, "_wait_for_delivery", return_value=True):
            self.assertEqual(self.submit(), str(self.transcript))
        self.assertEqual(len(sent), 1)
        self.assertGreaterEqual(sent[0][0], started + 5)
        self.assertEqual(sent[0][1], 0.0)

    def test_submit_sends_nothing_into_a_lock_that_outlasts_the_wait(self):
        self.lock_for(session.ANGER_LOCK_WAIT_SECONDS + 600)
        with mock.patch.object(session, "run_emacs_eval") as rpc:
            with self.assertRaises(session.AngerLockBlocked) as raised:
                self.submit()
        self.assertFalse(raised.exception.dispatched)
        rpc.assert_not_called()

    def test_return_waits_for_the_lock_too(self):
        clock = FakeClock()
        self.lock_for(4, now=clock.now)
        with mock.patch.object(session, "time", clock), \
             mock.patch.object(session, "run_emacs_eval", return_value="submitted") as rpc:
            session.send_return_to_agent("*fixture*", "codex")
        self.assertAlmostEqual(sum(clock.slept), 4.0, places=3)
        self.assertEqual(rpc.call_count, 1)
        self.lock_for(session.ANGER_LOCK_WAIT_SECONDS + 600)
        with mock.patch.object(session, "run_emacs_eval") as rpc:
            with self.assertRaises(session.AngerLockBlocked):
                session.send_return_to_agent("*fixture*", "codex")
        rpc.assert_not_called()

    def test_lock_at_the_return_retry_leaves_the_composer_prompt_uncertain(self):
        def relock(*_args, **_kwargs):
            self.lock_for(session.ANGER_LOCK_WAIT_SECONDS + 600)
            return False
        with mock.patch.object(session, "run_emacs_eval", return_value="submitted") as rpc, \
             mock.patch.object(session, "actor_identity", return_value=self.identity), \
             mock.patch.object(session, "_wait_for_delivery", side_effect=relock), \
             mock.patch.object(session, "pending_prompt_contains", return_value=True):
            with self.assertRaisesRegex(session.EmacsClientError, "unsubmitted in the composer"):
                self.submit()
        self.assertEqual(rpc.call_count, 1)

    # After dispatch: a block is recognized only on positive evidence.

    def dispatch_then(self, effect):
        def rpc(_expr):
            effect()
            return "submitted"
        return rpc

    def test_codex_prompt_blocked_by_the_lock_is_a_distinct_non_delivery(self):
        def hook_blocks():
            self.log(locked=True)
            self.append(*self.codex_blocked_turn())
        with mock.patch.object(session, "run_emacs_eval", side_effect=self.dispatch_then(hook_blocks)), \
             mock.patch.object(session, "actor_identity", return_value=self.identity), \
             mock.patch.object(session, "send_return_to_agent") as retry:
            started = time.monotonic()
            with self.assertRaises(session.AngerLockBlocked) as raised:
                self.submit(one_pass=True)
            # Reported as soon as the evidence is there, not after the full wait.
            self.assertLess(time.monotonic() - started, session.DELIVERY_INITIAL_WAIT_SECONDS / 2)
        self.assertTrue(raised.exception.dispatched)
        self.assertEqual(str(raised.exception), "blocked by the anger lock; not delivered")
        self.assertNotIsInstance(raised.exception, session.EmacsClientError)
        retry.assert_not_called()

    def test_claude_prompt_blocked_by_the_lock_is_a_distinct_non_delivery(self):
        def hook_blocks():
            self.log(agent="claude", locked=True)
            self.append(self.claude_notice())
        identity = {**self.identity, "backend": "claude-code"}
        with mock.patch.object(session, "run_emacs_eval", side_effect=self.dispatch_then(hook_blocks)), \
             mock.patch.object(session, "actor_identity", return_value=identity), \
             mock.patch.object(session, "pending_prompt_contains") as composer:
            with self.assertRaises(session.AngerLockBlocked) as raised:
                self.submit("claude-code")
        self.assertTrue(raised.exception.dispatched)
        composer.assert_not_called()

    def test_prompt_the_classifier_flagged_is_blocked_too(self):
        self.log(angry=True, locked=None)
        self.append(*self.codex_blocked_turn())
        self.assertTrue(self.blocked())

    def test_missing_receipt_alone_stays_uncertain(self):
        cases = {
            "no lock log": lambda: None,
            "another session's block": lambda: (self.log(session="someone-else"),
                                                self.append(*self.codex_blocked_turn())),
            "a block logged for the other tool": lambda: (self.log(agent="claude"),
                                                         self.append(*self.codex_blocked_turn())),
            "a block before this dispatch": lambda: (self.log(t=time.time() - 3600),
                                                     self.append(*self.codex_blocked_turn())),
            "a block the transcript does not show": lambda: self.log(),
            "an unanswered turn the lock did not log": lambda: self.append(*self.codex_blocked_turn()),
        }
        for name, arrange in cases.items():
            with self.subTest(name):
                self.transcript.write_bytes(b"")
                (self.lock_dir / "log.jsonl").unlink(missing_ok=True)
                with mock.patch.object(session, "run_emacs_eval",
                                       side_effect=self.dispatch_then(arrange)), \
                     mock.patch.object(session, "actor_identity", return_value=self.identity), \
                     mock.patch.object(session, "DELIVERY_INITIAL_WAIT_SECONDS", 0.2):
                    with self.assertRaises(session.EmacsClientError):
                        self.submit(one_pass=True)

    def test_recorded_prompt_is_delivered_whatever_the_lock_logged(self):
        def delivered_despite_log():
            self.log(locked=True)
            self.append(*self.codex_blocked_turn(),
                        {"type": "response_item", "payload": {
                            "type": "message", "role": "user",
                            "content": [{"type": "input_text", "text": self.PROMPT}]}})
        with mock.patch.object(session, "run_emacs_eval",
                               side_effect=self.dispatch_then(delivered_despite_log)), \
             mock.patch.object(session, "actor_identity", return_value=self.identity):
            self.assertEqual(self.submit(one_pass=True), str(self.transcript))
        self.assertFalse(self.blocked())

    def test_a_verdict_that_let_a_prompt_through_refutes_the_block(self):
        self.log(locked=True)
        self.append(*self.codex_blocked_turn())
        self.assertTrue(self.blocked())
        self.log(locked=False)
        self.assertFalse(self.blocked())
        (self.lock_dir / "log.jsonl").unlink()
        self.log(locked=True)
        self.log(angry=None, locked=False, error="API unreachable")  # sent unchecked
        self.assertFalse(self.blocked())

    def test_verdict_must_fall_inside_the_unanswered_turn(self):
        now = time.time()
        self.append(*self.codex_blocked_turn(now - 600))
        self.log(t=now)
        self.assertFalse(self.blocked(since=now - 3600))

    def test_codex_turn_with_a_prompt_model_activity_or_an_error_is_not_a_block(self):
        now = time.time()
        activity = (
            {"type": "response_item", "payload": {"type": "message", "role": "assistant",
                                                  "content": [{"type": "output_text", "text": "hi"}]}},
            {"type": "response_item", "payload": {"type": "reasoning", "summary": []}},
            {"type": "response_item", "payload": {"type": "function_call", "name": "shell"}},
            {"type": "event_msg", "payload": {"type": "token_count", "info": None}},
            {"type": "event_msg", "payload": {"type": "user_message", "message": "typed"}},
            {"type": "event_msg", "payload": {"type": "agent_message", "message": "hi"}},
        )
        for record in activity:
            with self.subTest(record=record["payload"]["type"]):
                self.transcript.write_bytes(b"")
                (self.lock_dir / "log.jsonl").unlink(missing_ok=True)
                self.log(t=now)
                self.append(*self.codex_blocked_turn(
                    now, extra=({"timestamp": self.stamp(now), **record},)))
                self.assertFalse(self.blocked())
        for change in ({"last_agent_message": "done"},
                       {"error": {"codex_error_info": "usage_limit_exceeded"}},
                       {"turn_id": "another-turn"}):
            with self.subTest(change=change):
                self.transcript.write_bytes(b"")
                turn = self.codex_blocked_turn(now)
                turn[-1]["payload"].update(change)
                self.append(*turn)
                self.assertFalse(self.blocked())

    def test_unreadable_or_partial_evidence_is_no_evidence(self):
        now = time.time()
        self.log(t=now)
        turn = self.codex_blocked_turn(now)
        self.append(*turn)
        self.assertTrue(self.blocked())
        with self.subTest("transcript still being written"):
            with self.transcript.open("a", encoding="utf-8") as stream:
                stream.write('{"type": "event_msg"')
            self.assertFalse(self.blocked())
        self.transcript.write_bytes(b"")
        self.append(*turn)
        with self.subTest("log line still being written"):
            with (self.lock_dir / "log.jsonl").open("a", encoding="utf-8") as stream:
                stream.write('{"t": 1')
            self.assertFalse(self.blocked())
        (self.lock_dir / "log.jsonl").unlink()
        with self.subTest("damaged line about this session"):
            self.log(t=now)
            with (self.lock_dir / "log.jsonl").open("a", encoding="utf-8") as stream:
                stream.write('{"session": "%s", "t": \n' % self.SESSION)
            self.assertFalse(self.blocked())
        (self.lock_dir / "log.jsonl").unlink()
        with self.subTest("damaged line about another session is ignored"):
            with (self.lock_dir / "log.jsonl").open("a", encoding="utf-8") as stream:
                stream.write('{"session": "someone-else", "t": \n')
            self.log(t=now)
            self.assertTrue(self.blocked())
        with self.subTest("no session id or transcript"):
            self.assertFalse(session.anger_lock_blocked(
                None, "codex", str(self.transcript), 0, "RECEIPT", since=now - 5))
            self.assertFalse(session.anger_lock_blocked(
                self.SESSION, "codex", None, 0, "RECEIPT", since=now - 5))
        with self.subTest("log shorter than the offset captured before dispatch"):
            self.assertFalse(self.blocked(log_offset=10 ** 9))

    def test_only_log_lines_written_since_the_dispatch_are_read(self):
        now = time.time()
        self.log(t=now)
        offset = (self.lock_dir / "log.jsonl").stat().st_size
        self.append(*self.codex_blocked_turn(now))
        self.assertTrue(self.blocked())
        self.assertFalse(self.blocked(log_offset=offset))

    def test_log_text_other_than_the_verdict_fields_is_never_returned(self):
        self.log(t=time.time(), angry=True, locked=None, prompt="PRIVATE WORDS",
                 reason="PRIVATE WORDS", suggestion="PRIVATE WORDS")
        verdicts = session._anger_lock_verdicts(self.SESSION, "codex", 0.0)
        self.assertEqual([blocked for _, blocked in verdicts], [True])
        self.assertNotIn("PRIVATE", repr(verdicts))


if __name__ == "__main__":
    unittest.main()
