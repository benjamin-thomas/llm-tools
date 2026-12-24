from __future__ import annotations

import json
import unittest
from datetime import datetime, timedelta, timezone
from typing import Any
from zoneinfo import ZoneInfo

from quota_gauges.cli import ENABLED, SOURCES
from quota_gauges.sources import opencode_gauges
from token_recap.opencode_usage import parse_go_limits

PARIS = ZoneInfo("Europe/Paris")
NOW = datetime(2026, 12, 16, 11, 0, tzinfo=PARIS)


def ms(moment: datetime) -> int:
    return int(moment.timestamp() * 1000)


FIVE_RESETS = NOW + timedelta(hours=2)
WEEK_RESETS = datetime(2026, 12, 21, tzinfo=timezone.utc)
MONTH_RESETS = datetime(2027, 1, 16, 8, 28, 59, tzinfo=timezone.utc)

# What `opencode api GET /api/experimental/usage/limits` answers, trimmed.
ANSWER: dict[str, Any] = {
    "location": {"directory": "/home/someone"},
    "data": {
        "workspace": {"id": "wrk_x", "name": "Default", "usageURL": "https://opencode.ai/console/wrk_x"},
        "go": {
            "rolling": {"percent": 40, "limited": False, "resetsAt": ms(FIVE_RESETS)},
            "weekly": {"percent": 25, "limited": False, "resetsAt": ms(WEEK_RESETS)},
            "monthly": {"percent": 12.5, "limited": False, "resetsAt": ms(MONTH_RESETS)},
        },
        "budgets": [],
    },
}


def answer_with(**go: dict[str, object]) -> dict[str, object]:
    body = json.loads(json.dumps(ANSWER))
    body["data"]["go"].update(go)
    return body


class ParseTest(unittest.TestCase):
    def test_each_window_is_a_share_and_its_reset(self) -> None:
        got = parse_go_limits(ANSWER, NOW)
        assert got is not None
        self.assertEqual(got.five, (0.40, FIVE_RESETS))
        self.assertEqual(got.week, (0.25, WEEK_RESETS))
        self.assertEqual(got.month, (0.125, MONTH_RESETS))

    def test_an_untouched_five_hour_window_has_no_clock(self) -> None:
        """Idle, the endpoint puts the reset five hours from now: a window not
        yet open, as Claude's reads with no session."""
        body = answer_with(rolling={"percent": 0, "limited": False, "resetsAt": ms(NOW + timedelta(hours=5))})
        got = parse_go_limits(body, NOW)
        assert got is not None
        self.assertEqual(got.five, (0.0, None))

    def test_no_go_subscription_says_nothing(self) -> None:
        body = json.loads(json.dumps(ANSWER))
        del body["data"]["go"]
        self.assertIsNone(parse_go_limits(body, NOW))

    def test_a_malformed_answer_says_nothing(self) -> None:
        self.assertIsNone(parse_go_limits(answer_with(weekly={"percent": "x"}), NOW))
        self.assertIsNone(parse_go_limits([], NOW))
        self.assertIsNone(parse_go_limits({}, NOW))


class SourceTest(unittest.TestCase):
    def _gauges(self, body: object = ANSWER):
        limits = parse_go_limits(body, NOW)
        assert limits is not None
        return opencode_gauges(limits, NOW)

    def test_the_month_is_the_budget_the_5h_and_week_only_cap_it(self) -> None:
        """Go's 5h and week are 20% and 50% of the month: kept to an even pace,
        the week would spend the month in two. So only the month is paced."""
        five, week, month = self._gauges()
        self.assertEqual((five.key, five.used, five.paced), ("opencode-5h", 0.40, False))
        self.assertEqual((five.start, five.end), (FIVE_RESETS - timedelta(hours=5), FIVE_RESETS))
        self.assertEqual((week.key, week.used, week.paced), ("opencode-week", 0.25, False))
        self.assertEqual((week.start, week.end), (WEEK_RESETS - timedelta(days=7), WEEK_RESETS))
        self.assertEqual((month.key, month.used, month.paced), ("opencode-month", 0.125, True))
        self.assertEqual(month.start, datetime(2026, 12, 16, 8, 28, 59, tzinfo=timezone.utc))
        self.assertEqual(month.end, MONTH_RESETS)

    def test_the_month_has_its_own_line_so_the_week_repeats_nothing(self) -> None:
        _, week, _ = self._gauges()
        self.assertEqual(week.detail, "")

    def test_an_idle_five_hour_window_is_empty_with_no_clock(self) -> None:
        body = answer_with(rolling={"percent": 0, "limited": False, "resetsAt": ms(NOW + timedelta(hours=5))})
        five, _, _ = self._gauges(body)
        self.assertEqual(five.used, 0.0)
        self.assertIsNone(five.end)

    def test_no_reading_still_gives_every_gauge_saying_why(self) -> None:
        gauges = opencode_gauges("opencode not found", NOW)
        self.assertEqual([g.key for g in gauges], ["opencode-5h", "opencode-week", "opencode-month"])
        for gauge in gauges:
            self.assertIsNone(gauge.used)
            self.assertEqual(gauge.problem, "opencode not found")


class EnabledTest(unittest.TestCase):
    def test_only_the_held_subscriptions_are_read(self) -> None:
        self.assertEqual(ENABLED, ("claude", "opencode", "mistral", "agy"))

    def test_the_lapsed_ones_are_kept_to_switch_back_on(self) -> None:
        self.assertLessEqual({"claude", "codex", "mistral", "opencode", "agy"}, set(SOURCES))


if __name__ == "__main__":
    unittest.main()
