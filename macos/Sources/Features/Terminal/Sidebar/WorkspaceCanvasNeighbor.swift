import AppKit
import GhosttyKit

/// Capture the association before any sheet or Git probe can suspend. A new
/// shell gets only these identifiers and a verified physical directory.
@MainActor
struct WorkspaceCanvasNeighbor {
    let sourceID: UUID
    let project: WorkspaceProject?
    let groupID: UUID?
    let checkout: WorkspaceCheckout?
    let agentID: UUID?

    init(_ source: Ghostty.SurfaceView, in catalog: WorkspaceCatalog) throws {
        sourceID = source.id
        let session = source.workspaceSession
        project = catalog.projects.first { $0.id == session.projectID }
        groupID = session.groupID
        checkout = source.workspaceCheckout
        agentID = source.workspaceAgent?.instanceID
        guard project?.id == session.projectID, project?.group(groupID)?.id == groupID else {
            throw WorkspaceGroupError.changed
        }
        if let checkout, let project {
            guard checkout.projectID == project.id, checkout.projectDirectory.path == project.directory.path else {
                throw WorkspaceLaunchError.directoryChanged
            }
        }
    }

    private enum Unverified: LocalizedError {
        case directory

        var errorDescription: String? { localized("Cannot verify the current local directory.") }
    }

    /// OSC 7 alone is not evidence of locality. In particular ssh and tmux
    /// may report an existing path on an entirely different machine.
    func currentDirectory(_ source: Ghostty.SurfaceView, in catalog: WorkspaceCatalog) throws -> WorkspaceFilesRoot {
        guard let group = source.surfaceModel?.foregroundPID.flatMap({ pid_t(exactly: $0) }), group > 1,
              let leader = TerminalShell.leader(group: group) else { throw Unverified.directory }
        let process: WorkspaceProcessID
        if let agent = source.workspaceAgent {
            guard agent.confirmsServiceGroup(group), let cli = agent.serviceProcess,
                  getpgid(cli.pid) == group else { throw Unverified.directory }
            process = cli
        } else {
            var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard leader.pid == group, proc_name(group, &name, UInt32(name.count)) > 0,
                  ["zsh", "bash", "fish", "nu", "elvish", "sh", "dash", "ksh", "tcsh"].contains(String(cString: name)) else {
                throw Unverified.directory
            }
            process = leader
        }
        guard let path = WorkspaceServiceProbe.directory(of: process.pid),
              WorkspaceProcessID.read(process.pid) == process else { throw Unverified.directory }
        // Darwin reports /private/tmp while the workspace catalog normalizes it to /tmp.
        let local = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        if let reported = source.pwd {
            guard reported.hasPrefix("/"), !reported.contains("\0"),
                  URL(fileURLWithPath: reported).standardizedFileURL.resolvingSymlinksInPath().path == local.path else {
                throw Unverified.directory
            }
        }
        return try destination(local, in: catalog)
    }

    func destination(_ url: URL, in catalog: WorkspaceCatalog) throws -> WorkspaceFilesRoot {
        let directory = try WorkspaceCatalog.checkedDirectory(url)
        guard directory.path == url.path, FileManager.default.isReadableFile(atPath: directory.path) else {
            throw WorkspaceLaunchError.directoryChanged
        }
        if let project {
            var location = WorkspaceLaunchDirectory()
            if let checkout { location.use(checkout.worktree, subdirectory: "") }
            try location.select(directory, in: project, catalog: catalog)
        } else if let checkout {
            try checkout.worktree.validate(for: checkout.projectDirectory)
            guard directory.pathComponents.starts(with: checkout.worktree.directory.pathComponents) else {
                throw WorkspaceLaunchError.outsideWorktree
            }
        }
        return try WorkspaceFilesRoot(directory)
    }

    func configuration(
        for source: Ghostty.SurfaceView, destination root: WorkspaceFilesRoot, explicit: Bool, in catalog: WorkspaceCatalog
    ) throws -> Ghostty.SurfaceConfiguration {
        let current = try Self(source, in: catalog)
        guard current.sourceID == sourceID, current.project?.id == project?.id, current.groupID == groupID,
              current.agentID == agentID, current.checkout == checkout, !source.processExited else {
            throw WorkspaceGroupError.changed
        }
        let verified = try explicit ? destination(root.directory, in: catalog) : currentDirectory(source, in: catalog)
        guard verified == root else { throw WorkspaceLaunchError.directoryChanged }
        var config = Ghostty.SurfaceConfiguration()
        config.context = GHOSTTY_SURFACE_CONTEXT_TAB
        config.workingDirectory = root.directory.path
        // nil would inherit the application's startup input.
        config.initialInput = ""
        config.workspaceSession = .init(projectID: project?.id, groupID: groupID)
        config.workspaceProjectDirectory = project?.directory
        if project == nil {
            config.inheritWorkspaceCheckout(checkout)
        } else {
            config.workspaceWorktree = checkout?.worktree
        }
        return config
    }
}

