#!/usr/bin/env python3
"""Turns Markdown into release notes. See docs/releasing.md.

    release_notes.py paragraph < pr-body.md     the PR's first paragraph
    release_notes.py plain < release-body.md    text for the App Store
    release_notes.py testflight [limit] < notes.md
                                                plain text that TestFlight's
                                                What to Test accepts
"""
import re
import sys

COMMENT = re.compile(r"<!--.*?-->", re.S)

# What to Test refuses these with "Text for whatsNew contains invalid
# characters": emoji, pictographic symbols, variation selectors and
# private-use characters. The ranges are the ones the asc CLI probed against
# App Store Connect (internal/cli/shared/test_notes.go). A zero-width joiner
# inside an emoji sequence goes with it.
TESTFLIGHT_REFUSED = re.compile(
    " ?(?:["
    "\u20d0-\u20ff\u2400-\u245f\u2500-\u259f\u2600-\u27ef\u2800-\u28ff"
    "\u2980-\u2bff\ue000-\uf8ff\ufe00-\ufe0f\ufffd\U00010000-\U0010ffff"
    "]\u200d?)+"
)
TESTFLIGHT_LIMIT = 4000
MORE = "…and more."


def paragraph(body):
    """The first prose paragraph, on one line. Headings and images don't count."""
    for block in re.split(r"\n\s*\n", COMMENT.sub("", body)):
        lines = [line.strip() for line in block.strip().splitlines()]
        while lines and lines[0].startswith("#"):
            lines.pop(0)
        if lines and not lines[0].startswith(("![", "<")):
            return " ".join(lines)
    return ""


def plain(markdown):
    """Plain text, since neither TestFlight nor the App Store renders Markdown."""
    text = COMMENT.sub("", markdown).replace("\r\n", "\n")
    lines = []
    for line in text.split("\n"):
        line = re.sub(r"\s*\(#\d+\)", "", line)
        line = re.sub(r"!?\[([^\]]*)\]\([^)]*\)", r"\1", line)
        line = re.sub(r"(\*\*|__)(.+?)\1", r"\2", line)
        line = re.sub(r"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])", r"\1", line)
        line = re.sub(r"`([^`]*)`", r"\1", line)
        line = re.sub(r"^#+\s*", "", line)
        line = re.sub(r"^(\s*)[-*+]\s+", r"\1• ", line)
        lines.append(line.rstrip())
    return re.sub(r"\n{3,}", "\n\n", "\n".join(lines)).strip()


def testflight(markdown, limit=TESTFLIGHT_LIMIT):
    """Plain text without the characters What to Test refuses, cut at a line
    to fit its 4,000 characters, or a lower limit that leaves room for more
    text, so a long draft can't stop a beta."""
    text = TESTFLIGHT_REFUSED.sub("", plain(markdown))
    text = "\n".join(line.rstrip() for line in text.split("\n")).strip()
    if len(text) <= limit:
        return text
    budget = limit - len(MORE) - 1
    kept = ""
    for line in text.split("\n"):
        if len(kept) + len(line) + 1 > budget:
            break
        kept += line + "\n"
    kept = kept.strip() or text[:budget].rstrip()
    return f"{kept}\n{MORE}"


if __name__ == "__main__":
    modes = {"paragraph": paragraph, "plain": plain, "testflight": testflight}
    if not 2 <= len(sys.argv) <= 3 or sys.argv[1] not in modes:
        sys.exit(__doc__)
    if len(sys.argv) == 3 and sys.argv[1] != "testflight":
        sys.exit(__doc__)
    limits = [int(sys.argv[2])] if len(sys.argv) == 3 else []
    print(modes[sys.argv[1]](sys.stdin.read(), *limits))
