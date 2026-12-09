#!/usr/bin/env python3
"""Compare the official examples with the editor's parser output.

Each example passes when the editor marks the same source ranges as the
reference parser: emphasis, code, links, headings, lists, quotes and tables.
`passing.txt` lists the examples that pass today; a run fails if any of them
stops passing, and `--update` rewrites it.
"""
from collections import Counter, defaultdict
from html import unescape
from html.parser import HTMLParser
import json
from pathlib import Path
import re
import string
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = Path(sys.argv[1]).resolve()
BASELINE = Path(__file__).resolve().with_name("passing.txt")
EXTENSIONS = {"tables": "table", "task-list-items": "tasklist",
              "strikethrough": "strikethrough", "autolinks": "autolink"}
MARKER = re.compile(rb"(?:[-+*]|[0-9]{1,9}[.)])(?=[ \t]|$)")
# These list examples exercise grouping, depth, or tightness that the native
# result does not expose. Preserve any independently measured mismatch.
UNOBSERVED_LIST_ASSERTIONS = {
    301: "list split when the bullet changes",
    302: "list split when the ordered delimiter changes",
    306: "list tightness across blank lines",
    308: "list split across an HTML comment",
    310: "sibling item hierarchy under variable indentation",
    311: "sibling item hierarchy under variable indentation",
    314: "list tightness across blank lines",
    315: "list tightness with an empty item",
    317: "list tightness with a consumed reference definition",
    322: "tight list and omission of a paragraph wrapper",
    323: "nested list ownership and tightness",
    326: "outer list loose while inner lists stay tight",
}
POSITION = re.compile(r"(\d+):(\d+)-(\d+):(\d+)")
INLINE = {"emph": "emphasis", "strong": "strong",
          "strikethrough": "strikethrough", "code": "code"}
PLAIN_SECTIONS = {"HTML blocks", "Raw HTML", "Entity and numeric character references",
                  "Hard line breaks", "Soft line breaks", "Textual content",
                  "Paragraphs", "Blank lines", "Link reference definitions"}


class HTMLSignature(HTMLParser):
    def __init__(self, source):
        super().__init__(convert_charrefs=True)
        self.tokens = []
        self.labels = []
        self.label = None
        self.feed(source)

    def handle_starttag(self, name, attrs):
        self.tokens.append(("+", name, tuple(sorted(attrs))))
        if name == "a":
            self.label = ""

    def handle_startendtag(self, name, attrs):
        self.handle_starttag(name, attrs)

    def handle_endtag(self, name):
        self.tokens.append(("-", name))
        if name == "a":
            self.labels.append(self.label)
            self.label = None

    def handle_data(self, data):
        if self.label is not None:
            self.label += data
        # The oracle check compares the tree, not layout whitespace.
        data = re.sub(r"\s+", " ", data).strip()
        if data:
            self.tokens.append(("text", data))

    def handle_comment(self, data):
        self.tokens.append(("comment", data))


def fixtures():
    for case in json.loads((ROOT / "spec.json").read_text()):
        yield {**case, "id": f"CM {case['example']}"}
    gfm = re.split(r"<h[1-6] ", (ROOT / "gfm.html").read_text())
    for name in EXTENSIONS:
        section = next(s for s in gfm if s.startswith(f'id="{name}-extension-"'))
        pattern = (r'id="example-(\d+)".*?class="language-markdown">(.*?)'
                   r'</code>.*?class="language-html">(.*?)</code>')
        for num, source, expected in re.findall(pattern, section, re.S):
            def decode(text):
                return unescape(re.sub(r'</?span(?: [^>]*)?>', '', text)).replace("→", "\t")
            yield {"id": f"GFM {num}", "markdown": decode(source), "html": decode(expected),
                   "section": f"GFM {name}", "extension": EXTENSIONS[name]}


def oracle(case, format):
    extension = case.get("extension")
    binary = ROOT / ("gfm/src/cmark-gfm" if extension else "cm/src/cmark")
    args = [binary, "--to", format, "--unsafe"]
    if format == "xml":
        args += ["--sourcepos"]
    if extension:
        args += ["-e", extension]
    return subprocess.check_output(args, input=case["markdown"].encode()).decode()


