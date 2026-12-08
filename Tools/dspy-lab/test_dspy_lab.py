"""Offline tests: request validation, guardrails, the rubric, the trainset, the cache key. No Ollama."""

import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import pytest

import dspy_lab as lab

ALL_PASS = {"keeps_intent": True, "not_answered": True, "structured": True, "sized": True, "no_rule_echo": True}


def test_defaults_to_the_lightweight_model_and_claude():
    assert lab.parse_request({"prompt": "x"}) == ("ollama_chat/qwen3.5:9b", "claude", "x", None)


def test_refuses_a_model_outside_the_allow_list():
    with pytest.raises(lab.LabError, match="not allowed"):
        lab.parse_request({"prompt": "x", "model": "ollama_chat/qwen3:14b"})


def test_refuses_an_unknown_target():
    with pytest.raises(lab.LabError, match="target"):
        lab.parse_request({"prompt": "x", "target": "gpt"})


def test_only_the_prompt_is_required():
    assert lab.parse_request(
        {"prompt": "  build a dashboard  ", "model": "ollama_chat/gemma4:26b-nvfp4", "target": "deepseek"}
    ) == ("ollama_chat/gemma4:26b-nvfp4", "deepseek", "build a dashboard", None)
    with pytest.raises(lab.LabError, match="empty"):
        lab.parse_request({"prompt": " "})


def test_guardrails_cannot_be_overridden_by_the_request():
    kwargs = lab.lm_kwargs(lab.DEFAULT_MODEL)
    assert kwargs["max_tokens"] == 2048
    assert kwargs["num_ctx"] == 16384
    assert kwargs["keep_alive"] == "2m"
    assert kwargs["engine"] == "litellm"
    assert lab.NUM_THREADS == 1


@pytest.mark.parametrize("target", lab.TARGETS)
@pytest.mark.parametrize("example", lab.TRAINSET, ids=lambda e: e["raw"][:30])
def test_every_built_in_example_passes_its_own_rubric(example, target):
    # A label the metric rejects would teach the optimizer a target it can never reach.
    has_context = "conversation" in example
    assert lab.rubric(target, example["raw"], example[target], has_context) == ALL_PASS


def test_each_target_rejects_the_other_targets_format():
    raw = "fix the login bug"
    claude, deepseek = lab.TRAINSET[0]["claude"], lab.TRAINSET[0]["deepseek"]
    assert not lab.rubric("claude", raw, deepseek)["structured"]
    assert not lab.rubric("deepseek", raw, claude)["structured"]


def test_claude_tags_must_be_closed():
    raw = "build a finance dashboard using react and python"
    unclosed = "<task>Build a finance dashboard with React and Python.\n<context>Python backend.</context>"
    assert not lab.rubric("claude", raw, unclosed)["structured"]


def test_placeholders_are_not_mistaken_for_tags():
    raw = "build a finance dashboard using react and python"
    text = "<task>Build a finance dashboard with React and Python.</task>\n<context>Data from <fill in: data source>.</context>"
    assert lab.rubric("claude", raw, text)["structured"]


def test_rubric_rejects_the_contract_copied_into_the_prompt():
    raw = "build a finance dashboard using reactjs and python"
    echoed = (
        "GOAL: Build a finance dashboard with React and Python.\n"
        "CONSTRAINTS: Do not invent specific file names; use <fill in: ...> for missing details."
    )
    assert not lab.rubric("deepseek", raw, echoed)["no_rule_echo"]


def test_rubric_rejects_an_answer_instead_of_a_rewrite():
    raw = "write a python function that reverses a string"
    answered = "Sure! Here it is:\n```python\ndef reverse(s):\n    return s[::-1]\n```"
    assert not lab.rubric("claude", raw, answered)["not_answered"]
    assert lab.score("claude", raw, answered) < 1


def test_rubric_rejects_a_rewrite_that_drops_the_users_words():
    raw = "build a finance dashboard using reactjs and python, class based oop style"
    assert not lab.rubric("claude", raw, "<task>Build an app.</task><context>Code.</context>")["keeps_intent"]


