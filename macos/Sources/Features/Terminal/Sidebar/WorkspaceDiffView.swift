import Combine
import SwiftUI

@MainActor
final class WorkspaceDiffNavigation: ObservableObject {
    @Published private(set) var matchCount = 0
    private weak var document: WorkspaceDiffDocument? {
        willSet {
            // SwiftUI can replace a selected document in either order during a view update.
            if document?.hunk != nil || document?.selection != nil {
                Task { [weak self] in self?.objectWillChange.send() }
            }
        }
    }
    private var query = ""

    var selectedHunk: Int? { document?.hunk }
    var hasSelection: Bool { document?.selection != nil }

    func addComment() {
        guard let document, let selection = document.selection else { return }
        document.commentAction?(selection, document.plan)
    }

    func jump(_ direction: Int) {
        document?.jump(direction)
    }

    func focus() {
        guard let document else { return }
        document.window?.makeFirstResponder(document)
    }

    func find(_ query: String, direction: Int) {
        if self.query != query { matchCount = 0 }
        self.query = query
        document?.find(query, direction: direction)
    }

    func attach(_ document: WorkspaceDiffDocument) {
        self.document = document
        document.selectionChanged = { [weak self, weak document] in
            guard let self, let document, self.document === document else { return }
            self.objectWillChange.send()
        }
        document.reportMatches = { [weak self, weak document] count in
            guard let self, let document, self.document === document else { return }
            self.matchCount = count
        }
        if !query.isEmpty { document.find(query, direction: 0) }
    }

    func detach(_ previous: WorkspaceDiffDocument) {
        guard previous === document else { return }
        document = nil
        Task { [weak self] in
            guard let self, self.document == nil else { return }
            self.matchCount = 0
        }
    }
}

struct WorkspaceDiffView: NSViewRepresentable {
    static let columnGap: CGFloat = 52

    let diff: WorkspaceDiff
    let split: Bool
    let filename: String
    let navigation: WorkspaceDiffNavigation
    struct HunkAction {
        let title: String
        let perform: (Int) -> Void
    }

    var wantsFocus: () -> Bool = { false }
    var hunkAction: HunkAction?
    var commentAction: ((WorkspaceDiffSelection, WorkspaceDiffLayout) -> Void)?
    var commentMarkers = WorkspaceDiffCommentMarkers()
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> WorkspaceDiffNavigation { navigation }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = WorkspaceDiffScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        let document = WorkspaceDiffDocument(diff: diff, split: split, filename: filename, dark: colorScheme == .dark)
        document.wantsFocus = wantsFocus
        scroll.documentView = document
        scroll.addSubview(scroll.markers)
        scroll.verticalLineScroll = document.style.lineHeight
        navigation.attach(document)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let document = scroll.documentView as? WorkspaceDiffDocument else { return }
        document.hunkAction = hunkAction
        document.commentAction = commentAction
        if document.commentMarkers != commentMarkers {
            document.commentMarkers = commentMarkers
            document.needsDisplay = true
        }
        document.update(split: split, dark: colorScheme == .dark)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: WorkspaceDiffNavigation) {
        guard let document = scroll.documentView as? WorkspaceDiffDocument else { return }
        coordinator.detach(document)
    }
}

private final class WorkspaceDiffScrollView: NSScrollView {
    private var previousOrigin: CGFloat = 0
    let markers = WorkspaceDiffMarkers()

    override func tile() {
        super.tile()
        (documentView as? WorkspaceDiffDocument)?.resize(to: contentSize)
        markers.frame = NSRect(x: contentView.frame.maxX - 4, y: contentView.frame.minY,
                               width: 4, height: contentView.frame.height)
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        guard let document = documentView as? WorkspaceDiffDocument else { return }
        let origin = clipView.bounds.minX
        // Horizontal scrolling moves only code, keeping gutters and ribbons pinned.
        if previousOrigin != origin {
            previousOrigin = origin
            document.setNeedsDisplay(document.visibleRect)
        }
    }
}

/// The overview is a sibling of the clip view, so scrolling doesn't redraw
/// every hunk. It passes mouse events through to the native scrollbar.
private final class WorkspaceDiffMarkers: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let scroll = superview as? NSScrollView,
              let document = scroll.documentView as? WorkspaceDiffDocument,
              document.frame.height > bounds.height else { return }
        let scale = bounds.height / document.frame.height
        func mark(_ range: Range<Int>, kind: WorkspaceDiffRow.Kind) {
            guard !range.isEmpty else { return }
            document.style.fill(for: kind, split: document.plan.split).withAlphaComponent(0.85).setFill()
            let top = floor(document.top(of: range.lowerBound) * scale)
            let end = document.top(of: range.upperBound) * scale
            NSRect(x: 0, y: min(top, bounds.height - 3), width: bounds.width, height: max(3, end - top)).fill()
        }
        for change in document.plan.hunks {
            if document.plan.split {
                mark(change.start..<max(change.old.upperBound, change.new.upperBound), kind: change.kind)
            } else {
                mark(change.old, kind: .deleted)
                mark(change.new, kind: .added)
            }
        }
    }
}

