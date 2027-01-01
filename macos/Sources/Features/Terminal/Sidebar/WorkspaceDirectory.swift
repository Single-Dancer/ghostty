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

/// A tall stack of recovery controls gets clipped in a narrow split.
/// Keep the same actions available at full size without resizing the tree.
struct WorkspaceSplitRecovery: View {
    @ObservedObject var surface: Ghostty.SurfaceView
    let record: WorkspacePaneRecord
    @State private var showingDetails = false

    private var label: String {
        if let agent = record.agent { return agent.tool.rawValue }
        return record.workspacePersistent != nil ? localized("Persistent Shell") : localized("Terminal")
    }

    private var symbol: String {
        if surface.workspaceCheckFailure != nil { return "exclamationmark.triangle" }
        if record.agent != nil { return "bubble.left" }
        return record.workspacePersistent != nil ? "link" : "terminal"
    }

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.width >= 320, geometry.size.height >= 300 {
                details
            } else {
                let compact = geometry.size.width < 88 || geometry.size.height < 90
                Button {
                    surface.window?.makeFirstResponder(surface)
                    showingDetails = true
                } label: {
                    VStack(spacing: 8) {
                        // A symbol's typographic size doesn't bound its width.
                        // Leave space for the split divider's drag target.
                        let side = max(0, min(compact ? 14 : 22, geometry.size.width - 12, geometry.size.height - 12))
                        Image(systemName: symbol)
                            .resizable()
                            .scaledToFit()
                            .frame(width: side, height: side)
                        if !compact {
                            Text(verbatim: label).font(.callout).lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: label))
                .help(label)
                .task(id: surface.workspaceCheckFailure) {
                    if surface.restoreUnconfirmed || surface.workspaceCheckFailure != nil ||
                        record.agent != nil || record.kind == .layout || record.directory == nil {
                        surface.reportUnavailableRestore()
                    }
                }
                .popover(isPresented: $showingDetails) {
                    details.frame(width: 340).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder private var details: some View {
        if record.workspacePersistent != nil {
            WorkspacePersistentRecoveryView(surface: surface)
        } else {
            WorkspaceDirectoryRecoveryView(surface: surface, path: record.pwd)
        }
    }
}

struct WorkspaceDirectoryRecoveryView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var surface: Ghostty.SurfaceView
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    let path: String?
    @ObservedObject private var registry = WorkspaceConversationRegistry.shared
    @State private var failure: Error?
    @EnvironmentObject private var ghostty: Ghostty.App

    @State private var volumeAvailable = false
    @State private var mountedVolumeCheck: UUID?
    private var restored: WorkspacePaneRecord? { surface.pendingWorkspaceLaunch?.restoration }

    private var original: Ghostty.SurfaceView? {
        guard let agent = restored?.agent, let id = agent.sessionID else { return nil }
        return registry.surface(for: agent.tool, sessionID: id, excluding: surface)
    }

    private var owner: TerminalController? {
        guard let original else { return nil }
        return TerminalController.all.first { !$0.restoreClosed && $0.surfaceTree.contains(original) }
    }

    private func location(_ projectID: UUID?, _ groupID: UUID?) -> String {
        guard let projectID else { return localized("Ungrouped") }
        let project = catalog.projects.first { $0.id == projectID }
        let name = project?.name ?? String(projectID.uuidString.suffix(8))
        guard let groupID else { return name }
        return name + " / " + (project?.group(groupID)?.name ?? String(groupID.uuidString.suffix(8)))
    }

    private var message: String {
        if surface.restoreUnconfirmed { return localized("Launch result unconfirmed") }
        if surface.restoreInvalidated { return localized("The original session cannot be restored.") }
        if conversationInUse { return localized("Go to the original session or try again after it exits") }
        if surface.branchChange != nil { return localized("Git branch changed") }
        if volumeAvailable { return localized("The original directory is available. Retry to start a new Shell.") }
        if let restored {
            if let agent = restored.agent {
                guard let id = agent.sessionID else { return agent.tool.rawValue + " · " + localized("No saved conversation") }
                let label = agent.tool.rawValue + " · " + id.uuidString.suffix(8)
                if original != nil {
                    return owner != nil ? String(label) : label + " · " + localized("Undo close or resume later")
                }
                return label + " · " + localized("Cannot verify exclusive access and a fresh approval state.")
            }
            if restored.kind != .shell { return localized("Layout only. The previous command was not run.") }
            if restored.directory != nil && surface.workspaceCheckFailure == nil {
                return localized("Select this pane to start a new Shell.")
            }
        }
        return localized("Working directory unavailable. The terminal has not started.")
    }

    private var conversationInUse: Bool {
        guard let config = surface.pendingWorkspaceLaunch, let agent = config.workspaceAgent,
              let id = config.workspaceResumeID else { return false }
        return registry.surface(for: agent, sessionID: id, excluding: surface) != nil
    }

    var body: some View {
        let background = ghostty.config.backgroundColor
        let inUse = conversationInUse
        VStack(spacing: 12) {
            Image(systemName: surface.branchChange != nil ? "arrow.triangle.branch" :
                  (inUse || restored?.agent != nil ? "bubble.left" : "folder.badge.questionmark"))
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text(verbatim: message).font(.headline)
            if let agent = restored?.agent, agent.projectID != surface.workspaceSession.projectID ||
                agent.groupID != surface.workspaceSession.groupID {
                let current = surface.workspaceSession
                VStack(spacing: 3) {
                    Text("Sidebar: \(location(current.projectID, current.groupID))")
                    Text("Launched in: \(location(agent.projectID, agent.groupID))")
                }.font(.callout)
            }
            if let path {
                Text(verbatim: path)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .help(path)
            }
            if !volumeAvailable, let failure = failure?.localizedDescription ?? surface.workspaceCheckFailure {
                Text(verbatim: failure).font(.callout).textSelection(.enabled)
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions }.fixedSize()
                VStack(spacing: 6) { actions }.controlSize(.small)
            }
            .disabled(inUse)
        }
        .multilineTextAlignment(.center)
        .padding(.vertical)
        .padding(.horizontal, 8)
        .frame(maxWidth: 460)
        .task(id: surface.workspaceCheckFailure) {
            if let restored, restored.kind != .shell || restored.directory == nil || surface.workspaceCheckFailure != nil {
                surface.reportUnavailableRestore()
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { event in
            guard let directory = restored?.directory, restored?.kind == .shell, surface.restoreAttempted,
                  !surface.restoreUnconfirmed, !surface.restoreInvalidated, surface.branchChange == nil,
                  let mount = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
                  directory.isOnVolume(at: mount) else { return }
            mountedVolumeCheck = UUID()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { event in
            guard let mount = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
                  restored?.directory?.isOnVolume(at: mount) == true else { return }
            mountedVolumeCheck = nil
            volumeAvailable = false
        }
        .task(id: mountedVolumeCheck) {
            guard let check = mountedVolumeCheck, let directory = restored?.directory else { return }
            // A slow probe can finish after another swap. Mounting never authorizes a launch.
            let current = try? await WorkspaceDirectoryObservations.shared.inspect(directory.path)
            guard !Task.isCancelled, mountedVolumeCheck == check else { return }
            volumeAvailable = current == directory
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(background)
        .environment(\.colorScheme, NSColor(background).isLightColor ? .light : .dark)
    }

    @ViewBuilder private var actions: some View {
        if let restored {
            if owner != nil {
                Button("Go to Session") {
                    guard let original, let owner, owner.surfaceTree.contains(original) else { return }
                    owner.sidebar.selectSession(original)
                }.buttonStyle(.borderedProminent)
            } else if !surface.restoreUnconfirmed, let change = surface.branchChange {
                Button("Continue") { surface.confirmRestoredBranch(change) }
                    .buttonStyle(.borderedProminent)
            } else {
                if restored.kind == .shell, restored.directory != nil, !surface.restoreInvalidated {
                    if surface.restoreUnconfirmed {
                        Button("Verify & Allow Retry") { surface.verifyUnconfirmedRestore() }
                    } else {
                        Button("Retry") { surface.activateRestoredShell(retry: true) }
                    }
                }
                Button("New Shell", action: chooseDirectory).buttonStyle(.borderedProminent)
            }
            Button("Close") { BaseTerminalController.controller(owning: surface)?.closeSurface(surface) }
        } else {
            Button("Locate…", action: chooseDirectory)
            Button("Retry") { retry() }.buttonStyle(.borderedProminent)
        }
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
            if restored != nil {
                surface.replaceRestoredShell(at: url)
            } else {
                retry(in: url)
            }
        }
    }
}
