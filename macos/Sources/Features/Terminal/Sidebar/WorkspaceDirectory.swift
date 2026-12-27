import SwiftUI

/// A split can be regrouped or removed from the sidebar without changing its checkout.
struct WorkspaceCheckout: Codable, Equatable {
    let projectID: UUID
    let projectDirectory: URL
    let worktree: WorkspaceWorktree
}

extension WorkspaceWorktree {
    /// A selection may name the checkout itself or a directory below it.
    @MainActor
    func reselect(_ selection: URL, in project: URL) throws -> WorkspaceWorktree {
        let parent = project.deletingLastPathComponent()
        let selected = try WorkspaceCatalog.checkedDirectory(selection)
        guard selected.path == selection.path,
              selected.pathComponents.starts(with: parent.pathComponents),
              let name = selected.pathComponents.dropFirst(parent.pathComponents.count).first else {
            throw WorkspaceGitError.invalidWorktree
        }
        return try relocated(to: parent.appendingPathComponent(name, isDirectory: true), for: project)
    }
}

extension Ghostty.SurfaceConfiguration {
    var workspaceCheckout: WorkspaceCheckout? {
        guard let projectID = inheritedWorkspaceProjectID ?? workspaceSession.projectID,
              let workspaceProjectDirectory, let workspaceWorktree else { return nil }
        return WorkspaceCheckout(projectID: projectID, projectDirectory: workspaceProjectDirectory, worktree: workspaceWorktree)
    }

    mutating func inheritSplitWorkspace(_ session: WorkspaceSession, checkout: WorkspaceCheckout?) {
        // The new-session panel has already chosen a project and may explicitly request its shared directory.
        guard workspaceSession.projectID == nil else { return }
        workspaceSession.projectID = session.projectID
        workspaceSession.groupID = session.groupID
        inheritWorkspaceCheckout(checkout)
    }

    mutating func inheritWorkspaceCheckout(_ checkout: WorkspaceCheckout?) {
        guard let checkout else { return }
        inheritedWorkspaceProjectID = checkout.projectID
        workspaceProjectDirectory = checkout.projectDirectory
        workspaceWorktree = checkout.worktree
        if workingDirectory == nil { workingDirectory = checkout.worktree.directory.path }
    }

    @MainActor
    private func launchProject(in catalog: WorkspaceCatalog) -> WorkspaceProject? {
        if let inheritedWorkspaceProjectID, let workspaceProjectDirectory {
            return WorkspaceProject(id: inheritedWorkspaceProjectID, directory: workspaceProjectDirectory,
                                    name: workspaceProjectDirectory.lastPathComponent)
        }
        return catalog.projects.first { $0.id == workspaceSession.projectID }
    }

    /// libghostty can silently inherit another working directory when opening
    /// the requested one fails. Never replace an explicit saved path with the root.
    @MainActor
    mutating func prepareWorkspaceDirectory(
        in catalog: WorkspaceCatalog, excluding owner: Ghostty.SurfaceView? = nil, selection: URL? = nil
    ) throws {
        if let selection, !selection.isFileURL { throw WorkspaceCatalog.DirectoryError.unavailable }
        if workspaceAgent != nil || workspaceWorktree != nil {
            // Native redo and recovery bypass the sidebar's launch checks.
            if let workspaceAgent, let workspaceResumeID {
                try WorkspaceConversationRegistry.shared.requireAvailable(
                    workspaceAgent, sessionID: workspaceResumeID, excluding: owner
                )
            }
            guard let project = launchProject(in: catalog),
                  selection != nil || project.directory.path == workspaceProjectDirectory?.path else {
                throw WorkspaceLaunchError.directoryChanged
            }
            guard let path = selection?.path ?? workingDirectory, path.hasPrefix("/"), !path.contains("\0") else {
                throw WorkspaceCatalog.DirectoryError.unavailable
            }
            let target = URL(fileURLWithPath: path)
            if inheritedWorkspaceProjectID != nil, workspaceAgent == nil, selection == nil, let workspaceWorktree {
                // A live shell may have changed directories or reported /private/var
                // instead of /var. Check the checkout before honoring its pwd.
                _ = try project.sessionDirectory(nil, worktree: workspaceWorktree)
                let directory = try WorkspaceCatalog.checkedDirectory(target)
                guard !target.pathComponents.contains(".."), directory.path == target.standardizedFileURL.path,
                      FileManager.default.isReadableFile(atPath: directory.path) else {
                    throw WorkspaceLaunchError.directoryChanged
                }
                workingDirectory = directory.path
                return
            }
            var tree = workspaceWorktree
            if let selection { tree = try tree?.reselect(selection, in: project.directory) }
            let directory = try project.sessionDirectory(target, worktree: tree)
            if let assignment = workspaceAssignment, try WorkspaceFilesRoot(directory) != assignment.root {
                throw WorkspaceLaunchError.directoryChanged
            }
            workingDirectory = directory.path
            workspaceWorktree = tree
            workspaceProjectDirectory = project.directory
            return
        }
        if let selection { workingDirectory = selection.path }
        guard let id = workspaceSession.projectID else { return }
        if workingDirectory == nil {
            workingDirectory = catalog.projects.first { $0.id == id }?.directory.path
        }
        guard let path = workingDirectory, path.hasPrefix("/"), !path.contains("\0") else {
            throw WorkspaceCatalog.DirectoryError.unavailable
        }
        let directory = try WorkspaceCatalog.checkedDirectory(URL(fileURLWithPath: path))
        guard FileManager.default.isReadableFile(atPath: directory.path) else {
            throw WorkspaceCatalog.DirectoryError.unavailable
        }
        workingDirectory = directory.path
    }
}

struct WorkspaceDirectoryRecoveryView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let surface: Ghostty.SurfaceView
    let path: String?
    @ObservedObject private var registry = WorkspaceConversationRegistry.shared
    @State private var failure: Error?
    @EnvironmentObject private var ghostty: Ghostty.App

    private var conversationInUse: Bool {
        guard let config = surface.pendingWorkspaceLaunch, let agent = config.workspaceAgent,
              let id = config.workspaceResumeID else { return false }
        return registry.surface(for: agent, sessionID: id, excluding: surface) != nil
    }

    var body: some View {
        let background = ghostty.config.backgroundColor
        let inUse = conversationInUse
        VStack(spacing: 12) {
            Image(systemName: inUse ? "bubble.left" : "folder.badge.questionmark")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text(inUse ? localized("Go to the original session or try again after it exits") : localized("Working directory unavailable. The terminal has not started.")).font(.headline)
            if let path {
                Text(verbatim: path)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .help(path)
            }
            HStack {
                Button("Locate…", action: chooseDirectory)
                Button("Retry") { retry() }.buttonStyle(.borderedProminent)
            }
            .disabled(inUse)
            if let failure = failure?.localizedDescription ?? surface.workspaceCheckFailure {
                Text(verbatim: failure).font(.callout)
            }
        }
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: 460)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(background)
        .environment(\.colorScheme, NSColor(background).isLightColor ? .light : .dark)
    }

    private func retry(in directory: URL? = nil) {
        do {
            try surface.retryWorkspaceLaunch(in: directory)
        } catch {
            failure = error
        }
    }

    private func chooseDirectory() {
        guard let window = surface.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        let languageObservation = InterfaceLanguageStore.shared.observe { [weak panel] in
            panel?.prompt = localized("Use for Session")
        }
        panel.beginSheetModal(for: window) { response in
            languageObservation.cancel()
            guard response == .OK, let url = panel.url else { return }
            retry(in: url)
        }
    }
}
