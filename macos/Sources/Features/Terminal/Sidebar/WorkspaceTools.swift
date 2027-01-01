import SwiftUI

struct WorkspaceToolRequest: Identifiable {
    enum Page {
        case snapshots(initialSelection: UUID? = nil)
        case persistentSessions
        case conductor(WorkspaceProject, Ghostty.SurfaceView)
        case templates(WorkspaceProject, autoPreviewTemplateID: UUID? = nil)
        case files(WorkspaceProject, WorkspaceWorktree?)
        case commands(WorkspaceProject, WorkspaceWorktree?)
        case serviceEditor(WorkspaceProject, WorkspaceCommand?)
        case serviceStart(WorkspaceServiceRow, occupant: WorkspaceServiceRow? = nil)
        case timeline(TimelineHandoff)
        case serviceDispatch(WorkspaceProject, WorkspaceTaskDraft, WorkspaceServiceLogHandoff)
        case dispatch(WorkspaceProject, context: String = "", initialDraft: WorkspaceTaskDraft? = nil)
        case filePreview(URL, line: Int?)
    }

    let id = UUID()
    let page: Page

    @MainActor @ViewBuilder
    func content(model: TerminalSidebarModel) -> some View {
        switch page {
        case .persistentSessions:
            WorkspaceServiceGuard(model: model) {
                WorkspacePersistentSessionsView(model: model, project: nil)
            }
        case .conductor(let project, let surface):
            WorkspaceServiceGuard(model: model) {
                WorkspaceConductorView(model: model, project: project, surface: surface)
            }
        case .snapshots(let initialSelection):
            WorkspaceSnapshotsView(model: model, initialSelection: initialSelection)
        case .templates(let project, let autoPreviewTemplateID):
            WorkspaceServiceGuard(model: model) {
                WorkspaceTemplatesView(model: model, project: project, autoPreviewTemplateID: autoPreviewTemplateID)
            }
        case .serviceEditor(let project, let command):
            WorkspaceServiceGuard(model: model) {
                WorkspaceCommandsView(model: model, project: project, directory: project.directory,
                                      editingService: true, service: command)
            }
        case .serviceStart(let row, let occupant):
            WorkspaceServiceGuard(model: model) {
                WorkspaceServiceLaunchView(model: model, row: row, occupant: occupant)
            }
        case .timeline(let handoff):
            WorkspaceServiceGuard(model: model, generation: handoff.privacyGeneration) {
                WorkspaceDispatchView(model: model, project: handoff.project, context: handoff.context,
                                      initialDraft: handoff.draft, timeline: handoff)
            }
        case .serviceDispatch(let project, let draft, let handoff):
            WorkspaceServiceGuard(model: model, generation: handoff.privacyGeneration) {
                WorkspaceDispatchView(model: model, project: project, initialDraft: draft, serviceLog: handoff)
            }
        case .dispatch(let project, let context, let initialDraft):
            WorkspaceDispatchView(model: model, project: project, context: context, initialDraft: initialDraft)
        case .filePreview(let fileURL, let line):
            WorkspaceQuickFilePreviewView(model: model, fileURL: fileURL, initialLine: line)
        case .commands(let project, let tree):
            WorkspaceServiceGuard(model: model) {
                WorkspaceToolDestination(request: self, model: model, project: project, tree: tree)
            }
        case .files(let project, let tree):
            WorkspaceToolDestination(request: self, model: model, project: project, tree: tree)
        }
    }
}

/// Mount workspace sheets on the window content so command palette actions,
/// file previews, and command-to-agent handoffs work even with the sidebar hidden.
struct WorkspaceToolPresenter: ViewModifier {
    @ObservedObject var model: TerminalSidebarModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.toolRequest, onDismiss: model.finishDispatch) { request in
                request.content(model: model).interfaceLanguage()
            }
            .sheet(item: $model.newSessionRequest) { request in
                WorkspaceNewSessionView(model: model, request: request)
                    .interfaceLanguage()
            }
            .sheet(item: $model.groupRequest) { request in
                WorkspaceGroupEditor(model: model, request: request)
                    .interfaceLanguage()
            }
            .sheet(item: $model.historyProject) { project in
                WorkspaceConversationView(model: model, initialProject: project)
                    .interfaceLanguage()
            }
            .sheet(isPresented: $model.showsAgentOverview, onDismiss: restoreOverviewFocus) {
                WorkspaceOverviewView(model: model)
                    .interfaceLanguage()
            }
    }

    private func restoreOverviewFocus() {
        model.finishDispatch(fromOverview: true)
        guard let target = model.overviewTarget else {
            model.overviewReview = nil
            // The parent can become key before the sheet finishes dismissing.
            (model.current.window?.firstResponder as? Ghostty.SurfaceView)?.markWorkspaceReplyReadIfVisible()
            return
        }
        model.overviewTarget = nil
        let review = model.overviewReview
        model.overviewReview = nil
        model.visitAgent(target, review: review)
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
                    WorkspaceCommandsView(model: model, project: project, directory: checked, tree: tree)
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
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hidden = false
    @State private var secure = WorkspaceServices.shared.protected

    var body: some View {
        Button { model.toolRequest = .init(page: .files(project, tree)) } label: {
            Label("Browse Files…", systemImage: "folder")
        }
        Button { model.toolRequest = .init(page: .commands(project, tree)) } label: {
            Label("Project Commands…", systemImage: "terminal")
        }
        if tree == nil {
            Button {
                guard WorkspaceServices.shared.outputAllowed() else { return }
                model.toolRequest = .init(page: .serviceEditor(project, nil))
            } label: {
                Label("Add Service…", systemImage: "server.rack")
            }
            .disabled(hidden || secure)
            .onReceive(WorkspaceServices.shared.$protected) { secure = $0 }
            if let restore = WorkspaceRestore.shared {
                WorkspaceProjectParkingMenu(restore: restore, model: model, project: project)
            }
            Button { model.toolRequest = .init(page: .templates(project)) } label: {
                Label("Launch Templates…", systemImage: "play.rectangle")
            }
            Button { model.toolRequest = .init(page: .dispatch(project)) } label: {
                Label("Assign Agent Tasks…", systemImage: "person.2")
            }
        }
    }
}
