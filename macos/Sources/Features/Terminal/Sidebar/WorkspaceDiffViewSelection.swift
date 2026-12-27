import AppKit
import CoreText

struct WorkspaceDiffSelection {
    struct Position: Comparable {
        let row: Int
        let offset: Int

        static func < (lhs: Position, rhs: Position) -> Bool {
            (lhs.row, lhs.offset) < (rhs.row, rhs.offset)
        }
    }

    let column: WorkspaceDiffColumn
    let anchor: Position
    var cursor: Position

    private var lower: Position { min(anchor, cursor) }
    private var upper: Position { max(anchor, cursor) }

    func range(at row: Int, length: Int) -> NSRange? {
        guard (lower.row...upper.row).contains(row) else { return nil }
        let start = row == lower.row ? min(lower.offset, length) : 0
        let end = row == upper.row ? min(upper.offset, length) : length
        return NSRange(location: start, length: end - start)
    }

    func text(in layout: WorkspaceDiffLayout) -> String {
        var result = ""
        var needsSeparator = false
        func append(_ text: String, terminator: String) {
            // The last old line in a unified replacement may have no EOF
            // newline. Insert one only when another row actually follows.
            if needsSeparator { result += "\n" }
            result += text
            result += terminator
            needsSeparator = terminator.isEmpty
        }
        for row in max(0, lower.row)..<min(upper.row + 1, layout.rows.count) {
            let display = layout.rows[row]
            if case .fold(let sources, false) = display.content, row < upper.row {
                for source in sources {
                    guard let line = layout.diff.rows[source].line(in: column) else { continue }
                    append(line.text, terminator: line.terminator)
                }
                continue
            }
            guard let line = display.line(in: column),
                  let range = range(at: row, length: line.text.utf16.count) else { continue }
            guard row < upper.row || range.length > 0 else { continue }
            append((line.text as NSString).substring(with: range), terminator: row < upper.row ? line.terminator : "")
        }
        return result
    }
}