class Source:
    def __init__(self, text):
        self.text = text.encode()
        self.lines = re.split(rb"\r\n|\n|\r", self.text)
        self.starts = [0] + [m.end() for m in re.finditer(rb"\r\n|\n|\r", self.text)]
        self.ends = [start + len(line) for start, line in zip(self.starts, self.lines)]
        self.units = {0: 0}
        byte = unit = 0
        for char in text:
            byte += len(char.encode())
            unit += 1 + (ord(char) > 0xffff)
            self.units[byte] = unit

    def add(self, records, kind, a, b):
        if a not in self.units or b not in self.units or a > b:
            raise ValueError(f"{kind} has invalid source bounds")
        records[kind].append((self.units[a], self.units[b]))

    def pos(self, node):
        if "sourcepos" not in node.attrib:
            raise ValueError("missing source position")
        l, c, r, d = map(int, POSITION.fullmatch(node.attrib["sourcepos"]).groups())
        if not (1 <= l <= r <= len(self.lines)) or c < 1:
            raise ValueError("invalid line or column")
        return l - 1, c - 1, r - 1, d

    def offsets(self, node):
        l, c, r, d = self.pos(node)
        if c > len(self.lines[l]) or d > len(self.lines[r]):
            raise ValueError("column off source line")
        return self.starts[l] + c, self.starts[r] + d

    def row(self, offset):
        return next(i for i in reversed(range(len(self.starts)))
                    if self.units[self.starts[i]] <= offset)

def escaped_pipes(source):
    return [m.start() for m in re.finditer(rb"\\\|", source)]


def table_cells(source, a, b):
    # Recover the rendered cell boundaries from physical pipe positions.
    separators = [m.start() for m in re.finditer(rb"(?<!\\)\|", source[a:b])]
    offsets = [a + p for p in separators]
    if offsets and offsets[0] == a:
        a = offsets.pop(0) + 1
    if offsets and offsets[-1] == b - 1:
        b = offsets.pop()
    result = []
    for end in offsets + [b]:
        cell = source[a:end]
        left = len(cell) - len(cell.lstrip(b" \t"))
        right = len(cell.rstrip(b" \t"))
        result.append((a + left, a + max(left, right)))
        a = end + 1
    return result


def normalized_records(snapshot, src):
    records = defaultdict(list)
    for name, pair in snapshot["spans"]:
        a, b = pair
        # Highlights aren't CommonMark; an unclosed backtick run is literal
        # text that only the line being edited shows as code. Code markers
        # sit inside the code spans that are compared.
        if name in ("highlight", "unclosedCode", "codeMarker"):
            continue
        if name == "code" and any(k == "codeBlock" and x[0] == a
                                  for k, x, _ in snapshot["paragraphs"]):
            continue
        if name == "blockquote":
            records["quote-line"].append(src.row(a))
        elif name.startswith("heading("):
            # For ATX, the editor styles the raw closing marker and trailing
            # whitespace. Compare the entire source heading through that line.
            records[name].append((a, b))
        elif name == "link":
            records["link-paint"].append((a, b))
        elif name == "rule":
            records["rule"].append((a, b))
        else:
            records[name].append((a, b))
    for k, bounds, _ in snapshot["paragraphs"]:
        if k == "codeBlock":
            records["fenced-code-line"].append(src.row(bounds[0]))
    records["list-line"] = sorted({src.row(bounds[0])
                                  for k, bounds, _ in snapshot["paragraphs"] if k == "list"}
                                  | {src.row(a) for a, _ in records["listMarker"]})
    for kind, embed, bounds, _, _ in snapshot["links"]:
        records["image" if embed else "link"].append(tuple(bounds))
    for table in snapshot["tables"]:
        rows = []
        width = len(table["alignments"])
        for row in table["rows"]:
            cells = [tuple(cell) if cell[0] != cell[1] else None
                     for cell in row["cells"][:width]]
            rows.append((src.row(row["range"][0]), tuple(cells + [None] * (width - len(cells)))))
        records["table"].append((src.row(table["delimiter"][0]),
                                 tuple(table["alignments"]), tuple(rows)))
    return records


