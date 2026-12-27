import Foundation

enum WorkspaceDiffGranularity: CaseIterable, Sendable {
    case line, word, character

    var title: String {
        switch self {
        case .line: return localized("Line")
        case .word: return localized("Word")
        case .character: return localized("Character")
        }
    }
}

struct WorkspaceDiffLine: Equatable, Sendable {
    /// One-based source line number. The terminator is separate so it can
    /// participate in comparisons without introducing a second display row.
    let number: Int
    let text: String
    let highlights: [NSRange]
    let terminator: String

    init(number: Int, text: String, highlights: [NSRange], terminator: String = "\n") {
        self.number = number
        self.text = text
        self.highlights = highlights
        self.terminator = terminator
    }
}

struct WorkspaceDiffRow: Equatable, Sendable {
    enum Kind: Sendable {
        case context, modified, added, deleted
    }

    let kind: Kind
    let old: WorkspaceDiffLine?
    let new: WorkspaceDiffLine?
    /// Zero-based index of the contiguous run of changes, absent on context rows.
    let hunk: Int?
}

struct WorkspaceDiff: Equatable, Sendable {
    let rows: [WorkspaceDiffRow]
    let additions: Int
    let deletions: Int
    let hunkCount: Int
    var usedLineFallback = false

    static func make(
        old: String,
        new: String,
        ignoringWhitespace: Bool,
        granularity: WorkspaceDiffGranularity
    ) throws -> WorkspaceDiff {
        try WorkspaceDiffBuilder(ignoringWhitespace: ignoringWhitespace, granularity: granularity)
            .build(old: old, new: new)
    }
}

struct WorkspaceDiffBuilder {
    let ignoringWhitespace: Bool
    let granularity: WorkspaceDiffGranularity
    let matcher = WorkspaceDiffMatcher()

    func build(old: String, new: String) throws -> WorkspaceDiff {
        try matcher.check()
        let before = try document(old)
        let after = try document(new)
        let changes = try matcher.changes(old: before.keys, new: after.keys)
        var rows: [WorkspaceDiffRow] = []
        rows.reserveCapacity(max(before.lines.count, after.lines.count))
        var oldOffset = 0
        var newOffset = 0
        var additions = 0
        var deletions = 0

        func appendContext(until end: Int) throws {
            while oldOffset < end {
                if oldOffset.isMultiple(of: 256) { try matcher.check() }
                rows.append(WorkspaceDiffRow(
                    kind: .context, old: before.lines[oldOffset], new: after.lines[newOffset], hunk: nil
                ))
                oldOffset += 1
                newOffset += 1
            }
        }

        for (hunk, change) in changes.enumerated() {
            try appendContext(until: change.old.lowerBound)
            try appendChanges(
                before.lines[change.old], after.lines[change.new], hunk: hunk, to: &rows
            )
            additions += change.new.count
            deletions += change.old.count
            oldOffset = change.old.upperBound
            newOffset = change.new.upperBound
        }
        try appendContext(until: before.lines.count)
        try matcher.check()

        // A valid line diff must survive an optional inline pass exceeding
        // the edit or time budget. Never publish partially highlighted rows.
        var usedLineFallback = false
        if granularity != .line {
            do {
                rows = try highlightedRows(rows)
            } catch WorkspaceDiffError.tooComplex {
                usedLineFallback = true
            }
        }
        try Task.checkCancellation()
        return WorkspaceDiff(rows: rows, additions: additions, deletions: deletions,
                             hunkCount: changes.count, usedLineFallback: usedLineFallback)
    }

    /// Scan LF bytes rather than Characters. Swift treats CRLF as a single
    /// grapheme and String equality considers some distinct UTF-8 files equal.
    private func document(_ source: String) throws -> (lines: [WorkspaceDiffLine], keys: [Data]) {
        guard source.utf8.count <= 8 * 1_024 * 1_024 else { throw WorkspaceDiffError.tooLarge }
        var bytes = source.utf8[...]
        var lines: [WorkspaceDiffLine] = []
        var keys: [Data] = []
        while !bytes.isEmpty {
            if lines.count.isMultiple(of: 256) { try matcher.check() }
            guard lines.count < 50_000 else { throw WorkspaceDiffError.tooManyLines }
            let end = bytes.firstIndex(of: 10) ?? bytes.endIndex
            var content = bytes[..<end]
            var terminator = end == bytes.endIndex ? "" : "\n"
            if !terminator.isEmpty && content.last == 13 {
                content = content.dropLast()
                terminator = "\r\n"
            }
            guard content.count <= 16_384 else { throw WorkspaceDiffError.lineTooLong }
            let text = String(source[content.startIndex..<content.endIndex])
            lines.append(WorkspaceDiffLine(number: lines.count + 1, text: text, highlights: [], terminator: terminator))
            if ignoringWhitespace {
                let key = text.filter { !$0.isWhitespace } + (terminator.isEmpty ? "" : "\n")
                keys.append(Data(key.utf8))
            } else {
                keys.append(Data((text + terminator).utf8))
            }
            bytes = bytes[end...].dropFirst()
        }
        return (lines, keys)
    }

    private func appendChanges(
        _ old: ArraySlice<WorkspaceDiffLine>,
        _ new: ArraySlice<WorkspaceDiffLine>,
        hunk: Int,
        to rows: inout [WorkspaceDiffRow]
    ) throws {
        let oldIsLonger = old.count >= new.count
        let longer = oldIsLonger ? old : new
        let shorter = oldIsLonger ? new : old
        let partners = try aligned(shorter, in: longer)
        for (index, line) in longer.enumerated() {
            if index.isMultiple(of: 256) { try matcher.check() }
            guard let partner = partners[index] else {
                rows.append(WorkspaceDiffRow(
                    kind: oldIsLonger ? .deleted : .added,
                    old: oldIsLonger ? line : nil,
                    new: oldIsLonger ? nil : line,
                    hunk: hunk
                ))
                continue
            }
            let before = oldIsLonger ? line : partner
            let after = oldIsLonger ? partner : line
            rows.append(WorkspaceDiffRow(kind: .modified, old: before, new: after, hunk: hunk))
        }
    }
}
