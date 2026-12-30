import AppKit
import GhosttyKit
import SwiftUI

@MainActor
final class CommandTimeline: ObservableObject {
    let source: CommandTimelineSource
    @Published var query = "" { didSet { if query != oldValue { reload(filterChanged: true) } } }
    @Published var failedOnly = false { didSet { if failedOnly != oldValue { reload(filterChanged: true) } } }
    @Published private(set) var rows = [TimelineRecord]()
    @Published private(set) var selection: UInt64?
    @Published private(set) var editable = false
    @Published private(set) var loading = false
    @Published private(set) var protected = false
    @Published private(set) var integrated = false
    @Published private(set) var message: String?
    @Published private(set) var busy = false
    @Published private(set) var confirmingCopy = false
    var searchFocused = false
    private let highlight = TimelineHighlight()
    private var reading: Task<Void, Never>?
    private var action: Task<Void, Never>?
    private var pendingCopy: String?
    private var revision: UInt64?
    private var cols: UInt16 = 0
    private var lastUpdate = Date.distantPast
    private var running = false
    private var active: Bool { source.owner?.sidebar.timeline === self }

    var selected: TimelineRecord? { rows.first { $0.id == selection } }
    var fillReason: String? {
        guard let selected else { return nil }
        if !selected.safeLine { return timelineText("Only a complete single-line command can be inserted.") }
        if !editable { return timelineText("Return to an empty shell prompt to insert a command.") }
        return nil
    }

    init(source: CommandTimelineSource) {
        self.source = source
    }

    func close(restore: Bool = true) {
        guard active else { return }
        source.owner?.sidebar.timeline = nil
        clear()
        if restore, source.current, let view = source.view, view.window?.attachedSheet == nil {
            view.window?.makeFirstResponder(view)
        }
    }

    private func clear() {
        reading?.cancel()
        cancelAction()
        rows = []
        selection = nil
        message = nil
        highlight.removeFromSuperview()
        revision = nil
        loading = false
        running = false
        query = ""
    }

    func refresh() {
        guard active else { return }
        guard source.current, source.owner?.commandPaletteIsShowing == false,
              source.owner?.window?.attachedSheet == nil else { return close(restore: false) }
        guard let status = source.status(selection ?? 0) else {
            if !protected {
                protected = true
                clear()
            }
            return
        }
        if protected { protected = false }
        if status.editable != editable { editable = status.editable }
        if status.integrated != integrated { integrated = status.integrated }
        if selection != nil && !status.valid {
            deselectExpired()
            revision = nil
        }
        if status.cols != cols || status.revision != revision {
            let reflow = status.cols != cols
            cols = status.cols
            revision = status.revision
            if reflow { highlight.removeFromSuperview() }
            reload(filterChanged: false, reveal: reflow)
        } else if running && !loading && Date().timeIntervalSince(lastUpdate) > 0.6 {
            reload(filterChanged: false)
        }
        if let selected, status.valid, !loading {
            highlight.show(status, match: selected.match, in: source.view)
        }
    }

    private func deselectExpired() {
        selection = nil
        cancelAction()
        highlight.removeFromSuperview()
        message = timelineText("This command is no longer in scrollback.")
    }

    func reload(filterChanged: Bool = false, reveal: Bool = false) {
        guard active, !protected else { return }
        reading?.cancel()
        if filterChanged {
            cancelAction()
            rows = []
            highlight.removeFromSuperview()
            message = nil
        }
        loading = true
        let query = self.query
        let failed = failedOnly
        reading = Task { [weak self, source] in
            do {
                let records = try await source.records(query: query, failedOnly: failed)
                try Task.checkCancellation()
                guard let self, self.active, let status = source.status(self.selection ?? 0) else { return }
                self.loading = false
                guard status.cols == self.cols, status.revision == self.revision else { return self.refresh() }
                self.running = source.view?.commandState.isRunning == true || records.first?.running == true
                self.lastUpdate = Date()
                self.rows = records
                if self.selection != nil && !status.valid {
                    self.deselectExpired()
                } else if self.selected == nil {
                    self.selection = nil
                    self.highlight.removeFromSuperview()
                } else if reveal || filterChanged, let selected = self.selected {
                    self.select(selected)
                } else {
                    self.refresh()
                }
            } catch {
                guard let self, self.active, !Task.isCancelled else { return }
                self.loading = false
                self.rows = []
                self.highlight.removeFromSuperview()
                self.cancelAction()
                self.message = timelineText("Could not read this command. Try again.")
                self.refreshProtection()
            }
        }
    }

    func refreshProtection() {
        if source.status() == nil || protected { refresh() }
    }

    func move(by offset: Int) {
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selection } ?? (offset < 0 ? rows.count : -1)
        select(rows[min(max(0, current + offset), rows.count - 1)])
    }

    func select(_ record: TimelineRecord) {
        guard active, !protected, rows.contains(where: { $0.id == record.id }) else { return }
        cancelAction()
        // A workspace panel can still be resizing the terminal when the first
        // selection arrives. Keep the ID and resolve its coordinates after reflow.
        selection = record.id
        message = nil
        if !source.reveal(record, cols: cols), source.status(record.id)?.cols == cols {
            deselectExpired()
        }
        refresh()
    }

    func cancelAction() {
        action?.cancel()
        action = nil
        pendingCopy = nil
        busy = false
        confirmingCopy = false
    }

    func fill() {
        guard let record = selected, fillReason == nil, valid(record), !busy else { return }
        guard source.fill(record) else {
            refresh()
            message = timelineText("The prompt changed. Nothing was inserted.")
            return
        }
        close()
    }

    private func valid(_ record: TimelineRecord) -> Bool {
        active && !protected && selection == record.id && selected != nil &&
            source.owner?.window?.attachedSheet == nil && source.status(record.id)?.valid == true
    }

    func copy() {
        readSelection { [weak self] record, output in
            guard let self else { return }
            guard !output.text.isEmpty else {
                self.message = timelineText("No output to copy.")
                return
            }
            if output.truncated {
                self.pendingCopy = output.text
                self.confirmingCopy = true
            } else {
                self.write(output.text, from: record)
            }
        }
    }

    func confirmCopy() {
        if let text = pendingCopy, let record = selected { write(text, from: record) }
        cancelAction()
    }

    private func write(_ text: String, from record: TimelineRecord) {
        guard valid(record) else { return refresh() }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        message = pasteboard.setString(text, forType: .string) ? timelineText("Output copied.") : timelineText("Copy failed.")
    }

    func handoff() {
        guard source.mode == .workspace else { return }
        let generation = WorkspaceServices.shared.privacyGeneration
        readSelection { [weak self] record, output in
            guard let self, let sidebar = self.source.owner?.sidebar else { return }
            let request = try TimelineHandoff(source: self.source, record: record, output: output, generation: generation)
            self.close()
            sidebar.toolRequest = .init(page: .timeline(request))
        }
    }

    private func readSelection(_ perform: @escaping (TimelineRecord, TimelineOutput) throws -> Void) {
        guard let record = selected, valid(record), !busy else { return }
        busy = true
        message = nil
        action = Task { [weak self, source] in
            do {
                let output = try await source.output(record.id)
                try Task.checkCancellation()
                guard let self else { return }
                self.busy = false
                guard self.valid(record) else { return self.refresh() }
                try perform(record, output)
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.busy = false
                self.message = error is CommandTimelineSource.Failure ?
                    timelineText("Could not read this command. Try again.") : error.localizedDescription
                self.refresh()
            }
        }
    }
}
