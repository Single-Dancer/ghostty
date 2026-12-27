import SwiftUI

/// A reference to a CLI-owned conversation, never a saved launch command.
struct WorkspaceConversation: Codable, Equatable, Identifiable {
    let tool: WorkspaceAgent
    let sessionID: UUID
    var name: String?
    var subdirectory: String
    let updated: Date
    var groupID: UUID?
    var worktree: WorkspaceWorktree?

    var id: String { "\(tool.rawValue)/\(sessionID)" }

    @MainActor
    func directory(in project: WorkspaceProject) throws -> URL {
        let root = worktree?.directory ?? project.directory
        let location = subdirectory.isEmpty ? root : root.appendingPathComponent(subdirectory, isDirectory: true)
        return try project.sessionDirectory(location, worktree: worktree)
    }

    @MainActor
    var liveSurface: Ghostty.SurfaceView? {
        WorkspaceConversationRegistry.shared.surface(for: tool, sessionID: sessionID)
    }

    enum Action { case resume, visit, wait, starting }

    @MainActor
    var action: Action {
        guard let surface = liveSurface else { return .resume }
        if surface.surface == nil, surface.pendingWorkspaceLaunch == nil { return .starting }
        return TerminalController.all.contains { $0.surfaceTree.contains(surface) } ? .visit : .wait
    }
}