# HTML that can interrupt a paragraph: CommonMark's block types 1 to 6.
HTML_START = (rb"<(?:\?|!(?:--|\[CDATA\[|[A-Za-z])|(?:pre|script|style|textarea)(?:[ \t>]|$)"
              rb"|/?(?:" + b"|".join(b"""address article aside base basefont blockquote body
              caption center col colgroup dd details dialog dir div dl dt fieldset figcaption
              figure footer form frame frameset h1 h2 h3 h4 h5 h6 head header hr html iframe
              legend li link main menu menuitem nav noframes ol optgroup option p param search
              section summary table tbody td tfoot th thead title tr track ul""".split())
              + rb")(?:[ \t>]|/>|$))")


def interrupts(line):
    """Whether `line` ends the paragraph above it, as a fence, heading,
    divider, underline, quote or list item does."""
    return re.match(rb" {0,3}(?:>|#{1,6}(?:[ \t]|$)|`{3,}[^`]*$|~{3}|=+[ \t]*$|-+[ \t]*$"
                    rb"|(?:(?:\*[ \t]*){3,}|(?:-[ \t]*){3,}|(?:_[ \t]*){3,})$"
                    rb"|[-*+][ \t]+\S|1[.)][ \t]+\S|" + HTML_START + rb")",
                    line, re.IGNORECASE) is not None


def definition_end(lines, first, column, quotes):
    """Last line of the link reference definition at `lines[first][column:]`."""
    texts = [lines[first][column:]]
    for line in lines[first + 1:]:
        stripped = re.sub(rb"^(?: {0,3}>){%d}" % quotes, b"", line)
        if not stripped.strip() or interrupts(stripped):
            break
        texts.append(stripped)
    text = b"\n".join(texts)
    space = rb"[ \t]*(?:\n[ \t]*)?"
    m = re.match(rb"\[(?:\\.|[^][\\]){0,999}\]:", text)
    if not m or not re.search(rb"\S", m.group()[1:-2]) or m.group().startswith(b"[^"):
        return None
    m = re.compile(space).match(text, m.end())
    cursor = m.end()
    if text[cursor:cursor + 1] == b"<":
        m = re.compile(rb"<(?:\\.|[^<>\n\\])*>").match(text, cursor)
        if not m:
            return None
        cursor = m.end()
    else:
        depth = 0
        start = cursor
        while cursor < len(text) and text[cursor] > 32 and text[cursor] != 127:
            if text[cursor] == 92 and cursor + 1 < len(text) and text[cursor + 1] > 32:
                cursor += 2
                continue
            depth += {40: 1, 41: -1}.get(text[cursor], 0)
            if depth < 0:
                break
            cursor += 1
        if cursor == start or depth:
            return None
    ends = re.compile(rb"[ \t]*(?:\n|$)")
    title = re.compile(rb"[ \t]*(?:\n[ \t]*)?(?<=[ \t\n])"
                       rb"(?:\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*'|\((?:\\.|[^()\\])*\))"
                       rb"[ \t]*(?:\n|$)")
    m = title.match(text, cursor) or ends.match(text, cursor)
    if not m:
        return None
    return first + text[:m.end()].rstrip(b"\n").count(b"\n")


