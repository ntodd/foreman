"""Tests for changelog.py. Run with python3 scripts/test_changelog.py."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import changelog

CHANGELOG = """# Changelog

Intro text.

## 1.3.0 (2026-12-02)

### New

- Something new.

### Fixed

- Something fixed.

## 1.2.10 (2026-11-30)

- An older entry.
"""


class SectionTest(unittest.TestCase):
    def test_returns_the_versions_entry_without_its_heading(self):
        self.assertEqual(
            changelog.section(CHANGELOG, "1.3.0"),
            "### New\n\n- Something new.\n\n### Fixed\n\n- Something fixed.\n",
        )

    def test_stops_at_the_next_version(self):
        self.assertEqual(changelog.section(CHANGELOG, "1.2.10"), "- An older entry.\n")

    def test_takes_a_heading_without_a_date(self):
        self.assertEqual(changelog.section("## 2.0.0\n\n- Done.\n", "2.0.0"), "- Done.\n")

    def test_does_not_match_a_version_that_starts_the_same(self):
        with self.assertRaisesRegex(ValueError, "no entry for 1.2.1"):
            changelog.section(CHANGELOG, "1.2.1")

    def test_refuses_a_missing_entry(self):
        with self.assertRaisesRegex(ValueError, "no entry for 9.9.9"):
            changelog.section(CHANGELOG, "9.9.9")

    def test_refuses_an_empty_entry(self):
        with self.assertRaisesRegex(ValueError, "entry for 1.0.0 is empty"):
            changelog.section("## 1.0.0\n\n\n## 0.9.0\n\n- Old.\n", "1.0.0")

    def test_refuses_two_entries_for_one_version(self):
        with self.assertRaisesRegex(ValueError, "2 entries for 1.0.0"):
            changelog.section("## 1.0.0\n\n- A.\n\n## 1.0.0\n\n- B.\n", "1.0.0")


class CommandTest(unittest.TestCase):
    def run_script(self, *args):
        script = Path(__file__).with_name("changelog.py")
        return subprocess.run([sys.executable, "-B", str(script), *args],
                              capture_output=True, text=True, check=False)

    def test_prints_the_entry(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "CHANGELOG.md"
            path.write_text(CHANGELOG)
            result = self.run_script("1.2.10", str(path))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "- An older entry.\n")

    def test_fails_without_an_entry(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "CHANGELOG.md"
            path.write_text(CHANGELOG)
            result = self.run_script("9.9.9", str(path))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no entry for 9.9.9", result.stderr)
        self.assertEqual(result.stdout, "")

    def test_the_repos_changelog_parses(self):
        # Every entry in the real file can be pulled out on its own.
        text = (Path(__file__).parent.parent / "CHANGELOG.md").read_text()
        versions = changelog.versions(text)
        self.assertTrue(versions)
        for version in versions:
            changelog.section(text, version)


if __name__ == "__main__":
    unittest.main()