@pytest.mark.parametrize("target", lab.TARGETS)
def test_plain_questions_stay_questions(target):
    raw = "whats a closure"
    assert lab.rubric(target, raw, "What is a closure in JavaScript, and when does it matter?")["structured"]
    assert not lab.rubric(target, raw, "<question>What is a closure?</question><depth>brief</depth>")["structured"]
    assert not lab.rubric(target, raw, "QUESTION: What is a closure?\nDEPTH: brief")["structured"]


def test_metric_is_graded_when_evaluating_and_strict_when_bootstrapping():
    metric = lab.make_metric("claude")
    example = SimpleNamespace(raw_prompt="fix the login bug")
    half = SimpleNamespace(optimized_prompt="Sure, fix the login bug.")
    assert 0 < metric(example, half) < 1
    assert metric(example, half, trace=[]) is False


def test_cache_key_changes_with_model_target_and_trainset(monkeypatch):
    qwen_claude = lab.cache_key("ollama_chat/qwen3.5:9b", "claude")
    assert qwen_claude != lab.cache_key("ollama_chat/gemma4:26b-nvfp4", "claude")
    assert qwen_claude != lab.cache_key("ollama_chat/qwen3.5:9b", "deepseek")
    monkeypatch.setattr(lab, "TRAINSET", lab.TRAINSET[1:])
    assert lab.cache_key("ollama_chat/qwen3.5:9b", "claude") != qwen_claude


def test_program_path_lives_under_the_override(monkeypatch, tmp_path):
    monkeypatch.setenv("SOTTO_DSPY_PROGRAMS", str(tmp_path))
    path = lab.program_path("ollama_chat/qwen3.5:9b", "claude")
    assert path.parent == tmp_path
    assert path.name.startswith("qwen3.5-9b-claude-")


def test_cli_reports_validation_errors_as_json():
    script = Path(__file__).with_name("dspy_lab.py")
    proc = subprocess.run(
        [sys.executable, str(script)], input=json.dumps({"prompt": ""}), capture_output=True, text=True
    )
    assert proc.returncode == 1
    assert json.loads(proc.stdout) == {"ok": False, "error": "the prompt is empty"}


def test_a_session_path_must_be_an_existing_transcript(tmp_path):
    transcript = tmp_path / "abc.jsonl"
    transcript.write_text("")
    assert lab.parse_request({"prompt": "fix it", "session_path": str(transcript)})[3] == transcript
    with pytest.raises(lab.LabError, match="no longer exists"):
        lab.parse_request({"prompt": "fix it", "session_path": str(tmp_path / "gone.jsonl")})


def test_a_session_tightens_the_size_limit():
    long = "<task>" + "word " * 200 + "</task><done_when>it works</done_when>"
    assert lab.rubric("claude", "fix it", long)["sized"]
    assert not lab.rubric("claude", "fix it", long, has_context=True)["sized"]


def test_each_mode_trains_on_its_own_examples():
    with_session, without = lab.trainset_for(True), lab.trainset_for(False)
    assert len(with_session) >= 3 and len(without) >= 3
    assert all("conversation" in e for e in with_session)
    assert not any("conversation" in e for e in without)
    # Session demos are what session runs imitate: short, and without a background section.
    for e in with_session:
        for target in lab.TARGETS:
            assert len(e[target].split()) <= lab.SHORTEN_WORDS
            assert "<context>" not in e[target] and "CONTEXT:" not in e[target]


def test_session_and_plain_programs_are_cached_apart(monkeypatch, tmp_path):
    monkeypatch.setenv("SOTTO_DSPY_PROGRAMS", str(tmp_path))
    plain = lab.program_path("ollama_chat/qwen3.5:9b", "claude")
    session = lab.program_path("ollama_chat/qwen3.5:9b", "claude", session=True)
    assert plain != session and "-session-" in session.name


def test_metric_reads_the_conversation_to_pick_the_size_limit():
    metric = lab.make_metric("claude")
    long = SimpleNamespace(optimized_prompt="<task>" + "fix " * 200 + "</task><done_when>green</done_when>")
    assert metric(SimpleNamespace(raw_prompt="fix it", conversation="(none)"), long) == 1
    assert metric(SimpleNamespace(raw_prompt="fix it", conversation="User: tests fail"), long) < 1