extension WorkspaceDiffDocument {
    override func resetCursorRects() {
        super.resetCursorRects()
        for index in visibleRows {
            let rect = NSRect(x: visibleRect.minX, y: top(of: index), width: visibleRect.width, height: style.lineHeight)
            switch plan.rows[index].content {
            case .fold: addCursorRect(rect, cursor: .pointingHand)
            case .code: addCursorRect(rect, cursor: .iBeam)
            case .header: break
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let index = row(at: point.y)
        selectHunk(at: index)
        let previousOrigin = lineSelectionOrigin
        lineSelectionOrigin = nil
        guard plan.rows.indices.contains(index) else { return }
        if case .fold(let range, _) = plan.rows[index].content {
            toggle(range)
            return
        }
        activeColumn = plan.split ? (point.x < visibleRect.midX ? .old : .new) : .unified
        let position = position(at: point)
        var anchor = position
        var cursor = position
        if let line = plan.rows[index].line(in: activeColumn) {
            if event.clickCount >= 3 || point.x < origin(of: activeColumn) + gutter {
                if commentAction != nil {
                    let extending = event.modifierFlags.contains(.shift) && selection?.column == activeColumn
                    let start = extending ? previousOrigin ?? selection?.anchor.row ?? index : index
                    lineSelectionOrigin = start
                    selection = .wholeLines(activeColumn, from: start, to: index)
                    needsDisplay = true
                    return
                }
                anchor = .init(row: index, offset: 0)
                cursor = .init(row: index + 1, offset: 0)
            } else if event.clickCount == 2, !line.text.isEmpty {
                let word = NSAttributedString(string: line.text).doubleClick(at: min(position.offset, line.text.utf16.count - 1))
                anchor = .init(row: index, offset: word.location)
                cursor = .init(row: index, offset: NSMaxRange(word))
            } else if event.modifierFlags.contains(.shift), let selection, selection.column == activeColumn {
                anchor = selection.anchor
            }
        }
        selection = .init(column: activeColumn, anchor: anchor, cursor: cursor)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard selection != nil else { return }
        autoscroll(with: event)
        let point = convert(event.locationInWindow, from: nil)
        if let start = lineSelectionOrigin {
            let end = max(0, min(row(at: point.y), plan.rows.count - 1))
            selection = .wholeLines(activeColumn, from: start, to: end)
        } else {
            selection?.cursor = position(at: point)
        }
        needsDisplay = true
    }

    private func position(at point: NSPoint) -> WorkspaceDiffSelection.Position {
        let index = max(0, min(row(at: point.y), plan.rows.count))
        guard index < plan.rows.count, let line = plan.rows[index].line(in: activeColumn) else {
            return .init(row: index, offset: 0)
        }
        let shaped = style.shaped(line.text)
        let horizontal = point.x - origin(of: activeColumn) - gutter + visibleRect.minX
        let offset = CTLineGetStringIndexForPosition(shaped, NSPoint(x: horizontal, y: 0))
        return .init(row: index, offset: offset == kCFNotFound ? 0 : offset)
    }

    @IBAction func copy(_ sender: Any?) {
        guard let text = selection?.text(in: plan), !text.isEmpty else { return }
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        clipboard.setString(text, forType: .string)
    }

    override func selectAll(_ sender: Any?) {
        selection = .init(column: activeColumn, anchor: .init(row: 0, offset: 0),
                          cursor: .init(row: plan.rows.count, offset: 0))
        needsDisplay = true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        let menu = NSMenu()
        let point = convert(event.locationInWindow, from: nil)
        let index = row(at: point.y)
        let column = plan.split ? (point.x < visibleRect.midX ? WorkspaceDiffColumn.old : .new) : .unified
        if commentAction != nil, plan.rows.indices.contains(index), plan.rows[index].line(in: column) != nil {
            let item = menu.addItem(withTitle: localized("Add Comment…"), action: #selector(addComment(_:)), keyEquivalent: "")
            item.target = self
            if let selection, selection.column == column, selection.selectedRows.contains(index) {
                item.representedObject = selection
            } else {
                let clicked = WorkspaceDiffSelection.Position(row: index, offset: 0)
                item.representedObject = WorkspaceDiffSelection(column: column, anchor: clicked, cursor: clicked)
            }
            menu.addItem(.separator())
        }
        if let hunkAction, plan.rows.indices.contains(index),
           case .code(let change) = plan.rows[index].content, let hunk = change.hunk {
            let item = menu.addItem(withTitle: hunkAction.title, action: #selector(changeHunk(_:)), keyEquivalent: "")
            item.target = self
            item.tag = hunk
            menu.addItem(.separator())
        }
        if let selection, selection.anchor != selection.cursor {
            menu.addItem(withTitle: localized("Copy"), action: #selector(copy(_:)), keyEquivalent: "c")
        }
        menu.addItem(withTitle: localized("Select All"), action: #selector(selectAll(_:)), keyEquivalent: "a")
        return menu
    }

    @objc private func changeHunk(_ item: NSMenuItem) {
        hunkAction?.perform(item.tag)
    }

    @objc private func addComment(_ item: NSMenuItem) {
        guard let selection = item.representedObject as? WorkspaceDiffSelection else { return }
        commentAction?(selection, plan)
    }

    override func accessibilitySelectedText() -> String? {
        selection?.text(in: plan)
    }

    private var visibleRows: Range<Int> {
        let start = max(0, row(at: visibleRect.minY))
        let end = min(plan.rows.count, row(at: visibleRect.maxY) + 1)
        return start..<max(start, end)
    }

    override func accessibilityValue() -> Any? {
        visibleRows.map { index in
            switch plan.rows[index].content {
            case .header(let title): return title
            case .fold(let range, let expanded):
                let state = expanded ? localized("Expanded") : localized("Collapsed")
                return localized("\(state) \(range.count) unchanged lines")
            case .code(let row):
                let old = row.old.map { localized("Deleted line \($0.number), \($0.text)") }
                let new = row.new.map { localized("Added line \($0.number), \($0.text)") }
                if row.kind == .context { return row.line(in: activeColumn)?.text ?? "" }
                return [old, new].compactMap { $0 }.joined(separator: "\n")
            }
        }.joined(separator: "\n")
    }

    override func keyDown(with event: NSEvent) {
        var position = visibleRect.origin
        switch event.specialKey {
        case .tab, .backTab:
            if event.modifierFlags.contains(.shift) {
                window?.selectPreviousKeyView(self)
            } else {
                window?.selectNextKeyView(self)
            }
            return
        case .home: position.y = 0
        case .end: position.y = bounds.height
        case .pageUp: position.y -= visibleRect.height
        case .pageDown: position.y += visibleRect.height
        case .leftArrow: position.x -= 40
        case .rightArrow: position.x += 40
        case .downArrow: position.y += style.lineHeight
        case .upArrow: position.y -= style.lineHeight
        default:
            super.keyDown(with: event)
            return
        }
        scroll(position)
    }
}
