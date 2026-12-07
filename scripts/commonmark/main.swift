import Foundation
import NoteCore

struct Input: Decodable {
    let markdown: String
    let timeSums: Bool?
}

func bounds(_ range: NSRange) -> [Int] {
    [range.location, NSMaxRange(range)]
}

func snapshot(_ input: Input) -> [String: Any] {
    let result = MarkdownSyntax.parse(input.markdown, timeSums: input.timeSums ?? false)
    let links = NotebookLinkParser.parse(input.markdown)
    return [
        "spans": result.spans.map { [String(describing: $0.role), bounds($0.range)] },
        "paragraphs": result.paragraphRuns.map {
            [String(describing: $0.kind), bounds($0.range), bounds($0.contentPrefixRange)]
        },
        "links": links.map {
            [$0.kind.rawValue, $0.isEmbed, bounds($0.range), bounds($0.destinationRange), $0.destination]
        },
        "tables": result.tables.map {
            [
                "range": bounds($0.range),
                "delimiter": bounds($0.delimiterRange),
                "rows": ([$0.header] + $0.rows).map {
                    ["range": bounds($0.range), "cells": $0.cells.map(bounds)]
                },
                "alignments": $0.alignments.map { String(describing: $0) }
            ] as [String: Any]
        },
        "linkContext": result.linkContextRanges.map(bounds)
    ]
}

let data = FileHandle.standardInput.readDataToEndOfFile()
let inputs = try JSONDecoder().decode([Input].self, from: data)
let output = try JSONSerialization.data(withJSONObject: inputs.map(snapshot), options: [.sortedKeys])
FileHandle.standardOutput.write(output)
