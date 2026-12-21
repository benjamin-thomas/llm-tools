"""The host's Vibe credential, for what cannot sign in itself.

Run with Vibe's own Python (`python -I vibe_credential.py ...`), never
imported: it uses Vibe's code to read the sign-in from the OS keyring and to
refresh it, with Vibe's own locks, so the host's vibe and this never fight
over the refresh token, which rotates. What it prints is an access token,
valid for minutes, never the refresh token.

    headers         the HTTP headers that carry the credential, as JSON: the
                    bearer token, and with a sign-in, the organization and
                    workspace it acts in (api.mistral.ai refuses it without)
    config COMMAND  reads a Vibe config.toml on stdin and prints it with the
                    mistral provider taking its token from COMMAND (a JSON
                    argument list), carrying those other headers, and looking
                    for no API key; and with the models of the host's cached
                    catalog, which vibe fetches only with a sign-in or a key

sandbox-agent uses both (sandbox-vibe.rb), quota-gauges the first
(mistral_usage.py). Failing, it says why on stderr and exits 1.
"""

# Vibe's packages are in its own environment, not this repository's.
# pyright: basic, reportMissingImports=false

from __future__ import annotations

import asyncio
import json
import sys
from typing import Any

API_BASE = "https://api.mistral.ai"


def headers() -> dict[str, str]:
    from vibe.app_server._credential_selection import cli_process_credentials
    from vibe.core.platform_auth._mistral import resolve_snapshot

    snapshot = asyncio.run(resolve_snapshot(cli_process_credentials("MISTRAL_API_KEY"), API_BASE))
    found = dict(getattr(snapshot, "headers", None) or {})
    if not found.get("Authorization", "").startswith("Bearer "):
        reason = getattr(snapshot, "reason", None) or type(snapshot).__name__
        raise SystemExit(f"no Vibe credential on the host ({reason}): run vibe there and sign in")
    return found


def catalog() -> dict[str, Any]:
    """The config the host's latest cached model catalog adds, converted by
    Vibe's own catalog layer; {} without one."""
    from pydantic import TypeAdapter
    from vibe.core.config.layers.model_catalog import _catalog_snapshot  # pyright: ignore[reportPrivateUsage]
    from vibe.core.model_catalog.models import parse_model_catalog_response
    from vibe.core.paths import MODEL_CATALOG_CACHE_FILE

    try:
        records = json.loads(MODEL_CATALOG_CACHE_FILE.path.read_text())
        latest = max(records.values(), key=lambda r: r.get("stored_at_timestamp", 0))
    except (OSError, ValueError, AttributeError):
        return {}
    data = _catalog_snapshot(parse_model_catalog_response(latest.get("payload"))).data
    return _without_none(TypeAdapter(dict[str, Any]).dump_python(data, mode="json"))


def _without_none(value: Any) -> Any:
    """TOML has no null: a missing value is the field's default."""
    if isinstance(value, dict):
        return {k: _without_none(v) for k, v in value.items() if v is not None}
    if isinstance(value, list):
        return [_without_none(v) for v in value]
    return value


def config(text: str, command: list[str], extra: dict[str, str], added: dict[str, Any]) -> str:
    import tomlkit
    from vibe.core.config.vibe_schema import DEFAULT_PROVIDERS

    doc = tomlkit.parse(text)
    providers: Any = doc.get("providers")
    if providers is None:
        providers = tomlkit.aot()
        doc["providers"] = providers
    mistral = [p for p in providers if p.get("name") == "mistral"]
    if not mistral:
        default = DEFAULT_PROVIDERS[0].model_dump(mode="json", exclude_none=True, exclude_defaults=True)
        providers.append(tomlkit.item({"name": "mistral", **default}))
        mistral = [providers[-1]]
    for provider in mistral:
        provider["credential_command"] = command
        # No key to look for: vibe would greet the sandbox with its sign-in.
        provider["api_key_env_var"] = ""
        provider["extra_headers"] = {**provider.get("extra_headers", {}), **extra}
    # The catalog's models after the config's own, which win. An entry with no
    # name or provider holds only settings of a catalog model (vibe writes one
    # when such a model's thinking is picked): vibe's catalog layer completes
    # it at merge, but a sandbox's vibe has no catalog cache, so it is
    # completed here, by alias as vibe does.
    models: Any = doc.get("models")
    if models is None:
        models = tomlkit.aot()
        doc["models"] = models
    settings_only = {m.get("alias"): m for m in models if not (m.get("name") and m.get("provider"))}
    taken = {m.get(k) for m in models for k in ("name", "alias")}
    for model in added.get("models", {}).values():
        if (entry := settings_only.get(model.get("alias"))) is not None:
            for key, value in model.items():
                entry.setdefault(key, value)
        elif model.get("name") not in taken and model.get("alias") not in taken:
            models.append(tomlkit.item(model))
    for key in ("catalog_model_aliases", "catalog_recommended_model"):
        if key in added and key not in doc:
            doc[key] = added[key]
    return tomlkit.dumps(doc)


def main(argv: list[str]) -> None:
    match argv:
        case ["headers"]:
            print(json.dumps(headers()))
        case ["config", command]:
            extra = {k: v for k, v in headers().items() if k.lower() != "authorization"}
            sys.stdout.write(config(sys.stdin.read(), json.loads(command), extra, catalog()))
        case _:
            raise SystemExit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