struct WorkspaceConversationView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var model: TerminalSidebarModel
    let initialProject: WorkspaceProject
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @ObservedObject private var registry = WorkspaceConversationRegistry.shared
    @Environment(\.dismiss) private var dismiss
    @State private var failure: Error?
    @State private var relocating = false
    @State private var relocatedRoot: URL?
    @State private var retry: (item: WorkspaceConversation, resume: Bool, root: URL)?

    private var project: WorkspaceProject? { catalog.projects.first { $0.id == initialProject.id } }
    private var confirmedRoot: URL { relocatedRoot ?? initialProject.directory }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Recent Conversations").font(.title2.weight(.semibold))
                if let project {
                    Text(verbatim: project.name).lineLimit(1).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let project, project.directory != confirmedRoot {
                Text(WorkspaceLaunchError.directoryChanged.localizedDescription).foregroundStyle(.red)
            } else if let project {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(project.conversations ?? []) { item in
                            Divider()
                            row(item, project: project)
                        }
                    }
                }
                .frame(height: min(350, CGFloat(project.conversations?.count ?? 0) * 66 + 2))
            } else {
                Text("The project has been removed. This conversation cannot be resumed.")
            }
            if let failure {
                Text(verbatim: failure.localizedDescription).foregroundStyle(.red).lineLimit(3).truncationMode(.middle)
                if let retry, let project, project.directory == retry.root {
                    if let tree = retry.item.worktree {
                        let path = tree.directory.appendingPathComponent(retry.item.subdirectory).path
                        Text(verbatim: path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                            .help(path).textSelection(.enabled)
                    }
                    HStack {
                        Button("Retry") { open(retry.item, in: project, resume: retry.resume) }
                        if retry.item.worktree?.hasRecordedIdentity != false {
                            Button("Locate…") { relocate(retry.item, in: project, resume: retry.resume) }
                        }
                    }
                }
            }
        }
        .buttonStyle(.automatic)
        .padding(20)
        .frame(width: 520)
        .disabled(relocating)
        .interactiveDismissDisabled(relocating)
        .onChange(of: project?.directory) { directory in
            guard let retry, retry.root != directory else { return }
            self.retry = nil
            failure = nil
        }
    }

    private func row(_ item: WorkspaceConversation, project: WorkspaceProject) -> some View {
        let location = item.subdirectory.isEmpty ? project.name : item.subdirectory
        return HStack(spacing: 10) {
            Image(systemName: "bubble.left").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.name ?? "\(item.tool.rawValue) · \(location)").font(.headline)
                HStack(spacing: 5) {
                    Text(verbatim: item.tool.rawValue)
                    if let tree = item.worktree {
                        Label(tree.directory.lastPathComponent, systemImage: "arrow.triangle.branch")
                    }
                    Text(item.updated, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                    Text(verbatim: String(item.sessionID.uuidString.suffix(8))).monospaced()
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            Spacer(minLength: 0)
            switch item.action {
            case .visit:
                Button("Go to Session") { visit(item) }
            case .resume:
                Button("Resume") { open(item, in: project) }
            case .wait:
                Text("Undo close or resume later").font(.caption).foregroundStyle(.secondary)
            case .starting:
                Text("Starting…").font(.caption).foregroundStyle(.secondary)
            }
            Menu {
                Button("New in Original Directory") { open(item, in: project, resume: false) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More Conversation Actions")
        }
        .frame(height: 64)
        .help("\(item.worktree?.directory.path ?? location) · \(item.sessionID.uuidString)")
    }

    private func visit(_ item: WorkspaceConversation) {
        // A stale "go to" button must never start a new CLI after another
        // window closes the original terminal.
        guard let surface = item.liveSurface,
              let owner = TerminalController.all.first(where: { $0.surfaceTree.contains(surface) }) else {
            registry.changed()
            return
        }
        dismiss()
        if model.tabs.contains(where: { $0.window?.terminalController === owner }) {
            model.visitAgent(surface)
        } else {
            owner.sidebar.selectSession(surface)
        }
    }

    private func open(_ item: WorkspaceConversation, in project: WorkspaceProject,
                      resume: Bool = true, directory: URL? = nil) {
        guard project.directory == confirmedRoot, let project = self.project, project.directory == confirmedRoot,
              let item = project.conversations?.first(where: { $0.id == item.id }) else {
            retry = nil
            failure = nil
            return
        }
        if resume, item.liveSurface != nil {
            retry = nil
            failure = nil
            registry.changed()
            return
        }
        do {
            let location = try directory ?? item.directory(in: project)
            guard try model.newSession(
                in: project, agent: item.tool, name: item.name ?? "", directory: location,
                resumeID: resume ? item.sessionID : nil, groupID: project.group(item.groupID)?.id,
                worktree: item.worktree
            ) != nil else {
                failure = WorkspaceLaunchError.cannotCreateTab
                retry = nil
                return
            }
            dismiss()
        } catch {
            failure = error
            retry = (item, resume, project.directory)
        }
    }

    private func relocate(_ item: WorkspaceConversation, in project: WorkspaceProject, resume: Bool) {
        let missingRoot = (try? project.sessionDirectory(nil)) == nil
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if !missingRoot, let tree = item.worktree {
            panel.directoryURL = (try? tree.validate(for: project.directory)) != nil
                ? tree.directory : project.directory.deletingLastPathComponent()
            panel.message = localized("Select the relocated worktree root to keep the original subdirectory, or choose a new starting directory in the worktree.")
        } else if !missingRoot {
            panel.directoryURL = project.directory
        }
        panel.prompt = missingRoot ? localized("Locate Project") : localized("Use for Conversation")
        guard panel.runModal() == .OK, let location = panel.url else { return }
        guard self.project?.directory.path == project.directory.path else {
            failure = WorkspaceLaunchError.directoryChanged
            retry = nil
            return
        }
        if !missingRoot, item.worktree != nil {
            relocating = true
            Task { @MainActor in
                defer { relocating = false }
                await relocateWorktree(item, in: project, to: location, resume: resume)
            }
            return
        }
        do {
            if missingRoot {
                try catalog.relocate(project.id, to: location)
                guard let updated = self.project else { throw WorkspaceLaunchError.directoryChanged }
                relocatedRoot = updated.directory
                open(item, in: updated, resume: resume)
            } else {
                open(item, in: project, resume: resume, directory: location)
            }
        } catch {
            failure = error
        }
    }

    private func relocateWorktree(
        _ item: WorkspaceConversation, in project: WorkspaceProject, to location: URL, resume: Bool
    ) async {
        do {
            let updated = try await catalog.relocateConversation(item, in: project, to: location)
            open(updated, in: project, resume: resume)
        } catch {
            failure = error
        }
    }
}
