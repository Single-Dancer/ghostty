import Foundation

extension WorkspaceDiffBuilder {
    func highlightedRows(_ rows: [WorkspaceDiffRow]) throws -> [WorkspaceDiffRow] {
        var result = rows
        for (index, row) in rows.enumerated() where row.kind == .modified {
            try matcher.check()
            guard let old = row.old, let new = row.new, let hunk = row.hunk else { continue }
            result[index] = try modifiedRow(old: old, new: new, hunk: hunk)
        }
        try matcher.check()
        return result
    }

    private func modifiedRow(old: WorkspaceDiffLine, new: WorkspaceDiffLine, hunk: Int) throws -> WorkspaceDiffRow {
        let before = tokens(old.text)
        let after = tokens(new.text)
        var changes = try matcher.changes(old: before.keys, new: after.keys)
        if ignoringWhitespace && granularity == .word {
            // A space can split an otherwise unchanged identifier into two
            // tokens on a line that also contains a real edit elsewhere.
            changes.removeAll { change in
                before.keys[change.old].joined().elementsEqual(after.keys[change.new].joined())
            }
        }
        return WorkspaceDiffRow(
            kind: .modified,
            old: before.highlight(old, changes: changes.map(\.old)),
            new: after.highlight(new, changes: changes.map(\.new)),
            hunk: hunk
        )
    }

    private struct Tokens {
        var keys: [Data] = []
        var ranges: [NSRange] = []

        func highlight(_ line: WorkspaceDiffLine, changes: [Range<Int>]) -> WorkspaceDiffLine {
            var highlights: [NSRange] = []
            for change in changes {
                for range in ranges[change] {
                    // Coalesce adjacent tokens without painting over skipped spaces.
                    if let last = highlights.last, NSMaxRange(last) == range.location {
                        highlights[highlights.count - 1].length += range.length
                    } else {
                        highlights.append(range)
                    }
                }
            }
            return WorkspaceDiffLine(
                number: line.number, text: line.text, highlights: highlights, terminator: line.terminator
            )
        }
    }

    private func tokens(_ text: String) -> Tokens {
        var result = Tokens()
        var index = text.startIndex
        var location = 0
        while index < text.endIndex {
            let start = index
            let character = text[index]
            text.formIndex(after: &index)
            if granularity == .word, let group = tokenGroup(character) {
                while index < text.endIndex, tokenGroup(text[index]) == group {
                    text.formIndex(after: &index)
                }
            }
            let value = text[start..<index]
            let length = value.utf16.count
            if !ignoringWhitespace || !character.isWhitespace {
                result.keys.append(Data(value.utf8))
                result.ranges.append(NSRange(location: location, length: length))
            }
            location += length
        }
        return result
    }

    private enum TokenGroup {
        case identifier, whitespace
    }

    private func tokenGroup(_ character: Character) -> TokenGroup? {
        if character.isWhitespace { return .whitespace }
        if character == "_" || character.isNumber { return .identifier }
        guard character.isLetter else { return nil }
        // Keep ideographs separate so editing a single character in a comment
        // doesn't paint the entire sentence as one changed identifier.
        return character.unicodeScalars.first?.properties.isIdeographic == true ? nil : .identifier
    }
}
