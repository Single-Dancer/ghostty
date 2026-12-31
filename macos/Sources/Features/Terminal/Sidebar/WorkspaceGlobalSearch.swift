import AppKit
import GhosttyKit

enum WorkspaceSearchScope: CaseIterable {
    case window, all, output, history

    static func available(hidden: Bool) -> [Self] { hidden ? [.window, .all] : allCases }

    var title: String {
        switch self {
        case .window: return localized("This Window")
        case .all: return localized("All Windows")
        case .output: return localized("Terminal Output")
        case .history: return localized("Task History")
        }
    }
}

struct WorkspaceSwitchTarget {
    let id: UUID
    let scope: WorkspaceSearchScope
    let query: String
    let project: WorkspaceProject?
}

extension WorkspaceSwitchTarget {
    init?(entry: WorkspaceSessionSearch.Entry, scope: WorkspaceSearchScope, query: String) {
        if scope == .output {
            guard let match = entry.outputMatch else { return nil }
            self.init(id: entry.id, scope: scope, query: match.needle, project: nil)
        } else {
            self.init(id: entry.id, scope: scope, query: query, project: entry.newProject)
        }
    }
}

extension TerminalSidebarModel {
    /// Freeze one row per split. AppKit lists each tab as a window, even in
    /// inactive groups, so a tab group must only be enumerated once.
    func workspaceSearch(in catalog: WorkspaceCatalog) -> WorkspaceSessionSearch {
        guard mode == .workspace else { return .init(entries: [], current: nil) }
        var entries = [WorkspaceSessionSearch.Entry]()
        var seen = Set<ObjectIdentifier>()
        var openProjects = Set<UUID>()
        var number = 0
        for model in [self] + TerminalController.all.map(\.sidebar) where model.mode == .workspace {
            guard let window = model.current.window, !seen.contains(ObjectIdentifier(window)) else { continue }
            let tabs = model.windowTabs
            for tab in tabs {
                if let member = tab.window { seen.insert(ObjectIdentifier(member)) }
            }
            number += 1
            for var entry in model.sessionEntries(tabs, in: catalog, workspaceOnly: true) {
                entry.windowNumber = number
                if let project = entry.projectID { openProjects.insert(project) }
                entries.append(entry)
            }
        }
        for project in catalog.projects where !openProjects.contains(project.id) {
            entries.append(.init(
                id: project.id, title: project.name, location: .init(tab: 0, split: nil),
                project: project.name, directory: project.directory.path, newProject: project
            ))
        }
        return .init(entries: entries, current: focusedSession?.id)
    }

    func switchAcrossWindows(_ target: WorkspaceSwitchTarget) -> Bool {
        guard mode == .workspace else { return false }
        if let project = target.project {
            guard let current = WorkspaceCatalog.shared.projects.first(where: { $0.id == project.id }),
                  current.directory.path == project.directory.path else { return false }
            openSession(in: current)
            return true
        }
        for owner in TerminalController.all where owner.sidebar.mode == .workspace {
            guard let surface = owner.surfaceTree.first(where: { $0.id == target.id }) else { continue }
            guard let window = owner.window, window.attachedSheet == nil, !owner.sidebar.showsAgentOverview,
                  owner.sidebar === self || !owner.sidebar.isSessionSwitcherActive, owner.sidebar.toolRequest == nil,
                  owner.sidebar.gitPreview == nil else { return false }
            // The visible canvas owns navigation for every split in its tab
            // group, even if the matching surface belongs to a background tab.
            let canvas = owner.sidebar.activeCanvas
            if let canvas {
                guard let model = canvas.model, model.current.window?.attachedSheet == nil,
                      !model.showsAgentOverview, model.toolRequest == nil,
                      model === self || !model.isSessionSwitcherActive else { return false }
            }
            if target.scope == .output {
                guard WorkspaceOutputSearch.readable(surface),
                      surface.searchLatest(target.query) else { return false }
            }
            if let canvas, let canvasWindow = canvas.model?.current.window {
                canvasWindow.makeKeyAndOrderFront(nil)
                canvas.locate(surface)
            } else {
                owner.sidebar.selectSession(surface)
            }
            return true
        }
        return false
    }
}

