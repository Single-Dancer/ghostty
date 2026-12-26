import SwiftUI

extension Ghostty.SurfaceConfiguration {
    /// libghostty can silently inherit another working directory when opening
    /// the requested one fails. Never replace an explicit saved path with the root.
    @MainActor
    mutating func prepareWorkspaceDirectory(in catalog: WorkspaceCatalog) throws {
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
    @State private var failure: String?
    @EnvironmentObject private var ghostty: Ghostty.App

    var body: some View {
        let background = ghostty.config.backgroundColor
        VStack(spacing: 12) {
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text("工作目录不可用，终端尚未启动").font(.headline)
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
