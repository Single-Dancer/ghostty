import AppKit
import SwiftUI

struct WorkspaceRecoverySummaryBanner: View {
    @ObservedObject var restore: WorkspaceRestore
    let model: TerminalSidebarModel
    @ObservedObject private var language = InterfaceLanguageStore.shared

    var body: some View {
        if let summary = restore.recoverySummary, !summary.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: message(summary))
                        .fixedSize(horizontal: false, vertical: true)
                    if !restore.unopened.isEmpty {
                        Button("Recover All") {
                            guard let owner = model.current.window?.terminalController else { return }
                            restore.retrieveAllUnopened(app: owner.ghostty)
                        }
                        .controlSize(.small)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button { restore.dismissRecoverySummary() } label: {
                    Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(localized("Dismiss recovery summary"))
                .help(localized("Dismiss recovery summary"))
            }
            .font(.callout)
            .padding(8)
        }
    }

    private func message(_ summary: WorkspaceRestore.RecoverySummary) -> String {
        var reasons = [String]()
        if summary.isReadOnlyFutureVersion { reasons.append(localized("Newer workspace format. Read-only.")) }
        if summary.kinds.contains(.quarantinedCorruptStore) { reasons.append(localized("Damaged workspace data isolated.")) }
        if summary.kinds.contains(.fallbackStructureOnly) { reasons.append(localized("Only the layout was restored.")) }
        if summary.kinds.contains(.isolatedCrashLoopGroup) { reasons.append(localized("A window group was isolated after repeated crashes.")) }
        if summary.unopenedCount > 0 { reasons.append(localized("Unopened window groups: \(summary.unopenedCount)")) }
        if summary.unavailableCount > 0 { reasons.append(localized("Unavailable panes: \(summary.unavailableCount)")) }
        return reasons.joined(separator: "\n")
    }
}

struct WorkspaceProjectParkingMenu: View {
    @ObservedObject var restore: WorkspaceRestore
    let model: TerminalSidebarModel
    let project: WorkspaceProject

    var body: some View {
        if restore.saving, model.mode == .workspace {
            if restore.snapshot.manifest.parked.contains(project.id) {
                Button { restore.reopen(project.id, from: model) } label: {
                    Label("Reopen Project", systemImage: "tray.and.arrow.up")
                }
            } else if !restore.members(of: project.id).isEmpty {
                Button { restore.confirmParking(project.id, from: model) } label: {
                    Label("Park Project…", systemImage: "tray.and.arrow.down")
                }
            }
        }
    }
}

extension WorkspaceRestore {
    fileprivate func members(of project: UUID) -> [Ghostty.SurfaceView] {
        WorkspaceProjectTransition.owners.flatMap { owner in
            owner.surfaceTree.filter { $0.workspaceSession.projectID == project }
        }
    }

    fileprivate func confirmParking(_ project: UUID, from model: TerminalSidebarModel) {
        guard let owner = model.current.window?.terminalController else { return }
        let approved = Set(members(of: project).map(ObjectIdentifier.init))
        guard !approved.isEmpty else { return }
        Task {
            let response = await owner.confirmCloseAsync(
                messageText: "Park all sessions in this project?",
                informativeText: "This closes the project's terminals in all windows. Running processes may stop. You can reopen the layout later.",
                confirmButtonTitle: "Park Project"
            )
            guard response == .alertFirstButtonReturn, model.mode == .workspace, !owner.restoreClosed else { return }
            do {
                let current = members(of: project)
                guard Set(current.map(ObjectIdentifier.init)) == approved,
                      !current.contains(where: \.isCheckingWorkspace) else { throw WorkspaceRestoreError.stale }
                let ids = Set(current.map(\.id))
                try changeMembership { next in
                    try next.park(project, panes: ids)
                    return WorkspaceProjectTransition(removing: ids)
                }
            } catch {
                reportFailure()
            }
        }
    }

    func canReopen(_ project: UUID) -> Bool {
        saving && (snapshot.manifest.parked.contains(project) || !members(of: project).isEmpty)
    }

    func reopen(_ project: UUID, from model: TerminalSidebarModel) {
        guard model.mode == .workspace, let owner = model.current.window?.terminalController else { return }
        if !snapshot.manifest.parked.contains(project) {
            if let first = members(of: project).first { WorkspaceProjectTransition.select(first) }
            return
        }
        recoverParked(project, app: owner.ghostty, structureOnly: false)
    }

    func recoverParked(_ project: UUID, app: Ghostty.App, structureOnly: Bool) {
        do {
            guard WorkspaceCatalog.shared.storageError == nil,
                  structureOnly || WorkspaceCatalog.shared.projects.contains(where: { $0.id == project }) else {
                throw WorkspaceRestoreError.unavailable
            }
            try changeMembership { next in
                let live = Set(WorkspaceProjectTransition.owners.map(\.restoreGroupID))
                let returning = try next.takeBack(project, liveGroups: live)
                return try WorkspaceProjectTransition(restoring: returning, in: next, app: app, structureOnly: structureOnly)
            }
        } catch {
            reportFailure()
        }
    }
}

