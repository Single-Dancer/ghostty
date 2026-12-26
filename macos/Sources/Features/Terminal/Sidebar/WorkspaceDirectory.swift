import SwiftUI

extension Ghostty.SurfaceConfiguration {
    /// libghostty can silently inherit another working directory when opening
    /// the requested one fails. Never replace an explicit saved path with the root.
    @MainActor
    mutating func prepareWorkspaceDirectory(
        in catalog: WorkspaceCatalog, excluding owner: Ghostty.SurfaceView? = nil, selection: URL? = nil
    ) throws {
        if let selection {
            guard selection.isFileURL else { throw WorkspaceCatalog.DirectoryError.unavailable }
            workingDirectory = selection.path
        }
        if let workspaceAgent {
            // Native redo and recovery bypass the sidebar's launch checks.
            if let workspaceResumeID {
                try WorkspaceConversationRegistry.shared.requireAvailable(
                    workspaceAgent, sessionID: workspaceResumeID, excluding: owner
                )
            }
            guard let project = catalog.projects.first(where: { $0.id == workspaceSession.projectID }),
                  selection != nil || project.directory.path == workspaceProjectDirectory?.path else {
                throw WorkspaceLaunchError.directoryChanged
            }
            guard let path = workingDirectory, path.hasPrefix("/"), !path.contains("\0") else {
                throw WorkspaceCatalog.DirectoryError.unavailable
            }
            workingDirectory = try project.sessionDirectory(URL(fileURLWithPath: path)).path
            workspaceProjectDirectory = project.directory
            return
        }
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
    let surface: Ghostty.SurfaceView
    let path: String?
    @ObservedObject private var registry = WorkspaceConversationRegistry.shared
    @State private var failure: String?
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
            Text(inUse ? "请前往原会话，或等它退出后重试" : "工作目录不可用，终端尚未启动").font(.headline)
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
                Button("重新定位…", action: chooseDirectory)
                Button("重试") { retry() }.buttonStyle(.borderedProminent)
            }
            .disabled(inUse)
            if let failure { Text(verbatim: failure).font(.callout) }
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
            failure = error.localizedDescription
        }
    }

    private func chooseDirectory() {
        guard let window = surface.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "用于此会话"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            retry(in: url)
        }
    }
}
