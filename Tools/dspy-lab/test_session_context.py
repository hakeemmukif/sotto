"""Offline tests for reading a Claude Code transcript into bounded context. No Ollama."""

import json

import pytest

import session_context as sc


def line(kind, content, **extra):
    return json.dumps({"type": kind, "message": {"role": kind, "content": content}, **extra})


def write(path, lines):
    path.write_text("\n".join(lines) + "\n")
    return path


@pytest.fixture(autouse=True)
def briefs(tmp_path, monkeypatch):
    monkeypatch.setenv("SOTTO_DSPY_BRIEFS", str(tmp_path / "briefs"))


def test_keeps_only_what_the_user_and_claude_said(tmp_path):
    path = write(tmp_path / "s.jsonl", [
        json.dumps({"type": "ai-title", "aiTitle": "x"}),
        line("user", "build the dashboard<system-reminder>injected</system-reminder>"),
        line("assistant", [{"type": "thinking", "thinking": "secret"}, {"type": "text", "text": "Done."},
                           {"type": "tool_use", "name": "Bash", "input": {}}]),
        line("user", [{"type": "tool_result", "content": "huge output"}]),
        line("user", "meta", isMeta=True),
        line("assistant", [{"type": "text", "text": "subagent"}], isSidechain=True),
        '{"type": "user", "message": {"content": "torn',
    ])
    assert sc.read_turns(path) == [sc.Turn("User", "build the dashboard"), sc.Turn("Claude", "Done.")]


def test_one_huge_message_is_capped_in_the_middle(tmp_path):
    path = write(tmp_path / "s.jsonl", [line("user", "start " + "x" * 50_000 + " end")])
    text = sc.read_turns(path)[0].text
    assert text.startswith("start") and text.endswith("end") and "omitted" in text
    assert sc.estimate_tokens(text) <= sc.TURN_CAP_TOKENS + 20


def test_a_short_session_goes_in_verbatim_with_no_model_call(tmp_path):
    path = write(tmp_path / "s.jsonl", [line("user", "fix the bug"), line("assistant", [{"type": "text", "text": "Fixed."}])])

    def summarize(brief, turns):
        raise AssertionError("no summary needed")

    context = sc.build_context(path, summarize)
    assert context.text == "Most recent turns, verbatim:\nUser: fix the bug\n\nClaude: Fixed."
    assert (context.recent_turns, context.summarized_turns, context.newly_summarized) == (2, 0, 0)


def long_session(path, turns):
    return write(path, [line("user" if i % 2 == 0 else "assistant", f"turn {i} " + "w" * 4000) for i in range(turns)])


def test_a_long_session_summarizes_only_turns_that_left_the_window(tmp_path):
    path = long_session(tmp_path / "s.jsonl", 20)  # ~1000 tokens a turn, window ~6000
    calls = []

    def summarize(brief, turns):
        calls.append(turns)
        return f"brief covering {turns.count('turn ')} turns after [{brief}]"

    first = sc.build_context(path, summarize)
    assert first.recent_turns + first.summarized_turns == 20
    assert first.newly_summarized == first.summarized_turns > 0
    assert first.text.startswith("Summary of the earlier conversation:\nbrief covering")
    assert sc.estimate_tokens(first.text) < sc.RECENT_TOKENS + 1000

    calls.clear()
    assert sc.build_context(path, summarize).newly_summarized == 0  # nothing new: no model call
    assert calls == []

    long_session(path, 24)  # four more turns: only those that left the window are summarized
    third = sc.build_context(path, summarize)
    assert third.newly_summarized == 4
    assert "turn 0 " not in "".join(calls)


def test_a_rewound_transcript_restarts_the_brief(tmp_path):
    path = long_session(tmp_path / "s.jsonl", 30)
    sc.build_context(path, lambda brief, turns: "old")
    long_session(path, 12)
    context = sc.build_context(path, lambda brief, turns: f"new from [{brief}]")
    assert "new from []" in context.text


def test_sessions_keep_separate_briefs(tmp_path):
    a = long_session(tmp_path / "a.jsonl", 20)
    b = long_session(tmp_path / "b.jsonl", 20)
    sc.build_context(a, lambda brief, turns: "brief a")
    assert "brief b" in sc.build_context(b, lambda brief, turns: "brief b").text
    assert "brief a" in sc.build_context(a, lambda brief, turns: "never called").text
