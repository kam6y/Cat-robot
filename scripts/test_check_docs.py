#!/usr/bin/env python3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import check_docs

REPO = Path(__file__).resolve().parent.parent


class LinkTests(unittest.TestCase):
    def problems(self, files):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            for name, text in files.items():
                path = root / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text, encoding="utf-8")
            return check_docs.check(root, files)

    def test_does_not_read_through_symbolic_links(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "outside").write_text("[bad](missing)")
            (root / "alias.md").symlink_to(root / "outside")
            self.assertEqual(check_docs.check(root, ["alias.md"]), [])

    def test_links_to_files_folders_and_headings_pass(self):
        self.assertEqual(self.problems({
            "README.md": '[a](docs/a.md) [b](docs/a.md#はじめ方) [c](docs/) [d](#top) ![e](<docs/an image.png> "title")\n# Top\n',
            "docs/a.md": "# はじめ方\n[back](../README.md) [root](/README.md) [web](https://example.com/none.md) [mail](mailto:a@example.com)\n",
            "docs/an image.png": "",
        }), [])

    def test_relative_file_with_percent_encoded_name_and_query(self):
        self.assertEqual(self.problems({
            "docs/guide.md": "[result](../test%20report.html?view=full#summary)",
            "test report.html": '<section id="summary"></section>',
        }), [])

    def test_missing_file_reports_its_source_line(self):
        problems = self.problems({"README.md": "one\n\n[a](docs/none.md)\n"})
        self.assertEqual(len(problems), 1)
        self.assertTrue(problems[0].startswith("README.md:3: docs/none.md"), problems)

    def test_missing_heading_fails(self):
        problems = self.problems({"README.md": "[a](a.md#後で) [b](#none)\n", "a.md": "# 先に\n"})
        self.assertEqual(len(problems), 2)

    def test_letter_case_must_match_even_on_a_mac(self):
        self.assertEqual(len(self.problems({"README.md": "[a](Docs/A.md)\n", "docs/a.md": ""})), 1)

    def test_link_outside_the_repository_fails(self):
        self.assertEqual(len(self.problems({"README.md": "[a](../other.md)\n"})), 1)

    def test_reference_definitions_and_inline_html_are_checked(self):
        problems = self.problems({"README.md": '[a][x]\n\n[x]: none.md\n<img src="none.png">\n[^1]: a footnote\n'})
        self.assertEqual([p.split(" ")[1] for p in problems], ["none.md", "none.png"])

    def test_code_is_not_a_link(self):
        self.assertEqual(self.problems({
            "README.md": "`[a](none.md)` [`b`](README.md)\n```sh\n# no heading\n[c](none.md)\n```\n~~~\n[d](none.md)\n~~~\n",
        }), [])

    def test_a_heading_inside_code_is_not_an_anchor(self):
        self.assertEqual(len(self.problems({"README.md": "[a](#setup)\n```sh\n# setup\n```\n"})), 1)

    def test_heading_names_follow_github(self):
        text = "\n".join([
            "## Hermes の接続", "## Simulatorでビルド・テスト", "## 今の仕様（`specs/`）", "## [名前](README.md) と_値",
            "## 同じ", "## 同じ",
            "[1](#hermes-の接続) [2](#simulatorでビルドテスト) [3](#今の仕様specs) [4](#名前-と_値) [5](#同じ) [6](#同じ-1)",
            "[7](#%E5%90%8C%E3%81%98)",
        ])
        self.assertEqual(self.problems({"README.md": text}), [])

    def test_html_links_and_ids(self):
        page = '<main id="top">\n<a href="#top">a</a>\n<a href="#none">b</a>\n<script src="none.js"></script>\n<a href="a.md#x">c</a></main>'
        problems = self.problems({"docs/flow.html": page, "docs/a.md": "# X\n[p](flow.html#top)\n[q](flow.html#gone)\n"})
        self.assertEqual([p.split(":")[1] for p in problems], ["3", "3", "4"])


class RepositoryTests(unittest.TestCase):
    def test_missing_targets_are_detected_from_each_entry_point(self):
        # Only provide the entry points, omitting their linked guides, specs and code.
        # The actual repository is checked separately by make check.
        sources = ["README.md", "docs/README.md", "docs/guides/robot.md",
                   "docs/architecture.md", "docs/application-flow.html"]
        problems = check_docs.check(REPO, sources)
        for source in sources:
            with self.subTest(source=source):
                self.assertTrue(any(p.startswith(source + ":") and p.endswith("no such file")
                                    for p in problems), problems)

    def test_command_line_fails_on_a_broken_link(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            subprocess.run(["git", "init", "-q", folder], check=True)
            (root / "a.md").write_text("[x](none.md)\n", encoding="utf-8")
            command = [sys.executable, str(REPO / "scripts/check_docs.py"), "--root", folder]
            broken = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(broken.returncode, 1, broken.stderr)
            self.assertIn("a.md:1: none.md", broken.stdout)


if __name__ == "__main__":
    unittest.main()
