"""Mistral's monthly budgets, read live from the public billing API.

Vibe's own footer reads them from `GET /v1/billing/budget` with the API key it
keeps in ~/.vibe/.env, so this does the same. The key is only ever read at
run time, from the environment or that file.

A paid plan has two budgets, both refilled on the subscription's day of the
month. Since 2026-12-01 only Mistral's own products (Vibe CLI) draw on the
Vibe budget; any other tool using the key (pi, opencode) draws on the much
smaller API budget instead.
"""

from __future__ import annotations

import json
import urllib.error
import urllib.request
from collections.abc import Mapping
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any, cast

from token_recap.parse import parse_iso

BUDGET_URL = "https://api.mistral.ai/v1/billing/budget"
VIBE_ENV = Path.home() / ".vibe" / ".env"
_KEY_VAR = "MISTRAL_API_KEY"
_CURRENCY = {"EUR": "€", "USD": "$"}


@dataclass(frozen=True)
class MistralBudget:
    used: float  # 0..1 of the month's budget
    spent: float
    size: float
    unit: str  # a currency symbol
    resets: datetime

    @property
    def detail(self) -> str:
        return f"{self.spent:.2f} {self.unit} of {self.size:g} {self.unit}"


def mistral_key(env: Mapping[str, str], dotenv: Path = VIBE_ENV) -> str | None:
    """The environment's key first, else the one Vibe keeps in its .env."""
    key = env.get(_KEY_VAR)
    if key:
        return key
    try:
        lines = dotenv.read_text().splitlines()
    except OSError:
        return None
    for line in lines:
        name, sep, value = line.strip().removeprefix("export ").partition("=")
        if sep and name.strip() == _KEY_VAR:
            value = value.strip().strip("\"'")
            return value or None
    return None


@dataclass(frozen=True)
class MistralBudgets:
    vibe: MistralBudget  # Vibe CLI's
    api: MistralBudget | None  # every other tool's, when the answer has one


def parse_budget(body: Any, part: str = "vibe_budget") -> MistralBudget | None:
    """One budget of the billing answer: `vibe_budget` or `api_budget`."""
    if not isinstance(body, dict):
        return None
    raw: Any = cast(dict[str, Any], body).get(part)
    if not isinstance(raw, dict):
        return None
    budget = cast(dict[str, Any], raw)
    percent = budget.get("usage_percentage")
    size = budget.get("initial_budget")
    resets = parse_iso(str(budget.get("reset_at") or ""))
    if not isinstance(percent, (int, float)) or not isinstance(size, (int, float)) or resets is None:
        return None
    currency = str(budget.get("currency") or "")
    return MistralBudget(
        used=percent / 100.0,
        spent=size * percent / 100.0,
        size=float(size),
        unit=_CURRENCY.get(currency, currency),
        resets=resets,
    )


def parse_budgets(body: Any) -> MistralBudgets | None:
    """Both budgets; none without the Vibe one, which every plan has."""
    vibe = parse_budget(body)
    if vibe is None:
        return None
    return MistralBudgets(vibe, parse_budget(body, "api_budget"))


def fetch_budget(key: str, timeout: float = 5.0) -> MistralBudgets | str:
    """The budgets, or why there are none."""
    request = urllib.request.Request(
        BUDGET_URL,
        headers={"Authorization": f"Bearer {key}", "User-Agent": "token-recap"},
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            body: Any = json.loads(response.read())
    except urllib.error.HTTPError as exc:
        # 403 is a key whose member lacks the usage permission.
        return f"billing endpoint answered HTTP {exc.code}"
    except (urllib.error.URLError, OSError, ValueError):
        return "billing endpoint unreachable"
    return parse_budgets(body) or "no Vibe budget in the billing answer"


def read_mistral(env: Mapping[str, str], dotenv: Path = VIBE_ENV) -> MistralBudgets | str:
    key = mistral_key(env, dotenv)
    if key is None:
        return f"no Mistral API key (${_KEY_VAR} or {dotenv})"
    return fetch_budget(key)
