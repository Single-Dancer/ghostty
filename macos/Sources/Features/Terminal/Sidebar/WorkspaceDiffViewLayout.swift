import Foundation

enum WorkspaceDiffColumn: Sendable {
    case old, new, unified
}

extension WorkspaceDiffRow {
    func line(in column: WorkspaceDiffColumn) -> WorkspaceDiffLine? {
        switch column {
        case .old: old
        case .new: new
        case .unified: new ?? old
        }
    }
}

/// A display row retains its source index across folding and mode switches.
/// Both panes use these same rows, including gaps where only one side has text.
struct WorkspaceDiffLayout: Sendable {
    struct Row: Sendable {
        enum Content: Sendable {
            case code(WorkspaceDiffRow)
            case fold(Range<Int>, expanded: Bool)
            case header(String)
        }

        let source: Int
        let content: Content

        func line(in column: WorkspaceDiffColumn) -> WorkspaceDiffLine? {
            guard case .code(let row) = content else { return nil }
            return row.line(in: column)
        }
    }

    struct Hunk: Sendable {
        let start: Int
        let old: Range<Int>
        let new: Range<Int>

        var kind: WorkspaceDiffRow.Kind {
            if old.isEmpty { return .added }
            if new.isEmpty { return .deleted }
            return .modified
        }
    }

    let diff: WorkspaceDiff
    let split: Bool
    private(set) var rows: [Row] = []
    private(set) var hunks: [Hunk] = []

    init(diff: WorkspaceDiff, split: Bool, expanded: Set<Int> = []) {
        self.diff = diff
        self.split = split
        var start = 0
        for fold in Self.foldRanges(in: diff.rows) {
            append(start..<fold.lowerBound)
            let open = expanded.contains(fold.lowerBound)
            rows.append(.init(source: fold.lowerBound, content: .fold(fold, expanded: open)))
            start = open ? fold.lowerBound : fold.upperBound
        }
        append(start..<diff.rows.count)
    }

    /// Keep three lines next to each change. A one-line gap saves no space.
    private static func foldRanges(in rows: [WorkspaceDiffRow]) -> [Range<Int>] {
        var folds: [Range<Int>] = []
        var start = 0
        for index in 0...rows.count where index == rows.count || rows[index].hunk != nil {
            let lower = start == 0 ? 0 : start + 3
            let upper = index == rows.count ? index : index - 3
            if upper > lower + 1 { folds.append(lower..<upper) }
            start = index + 1
        }
        return folds
    }

    private mutating func append(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        if !split {
            let old = headerRange(in: range, column: .old)
            let new = headerRange(in: range, column: .new)
            rows.append(.init(source: range.lowerBound, content: .header("@@ -\(old) +\(new) @@")))
        }
        var index = range.lowerBound
        while index < range.upperBound {
            let row = diff.rows[index]
            guard let hunk = row.hunk else {
                rows.append(.init(source: index, content: .code(row)))
                index += 1
                continue
            }
            let start = index
            while index < range.upperBound, diff.rows[index].hunk == hunk {
                index += 1
            }
            if split {
                let old = span(start..<index, in: .old)
                let new = span(start..<index, in: .new)
                hunks.append(.init(start: rows.count, old: old, new: new))
                for source in start..<index {
                    rows.append(.init(source: source, content: .code(diff.rows[source])))
                }
            } else {
                // A unified replacement lists the whole old run before the new run.
                let first = rows.count
                appendRun(start..<index, column: .old)
                let middle = rows.count
                appendRun(start..<index, column: .new)
                hunks.append(.init(start: first, old: first..<middle, new: middle..<rows.count))
            }
        }
    }

    /// The shorter side may be padded at either end after matching similar lines.
    private func span(_ range: Range<Int>, in column: WorkspaceDiffColumn) -> Range<Int> {
        let present = { (source: Int) in diff.rows[source].line(in: column) != nil }
        guard let first = range.first(where: present), let last = range.last(where: present) else {
            return rows.count..<rows.count
        }
        let offset = rows.count - range.lowerBound
        return (first + offset)..<(last + offset + 1)
    }

    private mutating func appendRun(_ range: Range<Int>, column: WorkspaceDiffColumn) {
        for source in range {
            let row = diff.rows[source]
            guard row.line(in: column) != nil else { continue }
            let code = WorkspaceDiffRow(
                kind: column == .old ? .deleted : .added,
                old: column == .old ? row.old : nil,
                new: column == .new ? row.new : nil,
                hunk: row.hunk
            )
            rows.append(.init(source: source, content: .code(code)))
        }
    }

    private func headerRange(in range: Range<Int>, column: WorkspaceDiffColumn) -> String {
        var start: Int?
        var count = 0
        for source in range {
            guard let line = diff.rows[source].line(in: column) else { continue }
            if start == nil { start = line.number }
            count += 1
        }
        return "\(start ?? 0),\(count)"
    }

    func displayIndex(source: Int, column: WorkspaceDiffColumn) -> Int? {
        rows.firstIndex { row in
            row.source == source && row.line(in: column) != nil
        }
    }

    func fold(containing source: Int) -> Int? {
        for row in rows {
            if case .fold(let range, false) = row.content, range.contains(source) { return range.lowerBound }
        }
        return nil
    }
}
