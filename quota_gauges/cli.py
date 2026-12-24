from __future__ import annotations

import argparse
import json
import os
from collections.abc import Callable
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any

from quota_gauges.gauge import (
    Gauge,
    bar,
    elapsed,
    margin,
    projected,
    runs_out_at,
    tone,
)
from quota_gauges.install import DEST, install
from quota_gauges.sources import (
    agy_gauges,
    claude_gauges,
    codex_gauges,
    mistral_gauges,
    opencode_gauges,
)
from token_recap.agy_usage import read_agy
from token_recap.anthropic_usage import best_claude_limits
from token_recap.format import fmt_span
from token_recap.mistral_usage import read_mistral
from token_recap.openai_usage import AUTH as CODEX_AUTH, best_codex_limits
from token_recap.opencode_usage import read_go
from token_recap.windows import aware_local, local_tz

CLAUDE_CREDENTIALS = Path.home() / ".claude" / ".credentials.json"
CODEX_SESSIONS = Path.home() / ".codex" / "sessions"
BAR_WIDTH = 20
_COLOURS = {"under": "34", "ok": "32", "warn": "33", "over": "31", "stale": "2", "unknown": "2"}


def _claude(now: datetime) -> list[Gauge]:
    return claude_gauges(best_claude_limits(CLAUDE_CREDENTIALS, now), now, problem="no reading: no session open and usage endpoint unreachable")


def _codex(now: datetime) -> list[Gauge]:
    return codex_gauges(
        best_codex_limits(CODEX_AUTH, CODEX_SESSIONS, now), now,
        problem="no reading: not logged in to Codex, or its token expired (run codex)",
    )


def _mistral(now: datetime) -> list[Gauge]:
    return mistral_gauges(read_mistral(os.environ), now)


def _opencode(now: datetime) -> list[Gauge]:
    return opencode_gauges(read_go(now), now)


def _agy(now: datetime) -> list[Gauge]:
    return agy_gauges(read_agy(), now)


# Every source this knows how to read, in the order shown.
SOURCES: dict[str, Callable[[datetime], list[Gauge]]] = {
    "claude": _claude,
    "codex": _codex,
    "mistral": _mistral,
    "opencode": _opencode,
    "agy": _agy,
}
# The subscriptions held now: only these are read, and the panel shows only
# what comes back. To take one back up, list it here again.
ENABLED = ("claude", "opencode", "mistral", "agy")


def collect(now: datetime) -> list[Gauge]:
    """Every enabled gauge, each source failing on its own without sinking the rest."""
    return [gauge for name in ENABLED for gauge in SOURCES[name](now)]


# How a tone reads at a glance, for the panel.
_STATUS = {
    "under": "room to spare",
    "ok": "on track",
    "warn": "a bit fast",
    "over": "too fast",
    "stale": "old reading",
    "unknown": "no reading",
}


def _short_span(delta: timedelta) -> str:
    """The two largest units only: "1d 18h", "3h 12m", "8m"."""
    return " ".join(fmt_span(delta).split()[:2]) if delta.days else fmt_span(delta)


def phrases(gauge: Gauge, now: datetime) -> dict[str, str]:
    """Each piece of what a gauge says, apart, so the terminal joins them on
    one line and the panel lays them out — with one wording for both."""
    said = {
        "status": _STATUS[tone(gauge, now)],
        "pace": "",
        "room": "",
        "outlook": "",
        "resets": "",
        "resets_short": "",
        "as_of": "",
    }
    if gauge.end is not None and gauge.end > now:
        said["resets_short"] = f"resets in {_short_span(gauge.end - now)}"
    if gauge.used is None:
        return said
    pace = elapsed(gauge, now) if gauge.paced else None
    room = margin(gauge, now) if gauge.paced else None
    if pace is not None and room is not None:
        said["pace"] = f"pace {pace * 100:.0f}%"
        said["room"] = f"{room * 100:+.0f} room" if room >= 0 else f"{room * 100:+.0f} over"
        empty = runs_out_at(gauge, now)
        landing = projected(gauge, now)
        if empty is not None:
            said["outlook"] = f"out {empty.astimezone(now.tzinfo):%a %H:%M}"
        elif landing is not None:
            said["outlook"] = f"→ {landing * 100:.0f}% at reset"
    if gauge.end is not None and gauge.end > now:
        said["resets"] = f"resets in {fmt_span(gauge.end - now)}"
    if tone(gauge, now) == "stale" and gauge.as_of is not None:
        said["as_of"] = f"as of {gauge.as_of.astimezone(now.tzinfo):%d %b %H:%M}"
    return said


def render_line(gauge: Gauge, now: datetime) -> str:
    head = f"{gauge.label:<14}"
    if gauge.used is None:
        return f"{head}{bar(0.0, None, BAR_WIDTH)}   --  {gauge.problem}"
    said = phrases(gauge, now)
    parts = [f"{head}{bar(gauge.used, elapsed(gauge, now), BAR_WIDTH)} {gauge.used * 100:>4.0f}%"]
    parts += [said[k] for k in ("pace", "room", "outlook") if said[k]]
    if gauge.detail:
        parts.append(gauge.detail)
    parts += [said[k] for k in ("resets", "as_of") if said[k]]
    return "  ".join(parts)


def render(gauges: list[Gauge], now: datetime, color: bool) -> str:
    lines: list[str] = []
    for gauge in gauges:
        line = render_line(gauge, now)
        if color:
            line = f"\033[{_COLOURS[tone(gauge, now)]}m{line}\033[0m"
        lines.append(line)
    return "\n".join(lines) + "\n"


def as_json(gauges: list[Gauge], now: datetime) -> list[dict[str, Any]]:
    def stamp(moment: datetime | None) -> str | None:
        return moment.isoformat() if moment else None

    return [
        {
            "key": g.key,
            "label": g.label,
            "used": g.used,
            # Even unpaced: the panel marks where an even pace would be.
            "elapsed": elapsed(g, now),
            "margin": margin(g, now) if g.paced else None,
            "projected": projected(g, now) if g.paced else None,
            "runs_out_at": stamp(runs_out_at(g, now)),
            "resets_at": stamp(g.end),
            "as_of": stamp(g.as_of),
            "tone": tone(g, now),
            "detail": g.detail,
            "problem": g.problem,
            # The panel extension shows these as they are: the wording lives here.
            "line": render_line(g, now),
            "phrases": phrases(g, now),
        }
        for g in gauges
    ]


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(
        description="Subscription meters against an even pace: Claude, OpenCode Go (Codex, Mistral when enabled)."
    )
    p.add_argument(
        "command",
        nargs="?",
        choices=["install"],
        help=(
            f"install: copy the tools to {DEST} and the GNOME extension beside "
            "the others. Rerun after reading any change to them."
        ),
    )
    p.add_argument("--json", action="store_true", help="Machine-readable output.")
    p.add_argument("--no-color", action="store_true")
    args = p.parse_args(argv)
    if args.command == "install":
        for line in install(Path(__file__).resolve().parent.parent):
            print(line)
        return 0
    now = aware_local(None, local_tz())
    gauges = collect(now)
    if args.json:
        print(json.dumps(as_json(gauges, now), indent=1))
    else:
        print(render(gauges, now, color=not args.no_color), end="")
    return 0
