import AppKit
import GhosttyKit

struct TimelineRecord: Identifiable, Equatable {
    let id: UInt64
    let command: String
    let cwd: String?
    let started: Date
    let duration: Duration?
    let exitCode: Int32?
    let running: Bool
    let incomplete: Bool
    let hasOutput: Bool
    let truncated: Bool
    var match: TimelineMatch?

    var failed: Bool { exitCode.map { $0 != 0 } ?? false }

    var safeLine: Bool {
        !incomplete && !command.isEmpty &&
            command.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    var status: String {
        if running { return timelineText("Running") }
        guard let exitCode else { return timelineText("Unknown result") }
        return failed ? timelineText("Exit code \(exitCode)") : timelineText("Succeeded")
    }

    var elapsed: String {
        guard let duration else { return running ? timelineText("Running") : "—" }
        let milliseconds = duration / .milliseconds(1)
        if milliseconds < 1000 { return "\(Int(milliseconds.rounded())) ms" }
        return String(format: "%.2f s", milliseconds / 1000)
    }

    init(_ raw: ghostty_timeline_record_s) {
        id = raw.id
        command = raw.command.ptr.map { String(cString: $0) } ?? ""
        cwd = raw.cwd.ptr.map { String(cString: $0) }
        started = Date(timeIntervalSince1970: Double(raw.started_ms) / 1000)
        duration = raw.duration_ms >= 0 ? .milliseconds(raw.duration_ms) : nil
        exitCode = raw.exit_code >= 0 ? raw.exit_code : nil
        running = raw.running
        incomplete = raw.incomplete
        hasOutput = raw.has_output
        truncated = raw.truncated
    }
}

struct TimelineMatch: Equatable, Sendable {
    struct Cell: Equatable, Sendable {
        let row: UInt32
        let column: UInt16
        let width: UInt16

        init(_ value: ghostty_timeline_cell_s) {
            row = value.row
            column = value.x
            width = value.width
        }
    }
    let start: Cell
    let end: Cell
}

struct TimelinePage: Sendable {
    let text: String
    let cells: [TimelineMatch.Cell]

    /// Retain only the unfinished line, with the byte-to-cell mapping for
    /// canonical Unicode matches, including wide and combining characters.
    func search(_ needle: String, after prefix: Self?) async -> (match: TimelineMatch?, carry: Self?) {
        guard needle.rangeOfCharacter(from: .newlines) == nil else { return (nil, nil) }
        let combined = (prefix?.text ?? "") + text
        let positions = (prefix?.cells ?? []) + cells
        if let range = combined.range(of: needle, options: .caseInsensitive) {
            let start = combined[..<range.lowerBound].utf8.count
            let end = start + combined[range].utf8.count
            if end > start, end <= positions.count {
                return (TimelineMatch(start: positions[start], end: positions[end - 1]), nil)
            }
        }
        let suffix = combined.suffix(needle.utf8.count + 1)
        let tail = suffix.lastIndex(of: "\n").map { suffix[suffix.index(after: $0)...] } ?? suffix
        return (nil, Self(text: String(tail), cells: Array(positions.suffix(tail.utf8.count))))
    }
}

struct TimelineOutput {
    static let limit = 256 * 1024
    let text: String
    let truncated: Bool
}

/// Bind every read and action to the original view and native surface. A
/// recreated split with the same title or directory cannot reuse its IDs.
@MainActor
final class CommandTimelineSource {
    weak var view: Ghostty.SurfaceView?
    weak var owner: TerminalController?
    private weak var native: Ghostty.Surface?
    let mode: TerminalSidebarMode
    let target: Result<TimelineHandoff.Target, Error>?

    init(_ view: Ghostty.SurfaceView, owner: TerminalController) {
        self.view = view
        self.owner = owner
        native = view.surfaceModel
        mode = owner.sidebar.mode
        target = mode == .workspace ? Result { try TimelineHandoff.Target(view) } : nil
    }

    var current: Bool {
        guard let owner, let window = owner.window, let view, let native,
              owner.focusedSurface === view, view.surfaceModel === native, view.window === window,
              owner.surfaceTree.contains(view), owner.sidebar.mode == mode,
              !view.processExited, !owner.sidebar.showsAgentOverview, !owner.sidebar.coversTerminal,
              owner.sidebar.gitPreview == nil, !owner.sidebar.isSessionSwitcherActive else { return false }
        // AppKit accepts a click from the search field into another split
        // before SwiftUI updates the controller's focused surface.
        if let responder = window.firstResponder as? Ghostty.SurfaceView, responder !== view { return false }
        return window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window
    }

