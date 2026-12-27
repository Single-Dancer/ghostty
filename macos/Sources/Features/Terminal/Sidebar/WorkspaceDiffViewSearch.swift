import Foundation

/// Count matches by line. A repeated character in a large file should not
/// allocate an object for every occurrence.
struct WorkspaceDiffSearch: Sendable {
    struct Hit: Equatable, Sendable {
        let source: Int
        let column: WorkspaceDiffColumn
        let occurrence: Int
        let range: NSRange
    }

    private struct Line: Sendable {
        let source: Int
        let column: WorkspaceDiffColumn
        let display: Int
        let matches: Range<Int>
    }

    let query: String
    private let pattern: NSRegularExpression
    private var lines: [Line] = []
    private var checkpoints: [Data: [Int]] = [:]
    private(set) var count = 0

    init(query: String, layout: WorkspaceDiffLayout) throws {
        self.query = query
        pattern = try NSRegularExpression(pattern: query, options: [.ignoreMetacharacters, .caseInsensitive])
        for (display, row) in layout.rows.enumerated() {
            try Task.checkCancellation()
            switch row.content {
            case .code(let code):
                index(code, source: row.source, display: display, split: layout.split)
            case .fold(let range, false):
                for source in range {
                    try Task.checkCancellation()
                    index(layout.diff.rows[source], source: source, display: display, split: layout.split)
                }
            default:
                continue
            }
        }
    }

    private mutating func index(_ row: WorkspaceDiffRow, source: Int, display: Int, split: Bool) {
        if row.kind == .context && (!split || row.old?.text == row.new?.text) {
            add(row, source: source, display: display, column: .unified)
        } else {
            add(row, source: source, display: display, column: .old)
            add(row, source: source, display: display, column: .new)
        }
    }

    private mutating func add(_ row: WorkspaceDiffRow, source: Int, display: Int, column: WorkspaceDiffColumn) {
        guard let text = row.line(in: column)?.text else { return }
        let full = NSRange(location: 0, length: text.utf16.count)
        let occurrences = pattern.numberOfMatches(in: text, range: full)
        guard occurrences > 0 else { return }
        lines.append(.init(source: source, column: column, display: display, matches: count..<(count + occurrences)))
        count += occurrences

        // A viewport can start inside a non-overlapping match such as "aa".
        // Record sparse, exact UTF-16 restart points off the main thread so
        // scrolling never has to visit thousands of earlier matches again.
        let stride = 128
        guard occurrences > stride else { return }
        // Canonically equivalent Swift strings may have distinct UTF-16 ranges.
        let key = Data(text.utf8)
        guard checkpoints[key] == nil else { return }
        var offsets: [Int] = []
        var index = 0
        pattern.enumerateMatches(in: text, range: full) { match, _, _ in
            guard let match else { return }
            if index > 0 && index.isMultiple(of: stride) { offsets.append(match.range.location) }
            index += 1
        }
        checkpoints[key] = offsets
    }

    func ranges(in text: String, visible: NSRange? = nil) -> [NSRange] {
        let full = NSRange(location: 0, length: text.utf16.count)
        guard let visible, visible.length < full.length else {
            return pattern.matches(in: text, range: full).map(\.range)
        }
        let start = checkpoints[Data(text.utf8)]?.last(where: { $0 <= visible.location }) ?? 0
        var result: [NSRange] = []
        pattern.enumerateMatches(in: text, range: NSRange(location: start, length: full.length - start)) { match, _, stop in
            guard let range = match?.range else { return }
            if range.location >= NSMaxRange(visible) {
                stop.pointee = true
            } else if NSMaxRange(range) > visible.location {
                result.append(range)
            }
        }
        return result
    }

    /// Adjacent occurrences still navigate separately, but only need one
    /// background attribute. The active occurrence is painted over this span.
    func highlights(in text: String, visible: NSRange) -> [NSRange] {
        var spans: [NSRange] = []
        for range in ranges(in: text, visible: visible) {
            if let last = spans.last, NSMaxRange(last) == range.location {
                spans[spans.count - 1].length += range.length
            } else {
                spans.append(range)
            }
        }
        return spans
    }

    func hit(at index: Int, in diff: WorkspaceDiff) -> Hit? {
        guard index >= 0, index < count,
              let line = lines.last(where: { $0.matches.contains(index) }),
              let text = diff.rows[line.source].line(in: line.column)?.text else { return nil }
        let occurrence = index - line.matches.lowerBound
        return .init(source: line.source, column: line.column, occurrence: occurrence, range: ranges(in: text)[occurrence])
    }

    func index(of hit: Hit, in layout: WorkspaceDiffLayout) -> Int? {
        // Ignoring whitespace can leave distinct columns on a context row.
        // Unified mode displays the new text, whose UTF-16 offsets may differ.
        let match = lines.first { line in
            guard hit.source == line.source else { return false }
            if hit.column == line.column { return true }
            return line.column == .unified || (hit.column == .unified && line.column == .new)
        }
        if let match {
            return min(match.matches.lowerBound + hit.occurrence, match.matches.upperBound - 1)
        }
        // A query containing or spanning whitespace can disappear entirely
        // on the visible side. Stay near the reader in the new display order.
        guard let row = layout.displayIndex(source: hit.source, column: hit.column) else { return nil }
        return lines.min { abs($0.display - row) < abs($1.display - row) }?.matches.lowerBound
    }
}
