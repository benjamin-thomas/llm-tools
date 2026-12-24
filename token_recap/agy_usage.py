"""Antigravity's weekly limit, read live from its CLI, agy.

`agy usage --json` answers with the account's quota: groups of models, each
with buckets holding the share left and the reset. Asking agy leaves the
login to it (the OS keyring): no credential is read here.
"""

from __future__ import annotations

import json
import os
import subprocess
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any

# Absolute: GNOME runs quota-gauges without ~/.local/bin on its PATH.
AGY = Path.home() / ".local" / "bin" / "agy"
# The bucket every Gemini model draws on.
WEEKLY = "gemini-weekly"


@dataclass(frozen=True)
class AgyWeek:
    used: float  # 0..1
    resets: datetime


def parse_agy_week(body: Any) -> AgyWeek | None:
    """The Gemini models' week, or None when the answer has none."""
    try:
        buckets = [b for group in body["command"]["data"]["groups"] for b in group["buckets"]]
        week = next(b for b in buckets if b["id"] == WEEKLY)
        left, resets = week["remaining_fraction"], datetime.fromisoformat(week["reset_time"].replace("Z", "+00:00"))
    except (KeyError, TypeError, AttributeError, ValueError, StopIteration):
        return None
    if not isinstance(left, (int, float)) or resets.tzinfo is None:
        return None
    return AgyWeek(min(1.0, max(0.0, 1 - left)), resets)


def read_agy(agy: Path = AGY, timeout: float = 15.0) -> AgyWeek | str:
    """The week, or why there is none."""
    if not agy.is_file():
        return f"agy not found at {agy}"
    try:
        done = subprocess.run(
            # No log file: agy writes one per run, and the panel asks every minute.
            [str(agy), "--log-file", os.devnull, "usage", "--json"],
            capture_output=True, text=True, timeout=timeout, check=False, stdin=subprocess.DEVNULL,
            # Asking for a number must not replace the binary.
            env={**os.environ, "AGY_CLI_DISABLE_AUTO_UPDATE": "true"},
        )
    except (OSError, subprocess.TimeoutExpired):
        return "agy did not answer"
    if done.returncode != 0:
        return "agy usage failed (signed in? run agy login)"
    try:
        body: Any = json.loads(done.stdout)
    except ValueError:
        return "agy answered no JSON"
    return parse_agy_week(body) or "no weekly limit in agy's answer"
