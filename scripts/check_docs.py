#!/usr/bin/env python3
"""Check that local links in the repository's Markdown and HTML files lead somewhere.

Files and headings are checked without network access. Names must match Git's list exactly,
because a link with the wrong letter case works on a Mac but not on GitHub.
"""
import argparse
from collections import Counter
from html.parser import HTMLParser
from pathlib import Path
import posixpath
import re
import subprocess
import sys
import unicodedata
from urllib.parse import unquote

FENCE = re.compile(r"\s*(?:>\s*)*(`{3,}|~{3,})(.*)")
HEADING = re.compile(r" {0,3}#{1,6}\s+(.*?)(?:\s+#+)?\s*$")
CODE = re.compile(r"(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)")
INLINE = re.compile(r"""\]\(\s*(<[^>]*>|(?:[^()\s]|\([^()\s]*\))*)(?:\s+(?:"[^"]*"|'[^']*'))?\s*\)""")
REFERENCE = re.compile(r" {0,3}\[(?!\^)[^\]]+\]:\s*(\S+)")
ATTRIBUTE = re.compile(r"""\b(?:href|src)=(?:"([^"]*)"|'([^']*)')""")
ANCHOR = re.compile(r"""\b(?:id|name)=(?:"([^"]*)"|'([^']*)')""")
EXTERNAL = re.compile(r"[a-zA-Z][a-zA-Z0-9+.-]*:|//")


def heading_name(text):
    text = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", text).lower()
    kept = (c for c in text if c in " -" or unicodedata.category(c) in ("Nd", "Pc") or unicodedata.category(c)[0] in "LM")
    return "".join(kept).replace(" ", "-")


def read_markdown(text):
    links, anchors, seen, fence = [], set(), Counter(), None
    for number, line in enumerate(text.splitlines(), 1):
        mark = FENCE.match(line)
        if fence:
            if mark and mark[1].startswith(fence) and not mark[2].strip():
                fence = None
            continue
        if mark and not (mark[1][0] == "`" and "`" in mark[2]):
            fence = mark[1]
            continue
        heading = HEADING.match(line)
        if heading:
            name = heading_name(heading[1])
            anchors.add(f"{name}-{seen[name]}" if seen[name] else name)
            seen[name] += 1
        line = CODE.sub(lambda code: " " * len(code[0]), line)
        anchors.update(a or b for a, b in ANCHOR.findall(line))
        targets = [m[1].strip("<>") for m in INLINE.finditer(line)]
        targets += [m[1].strip("<>") for m in [REFERENCE.match(line)] if m]
        targets += [a or b for a, b in ATTRIBUTE.findall(line)]
        links += [(number, target) for target in targets]
    return links, anchors


class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.links, self.anchors = [], set()

    def handle_starttag(self, tag, attributes):
        for name, value in attributes:
            if name in ("href", "src"):
                self.links.append((self.getpos()[0], value or ""))
            elif name == "id" or (name == "name" and tag == "a"):
                self.anchors.add(value)


def read_html(text):
    page = Page()
    page.feed(text)
    return page.links, page.anchors


def check(root, files):
    """Return one line per broken link. `files` holds repository-relative paths."""
    files = set(files)
    known = files | {str(parent) for name in files for parent in Path(name).parents}
    pages = {}
    for name in files:
        reader = {".md": read_markdown, ".html": read_html}.get(Path(name).suffix)
        if reader and not (root / name).is_symlink():
            pages[name] = reader((root / name).read_text(encoding="utf-8"))
    problems = []
    for source, (links, _) in sorted(pages.items()):
        for line, link in links:
            if EXTERNAL.match(link):
                continue
            path, _, anchor = link.partition("#")
            path = unquote(path.partition("?")[0])
            base = "" if path.startswith("/") else posixpath.dirname(source)
            target = posixpath.normpath(posixpath.join(base, path.lstrip("/"))) if path else source
            if not link or target not in known:
                problems.append(f"{source}:{line}: {link} — no such file")
            elif anchor and target in pages and unquote(anchor) not in pages[target][1]:
                problems.append(f"{source}:{line}: {link} — no such heading")
    return problems


def repository_files(root):
    command = ["git", "-C", str(root), "ls-files", "-z", "--cached", "--others", "--exclude-standard"]
    names = subprocess.run(command, check=True, capture_output=True).stdout.decode().split("\0")
    return [name for name in names if name and (root / name).is_file()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    root = parser.parse_args().root
    files = repository_files(root)
    problems = check(root, files)
    for problem in problems:
        print(problem)
    if problems:
        print(f"{len(problems)} broken local links", file=sys.stderr)
        return 1
    print(f"PASS: local links in {sum(name.endswith(('.md', '.html')) for name in files)} documents")
    return 0


if __name__ == "__main__":
    sys.exit(main())
