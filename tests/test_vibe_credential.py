"""The sandbox's vibe config, from the host's and its cached catalog.

Needs Vibe's own Python, which has tomlkit and vibe:

    ~/.local/share/uv/tools/mistral-vibe/bin/python -B -m unittest tests/test_vibe_credential.py
"""

# Vibe's packages are in its own environment, not this repository's.
# pyright: basic, reportMissingImports=false

import unittest

try:
    import tomlkit
except ImportError as error:
    raise unittest.SkipTest("needs Vibe's Python") from error

from token_recap.vibe_credential import config

FLASH = {"name": "mistral-5-0-flash", "provider": "mistral", "alias": "mistral-5-0-flash", "thinking": "high"}


def models(host: str, catalog: dict) -> dict[str, dict]:
    doc = tomlkit.parse(config(host, ["true"], {}, {"models": catalog}))
    return {m["alias"]: dict(m) for m in doc["models"]}


class SandboxConfigModelsTest(unittest.TestCase):
    def test_a_catalog_model_the_host_does_not_name_is_added(self) -> None:
        self.assertEqual(FLASH, models("", {"mistral-5-0-flash": FLASH})["mistral-5-0-flash"])

    # vibe writes a field-only entry when a setting of a catalog model is
    # changed in its picker; its own catalog layer completes it at merge, which
    # a sandbox's vibe, with no catalog cache, cannot.
    def test_a_host_entry_with_only_settings_is_completed_by_the_catalog(self) -> None:
        host = '[[models]]\nthinking = "max"\nalias = "mistral-5-0-flash"\n'
        self.assertEqual({**FLASH, "thinking": "max"}, models(host, {"mistral-5-0-flash": FLASH})["mistral-5-0-flash"])

    def test_a_complete_host_entry_is_kept_as_it_is(self) -> None:
        host = '[[models]]\nname = "own-flash"\nprovider = "mistral"\nalias = "mistral-5-0-flash"\n'
        self.assertEqual(
            {"name": "own-flash", "provider": "mistral", "alias": "mistral-5-0-flash"},
            models(host, {"mistral-5-0-flash": FLASH})["mistral-5-0-flash"],
        )


if __name__ == "__main__":
    unittest.main()