def expected_records(case, src, tree):
    expected = defaultdict(list)
    uncertain = defaultdict(list)
    literal = []
    definitions = []
    meaningful = []
    paragraph_starts = set()
    paragraph_lines = set()
    claimed_links = set()
    quote_depth = Counter()
    # Reviewed positions where cmark's inline line/column accounting drifts.
    # Keys are fixture IDs and roles, and values are physical byte bounds.
    corrected = {"CM 82": {"emphasis": (6, 15)},
                 "CM 216": {"link": (16, 21)},
                 "CM 510": {"link": (0, 25)},
                 "CM 639": {"emphasis": (0, 10)}}
    blocks = {"heading", "paragraph", "html_block", "code_block", "thematic_break", "table"}

    def add(kind, a, b):
        src.add(expected, kind, a, b)

    def link_position(node, kind, parent):
        if kind in corrected.get(case["id"], {}):
            return corrected[case["id"]][kind]
        try:
            a, b = src.offsets(node)
            if src.text[a:b].startswith(b"![" if kind == "image" else b"[") and (
                src.text[b-1:b] in (b")", b"]")
            ):
                return a, b
        except ValueError:
            pass
        label = "".join(node.itertext()).strip()
        children = list(node)
        if len(children) != 1 or children[0].tag != "text":
            raise ValueError("bracketed link or image extent cannot be recovered")
        try:
            la, lb = src.offsets(children[0])
            if (src.text[la-1:la] == b"<" and src.text[lb:lb+1] == b">"
                    and unescape(src.text[la:lb].decode()) == label):
                literal.append((la-1, lb+1))
                return la-1, lb+1
        except ValueError:
            pass
        la, lb = src.offsets(parent)
        text = label.encode()
        candidates = [(m.start(), m.end()) for m in re.finditer(
            rb"<" + re.escape(text) + rb">", src.text)]
        candidates = [p for p in candidates if la <= p[0] and p[1] <= lb
                      and p not in claimed_links]
        if len(candidates) != 1:
            raise ValueError("autolink extent cannot be recovered uniquely")
        claimed_links.add(candidates[0])
        literal.append(candidates[0])
        return candidates[0]

    def visit(node, parent=None, cell=None):
        tag = node.tag
        kind = INLINE.get(tag, tag)
        try:
            if tag in blocks - {"html_block"}:
                l, _, r, d = src.pos(node)
                actual_end = r - (d == 0 and r > l)
                if tag in {"paragraph", "heading"}:
                    paragraph_starts.add(l)
                    paragraph_lines.update(range(l + 1, r + 1))
                    for part in node.iter():
                        if part.tag in {*INLINE, "text", "raw_html", "html_inline", "link", "image"}:
                            try:
                                meaningful.append(src.pos(part)[0])
                            except ValueError:
                                pass
                else:
                    meaningful.extend(range(l, actual_end + 1))
            if tag in INLINE:
                manual = corrected.get(case["id"], {}).get(kind)
                a, b = manual if manual else src.offsets(node)
                if cell:
                    ca, cb = cell
                    # cmark-gfm removes the escape byte before parsing each cell.
                    for offset in escaped_pipes(src.text[ca:cb]):
                        p = ca + offset
                        a += p < a
                        b += p < b
                if tag == "code":
                    left = re.search(rb"`+$", src.text[:a])
                    right = re.match(rb"`+", src.text[b:])
                    if not left or not right or len(left[0]) != len(right[0]):
                        raise ValueError("code interior does not bracket matching backticks")
                    a, b = left.start(), b + len(right[0])
                    literal.append((a, b))
                    # The editor styles a span over several lines line by
                    # line, after each line's container markers.
                    while (newline := src.text.find(b"\n", a, b)) != -1:
                        end = newline - (src.text[newline-1:newline] == b"\r")
                        add(kind, a, end)
                        a = newline + 1
                        while a < b and src.text[a:a+1] in (b" ", b"\t", b">"):
                            a += 1
                else:
                    delim = b"~" if tag == "strikethrough" else src.text[a:a+1]
                    width = 2 if tag == "strong" else 1
                    if delim not in (b"~", b"*", b"_") or not (
                        src.text[a:a+width] == delim * width
                        and src.text[b-width:b] == delim * width
                    ):
                        raise ValueError("inline position misses delimiters")
                add(kind, a, b)
            elif tag in {"link", "image"} and case.get("extension") != "autolink":
                a, b = link_position(node, tag, parent)
                add(tag, a, b)
                if tag == "link":
                    add("link-paint", a, b)
            elif tag == "code_block":
                fenced = node.get("fenced") == "yes"
                if not fenced:
                    actual_end = l + (node.text or "").count("\n") - 1
                expected["fenced-code-line" if fenced else "indented-code-line"].extend(
                    range(l, actual_end + 1))
                literal.append((src.starts[l], src.ends[actual_end]))
            elif tag == "heading":
                a = src.starts[l] + src.pos(node)[1]
                level = node.get("level")
                if re.match(rb"#{1,6}(?:[ \t]|$)", src.text[a:src.ends[l]]):
                    add(f"heading(level: {level})", a, src.ends[l])
                else:
                    marker = b"=" if level == "1" else b"-"
                    possible = [i for i in range(l + 1, r + 1)
                                if re.fullmatch(rb"[ \t>]*" + re.escape(marker) + rb"+[ \t]*",
                                                 src.lines[i])]
                    if not possible:
                        raise ValueError("setext underline cannot be recovered")
                    row = possible[0]
                    if case["id"] == "CM 215":  # Definition consumed before heading.
                        a = src.starts[1]
                    add(f"heading(level: {level})", a, src.ends[row-1])
                    match = re.search(re.escape(marker) + rb"+", src.lines[row])
                    add("rule", src.starts[row] + match.start(), src.starts[row] + match.end())
            elif tag == "thematic_break":
                l, c, _, _ = src.pos(node)
                add("rule", src.starts[l] + c, src.starts[l] + len(src.lines[l].rstrip(b" \t")))
            elif tag in {"item", "tasklist", "block_quote"}:
                l, c, r, d = src.pos(node)
                if tag == "block_quote":
                    if src.lines[l][c:c+1] != b">":
                        raise ValueError("quote opener position misses marker")
                    for i in range(l, r + 1 - (d == 0 and r > l)):
                        if src.lines[i].strip():
                            expected["quote-line"].append(i)
                            quote_depth[i] += 1
                    # Explicit prefix markers are found per physical line below.
                else:
                    marker = MARKER.match(src.lines[l], c)
                    if not marker:
                        raise ValueError("item position misses list marker")
                    add("listMarker", src.starts[l] + c, src.starts[l] + marker.end())
                    for i in range(l, r + 1 - (d == 0 and r > l)):
                        if src.lines[i].strip(b" >\t"):
                            expected["list-line"].append(i)
                    if tag == "tasklist":
                        m = re.match(rb"[ \t]+\[[ xX]\]", src.lines[l][marker.end():])
                        if not m:
                            raise ValueError("task item position misses checkbox")
                        end = src.starts[l] + marker.end() + m.end()
                        state = node.attrib["completed"]
                        add(f"taskMarker(checked: {state})", end-3, end)
            elif tag == "table":
                rows = []
                aligns = []
                for i, row in enumerate(node):
                    line, c, _, _ = src.pos(row)
                    a, b = src.starts[line] + c, src.ends[line]
                    ranges = table_cells(src.text, a, b)
                    cells = []
                    for j, entry in enumerate(row):
                        if not i:
                            aligns.append(entry.get("align", "left"))
                        if j < len(ranges) and ranges[j][0] != ranges[j][1]:
                            cells.append(tuple(src.units[p] for p in ranges[j]))
                        else:
                            cells.append(None)
                    rows.append((line, tuple(cells)))
                expected["table"].append((rows[0][0] + 1, tuple(aligns), tuple(rows)))
            elif tag == "table_cell" and len(node):
                l, c, _, d = src.pos(node)
                cell = (src.starts[l]+c, src.starts[l]+d)
        except ValueError as exc:
            uncertain[kind].append(str(exc))
        if tag in {"html_block", "html_inline", "raw_html"}:
            try:
                if tag == "html_block":
                    row = int(node.attrib["sourcepos"].split(":")[0]) - 1
                    count = max(1, (node.text or "").count("\n"))
                    a, b = src.starts[row], src.ends[row + count - 1]
                else:
                    a, b = src.offsets(node)
            except (ValueError, IndexError):
                uncertain["raw HTML"].append("cannot mask raw HTML source extent")
            else:
                literal.append((a, b))
                src.add(raw, "mask", a, b)
        for child in node:
            visit(child, node, cell)

    raw = defaultdict(list)
    visit(tree)
    for key in ("quote-line", "list-line"):
        expected[key] = sorted(set(expected[key]))
    for row in expected["quote-line"]:
        # Structural quote prefixes can alternate with list markers.
        line = src.lines[row]
        prefix = re.match(rb"(?:[ \t]*(?:>|(?:[-+*]|[0-9]{1,9}[.)])(?=[ \t])))*", line)
        for mark in list(re.finditer(rb">", prefix[0]))[:quote_depth[row]]:
            a = src.starts[row] + mark.start()
            add("blockquoteMarker", a, a + 1)

    if case.get("extension") == "autolink":
        cursor = 0
        for label in HTMLSignature(case["html"]).labels:
            needle = label.encode()
            a = src.text.find(needle, cursor)
            if a < 0:
                uncertain["link"].append("official link text cannot be located")
                continue
            b = a + len(needle)
            if src.text[a-1:a] == b"<" and src.text[b:b+1] == b">":
                a, b = a-1, b+1
            cursor = b
            add("link", a, b)
            add("link-paint", a, b)
            literal.append((a, b))
    # cmark keeps definition lines inside the paragraph that follows them, and
    # its inline positions drift there, so definitions are found from the text.
    i = 0
    while i < len(src.lines):
        prefix = re.match(rb"(?: {0,3}>)* {0,3}(?=\[)", src.lines[i])
        if not prefix or not (i in paragraph_starts
                              or (i not in meaningful and i not in paragraph_lines)):
            i += 1
            continue
        while prefix:
            quotes = prefix.group().count(b">")
            last = definition_end(src.lines, i, len(prefix.group()), quotes)
            if last is None:
                break
            # From the `[`, so quote markers before it still count.
            definitions.append((src.starts[i] + prefix.end(), src.ends[last]))
            i = last + 1
            prefix = i < len(src.lines) and re.match(rb"(?: {0,3}>)* {0,3}(?=\[)", src.lines[i])
        i += 1
    for a, b in definitions:
        src.add(raw, "mask", a, b)
    literal += definitions
    if case.get("extension") == "table":
        for _, _, rows in expected["table"]:
            for row, _ in rows:
                for offset in escaped_pipes(src.lines[row]):
                    a = src.starts[row] + offset
                    add("escape", a, a + 1)
                    literal.append((a, a + 2))
    for m in re.finditer(rb"\\([" + re.escape(string.punctuation.encode()) + rb"])", src.text):
        a = m.start()
        if not any(x <= a < y for x, y in literal):
            add("escape", a, a+1)
    return expected, uncertain, raw["mask"]


