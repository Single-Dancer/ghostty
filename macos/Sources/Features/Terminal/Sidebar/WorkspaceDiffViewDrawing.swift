import AppKit
import CoreText

extension WorkspaceDiffDocument {
    var gutter: CGFloat { style.numberWidth * (plan.split ? 1 : 2) + 30 }

    func columnWidth(_ width: CGFloat) -> CGFloat {
        plan.split ? max(0, floor((width - WorkspaceDiffView.columnGap) / 2)) : width
    }

    func origin(of column: WorkspaceDiffColumn) -> CGFloat {
        column == .new ? visibleRect.maxX - columnWidth(visibleRect.width) : visibleRect.minX
    }

    func top(of index: Int) -> CGFloat { style.inset + CGFloat(index) * style.lineHeight }

    func row(at coordinate: CGFloat) -> Int { Int(floor((coordinate - style.inset) / style.lineHeight)) }

    override func draw(_ dirtyRect: NSRect) {
        style.background.setFill()
        dirtyRect.fill()
        let first = max(0, row(at: dirtyRect.minY))
        let last = min(plan.rows.count, row(at: dirtyRect.maxY) + 1)
        guard first < last else { return }
        if plan.split { drawGap(in: dirtyRect) }
        var previous: Int?
        for index in first..<last {
            let display = plan.rows[index]
            if plan.split, case .code(let row) = display.content, let hunk = row.hunk, hunk != previous {
                drawRibbon(plan.hunks[hunk])
                previous = hunk
            }
            for column in columns {
                let rect = NSRect(x: origin(of: column), y: top(of: index),
                                  width: columnWidth(visibleRect.width), height: style.lineHeight)
                guard rect.intersects(dirtyRect) else { continue }
                switch display.content {
                case .header(let title):
                    style.modified.withAlphaComponent(0.15).setFill()
                    NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
                    label(title, at: rect.minX + 10, in: rect, color: style.modified)
                case .fold(let range, let expanded):
                    drawFold(count: range.count, expanded: expanded, in: rect)
                case .code(let row):
                    drawLine(row, at: index, in: column, rect: rect)
                }
            }
        }
    }

    private func drawGap(in dirty: NSRect) {
        let width = columnWidth(visibleRect.width)
        NSColor.separatorColor.setFill()
        for edge in [visibleRect.minX + width, visibleRect.maxX - width - 1] {
            NSRect(x: edge, y: dirty.minY, width: 1, height: dirty.height).fill()
        }
    }

    private func drawRibbon(_ change: WorkspaceDiffLayout.Hunk) {
        let left = origin(of: .old) + columnWidth(visibleRect.width)
        let right = origin(of: .new)
        let control = (right - left) * 0.45
        let middle = (top(of: change.start) + top(of: max(change.old.upperBound, change.new.upperBound))) / 2
        let startOld = change.old.isEmpty ? middle : top(of: change.old.lowerBound)
        let startNew = change.new.isEmpty ? middle : top(of: change.new.lowerBound)
        let endOld = change.old.isEmpty ? middle : top(of: change.old.upperBound)
        let endNew = change.new.isEmpty ? middle : top(of: change.new.upperBound)
        let inset: CGFloat = change.old == change.new ? 4 : 0
        let path = NSBezierPath()
        path.move(to: NSPoint(x: left, y: startOld))
        path.curve(to: NSPoint(x: right, y: startNew),
                   controlPoint1: NSPoint(x: left + control, y: startOld + inset),
                   controlPoint2: NSPoint(x: right - control, y: startNew + inset))
        path.line(to: NSPoint(x: right, y: endNew))
        path.curve(to: NSPoint(x: left, y: endOld),
                   controlPoint1: NSPoint(x: right - control, y: endNew - inset),
                   controlPoint2: NSPoint(x: left + control, y: endOld - inset))
        path.close()
        let color = style.fill(for: change.kind, split: true)
        color.withAlphaComponent(0.2).setFill()
        path.fill()
        color.withAlphaComponent(0.4).setStroke()
        path.lineWidth = 0.7
        path.stroke()
    }

    private func drawFold(count: Int, expanded: Bool, in rect: NSRect) {
        let title = expanded ? localized("⌃  Collapse \(count) lines") : localized("···  \(count) unchanged lines  ···")
        let font = NSFont.systemFont(ofSize: 12)
        let width = (title as NSString).size(withAttributes: [.font: font]).width
        let start = max(rect.minX, round(rect.midX - width / 2))
        let bar = start - rect.minX - 22
        if bar > 0 {
            NSColor.separatorColor.setFill()
            for edge in [rect.minX + 12, rect.maxX - 12 - bar] {
                NSRect(x: edge, y: floor(rect.midY), width: bar, height: 1).fill()
            }
        }
        label(title, at: start, in: rect, color: style.secondary, font: font)
    }

