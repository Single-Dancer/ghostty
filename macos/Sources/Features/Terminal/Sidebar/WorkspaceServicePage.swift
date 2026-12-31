import SwiftUI

@MainActor
final class WorkspaceServicePage: ObservableObject {
    enum Source: CaseIterable {
        case all, processes, services, temporary, ended

        var title: String {
            switch self {
            case .all: return localized("All")
            case .processes: return localized("Processes")
            case .services: return localized("Services")
            case .temporary: return localized("Temporary Tasks")
            case .ended: return localized("Ended")
            }
        }
    }
    @Published var source = Source.all
    @Published var littleSelection: UUID?
    @Published var selected: WorkspaceServiceRow.ID? {
        didSet {
            guard selected != oldValue else { return }
            // Invalidate the old selection synchronously. A deferred SwiftUI
            // callback could cancel an action already started on the new row.
            cancelAccess()
            error = nil
            if selected != nil { littleSelection = nil }
        }
    }
    @Published var search = ""
    @Published var filter = WorkspaceServiceFilter.all
    @Published var expanded = Set<UUID>()
    @Published var collapsedProcesses = Set<WorkspaceProcessID>()
    @Published var error: String?
    @Published var confirmation: WorkspaceJobInterrupt?
    private var access: Task<Void, Never>?

    func includes(_ row: WorkspaceServiceRow, hidden: Bool) -> Bool {
        if row.processOrigin != nil {
            return !hidden && source == .processes && row.matches(.all, search: search)
        }
        if hidden && row.source != nil { return false }
        switch source {
        case .temporary, .processes: return false
        case .services: return row.isService && row.matches(filter, search: search)
        case .ended: return [.failed, .stopped, .startFailed].contains(row.state) && row.matches(.all, search: search)
        case .all: return row.matches(.all, search: search)
        }
    }

    func requestInterrupt(_ row: WorkspaceServiceRow) {
        cancelAccess()
        let services = WorkspaceServices.shared
        guard services.outputAllowed(), let request = row.interruptRequest(generation: services.privacyGeneration),
              services.rows.contains(where: { $0.id == row.id && $0.hasSameOrigin(as: row) }) else {
            error = WorkspaceServiceError.identity.localizedDescription
            return
        }
        confirmation = request
    }

    func hasValidConfirmation(in rows: [WorkspaceServiceRow]) -> Bool {
        guard let confirmation else { return true }
        guard let row = rows.first(where: { $0.id == .job(confirmation.id) }),
              let current = row.interruptRequest(generation: WorkspaceServices.shared.privacyGeneration) else { return false }
        return confirmation.matches(current)
    }

