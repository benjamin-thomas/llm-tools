"""OpenCode Go's three meters (5h, week, month), read live from opencode.

opencode's own server answers `GET /api/experimental/usage/limits` with the
Go subscription's windows, a percentage and a reset each. Asking it through
`opencode api` leaves the login to opencode: no credential is read here.
"""

from __future__ import annotations

import json
import subprocess
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, cast

# Absolute: GNOME runs quota-gauges without ~/.opencode/bin on its PATH.
OPENCODE = Path.home() / ".opencode" / "bin" / "opencode"
LIMITS_PATH = "/api/experimental/usage/limits"
# Idle, the endpoint sets the 5h reset this far ahead: no window is open.
_IDLE_SLACK = timedelta(minutes=1)
_FIVE_HOURS = timedelta(hours=5)

Reading = tuple[float, datetime]


@dataclass(frozen=True)
class GoLimits:
    five: tuple[float, datetime | None]  # no reset while no window is open
    week: Reading
    month: Reading


def _window(raw: Any) -> Reading | None:
    if not isinstance(raw, dict):
        return None
    window = cast(dict[str, Any], raw)
    percent, resets = window.get("percent"), window.get("resetsAt")
    if not isinstance(percent, (int, float)) or not isinstance(resets, (int, float)):
        return None
    return percent / 100, datetime.fromtimestamp(resets / 1000, timezone.utc)


def parse_go_limits(body: Any, now: datetime) -> GoLimits | None:
    """The Go windows, or None when the answer has none."""
    try:
        go = body["data"]["go"]
    except (KeyError, TypeError, IndexError):
        return None
    if not isinstance(go, dict):
        return None
    windows = cast(dict[str, Any], go)
    five, week, month = (_window(windows.get(k)) for k in ("rolling", "weekly", "monthly"))
    if five is None or week is None or month is None:
        return None
    used, resets = five
    idle = used == 0 and resets >= now + _FIVE_HOURS - _IDLE_SLACK
    return GoLimits((0.0, None) if idle else five, week, month)


def read_go(now: datetime, opencode: Path = OPENCODE, timeout: float = 10.0) -> GoLimits | str:
    """The Go windows, or why there are none."""
    if not opencode.is_file():
        return f"opencode not found at {opencode}"
    try:
        done = subprocess.run(
            [str(opencode), "api", "GET", LIMITS_PATH],
            capture_output=True, text=True, timeout=timeout, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return "opencode did not answer"
    if done.returncode != 0:
        return "opencode api failed (logged in to OpenCode?)"
    try:
        body: Any = json.loads(done.stdout)
    except ValueError:
        return "opencode answered no JSON"
    return parse_go_limits(body, now) or "no Go subscription in opencode's answer"
