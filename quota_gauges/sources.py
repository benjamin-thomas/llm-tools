"""Each provider's meter, turned into Gauges.

The readings themselves live in token_recap (anthropic_usage, openai_usage,
mistral_usage, opencode_usage, agy_usage), which both tools share. The mapping here is pure
and takes whatever the fetch produced (None, or why there is none), so every source is testable offline.
"""

from __future__ import annotations

from datetime import datetime, timedelta

from quota_gauges.gauge import Gauge
from token_recap.agy_usage import AgyWeek
from token_recap.anthropic_usage import ClaudeLimits
from token_recap.codex import CodexLimits
from token_recap.mistral_usage import MistralBudgets
from token_recap.opencode_usage import GoLimits
from token_recap.windows import month_before

_FIVE_HOURS = timedelta(hours=5)


def claude_gauges(
    limits: ClaudeLimits | None, now: datetime, problem: str = ""
) -> list[Gauge]:
    """The 5h window and the week, both from the one usage answer."""
    if limits is None:
        return [
            Gauge("claude-5h", "Claude 5h", None, paced=False, problem=problem),
            Gauge("claude-week", "Claude week", None, problem=problem),
        ]
    five = Gauge(
        "claude-5h", "Claude 5h", None, paced=False, as_of=limits.as_of,
        problem="no 5h reading",
    )
    if limits.session is not None:
        used, resets = limits.session
        five = Gauge(
            "claude-5h",
            "Claude 5h",
            used,
            resets - _FIVE_HOURS if resets else None,
            resets,
            paced=False,
            as_of=limits.as_of,
        )
    weekly = Gauge(
        "claude-week",
        "Claude week",
        limits.used,
        limits.window.start,
        limits.window.end,
        as_of=limits.as_of,
    )
    return [five, weekly]


def codex_gauges(
    limits: CodexLimits | None, now: datetime, problem: str = ""
) -> list[Gauge]:
    """The week, preceded by a 5h window only on plans that have one: Pro
    Lite has none."""
    if limits is None:
        return [Gauge("codex-week", "Codex week", None, problem=problem)]
    gauges: list[Gauge] = []
    if limits.short is not None:
        used, resets = limits.short
        gauges.append(Gauge(
            "codex-5h", "Codex 5h", used, resets - _FIVE_HOURS, resets,
            paced=False, as_of=limits.as_of,
        ))
    gauges.append(Gauge(
        "codex-week", "Codex week", limits.used,
        limits.window.start, limits.window.end, as_of=limits.as_of,
    ))
    return gauges


def mistral_gauges(reading: MistralBudgets | str, now: datetime) -> list[Gauge]:
    """Vibe CLI's month, then the API budget every other tool draws on (pi,
    opencode: since 2026-12-01, not the Vibe one). `reading` is the budgets,
    or why there are none. The API budget is a cap, judged by how full it is:
    nothing is lost by leaving it unspent."""
    if isinstance(reading, str):
        return [
            Gauge("mistral", "Mistral month", None, problem=reading),
            Gauge("mistral-api", "Mistral API", None, paced=False, problem=reading),
        ]
    vibe = reading.vibe
    gauges = [Gauge(
        "mistral", "Mistral month", vibe.used,
        month_before(vibe.resets), vibe.resets, detail=vibe.detail,
    )]
    api = reading.api
    gauges.append(
        Gauge("mistral-api", "Mistral API", None, paced=False, problem="no API budget in the billing answer")
        if api is None else
        Gauge(
            "mistral-api", "Mistral API", api.used,
            month_before(api.resets), api.resets, paced=False, detail=api.detail,
        )
    )
    return gauges


def opencode_gauges(reading: GoLimits | str, now: datetime) -> list[Gauge]:
    """Go's 5h window, its week and its month. `reading` is the limits, or
    why there are none. The month is the one budget; the 5h (20% of it) and
    the week (50%) only cap how fast it goes, so they are judged by how full
    they are: an even weekly pace would spend the month in two weeks."""
    if isinstance(reading, str):
        return [
            Gauge("opencode-5h", "Go 5h", None, paced=False, problem=reading),
            Gauge("opencode-week", "Go week", None, problem=reading),
            Gauge("opencode-month", "Go month", None, problem=reading),
        ]
    used, resets = reading.five
    five = Gauge(
        "opencode-5h", "Go 5h", used,
        resets - _FIVE_HOURS if resets else None, resets, paced=False,
    )
    week_used, week_resets = reading.week
    month_used, month_resets = reading.month
    week = Gauge(
        "opencode-week", "Go week", week_used,
        week_resets - timedelta(days=7), week_resets, paced=False,
    )
    month = Gauge(
        "opencode-month", "Go month", month_used,
        month_before(month_resets), month_resets,
    )
    return [five, week, month]


def agy_gauges(reading: AgyWeek | str, now: datetime) -> list[Gauge]:
    """Antigravity's week, over the seven days before its reset. `reading` is
    the week, or why there is none."""
    if isinstance(reading, str):
        return [Gauge("agy-week", "Agy week", None, problem=reading)]
    return [Gauge(
        "agy-week", "Agy week", reading.used,
        reading.resets - timedelta(days=7), reading.resets,
    )]