/// Prepare only new placeholders. The panes that stayed open keep their
/// NSViews, PTYs and current focus until the storage transaction succeeds.
@MainActor
struct WorkspaceProjectTransition {
    typealias Tree = SplitTree<Ghostty.SurfaceView>
    static var owners: [TerminalController] {
        TerminalController.all.filter { !$0.restoreClosed && $0.isWindowLoaded && $0.sidebar.mode == .workspace }
    }

    private var edits = [(TerminalController, Tree)]()
    private var prepared = [WorkspaceWindowGroup]()
    private var layouts = [UUID: WorkspaceManifest.Group]()
    private var returning = Set<UUID>()
    var groups: Set<UUID> { Set(layouts.keys) }

    init(removing ids: Set<UUID>) {
        for owner in Self.owners {
            var tree = owner.surfaceTree
            for pane in owner.surfaceTree where ids.contains(pane.id) {
                tree = tree.removing(.leaf(view: pane))
            }
            if tree.count != owner.surfaceTree.count { edits.append((owner, tree)) }
        }
    }

    init(restoring ids: Set<UUID>, in manifest: WorkspaceManifest, app: Ghostty.App, structureOnly: Bool = false) throws {
        guard let handle = app.app, !ids.isEmpty else { throw WorkspaceRestoreError.stale }
        let owners = Self.owners
        let live = owners.flatMap { Array($0.surfaceTree) }
        guard ids.isDisjoint(with: live.map(\.id)) else { throw WorkspaceRestoreError.stale }
        returning = ids
        var complete = false
        defer { if !complete { cancel() } }
        for group in manifest.visible {
            guard var missing = group.keeping({ ids.contains($0.id) }) else { continue }
            layouts[group.id] = group
            let present = owners.filter { $0.restoreGroupID == group.id }
            for owner in present {
                guard let tab = group.tabs.first(where: { $0.id == owner.restoreTabID }),
                      tab.state.surfaceTree.contains(where: { ids.contains($0.id) }) else { continue }
                let tree = try tab.state.surfaceTree.mappingLeaves { record -> Ghostty.SurfaceView in
                    if ids.contains(record.id) {
                        let view = record.makeView(handle, deferred: true)
                        view.restoreStructureOnly = structureOnly
                        return view
                    }
                    guard let existing = owner.surfaceTree.first(where: { $0.id == record.id }) else {
                        throw WorkspaceRestoreError.stale
                    }
                    return existing
                }
                edits.append((owner, tree))
                missing.tabs.removeAll { $0.id == tab.id }
            }
            guard let first = missing.tabs.first else { continue }
            if !missing.tabs.contains(where: { $0.id == missing.selected }) { missing.selected = first.id }
            missing.light = nil
            prepared.append(try missing.open(app, structureOnly: structureOnly))
        }
        complete = true
    }

    func cancel() {
        for batch in prepared { batch.windows.forEach { $0.close() } }
    }

    func apply() {
        for (owner, tree) in edits {
            let prior = owner.focusedSurface
            // Split undo closures retain an entire pre-transition tree.
            // Replaying one would restore parked IDs or discard returned panes.
            owner.undoManager?.removeAllActions(withTarget: owner)
            owner.surfaceTree = tree
            if tree.isEmpty { continue }
            if let prior, tree.contains(prior) { continue }
            owner.bindFocusedSurface(tree.first)
            if let first = tree.first, let window = owner.window, window.isKeyWindow, owner.sidebar.canvas == nil {
                TerminalWindowRestoration.restoreFocus(to: first, inWindow: window)
            }
        }
        for batch in prepared { insert(batch) }
        var selected: Ghostty.SurfaceView?
        for owner in Self.owners {
            if let group = layouts[owner.restoreGroupID], let layout = group.canvas {
                owner.sidebar.savedCanvas = layout
                owner.sidebar.canvas?.layout = layout
            }
            owner.sidebar.refresh()
            if selected == nil { selected = owner.surfaceTree.first { returning.contains($0.id) } }
        }
        if let selected { Self.select(selected) }
    }

    private func insert(_ batch: WorkspaceWindowGroup) {
        guard let group = layouts[batch.group.id] else { return }
        let siblings = Self.owners.filter { owner in
            owner.restoreGroupID == group.id && !batch.windows.contains { $0 === owner.window }
        }
        let first = group.tabs.compactMap { tab -> NSWindow? in
            siblings.first { $0.restoreTabID == tab.id }?.window
        }.first
        var previous: NSWindow?
        for tab in group.tabs {
            if let existing = siblings.first(where: { $0.restoreTabID == tab.id }) {
                previous = existing.window
                continue
            }
            guard let window = batch.windows.first(where: { $0.terminalController?.restoreTabID == tab.id }) else { continue }
            let anchor = previous ?? first
            if anchor?.addTabbedWindowSafely(window, ordered: previous == nil ? .below : .above) != true {
                window.orderFront(nil)
            }
            previous = window
        }
    }

    static func select(_ surface: Ghostty.SurfaceView) {
        guard let owner = BaseTerminalController.controller(owning: surface) as? TerminalController else { return }
        owner.window?.makeKeyAndOrderFront(nil)
        owner.sidebar.selectSession(surface)
    }
}