enum WorkspaceOutputSearch {
    struct Match: Sendable, Equatable {
        let snippet: String
        let needle: String
    }

    /// Read a surface only after an explicit search. Never index terminal text
    /// persistently or pass a live PTY across actors.
    @MainActor
    static func find(
        _ query: String, in entries: [WorkspaceSessionSearch.Entry]
    ) async throws -> [WorkspaceSessionSearch.Entry] {
        guard !query.isEmpty else { return [] }
        var surfaces = [UUID: Ghostty.SurfaceView]()
        for controller in TerminalController.all where controller.sidebar.mode == .workspace {
            for surface in controller.surfaceTree { surfaces[surface.id] = surface }
        }
        var matches = [WorkspaceSessionSearch.Entry]()
        for var row in entries where row.newProject == nil {
            try Task.checkCancellation()
            guard let surface = surfaces[row.id], readable(surface) else { continue }
            if let match = try await latest(in: surface, matching: query), readable(surface) {
                row.outputMatch = match
                matches.append(row)
            }
            await Task.yield()
        }
        try Task.checkCancellation()
        return matches.filter { row in
            guard let surface = surfaces[row.id] else { return false }
            return readable(surface)
        }
    }

    /// The reader owns a tracked position, not a snapshot. Retain the surface
    /// until the position has been released, including on cancellation.
    @MainActor
    private static func latest(in surface: Ghostty.SurfaceView, matching query: String) async throws -> Match? {
        guard let model = surface.surfaceModel else { throw ReadError.unavailable }
        // A newly opened window can reflow between pages. Start once more
        // with a clean cursor and never stitch text from different layouts.
        for _ in 0..<2 {
            try Task.checkCancellation()
            guard model === surface.surfaceModel, readable(surface) else { return nil }
            guard let reader = ghostty_surface_output_reader_new(model.unsafeCValue) else { throw ReadError.unavailable }
            defer { withExtendedLifetime(model) { ghostty_output_reader_free(reader) } }
            var continuation = ""
            while true {
                var page = ghostty_string_s()
                guard ghostty_output_reader_next(reader, &page) else { break }
                guard let bytes = page.ptr else { return nil }
                let text = String(cString: bytes)
                ghostty_string_free(page)
                let result = await searchPage(text, following: continuation, matching: query)
                try Task.checkCancellation()
                guard model === surface.surfaceModel, readable(surface) else { return nil }
                if let match = result.match { return match }
                continuation = result.continuation
            }
        }
        throw ReadError.unavailable
    }

    enum ReadError: LocalizedError {
        case unavailable
        var errorDescription: String? { localized("Terminal output changed. Search again.") }
    }

    @MainActor
    fileprivate static func readable(_ surface: Ghostty.SurfaceView) -> Bool {
        guard !WorkspacePendingCenter.protectsOutput(surface),
              let owner = TerminalController.controller(owning: surface) as? TerminalController else { return false }
        return owner.sidebar.mode == .workspace && !UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey)
    }

    /// Pages arrive in reverse order. Keep just enough of the following
    /// soft-wrapped line to search across the boundary and build a preview.
    static func searchPage(
        _ page: String, following: String = "", matching query: String
    ) async -> (match: Match?, continuation: String) {
        guard !query.isEmpty else { return (nil, "") }
        let text = page + following
        guard let range = text.range(of: query, options: [.caseInsensitive, .backwards]) else {
            return (nil, String(text.prefix(query.utf8.count + 112).prefix { !$0.isNewline }))
        }
        let before = text[..<range.lowerBound].suffix(48)
        let after = text[range.lowerBound...].prefix(112)
        let left = before.lastIndex(where: \.isNewline).map { before[before.index(after: $0)...] } ?? before
        let right = after.prefix { !$0.isNewline }
        // Native search folds ASCII only. Preserve the exact Unicode bytes
        // that matched so the find overlay can locate this occurrence.
        return (Match(snippet: String(left + right), needle: String(text[range])), "")
    }
}
