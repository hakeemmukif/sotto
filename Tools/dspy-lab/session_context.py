"""Turn a Claude Code session transcript into conversation context that fits the local model.

A transcript is `~/.claude/projects/<project>/<session-id>.jsonl`, one JSON object per line. Almost
all of it is tool traffic: measured 2026-12-07, a 15.1 MB session held ~32k characters (~8k tokens)
of what the user and Claude actually said. So the first step — keeping only user and assistant text —
already fits most sessions. For the ones that grow past the budget:

- the most recent turns are kept verbatim, up to RECENT_TOKENS;
- everything older is folded into a running brief, cached per session, so each run summarizes only
  the turns that fell out of the recent window since the last run. Any length works, and the cost
  of a run grows with new turns, never with the whole session.

Nothing here writes to the transcript; Claude Code's conversation is never touched.
"""

from __future__ import annotations

import json
import os
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

RECENT_TOKENS = 6000  # verbatim recent turns; with the brief, stays well inside NUM_CTX 16384
SUMMARY_CHUNK_TOKENS = 6000  # older turns folded into the brief per summarize call
TURN_CAP_TOKENS = 1500  # one giant paste never crowds out the rest of the recent window
BRIEF_WORDS = 300

# Text Claude Code injects into user turns that the user never wrote.
_INJECTED = re.compile(
    r"<(system-reminder|command-name|command-message|command-args|local-command-stdout|"
    r"pasted_content[^>]*)>.*?</\1[^>]*>",
    re.DOTALL,
)


@dataclass(frozen=True)
class Turn:
    role: str  # "User" or "Claude"
    text: str


def estimate_tokens(text: str) -> int:
    return max(1, len(text) // 4)


def _text_of(content) -> str:
    if isinstance(content, str):
        return content
    parts = []
    for block in content or []:
        # Only text: tool_use, tool_result, thinking and images are the bulk of a transcript and
        # none of them is something the user or Claude said to each other.
        if isinstance(block, dict) and block.get("type") == "text":
            parts.append(block.get("text", ""))
    return "\n".join(parts)


def _cap(text: str, tokens: int) -> str:
    limit = tokens * 4
    if len(text) <= limit:
        return text
    half = limit // 2
    return text[:half] + "\n[… middle of a long message omitted …]\n" + text[-half:]


def read_turns(path: Path) -> list[Turn]:
    turns: list[Turn] = []
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            try:
                entry = json.loads(line)
            except json.JSONDecodeError:
                continue  # the file is appended while Claude Code runs; a torn last line is normal
            kind = entry.get("type")
            if kind not in ("user", "assistant") or entry.get("isMeta") or entry.get("isSidechain"):
                continue  # meta lines and subagent traffic are not the main conversation
            text = _INJECTED.sub("", _text_of((entry.get("message") or {}).get("content"))).strip()
            if text:
                turns.append(Turn("User" if kind == "user" else "Claude", _cap(text, TURN_CAP_TOKENS)))
    return turns


def recent_cutoff(turns: list[Turn], budget: int = RECENT_TOKENS) -> int:
    """Index of the first turn kept verbatim: walk back from the end until the budget is spent."""
    used = 0
    for index in range(len(turns) - 1, -1, -1):
        used += estimate_tokens(turns[index].text)
        if used > budget:
            return index + 1
    return 0


def render(turns: list[Turn]) -> str:
    return "\n\n".join(f"{t.role}: {t.text}" for t in turns)


def chunks(turns: list[Turn], budget: int = SUMMARY_CHUNK_TOKENS) -> list[list[Turn]]:
    out: list[list[Turn]] = []
    current: list[Turn] = []
    used = 0
    for turn in turns:
        cost = estimate_tokens(turn.text)
        if current and used + cost > budget:
            out.append(current)
            current, used = [], 0
        current.append(turn)
        used += cost
    if current:
        out.append(current)
    return out


def briefs_dir() -> Path:
    override = os.environ.get("SOTTO_DSPY_BRIEFS")
    if override:
        return Path(override)
    return Path.home() / "Library/Application Support/Sotto/dspy-lab-briefs"


@dataclass(frozen=True)
class SessionContext:
    text: str
    recent_turns: int
    summarized_turns: int
    newly_summarized: int


def build_context(
    path: Path,
    summarize: Callable[[str, str], str],
    log: Callable[[str], None] = lambda _: None,
) -> SessionContext:
    """Brief of the older turns (updated incrementally) + the recent turns verbatim.

    `summarize(brief, new_turns_text) -> updated_brief` is the only model call, made once per chunk
    of turns that have fallen out of the recent window since the last run.
    """
    turns = read_turns(path)
    cutoff = recent_cutoff(turns)
    recent = turns[cutoff:]

    brief = ""
    newly = 0
    if cutoff > 0:
        cache_path = briefs_dir() / f"{path.stem}.json"
        cache = {}
        if cache_path.exists():
            try:
                cache = json.loads(cache_path.read_text())
            except json.JSONDecodeError:
                cache = {}
        covered = int(cache.get("covered", 0))
        brief = cache.get("brief", "")
        if covered > cutoff:
            # The transcript is shorter than what the brief covers (rewound or replaced): start over
            # rather than keep a summary of turns that no longer exist.
            covered, brief = 0, ""
        pending = turns[covered:cutoff]
        if pending:
            log(f"Summarizing {len(pending)} older turns of this session (only the new ones)…")
            for chunk in chunks(pending):
                brief = summarize(brief, render(chunk)).strip()
            newly = len(pending)
            cache_path.parent.mkdir(parents=True, exist_ok=True)
            cache_path.write_text(json.dumps({"covered": cutoff, "brief": brief}))

    parts = []
    if brief:
        parts.append(f"Summary of the earlier conversation:\n{brief}")
    if recent:
        parts.append("Most recent turns, verbatim:\n" + render(recent))
    return SessionContext(
        text="\n\n".join(parts) or "(none)",
        recent_turns=len(recent),
        summarized_turns=cutoff,
        newly_summarized=newly,
    )