def measure(case, snapshot):
    src = Source(case["markdown"])
    if case.get("extension"):
        xml = oracle(case, "xml")
        block_types = ""
    else:
        raw = subprocess.check_output([ROOT / "cm-positions"],
                                      input=case["markdown"].encode()).decode()
        block_types, xml = raw.split("\n", 1)
    tree = ET.fromstring(xml.replace(' xmlns="http://commonmark.org/xml/1.0"', ''))
    for node, kind in zip(tree.iter("code_block"), block_types, strict=True):
        node.set("fenced", "yes" if kind == "F" else "no")
    official = HTMLSignature(case["html"])
    agrees = official.tokens == HTMLSignature(oracle(case, "html")).tokens
    expected, uncertain, masks = expected_records(case, src, tree)
    actual = normalized_records(snapshot, src)
    if not agrees and case.get("extension") != "autolink":
        uncertain["oracle"].append("HTML signature differs from fixture")
    # Inline positions inside tab-expanded or lazy-container prefixes occasionally
    # differ from physical columns. A bad oracle range is never a measured failure.
    ambiguous = set(uncertain)
    if ambiguous & {"link", "image"}:
        ambiguous.update({"link-paint", "escape"})
    if "code" in ambiguous or "raw HTML" in ambiguous:
        ambiguous.add("escape")
    if ambiguous & {"item", "tasklist"}:
        ambiguous.update({"listMarker", "list-line", "taskMarker(checked: true)",
                          "taskMarker(checked: false)"})
    if "block_quote" in ambiguous:
        ambiguous.update({"quote-line", "blockquoteMarker"})
    if "heading" in ambiguous or "thematic_break" in ambiguous:
        ambiguous.update({"rule", *(f"heading(level: {i})" for i in range(1, 7))})
    differences = {}
    measured_expected = {}
    measured_actual = {}
    for kind in sorted(set(expected) | set(actual)):
        if kind in ambiguous or "oracle" in ambiguous:
            continue
        def visible(entries):
            result = []
            for p in entries:
                if isinstance(p, int):
                    a, b = src.units[src.starts[p]], src.units[src.ends[p]]
                elif kind == "table":
                    a, b = src.units[src.starts[p[2][0][0]]], src.units[src.ends[p[2][-1][0]]]
                else:
                    a, b = p
                if not any(x <= a and b <= y for x, y in masks):
                    result.append(p)
            return Counter(result)
        want, got = visible(expected[kind]), visible(actual[kind])
        if want or got:
            measured_expected[kind] = list(want.elements())
            measured_actual[kind] = list(got.elements())
        if want != got:
            differences[kind] = {"missing": list((want-got).elements()),
                                 "extra": list((got-want).elements())}
    ignored = UNOBSERVED_LIST_ASSERTIONS.get(case.get("example"))
    if ignored and not differences:
        uncertain["list-grouping"].append(ignored)
    if differences:
        status = "Fail"
    elif uncertain:
        status = "Unclear"
    elif (case["section"] in PLAIN_SECTIONS or case["id"] == "CM 16") and not any(expected.values()):
        status = "N/A"
    elif masks and not any(expected.values()):
        status = "N/A"
    else:
        status = "Pass"
    return {**case, "status": status, "differences": differences,
            "expected": measured_expected, "actual": measured_actual,
            "uncertain": uncertain, "oracleHtmlAgrees": agrees}