    func confirmInterrupt(_ request: WorkspaceJobInterrupt) {
        guard confirmation == request else { return }
        cancelAccess()
        error = nil
        access = Task {
            let services = WorkspaceServices.shared
            do {
                try await services.interrupt(request)
                try await Task.sleep(for: .seconds(1))
                let active = try await services.sampleJobs()
                if services.outputAllowed(since: request.generation),
                   active.contains(where: { $0.id == .job(request.id) }) {
                    error = localized("The task is still running. Check the original terminal.")
                }
                services.refresh()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func resetFilter() {
        source = .all
        search = ""
        filter = .all
    }

    func cancelAccess() {
        if confirmation != nil { confirmation = nil }
        access?.cancel()
        access = nil
    }

    func stop(_ row: WorkspaceServiceRow) {
        guard let run = row.run, run.state == .running,
              WorkspaceCommandsStore.shared.activeService(run.serviceKey) === run, run.ownsLeader else {
            error = WorkspaceServiceError.identity.localizedDescription
            return
        }
        run.stop()
        error = run.stopFailure
        WorkspaceServices.shared.refresh()
    }

    func use(
        _ row: WorkspaceServiceRow, endpoint: WorkspaceServiceEndpoint? = nil, action: Action,
        from model: TerminalSidebarModel
    ) {
        cancelAccess()
        error = nil
        access = Task {
            do {
                let current: WorkspaceServiceRow
                if let origin = row.processOrigin {
                    let services = WorkspaceServices.shared
                    let consent = services.privacyGeneration
                    let live = try await services.sampleProcesses()
                    try Task.checkCancellation()
                    guard services.outputAllowed(since: consent),
                          let match = live.first(where: { $0.id == row.id && $0.processOrigin == origin }),
                          endpoint.map({ match.endpoints.contains($0) }) ?? true else { throw WorkspaceServiceError.identity }
                    current = match
                } else if let endpoint {
                    current = try await WorkspaceServices.shared.verify(row, endpoint: endpoint)
                } else {
                    current = try await WorkspaceServices.shared.verifyJob(row)
                }
                guard model.mode == .workspace, model.current.window?.isKeyWindow == true,
                      model.current.window?.attachedSheet == nil else { throw WorkspaceServiceError.identity }
                switch action {
                case .open:
                    guard let endpoint, let url = current.webURL(endpoint), case .allow(let safeURL) = UntrustedURL(url.absoluteString).decision, NSWorkspace.shared.open(safeURL) else {
                        throw WorkspaceServiceError.identity
                    }
                case .copy:
                    guard let endpoint else { throw WorkspaceServiceError.identity }
                    let address = current.webURL(endpoint)?.absoluteString ?? endpoint.address
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(address, forType: .string)
                case .visit:
                    if let origin = current.processOrigin {
                        try WorkspaceProcessMonitor.visit(origin, from: model)
                        return
                    }
                    guard let source = current.source,
                          let owner = TerminalController.all.first(where: { $0.window.map(ObjectIdentifier.init) == source.window }),
                          let surface = owner.surfaceTree.first(where: { $0.id == source.surface }),
                          owner.sidebar.mode == .workspace, !WorkspacePendingCenter.protectsOutput(surface) else {
                        throw WorkspaceServiceError.identity
                    }
                    model.visitServiceTerminal(surface, in: owner)
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    enum Action { case open, copy, visit }
}

extension TerminalSidebarModel {
    func visitServiceTerminal(_ surface: Ghostty.SurfaceView, in owner: TerminalController) {
        if owner.sidebar !== self, let issue = WorkspacePendingNavigation.obstruction(in: owner, leavingServices: true) {
            servicePage.error = issue
            return
        }
        // The selected tab can own a canvas spanning the entire target window.
        // Enter its terminal instead of merely locating the card in that canvas.
        let sidebar = owner.sidebar.activeCanvas?.model ?? owner.sidebar
        sidebar.selectSession(surface, enteringFromCanvas: sidebar.canvas != nil)
    }

    func openServices(_ row: WorkspaceServiceRow? = nil) {
        guard mode == .workspace, let window = current.window, window.attachedSheet == nil else { return }
        closeCanvas(restoreFocus: false)
        WorkspaceServices.shared.updateProtection()
        if !showsServices {
            serviceReturnTarget = focusedSession
            window.terminalController?.closeGitPreview(restoreFocus: false)
            showsServices = true
            window.makeFirstResponder(nil)
        }
        if let row {
            if !row.matches(servicePage.filter, search: servicePage.search) { servicePage.resetFilter() }
            servicePage.source = row.isService ? .services : .all
            servicePage.littleSelection = nil
            servicePage.selected = row.id
        }
        WorkspaceServices.shared.refresh()
    }

    func closeServices(restoreFocus: Bool = true) {
        guard showsServices else { return }
        servicePage.cancelAccess()
        if !servicePage.collapsedProcesses.isEmpty { servicePage.collapsedProcesses.removeAll() }
        showsServices = false
        defer { serviceReturnTarget = nil }
        guard restoreFocus, let owner = current.window?.terminalController else { return }
        let target = serviceReturnTarget.flatMap { owner.surfaceTree.contains($0) ? $0 : nil } ?? owner.focusedSurface
        if let target, target.window === current.window { current.window?.makeFirstResponder(target) }
    }
}

struct WorkspaceServicesPresenter<Terminal: View>: View {
    @ObservedObject var model: TerminalSidebarModel
    let terminal: Terminal
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hidden = false
    @State private var secure = WorkspaceServices.shared.protected
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Leave the original split tree and column widths intact behind the
        // page, including when a narrow window needs the entire content area.
        let coversSidebar = model.coversTerminal && (hidden || secure || model.needsFullWidthPage)
        HStack(spacing: 0) {
            if coversSidebar {
                // Removing sidebar labels also removes their native AX help strings.
                Color.clear.frame(width: model.layoutWidth)
            } else {
                TerminalSidebarView(model: model)
                    .background {
                        if model.coversTerminal && model.usesGlass && scheme == .light {
                            Color(nsColor: .windowBackgroundColor).opacity(0.72)
                        }
                    }
            }
            terminal
                .opacity(model.coversTerminal ? 0 : 1)
                .allowsHitTesting(!model.coversTerminal)
                .accessibilityHidden(model.coversTerminal)
        }
        .overlay {
            if model.mode == .workspace, let canvas = model.canvas {
                WorkspaceCanvasView(canvas: canvas, sessions: canvas.sessions, hidden: hidden || secure)
                    .id(ObjectIdentifier(canvas))
                    .interfaceLanguage()
                    .padding(.leading, coversSidebar ? 0 : model.layoutWidth)
                    .transaction { $0.animation = nil }
            } else if model.mode == .workspace && model.showsServices {
                WorkspaceServicesView(model: model, page: model.servicePage)
                    .interfaceLanguage()
                    .padding(.leading, coversSidebar ? 0 : model.layoutWidth)
            }
        }
        .onReceive(WorkspaceServices.shared.$protected) { secure = $0 }
    }
}

/// Remove the sheet's entire content (including field editors and help)
/// if password entry or the global output cover becomes active.
struct WorkspaceServiceGuard<Content: View>: View {
    @ObservedObject var model: TerminalSidebarModel
    var generation: UInt64?
    @ViewBuilder let content: () -> Content
    @ObservedObject private var services = WorkspaceServices.shared
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hidden = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if hidden || services.protected || model.mode != .workspace ||
            (generation != nil && generation != services.privacyGeneration) {
            VStack {
                Text("Terminal output is hidden.")
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }.padding(24).onAppear { dismiss() }
        } else {
            content()
        }
    }
}
