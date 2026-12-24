from __future__ import annotations

import json
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

from quota_gauges.gauge import elapsed
from quota_gauges.sources import agy_gauges
from token_recap.agy_usage import AgyWeek, parse_agy_week, read_agy

RESETS = datetime(2026, 12, 30, 13, 27, 11, tzinfo=timezone.utc)
NOW = RESETS - timedelta(days=3.5)


def answer(**bucket: object) -> dict[str, Any]:
    """What `agy usage --json` prints, trimmed."""
    week = {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly",
            "remaining_fraction": 0.75, "reset_time": "2026-12-30T13:27:11Z", **bucket}
    return {"status": "SUCCESS", "command": {"name": "usage", "data": {
        "groups": [{"name": "Gemini Models", "buckets": [week]}]}}}


class ParseTest(unittest.TestCase):
    def test_the_share_left_becomes_the_share_used(self) -> None:
        self.assertEqual(parse_agy_week(answer()), AgyWeek(0.25, RESETS))

    def test_an_answer_without_the_week_says_nothing(self) -> None:
        bodies: list[Any] = [answer(id="other"), answer(remaining_fraction="x"), answer(reset_time="soon"),
                             answer(reset_time=None), {"command": None}, [], {}]
        for body in bodies:
            self.assertIsNone(parse_agy_week(body))


class GaugeTest(unittest.TestCase):
    def test_the_week_is_paced_over_the_seven_days_before_its_reset(self) -> None:
        (week,) = agy_gauges(AgyWeek(0.25, RESETS), NOW)
        self.assertEqual((week.key, week.used, week.end, week.paced), ("agy-week", 0.25, RESETS, True))
        self.assertEqual(elapsed(week, NOW), 0.5)

    def test_no_reading_says_why(self) -> None:
        (week,) = agy_gauges("agy did not answer", NOW)
        self.assertEqual((week.key, week.used, week.problem), ("agy-week", None, "agy did not answer"))


class ReadTest(unittest.TestCase):
    def _read(self, script: str) -> AgyWeek | str:
        with tempfile.TemporaryDirectory() as tmp:
            agy = Path(tmp) / "agy"
            agy.write_text(f"#!/bin/sh\n{script}\n")
            agy.chmod(0o755)
            return read_agy(agy)

    def test_it_asks_without_a_log_file_nor_an_update(self) -> None:
        """The panel asks every minute: a log each time would pile up."""
        script = (f"[ \"$*\" = '--log-file /dev/null usage --json' ] && [ \"$AGY_CLI_DISABLE_AUTO_UPDATE\" = true ] "
                  f"&& echo '{json.dumps(answer())}'")
        self.assertEqual(self._read(script), AgyWeek(0.25, RESETS))

    def test_each_failure_says_why(self) -> None:
        self.assertIn("agy login", str(self._read("exit 1")))
        self.assertEqual(self._read("echo hello"), "agy answered no JSON")
        self.assertEqual(self._read("echo '{}'"), "no weekly limit in agy's answer")
        self.assertIn("not found", str(read_agy(Path("/missing/agy"))))


if __name__ == "__main__":
    unittest.main()
