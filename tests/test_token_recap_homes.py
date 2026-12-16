"""The sessions run in sandboxes live in each repository's agent home."""

import tempfile
import unittest
from pathlib import Path

from token_recap.recap import in_homes


class InHomesTest(unittest.TestCase):
    def test_finds_the_logs_of_every_home(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            homes = Path(tmp)
            for repo in ("a-1", "b-2"):
                (homes / repo / "home" / ".claude" / "projects").mkdir(parents=True)
            (homes / "c-3").mkdir()
            found = in_homes(homes, "home/.claude/projects")
            self.assertEqual([homes / "a-1/home/.claude/projects", homes / "b-2/home/.claude/projects"], found)

    def test_nothing_without_homes(self) -> None:
        self.assertEqual([], in_homes(None, ".claude/projects"))


if __name__ == "__main__":
    unittest.main()
