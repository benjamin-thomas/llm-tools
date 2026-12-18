"""Mistral's monthly budgets, read live from the public billing API.

Vibe's own footer reads them from `GET /v1/billing/budget`, so this does the
same, with an API key from the environment or ~/.vibe/.env, else with Vibe's
sign-in (a Mistral account, its tokens in the OS keyring), which
vibe_credential.py turns into request headers with Vibe's own code. Read at
run time, never kept.

A paid plan has two budgets, both refilled on the subscription's day of the
month. Since 2026-12-01 only Mistral's own products (Vibe CLI) draw on the
Vibe budget; any other tool using the key (pi, opencode) draws on the much
smaller API budget instead.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import urllib.error
import urllib.request
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any, cast

from token_recap.parse import parse_iso

BUDGET_URL = "https://api.mistral.ai/v1/billing/budget"
VIBE_ENV = Path.home() / ".vibe" / ".env"
_KEY_VAR = "MISTRAL_API_KEY"
_CURRENCY = {"EUR": "€", "USD": "$"}
CREDENTIAL_HELPER = Path(__file__).with_name("vibe_credential.py")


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


def vibe_python(path: str | None = None) -> str | None:
    """Vibe's own Python, from the shebang of `vibe` on PATH or in
    ~/.local/bin (uv installs it as a tool, in its own environment)."""
    if path is None:
        path = os.pathsep.join([os.environ.get("PATH", ""), str(Path.home() / ".local" / "bin")])
    vibe = shutil.which("vibe", path=path)
    if vibe is None:
        return None
    try:
        with open(vibe, "rb") as script:
            first = script.readline().decode(errors="replace")
    except OSError:
        return None
    match = re.fullmatch(r"#!(\S+python\S*)\s*", first)
    return match[1] if match and os.access(match[1], os.X_OK) else None


def vibe_headers(python: str | None, helper: Path = CREDENTIAL_HELPER) -> dict[str, str] | str:
    """The headers of Vibe's sign-in on this machine, or why there are none."""
    if python is None:
        return "no Mistral API key, and no vibe to sign in with"
    try:
        done = subprocess.run(
            [python, "-I", str(helper), "headers"], capture_output=True, text=True, timeout=30, check=False
        )
    except (OSError, subprocess.TimeoutExpired):
        return "vibe's sign-in did not answer"
    if done.returncode != 0:
        lines = done.stderr.strip().splitlines()
        return lines[-1] if lines else "vibe's sign-in failed"
    try:
        found: Any = json.loads(done.stdout)
    except ValueError:
        return "vibe's sign-in printed no headers"
    if not isinstance(found, dict) or not all(isinstance(v, str) for v in cast(dict[Any, Any], found).values()):
        return "vibe's sign-in printed no headers"
    return cast(dict[str, str], found)


def fetch_budget(credential: str | dict[str, str], timeout: float = 5.0) -> MistralBudgets | str:
    """The budgets, or why there are none: credential is an API key or the
    headers of a sign-in."""
    headers = {"Authorization": f"Bearer {credential}"} if isinstance(credential, str) else dict(credential)
    request = urllib.request.Request(BUDGET_URL, headers={**headers, "User-Agent": "token-recap"})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            body: Any = json.loads(response.read())
    except urllib.error.HTTPError as exc:
        # 403 is a key whose member lacks the usage permission.
        return f"billing endpoint answered HTTP {exc.code}"
    except (urllib.error.URLError, OSError, ValueError):
        return "billing endpoint unreachable"
    return parse_budgets(body) or "no Vibe budget in the billing answer"


def read_mistral(
    env: Mapping[str, str],
    dotenv: Path = VIBE_ENV,
    sign_in: Callable[[], dict[str, str] | str] = lambda: vibe_headers(vibe_python()),
) -> MistralBudgets | str:
    key = mistral_key(env, dotenv)
    credential = key if key is not None else sign_in()
    if isinstance(credential, str) and key is None:
        return credential  # why there is no sign-in
    return fetch_budget(credential)
