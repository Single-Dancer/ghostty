import Foundation

/// Freeze the list for one invocation. A title change or an exiting tab must
/// never put a different session under Return while the user is typing.
struct WorkspaceSessionSearch: Identifiable {
    struct Entry: Identifiable {
        let id: UUID
        let title: String
        let location: WorkspaceLocation
        var project: String?
        var group: String?
        var directory: String?
        var worktreeDirectory: String?
        var tool: WorkspaceAgent?
        var tabTitle: String?
        var projectID: UUID?
        var newProject: WorkspaceProject?
        var windowNumber: Int?
        var outputMatch: WorkspaceOutputSearch.Match?
        var snippet: String? { outputMatch?.snippet }

        var toolName: String { tool?.rawValue ?? "Shell" }
        var displayTitle: String {
            let title = title.isEmpty ? localized("Terminal") : title
            guard let tabTitle, !tabTitle.isEmpty, tabTitle != title else { return title }
            return location.split == nil ? "\(tabTitle) · \(title)" : "\(title) · \(tabTitle)"
        }

        enum Match { case name, metadata }

        func match(_ words: [String], terminalTitle: String) -> Match? {
            let name = title.isEmpty ? terminalTitle : title
            var result = Match.metadata
            for word in words {
                if name.localizedStandardContains(word) || tabTitle?.localizedStandardContains(word) == true {
                    result = .name
                    continue
                }
                guard project?.localizedStandardContains(word) == true ||
                        group?.localizedStandardContains(word) == true ||
                        directory?.localizedStandardContains(word) == true ||
                        worktreeDirectory?.localizedStandardContains(word) == true ||
                        toolName.localizedStandardContains(word) else { return nil }
            }
            return result
        }
    }

    enum Direction { case up, down }

    struct ScrollTarget: Equatable {
        let id: UUID
        let query: String
        let terminalTitle: String
    }

    let id = UUID()
    let entries: [Entry]
    let current: UUID?
    private(set) var matches: [Entry]
    private(set) var selectedID: UUID?
    private var query = ""
    private var terminalTitle = localized("Terminal")

    // Filtering can move the same session to another row or follow a manual scroll.
    var scrollTarget: ScrollTarget? {
        selectedID.map { ScrollTarget(id: $0, query: query, terminalTitle: terminalTitle) }
    }

    init(entries: [Entry], current: UUID?) {
        self.entries = entries
        self.current = current
        matches = entries
        selectedID = entries.first { $0.id == current }?.id ?? entries.first?.id
    }

    mutating func filter(_ query: String) {
        self.query = query
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else {
            matches = entries
            selectedID = entries.first { $0.id == current }?.id ?? entries.first?.id
            return
        }
        var names: [Entry] = []
        var other: [Entry] = []
        for entry in entries {
            switch entry.match(words, terminalTitle: terminalTitle) {
            case .name: names.append(entry)
            case .metadata: other.append(entry)
            case nil: continue
            }
        }
        matches = names + other
        selectedID = matches.first?.id
    }

    mutating func refreshLanguage(terminalTitle: String = localized("Terminal")) {
        self.terminalTitle = terminalTitle
        let previous = selectedID
        filter(query)
        // A translation can hide the selected session. Never redirect Return to another one.
        selectedID = matches.first { $0.id == previous }?.id
    }

    mutating func move(_ direction: Direction) {
        guard let index = matches.firstIndex(where: { $0.id == selectedID }) else {
            selectedID = (direction == .up ? matches.last : matches.first)?.id
            return
        }
        let offset = direction == .up ? -1 : 1
        selectedID = matches[(index + offset + matches.count) % matches.count].id
    }
}

extension TerminalSidebarModel {
    func sessionSearch(in catalog: WorkspaceCatalog) -> WorkspaceSessionSearch {
        // A hidden sidebar deliberately stops observing native tabs.
        .init(entries: sessionEntries(windowTabs, in: catalog, workspaceOnly: false), current: focusedSession?.id)
    }

    func sessionEntries(
        _ tabs: [TerminalSidebarTab], in catalog: WorkspaceCatalog, workspaceOnly: Bool
    ) -> [WorkspaceSessionSearch.Entry] {
        let hidden = mode == .workspace && UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey)
        return tabs.enumerated().flatMap { tabIndex, tab -> [WorkspaceSessionSearch.Entry] in
            guard let owner = tab.window?.terminalController, !workspaceOnly || owner.sidebar.mode == .workspace else { return [] }
            let tree = owner.surfaceTree
            return tree.enumerated().map { index, surface in
                let session = surface.workspaceSession
                let project = catalog.projects.first { $0.id == session.projectID }
                let tool = surface.workspaceAgent?.tool ?? surface.pendingWorkspaceLaunch?.workspaceAgent
                // Empty OSC 7 clears the working directory, not the launch checkout.
                let directory = surface.pwd.flatMap { $0.isEmpty ? nil : $0 }
                let title = hidden ? surface.titleOverride ?? "" : surface.title
                return .init(
                    id: surface.id,
                    title: title.isEmpty ? tool?.rawValue ?? "" : title,
                    location: .init(tab: tabIndex + 1, split: tree.isSplit ? index + 1 : nil),
                    project: project?.name,
                    group: project?.group(session.groupID)?.name,
                    directory: directory,
                    worktreeDirectory: surface.workspaceCheckout?.worktree.directory.path,
                    tool: tool,
                    tabTitle: owner.titleOverride, projectID: project?.id
                )
            }
        }
    }
}
