import SwiftUI

struct WorkspaceToolRequest: Identifiable {
    enum Page {
        case snapshots
        case templates(WorkspaceProject)
        case files(WorkspaceProject, WorkspaceWorktree?)
        case commands(WorkspaceProject, WorkspaceWorktree?)
        case dispatch(WorkspaceProject, context: String = "", initialDraft: WorkspaceTaskDraft? = nil)
        case filePreview(URL, line: Int?)
    }

    let id = UUID()
    let page: Page

    @MainActor @ViewBuilder
    func content(model: TerminalSidebarModel) -> some View {
        switch page {
        case .snapshots:
            WorkspaceSnapshotsView(model: model)
        case .templates(let project):
            WorkspaceTemplatesView(model: model, project: project)
        case .dispatch(let project, let context, let initialDraft):
            WorkspaceDispatchView(model: model, project: project, context: context, initialDraft: initialDraft)
        case .filePreview(let fileURL, let line):
            WorkspaceQuickFilePreviewView(model: model, fileURL: fileURL, initialLine: line)
        case .files(let project, let tree), .commands(let project, let tree):
            WorkspaceToolDestination(request: self, model: model, project: project, tree: tree)
        }
    }
}

/// Mount tool sheets on the window content so file previews and command-to-agent
/// handoffs still present when the sidebar is hidden.
struct WorkspaceToolPresenter: ViewModifier {
    @ObservedObject var model: TerminalSidebarModel

    func body(content: Content) -> some View {
        content.sheet(item: $model.toolRequest, onDismiss: model.finishDispatch) { request in
            request.content(model: model).interfaceLanguage()
        }
    }
}

/// Resolve once for the chosen checkout. A tab switch must not redirect a command.
private struct WorkspaceToolDestination: View {
    let request: WorkspaceToolRequest
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    let tree: WorkspaceWorktree?
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @Environment(\.dismiss) private var dismiss
    @State private var checked: URL?
    @State private var failure: Error?

    var body: some View {
        let current = catalog.projects.first { $0.id == project.id }
        Group {
            if current?.directory.path != project.directory.path {
                error(WorkspaceLaunchError.directoryChanged)
            } else if let failure {
                if case .commands = request.page {
                    WorkspaceCommandsView(
                        model: model, project: project, directory: tree?.directory ?? project.directory,
                        directoryError: failure
                    )
                } else {
                    error(failure)
                }
            } else if let checked {
                if case .files = request.page {
                    WorkspaceFilesView(model: model, project: project, directory: checked)
                } else {
                    WorkspaceCommandsView(model: model, project: project, directory: checked)
                }
            } else {
                ProgressView().padding(36)
            }
        }
        .task {
            do {
                try await tree?.validateGit(for: project.directory)
                checked = try project.sessionDirectory(nil, in: catalog, worktree: tree)
            } catch {
                failure = error
            }
        }
    }

    private func error(_ problem: Error) -> some View {
        VStack(spacing: 16) {
            Text(verbatim: problem.localizedDescription).fixedSize(horizontal: false, vertical: true)
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(20).frame(maxWidth: 350)
    }
}

struct WorkspaceToolMenu: View {
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    var tree: WorkspaceWorktree?

    var body: some View {
        Button { model.toolRequest = .init(page: .files(project, tree)) } label: {
            Label("Browse Files…", systemImage: "folder")
        }
        Button { model.toolRequest = .init(page: .commands(project, tree)) } label: {
            Label("Project Commands…", systemImage: "terminal")
        }
        if tree == nil {
            Button { model.toolRequest = .init(page: .templates(project)) } label: {
                Label("Launch Templates…", systemImage: "play.rectangle")
            }
            Button { model.toolRequest = .init(page: .dispatch(project)) } label: {
                Label("Assign Agent Tasks…", systemImage: "person.2")
            }
        }
    }
}
