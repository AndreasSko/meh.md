#!/bin/bash
# Scores the editor's parser against the CommonMark 0.31.2 and GFM examples.
# Downloads and builds go to .build/commonmark; pass --update to accept the
# current passes as the new baseline.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
work="${MEH_COMMONMARK_WORK:-$repo/.build/commonmark}"
mkdir -p "$work/cache"
cd "$work"
work="$PWD"

fetch() {
    if [[ ! -s "$2" ]]; then curl -fLSs "$1" -o "$2"; fi
    if ! echo "$3  $2" | shasum -a 256 -c --status; then
        echo "error: $2 does not match its pinned checksum" >&2
        exit 1
    fi
}
fetch https://spec.commonmark.org/0.31.2/spec.json spec.json \
    d431b29d97b6f73e69d547109cf5081578fac931e72afe95639ebe766c1b2a20
fetch https://github.github.com/gfm/ gfm.html \
    b153d814fdfc8624bb6da7449162c1cd707a637f7d1c1b636eb44b9cf63fa220
fetch https://codeload.github.com/commonmark/cmark/tar.gz/refs/tags/0.31.2 cmark.tar.gz \
    f9bc5ca38bcb0b727f0056100fac4d743e768872e3bacec7746de28f5700d697
fetch https://codeload.github.com/github/cmark-gfm/tar.gz/refs/tags/0.29.0.gfm.13 cmark-gfm.tar.gz \
    5abc61798ebd9de5660bc076443c07abad2b8d15dbc11094a3a79644b8ad243a

# The reference parsers only need building once.
if [[ ! -x cm-positions || ! -x gfm/src/cmark-gfm ]]; then
    for suite in cm gfm; do
        if [[ $suite == cm ]]; then source=cmark-0.31.2; archive=cmark.tar.gz
        else source=cmark-gfm-0.29.0.gfm.13; archive=cmark-gfm.tar.gz; fi
        [[ -d $source ]] || tar xf "$archive"
        cmake -S "$source" -B "$suite" -DCMARK_TESTS=OFF \
            -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_BUILD_TYPE=Release >> reference.log 2>&1
        cmake --build "$suite" -j 8 >> reference.log 2>&1
    done
    cc -std=c99 -Icmark-0.31.2/src -Icm/src "$here/positions.c" cm/src/libcmark.a -o cm-positions 2>> reference.log
fi

swiftc -O -module-cache-path "$work/cache" -emit-library -emit-module \
    -module-name NoteCore "$repo"/Sources/NoteCore/{NotebookLinks,MarkdownSetextHeadings}.swift \
    -o "$work/libNoteCore.dylib"
swiftc -O -module-cache-path "$work/cache" -I "$work" -L "$work" \
    -lNoteCore -Xlinker -rpath -Xlinker "$work" "$repo/meh.md/MarkdownSyntax.swift" \
    "$here/main.swift" -o "$work/editor"
python3 -I "$here/measure.py" "$work" "$@"