def main():
    cases = list(fixtures())
    assert len(cases) == 679, len(cases)
    snapshots = json.loads(subprocess.check_output([ROOT / "editor"],
                                                   input=json.dumps(cases).encode()))
    rows = [measure(c, s) for c, s in zip(cases, snapshots, strict=True)]
    (ROOT / "results.json").write_text(json.dumps(rows, indent=2, ensure_ascii=False))
    counts = defaultdict(Counter)
    for row in rows:
        counts[row["section"]][row["status"]] += 1
    print("| Section | Pass | Fail | N/A | Unclear | Total |")
    print("| --- | --- | --- | --- | --- | --- |")
    for name, count in [("Total", sum(counts.values(), Counter())), *counts.items()]:
        print("|", name, "|", " | ".join(str(count[c]) for c in ("Pass", "Fail", "N/A", "Unclear")),
              "|", count.total(), "|")
    passing = [row["id"] for row in rows if row["status"] == "Pass"]
    if "--update" in sys.argv:
        BASELINE.write_text("\n".join(passing) + "\n")
        print(f"Updated {BASELINE.name} with {len(passing)} passing examples.")
        return
    baseline = BASELINE.read_text().split("\n") if BASELINE.exists() else []
    baseline = [line for line in baseline if line]
    status = {row["id"]: row["status"] for row in rows}
    lost = [case for case in baseline if status.get(case) != "Pass"]
    gained = sorted(set(passing) - set(baseline), key=passing.index)
    if gained:
        print(f"Newly passing ({len(gained)}): {', '.join(gained)}. Run with --update to keep them.")
    if lost:
        print(f"error: no longer passing ({len(lost)}): {', '.join(lost)}", file=sys.stderr)
        print(f"Details are in {ROOT / 'results.json'}.", file=sys.stderr)
        sys.exit(1)

if __name__ == "__main__":
    main()
