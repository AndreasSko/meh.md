# CommonMark score

Checks how closely the editor's Markdown parser follows CommonMark 0.31.2
and the GFM extensions we support. It runs every official example through
the reference parsers (cmark and cmark-gfm) and through `MarkdownSyntax`,
then compares which source ranges each one marks as emphasis, code, links,
headings, lists, quotes and tables.

```sh
scripts/commonmark/run.sh           # print the score, fail if an example regressed
scripts/commonmark/run.sh --update  # accept today's passes as the baseline
```

The first run downloads the spec and the reference parsers into
`.build/commonmark` and builds them, which needs `cmake`. Later runs only
rebuild the parser and take a few seconds.

`passing.txt` lists the examples that pass. A change that makes one of them
fail exits with an error and names the example; `results.json` in the work
directory shows what differed. When a change makes more examples pass, run
with `--update` and commit the new list with it.

Examples are "N/A" when they only test something the editor shows as source,
such as raw HTML or entities, and "Unclear" when they depend on list
grouping that the parser output doesn't expose. Some failures are on
purpose: indented code at the top level stays text, because people indent
prose in notes.