    private func label(_ text: String, at origin: CGFloat, in rect: NSRect, color: NSColor, font: NSFont? = nil) {
        let font = font ?? style.numberFont
        (text as NSString).draw(at: NSPoint(x: origin, y: rect.minY + 3), withAttributes: [.font: font, .foregroundColor: color])
    }

    private func drawLine(_ row: WorkspaceDiffRow, at index: Int, in column: WorkspaceDiffColumn, rect: NSRect) {
        guard let line = row.line(in: column) else { return }
        if let change = row.hunk {
            let kind = plan.split ? plan.hunks[change].kind : row.kind
            let color = plan.split && kind == .deleted ? style.text : style.color(for: kind)
            style.fill(for: kind, split: plan.split).withAlphaComponent(0.2).setFill()
            rect.fill()
            if hunk == change {
                color.setFill()
                NSRect(x: rect.minX, y: rect.minY, width: 3, height: rect.height).fill()
            }
            let minus = column == .old || row.kind == .deleted
            label(minus ? "−" : "+", at: rect.minX + gutter - 20, in: rect, color: color, font: style.font)
        }
        if commentAction != nil, let selection, selection.column == column, selection.selectedRows.contains(index) {
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
            NSRect(x: rect.minX, y: rect.minY, width: min(gutter, rect.width), height: rect.height).fill()
        }
        if commentMarkers.contains(row, in: column) {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.minX + 5, y: rect.midY - 2.5, width: 5, height: 5)).fill()
        }
        if column != .new, let old = row.old { drawNumber(old.number, in: rect, offset: 0) }
        if column != .old, let new = row.new {
            drawNumber(new.number, in: rect, offset: plan.split ? 0 : style.numberWidth)
        }
        guard rect.width > gutter else { return }
        let start = visibleRect.minX
        let fragment = WorkspaceDiffFragment(line.text, visible: start..<(start + rect.width - gutter), style: style)
        let code = style.code(fragment, line: line, kind: row.kind)
        if let search {
            let side = column == .unified ? (row.kind == .deleted ? WorkspaceDiffColumn.old : .new) : column
            for visible in fragment.visibleRanges {
                for match in search.highlights(in: line.text, visible: visible) {
                    guard let range = fragment.local(NSIntersectionRange(match, visible)) else { continue }
                    code.addAttributes([.backgroundColor: NSColor.systemYellow, .foregroundColor: NSColor.black], range: range)
                }
            }
            if let hit, hit.source == plan.rows[index].source, hit.column == .unified || hit.column == side,
               let range = fragment.local(hit.range) {
                code.addAttributes([.backgroundColor: NSColor.systemOrange, .foregroundColor: NSColor.black], range: range)
            }
        }
        if let selection, selection.column == column,
           let selected = selection.range(at: index, length: line.text.utf16.count), let range = fragment.local(selected) {
            code.addAttributes([.backgroundColor: NSColor.selectedTextBackgroundColor,
                                .foregroundColor: NSColor.selectedTextColor], range: range)
        }
        let source = plan.diff.rows[plan.rows[index].source]
        if NSMaxRange(fragment.range) == line.text.utf16.count,
           line.terminator.isEmpty || (source.kind == .modified && source.old?.terminator != source.new?.terminator) {
            let ending = line.terminator.isEmpty ? localized("No newline at end of file") : line.terminator == "\r\n" ? "CRLF" : "LF"
            code.append(NSAttributedString(string: "  ⟨\(ending)⟩", attributes: [.font: style.numberFont, .foregroundColor: style.secondary]))
        }
        NSGraphicsContext.saveGraphicsState()
        NSRect(x: rect.minX + gutter, y: rect.minY, width: rect.width - gutter, height: rect.height).clip()
        code.draw(at: NSPoint(x: rect.minX + gutter + fragment.offset - start, y: rect.minY + 2))
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawNumber(_ number: Int, in rect: NSRect, offset: CGFloat) {
        let text = String(number)
        let width = (text as NSString).size(withAttributes: [.font: style.numberFont]).width
        label(text, at: rect.minX + offset + style.numberWidth - ceil(width), in: rect, color: style.secondary)
    }

    func offset(in line: WorkspaceDiffLine, index: Int) -> CGFloat {
        let shaped = style.shaped(line.text)
        var secondary: CGFloat = 0
        let primary = CTLineGetOffsetForStringIndex(shaped, index, &secondary)
        // At a bidi boundary CoreText may return the preceding run's caret.
        // A search hit belongs to the run starting at this logical index.
        guard primary != secondary, let runs = CTLineGetGlyphRuns(shaped) as? [CTRun],
              let run = runs.first(where: { CTRunGetStringRange($0).location == index }) else { return primary }
        let bounds = run.diffBounds
        return CTRunGetStatus(run).contains(.rightToLeft) ? bounds.upperBound : bounds.lowerBound
    }
}
