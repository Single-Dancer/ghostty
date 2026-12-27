import Foundation

/// Preserve the numbers users saw on each side, including replacements that
/// unified mode displays as a run of deletions followed by a run of additions.
struct WorkspaceDiffExcerpt: Sendable {
    struct Line: Sendable {
        let old: Bool
        let number: Int
        let text: String

        var label: String { "\(old ? "−" : "+")\(number)" }
    }

    let lines: [Line]

    var location: String {
        [true, false].compactMap { old -> String? in
            guard let first = lines.first(where: { $0.old == old }),
                  let last = lines.last(where: { $0.old == old }) else { return nil }
            return first.number == last.number ? first.label : "\(first.label)–\(last.number)"
        }.joined(separator: "  ")
    }

    var context: String { lines.map { "\($0.label)  \($0.text)" }.joined(separator: "\n") }
}

extension WorkspaceDiffSelection {
    static func wholeLines(_ column: WorkspaceDiffColumn, from start: Int, to end: Int) -> Self {
        Self(column: column, anchor: .init(row: min(start, end), offset: 0), cursor: .init(row: max(start, end) + 1, offset: 0))
    }

    var selectedRows: ClosedRange<Int> {
        let lower = min(anchor, cursor)
        let upper = max(anchor, cursor)
        // Clicking the gutter selects up to, but not including, the next line.
        let end = upper.offset == 0 && upper.row > lower.row ? upper.row - 1 : upper.row
        return lower.row...end
    }

    func reviewExcerpt(in layout: WorkspaceDiffLayout) throws -> WorkspaceDiffExcerpt {
        var lines = [WorkspaceDiffExcerpt.Line]()
        var bytes = 0
        for index in selectedRows where layout.rows.indices.contains(index) {
            let row = layout.rows[index]
            if case .fold(_, false) = row.content {
                throw WorkspaceGitError.gitMessage("Expand folded lines before commenting across them.")
            }
            guard case .code(let code) = row.content, let line = code.line(in: column) else { continue }
            bytes += line.text.utf8.count
            guard lines.count < 100, bytes <= 24 * 1_024 else {
                throw WorkspaceGitError.gitMessage("Select at most 100 lines and 24 KiB of code for one comment.")
            }
            let old = column == .old || (column == .unified && code.new == nil)
            lines.append(.init(old: old, number: line.number, text: line.text))
        }
        guard !lines.isEmpty else { throw WorkspaceGitError.gitMessage("Select a line of code to comment on.") }
        return WorkspaceDiffExcerpt(lines: lines)
    }
}

struct WorkspaceDiffCommentMarkers: Equatable {
    var old = Set<Int>()
    var new = Set<Int>()

    func contains(_ row: WorkspaceDiffRow, in column: WorkspaceDiffColumn) -> Bool {
        if column != .new, let line = row.old, old.contains(line.number) { return true }
        if column != .old, let line = row.new, new.contains(line.number) { return true }
        return false
    }
}