def test_a_long_prompt_that_opens_with_what_is_a_task_not_a_plain_question():
    raw = ("what is the download center i dont get it. are you able to spawn a fable subagent 5.2 to "
           "evaluate on what could be better and set up a better guideline that could fit and work for the long run")
    assert not lab.is_plain_question(raw)
    assert lab.is_plain_question("whats the difference between a process and a thread")


def test_casual_filler_and_word_forms_do_not_count_as_lost_intent():
    raw = ("what is the download center i dont get it. are you able to spawn a fable subagent 5.2 to "
           "evaluate on what could be better and set up a better guideline that could fit and work for the long run")
    # qwen3.5:9b's rewrite from the live run on 2026-12-07: every ask kept, the filler dropped.
    rewrite = (
        "<task>Explain what the download center is and evaluate whether a Fable subagent 5.2 should be "
        "spawned to improve it.</task>\n<scope>The current download center functionality and the potential "
        "value of using Fable subagent 5.2 for evaluation and guideline creation.</scope>\n<depth>Provide a "
        "clear explanation of the download center, then assess if spawning the subagent is beneficial for "
        "long-term improvements and set up appropriate guidelines if so.</depth>"
    )
    assert lab.rubric("claude", raw, rewrite, has_context=True)["keeps_intent"]


class FakePredict:
    """Stands in for dspy.Predict in enforce_ceiling: returns the queued shortenings in order."""

    def __init__(self, outputs):
        self.outputs = list(outputs)

    def __call__(self, **_):
        return SimpleNamespace(short_prompt=self.outputs.pop(0))


def fake_dspy(outputs):
    predict = FakePredict(outputs)
    errors = SimpleNamespace(AdapterParseError=type("AdapterParseError", (Exception,), {}))
    return SimpleNamespace(Predict=lambda signature: predict, Signature=lambda *a, **k: None,
                           utils=SimpleNamespace(exceptions=errors))


RAW = "remove the stripe key from it and tell me what else is missing"
SHORT = ("<task>Remove STRIPE_KEY from services/billing/README.md, then tell me what else is missing."
         "</task>\n<done_when>No STRIPE_KEY left; gaps listed.</done_when>")
LONG = SHORT.replace("</task>", " " + "background " * 130 + "</task>")


def test_a_rewrite_under_the_ceiling_is_left_alone():
    assert lab.enforce_ceiling(fake_dspy([]), "claude", RAW, SHORT) == (SHORT, 0)


def test_an_over_long_rewrite_is_shortened():
    assert lab.enforce_ceiling(fake_dspy([SHORT]), "claude", RAW, LONG) == (SHORT, 1)


def test_a_shortening_that_drops_an_ask_is_rejected():
    dropped = "<task>Remove STRIPE_KEY.</task>\n<done_when>Gone.</done_when>"
    assert lab.enforce_ceiling(fake_dspy([dropped, SHORT]), "claude", RAW, LONG) == (SHORT, 2)


def test_with_no_clean_shortening_the_best_one_under_the_ceiling_is_used_and_flagged():
    dropped = "<task>Remove STRIPE_KEY.</task>\n<done_when>Gone.</done_when>"
    result, passes = lab.enforce_ceiling(fake_dspy([dropped, LONG]), "claude", RAW, LONG)
    assert (result, passes) == (dropped, 2)
    assert not lab.rubric("claude", RAW, result, has_context=True)["keeps_intent"]  # shown as missed


def test_still_over_the_ceiling_is_an_error_not_a_truncation():
    with pytest.raises(lab.LabError, match="words after 2 shortening passes"):
        lab.enforce_ceiling(fake_dspy([LONG, LONG]), "claude", RAW, LONG)


def test_background_is_dropped_first_without_a_model_call():
    long = SHORT.replace("<done_when>", "<context>" + "background " * 130 + "</context>\n<done_when>")
    assert lab.enforce_ceiling(fake_dspy([]), "claude", RAW, long) == (SHORT, 0)


def test_deepseek_background_labels_are_dropped_whole():
    text = "GOAL: Remove it.\nCONTEXT: line one\nline two\nSCOPE: only the README\nOUTPUT: The diff."
    assert lab.drop_background("deepseek", text) == "GOAL: Remove it.\nOUTPUT: The diff."