extension WorkspaceCanvas {
    func newNeighbor() {
        guard !creatingNeighbor, let source = selected, let window = model?.current.window,
              model?.canvas === self, window.attachedSheet == nil, editing == nil, inline == nil,
              WorkspaceServices.shared.outputAllowed() else { return }
        creatingNeighbor = true
        let generation = WorkspaceServices.shared.privacyGeneration
        let captured = Result { try WorkspaceCanvasNeighbor(source, in: .shared) }
        Task { @MainActor in
            defer { creatingNeighbor = false }
            do {
                guard model?.canvas === self, selected === source, !source.processExited,
                      WorkspaceServices.shared.outputAllowed(since: generation) else { return }
                let request = try captured.get()
                let root: WorkspaceFilesRoot
                var explicit = false
                do {
                    root = try request.currentDirectory(source, in: .shared)
                } catch {
                    let picker = NSOpenPanel()
                    picker.canChooseFiles = false
                    picker.canChooseDirectories = true
                    picker.message = error.localizedDescription + "\n" + localized("Choose a local directory for the new shell.")
                    picker.prompt = localized("Choose Directory")
                    guard await picker.beginSheetModal(for: window) == .OK, let chosen = picker.url else { return }
                    explicit = true
                    root = try request.destination(chosen, in: .shared)
                }
                if let checkout = request.checkout { try await checkout.worktree.validateGit(for: checkout.projectDirectory) }
                guard model?.canvas === self, selected === source, model?.current.window === window,
                      let owner = window.terminalController, window.isKeyWindow, window.attachedSheet == nil,
                      editing == nil, inline == nil, WorkspaceServices.shared.outputAllowed(since: generation) else { return }
                let config = try request.configuration(for: source, destination: root, explicit: explicit, in: .shared)
                save()
                guard let created = TerminalController.newTab(owner.ghostty, from: window, withBaseConfig: config,
                                                               projectID: request.project?.id) else { throw WorkspaceLaunchError.cannotCreateTab }
                if !placeNeighbor(created, beside: request.sourceID) {
                    await recoverNeighbor(created, from: window)
                }
            } catch {
                guard model?.canvas === self, window.attachedSheet == nil else { return }
                _ = await LocalizedAlert(message: error.localizedDescription).beginSheetModal(for: window)
            }
        }
    }

    func placeNeighbor(_ created: TerminalController, beside anchor: UUID) -> Bool {
        guard created.window != nil, let shell = created.surfaceTree.first else { return false }
        let sidebar = created.sidebar
        sidebar.openCanvas()
        guard let board = sidebar.canvas, board.sessions.contains(where: { $0.id == anchor }),
              board.sessions.contains(shell), layout.frames[anchor] != nil else { return false }
        var next = layout
        next.insert(shell.id, beside: anchor)
        next.reveal(shell.id, in: size)
        board.layout = next
        board.selection = [shell.id]
        board.save()
        board.restoreBrowsingFocus()
        sidebar.objectWillChange.send()
        return true
    }

    /// Hold on to this exact controller while AppKit recovers. The button
    /// must never retry the launch, even if no window was presented.
    private func recoverNeighbor(_ created: TerminalController, from origin: NSWindow) async {
        let window = created.window.flatMap { $0.isVisible ? $0 : nil } ?? origin
        let separate = window !== origin && origin.tabGroup?.windows.contains(window) != true
        let alert = LocalizedAlert(
            message: separate ? localized("The shell opened in a separate window.") :
                localized("The new shell could not be placed on this canvas."),
            buttons: ["Show Session", "Cancel"], style: .informational
        )
        guard await alert.beginSheetModal(for: window) == .alertFirstButtonReturn else { return }
        if !Self.revealNeighbor(created) {
            let failure = LocalizedAlert(message: localized("Could not show the session. Check the existing tabs before creating a new shell."))
            _ = await failure.beginSheetModal(for: window)
        }
    }

    static func revealNeighbor(_ created: TerminalController) -> Bool {
        guard created.surfaceTree.first != nil else { return false }
        if created.window?.isVisible != true, !created.showWindowSafely(nil) { return false }
        guard let window = created.window else { return false }
        window.makeKeyAndOrderFront(nil)
        return window.isVisible
    }
}