    private var handle: ghostty_surface_t? {
        guard current, let view, !view.passwordInput,
              mode != .workspace || !UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey) else { return nil }
        return view.surface
    }

    func status(_ id: UInt64 = 0) -> ghostty_timeline_status_s? {
        var value = ghostty_timeline_status_s()
        guard let handle, ghostty_surface_timeline_status(handle, id, &value) else { return nil }
        return value
    }

    func reveal(_ record: TimelineRecord, cols: UInt16) -> Bool {
        guard let handle else { return false }
        return ghostty_surface_timeline_reveal(handle, record.id, record.match?.start.row ?? 0, cols)
    }

    func fill(_ record: TimelineRecord) -> Bool {
        guard record.safeLine, let handle, view?.readonly == false else { return false }
        return record.command.withCString {
            ghostty_surface_timeline_fill(handle, record.id, $0, UInt(record.command.utf8.count))
        }
    }

    enum Failure: Error { case changed }

    private func previous(_ before: UInt64) throws -> TimelineRecord? {
        var item = ghostty_timeline_record_s()
        guard let handle, ghostty_surface_timeline_previous(handle, before, &item) else { throw Failure.changed }
        guard item.id != 0 else { return nil }
        defer {
            ghostty_string_free(item.command)
            ghostty_string_free(item.cwd)
        }
        return TimelineRecord(item)
    }

    private func page(_ id: UInt64, _ cursor: inout ghostty_timeline_cursor_s, map: Bool) throws -> TimelinePage {
        try Task.checkCancellation()
        var chunk = ghostty_timeline_chunk_s()
        guard let handle, ghostty_surface_timeline_read(handle, id, &cursor, map, &chunk) else { throw Failure.changed }
        defer { ghostty_timeline_chunk_free(chunk) }
        let text = chunk.text.ptr.map { String(cString: $0) } ?? ""
        let cells = chunk.cells.map {
            UnsafeBufferPointer(start: $0, count: Int(chunk.text.len)).map(TimelineMatch.Cell.init)
        } ?? []
        return TimelinePage(text: text, cells: cells)
    }

    func output(_ id: UInt64) async throws -> TimelineOutput {
        var bytes = Data()
        var truncated = false
        var cursor = ghostty_timeline_cursor_s()
        repeat {
            bytes.append(contentsOf: try page(id, &cursor, map: false).text.utf8)
            if bytes.count > TimelineOutput.limit {
                truncated = true
                bytes.removeFirst(bytes.count - TimelineOutput.limit)
                // Keep the first complete UTF-8 scalar at the tail boundary.
                while let byte = bytes.first, byte & 0xc0 == 0x80 { bytes.removeFirst() }
            }
            await Task.yield()
        } while !cursor.done
        guard let text = String(data: bytes, encoding: .utf8) else { throw Failure.changed }
        return TimelineOutput(text: text, truncated: truncated)
    }

    private func match(_ query: String, record: TimelineRecord) async throws -> TimelineMatch? {
        for command in [true, false] {
            // An incomplete preview may omit a match in a later input page.
            if command && !record.incomplete && record.command.range(of: query, options: .caseInsensitive) == nil { continue }
            if !command && !record.hasOutput { break }
            var cursor = ghostty_timeline_cursor_s()
            cursor.command = command
            var carry: TimelinePage?
            repeat {
                let chunk = try page(record.id, &cursor, map: true)
                let result = await chunk.search(query, after: carry)
                if let match = result.match { return match }
                carry = result.carry
            } while !cursor.done
        }
        return nil
    }

    func records(query: String, failedOnly: Bool) async throws -> [TimelineRecord] {
        var all = [TimelineRecord]()
        var before: UInt64 = 0
        while var item = try previous(before) {
            before = item.id
            try Task.checkCancellation()
            if before.isMultiple(of: 8) { await Task.yield() }
            if failedOnly && !item.failed { continue }
            if !query.isEmpty {
                item.match = try await match(query, record: item)
                if item.match == nil { continue }
            }
            all.append(item)
        }
        return all
    }
}