/// One scroll document gives both columns exactly the same scroll offset.
/// Only visible lines are shaped, including after a jump into a large file.
final class WorkspaceDiffDocument: NSView {
    private(set) var plan: WorkspaceDiffLayout
    private(set) var style: WorkspaceDiffStyle
    private let filename: String
    private var languageObservation: AnyCancellable?
    private let textWidth: CGFloat
    private var expanded = Set<Int>()
    private var query = ""
    private var searchTask: Task<Void, Never>?
    private var matchIndex = 0
    private(set) var search: WorkspaceDiffSearch?
    private(set) var hit: WorkspaceDiffSearch.Hit?
    private(set) var hunk: Int? {
        didSet {
            if oldValue != hunk { selectionChanged?() }
        }
    }
    var selectionChanged: (() -> Void)?
    var hunkAction: WorkspaceDiffView.HunkAction?
    var commentAction: ((WorkspaceDiffSelection, WorkspaceDiffLayout) -> Void)?
    var commentMarkers = WorkspaceDiffCommentMarkers()
    var lineSelectionOrigin: Int?
    var reportMatches: ((Int) -> Void)?
    var wantsFocus: (() -> Bool)?
    var selection: WorkspaceDiffSelection? {
        didSet {
            if commentAction != nil, (oldValue == nil) != (selection == nil) {
                Task { [weak self] in self?.selectionChanged?() }
            }
        }
    }
    var activeColumn: WorkspaceDiffColumn
    var columns: [WorkspaceDiffColumn] { plan.split ? [.old, .new] : [.unified] }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    init(diff: WorkspaceDiff, split: Bool, filename: String, dark: Bool) {
        self.filename = filename
        activeColumn = split ? .new : .unified
        plan = .init(diff: diff, split: split)
        style = .init(filename: filename, dark: dark, rowCount: diff.rows.count)
        var longest = 0
        for row in diff.rows {
            let endingChanged = row.kind == .modified && row.old?.terminator != row.new?.terminator
            longest = Self.columns(for: row.old, minimum: longest, endingChanged: endingChanged)
            longest = Self.columns(for: row.new, minimum: longest, endingChanged: endingChanged)
        }
        textWidth = ceil(CGFloat(longest) * style.advance) + 20
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        languageObservation = InterfaceLanguageStore.shared.observe { [weak self] in
            self?.setAccessibilityLabel(localized("File differences, \(filename)"))
            self?.setAccessibilityHelp(localized("Scroll with the arrow keys or Page Up and Page Down. Select text and press Command-C to copy."))
            self?.needsDisplay = true
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit { searchTask?.cancel() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // SwiftUI may publish a new revision before AppKit has installed its
        // scroll view. Restore focus only once the document is in a window.
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, self.wantsFocus?() == true else { return }
            window.makeFirstResponder(self)
        }
    }

    /// A byte estimate includes room for wide glyphs. Scanning only for tabs
    /// avoids shaping and iterating all characters of two 8 MiB documents.
    private static func columns(for line: WorkspaceDiffLine?, minimum: Int, endingChanged: Bool) -> Int {
        guard let line else { return minimum }
        var text = line.text
        let label = line.terminator.isEmpty ? 14 : (endingChanged ? 8 : 0)
        guard text.utf8.count * 4 + label > minimum else { return minimum }
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return max(minimum, label) }
            var width = bytes.count + label
            var offset = 0
            while offset < bytes.count, let tab = memchr(base + offset, 9, bytes.count - offset) {
                offset = UnsafeRawPointer(tab) - UnsafeRawPointer(base) + 1
                width += WorkspaceDiffStyle.tabColumns - 1
            }
            return max(minimum, width)
        }
    }

    func update(split: Bool, dark: Bool) {
        if dark != style.dark {
            style = .init(filename: filename, dark: dark, rowCount: plan.diff.rows.count)
            needsDisplay = true
            (enclosingScrollView as? WorkspaceDiffScrollView)?.markers.needsDisplay = true
        }
        guard split != plan.split else { return }
        let visibleHit = hit.flatMap(visibleRow)
        let index = visibleHit ?? max(0, min(row(at: visibleRect.minY), plan.rows.count - 1))
        let source = plan.rows.isEmpty ? 0 : plan.rows[index].source
        let offset = visibleRect.minY - top(of: index)
        let column = visibleHit == nil ? activeColumn : hit?.column ?? activeColumn
        activeColumn = split ? (column == .old ? .old : .new) : .unified
        rebuild(split: split)
        // Unified replacements put all old lines before all new lines.
        // Keep a visible hit anchored by side and source, without pulling a
        // reader back to a match they've deliberately scrolled away from.
        if visibleHit != nil, let hit {
            reveal(hit, offset: offset)
        } else if index == 0, offset <= 0 {
            // At the document start keep the unified header and old run in view.
            scroll(to: 0, offset: offset)
        } else if let target = plan.displayIndex(source: source, column: column)
                    ?? plan.rows.firstIndex(where: { $0.source == source }) {
            scroll(to: target, offset: offset)
        }
        if !query.isEmpty { startSearch(query, preserving: hit) }
    }

    private func visibleRow(of match: WorkspaceDiffSearch.Hit) -> Int? {
        guard let index = plan.displayIndex(source: match.source, column: match.column),
              top(of: index) < visibleRect.maxY, top(of: index) + style.lineHeight > visibleRect.minY,
              let line = plan.rows[index].line(in: match.column) else { return nil }
        let location = offset(in: line, index: match.range.location)
        let right = visibleRect.minX + columnWidth(visibleRect.width) - gutter
        return location >= visibleRect.minX && location < right ? index : nil
    }

    func resize(to viewport: NSSize) {
        guard viewport.width > 0, viewport.height > 0 else { return }
        let space = columnWidth(viewport.width) - gutter
        let size = NSSize(
            width: viewport.width + max(0, textWidth - space),
            height: max(viewport.height, top(of: plan.rows.count) + style.inset)
        )
        if frame.size != size { setFrameSize(size) }
    }

    func toggle(_ range: Range<Int>) {
        if !expanded.insert(range.lowerBound).inserted { expanded.remove(range.lowerBound) }
        rebuild(split: plan.split)
    }

    private func rebuild(split: Bool) {
        selection = nil
        plan = .init(diff: plan.diff, split: split, expanded: expanded)
        if let scroll = enclosingScrollView {
            resize(to: scroll.contentSize)
            (scroll as? WorkspaceDiffScrollView)?.markers.needsDisplay = true
        }
        needsDisplay = true
    }

    func selectHunk(at row: Int) {
        if plan.rows.indices.contains(row), case .code(let change) = plan.rows[row].content {
            hunk = change.hunk
        } else {
            hunk = nil
        }
        needsDisplay = true
    }

    func jump(_ direction: Int) {
        let count = plan.hunks.count
        guard count > 0 else { return }
        let step = direction < 0 ? -1 : 1
        let index = ((hunk ?? (step > 0 ? -1 : 0)) + step + count) % count
        hunk = index
        scroll(to: plan.hunks[index].start, offset: -3 * style.lineHeight)
        needsDisplay = true
    }

    func find(_ query: String, direction: Int) {
        if let search, search.query == query, direction != 0, search.count > 0 {
            show(search, at: (matchIndex + direction.signum() + search.count) % search.count)
            return
        }
        startSearch(query, preserving: nil)
    }

    private func startSearch(_ query: String, preserving previous: WorkspaceDiffSearch.Hit?) {
        searchTask?.cancel()
        self.query = query
        search = nil
        hit = previous
        needsDisplay = true
        guard !query.isEmpty else { return }
        searchTask = Task.detached(priority: .userInitiated) { [weak self, plan] in
            do {
                let result = try WorkspaceDiffSearch(query: query, layout: plan)
                let index = previous.flatMap { result.index(of: $0, in: plan) }
                await self?.show(result, at: index ?? 0, reveal: previous == nil)
            } catch is CancellationError {
                return
            } catch {
                await self?.reportSearchError(error)
            }
        }
    }

    private func reportSearchError(_ error: Error) {
        guard !Task.isCancelled else { return }
        reportMatches?(0)
        NSApp.presentError(error)
    }

    private func show(_ result: WorkspaceDiffSearch, at index: Int, reveal shouldReveal: Bool = true) {
        guard !Task.isCancelled else { return }
        let anchor = shouldReveal ? nil : hit.flatMap(visibleRow)
        search = result
        matchIndex = index
        reportMatches?(result.count)
        hit = result.hit(at: index, in: plan.diff)
        needsDisplay = true
        guard let hit else { return }
        if shouldReveal {
            reveal(hit, offset: -visibleRect.height / 3)
        } else if let anchor, visibleRow(of: hit) == nil {
            reveal(hit, offset: visibleRect.minY - top(of: anchor))
        }
    }

    private func reveal(_ match: WorkspaceDiffSearch.Hit, offset verticalOffset: CGFloat) {
        if let fold = plan.fold(containing: match.source) {
            expanded.insert(fold)
            rebuild(split: plan.split)
        }
        guard let target = plan.displayIndex(source: match.source, column: match.column),
              let line = plan.rows[target].line(in: match.column) else { return }
        let location = offset(in: line, index: match.range.location)
        let width = columnWidth(visibleRect.width) - gutter
        var origin = visibleRect.minX
        if location < origin || location + 48 > origin + width {
            origin = max(0, location - width * 0.25)
        }
        scroll(to: target, offset: verticalOffset, horizontal: origin)
    }

    func scroll(to index: Int, offset: CGFloat, horizontal: CGFloat? = nil) {
        guard let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        var target = clip.bounds
        target.origin = NSPoint(x: horizontal ?? clip.bounds.minX, y: top(of: index) + offset)
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        scroll.reflectScrolledClipView(clip)
    }
}
