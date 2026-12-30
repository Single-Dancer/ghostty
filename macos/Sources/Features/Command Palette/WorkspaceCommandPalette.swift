import AppKit
import SwiftUI

/// Builds Command Palette options for high-frequency workspace, worktree,
/// snapshot, template, mode, and command-block workflows.
enum WorkspaceCommandPalette {
    struct SnapshotItem: Equatable {
        let id: UUID
        let name: String
        let tabCount: Int
        let paneCount: Int
    }

    struct TemplateItem: Equatable {
        let id: UUID
        let name: String
        let projectID: UUID
        let projectName: String
        let tabCount: Int
        let serviceCount: Int
    }

    struct ProjectItem: Equatable {
        let id: UUID
        let name: String
        let directoryPath: String
        let openSessionCount: Int
    }

    struct Context {
        let sidebarAvailable: Bool
        let sidebarVisible: Bool
        let sidebarMode: TerminalSidebarMode
        let sessionSwitcherSymbols: [String]?
        let passwordInput: Bool
        var currentPWD: String?
        var gitDirectoryPath: String?
        var activeProject: ProjectItem?
        var projects: [ProjectItem] = []
        var snapshots: [SnapshotItem] = []
        var templates: [TemplateItem] = []

        var workspaceAvailable: Bool { sidebarAvailable && sidebarMode == .workspace }
    }

    struct Handlers {
        var toggleSidebar: () -> Void = {}
        var switchToWorkspaceMode: () -> Void = {}
        var switchToCompactMode: () -> Void = {}
        var showSessionSwitcher: () -> Void = {}
        var showAgentOverview: () -> Void = {}
        var addProject: () -> Void = {}
        var addCurrentDirectoryAsProject: () -> Void = {}
        var switchProject: (UUID) -> Void = { _ in }
        var newSession: (UUID, Bool) -> Void = { _, _ in }
        var manageWorktrees: () -> Void = {}
        var showGitChanges: () -> Void = {}
        var openSnapshots: (UUID?) -> Void = { _ in }
        var openTemplates: (UUID, UUID?) -> Void = { _, _ in }
        var browseFiles: (UUID) -> Void = { _ in }
        var openProjectCommands: (UUID) -> Void = { _ in }
        var assignAgentTasks: (UUID) -> Void = { _ in }
        var openConversationHistory: (UUID) -> Void = { _ in }
        var toggleCommandTimeline: () -> Void = {}
        var copyLastCommandOutput: () -> Void = {}
        var sendLastCommandOutputToAgent: () -> Void = {}
    }

    static func options(for context: Context, handlers: Handlers) -> [CommandOption] {
        var options: [CommandOption] = []

        if context.sidebarAvailable {
            let toggleTitle = context.sidebarVisible
                ? localized("Workspace: Hide Sidebar")
                : localized("Workspace: Show Sidebar")
            let toggleOriginal = context.sidebarVisible
                ? "Workspace: Hide Sidebar"
                : "Workspace: Show Sidebar"
            options.append(option(
                id: "toggle-sidebar",
                title: toggleTitle,
                originalTitle: toggleOriginal,
                leadingIcon: "sidebar.left",
                action: handlers.toggleSidebar
            ))

            if context.sidebarMode == .light {
                options.append(option(
                    id: "mode-workspace",
                    title: localized("Workspace: Switch to Project Workspace Mode"),
                    originalTitle: "Workspace: Switch to Project Workspace Mode",
                    leadingIcon: "folder.badge.gearshape",
                    action: handlers.switchToWorkspaceMode
                ))
            } else {
                options.append(option(
                    id: "mode-compact",
                    title: localized("Workspace: Switch to Compact Mode"),
                    originalTitle: "Workspace: Switch to Compact Mode",
                    leadingIcon: "rectangle.leadinghalf.inset.filled",
                    action: handlers.switchToCompactMode
                ))
            }

            options.append(option(
                id: "quick-switch-session",
                title: localized("Workspace: Quick Switch Session…"),
                originalTitle: "Workspace: Quick Switch Session…",
                symbols: context.sessionSwitcherSymbols,
                leadingIcon: "magnifyingglass",
                action: handlers.showSessionSwitcher
            ))
        }

        if !context.passwordInput {
            options.append(option(
                id: "command-timeline",
                title: timelineText("Terminal: Command Timeline"),
                originalTitle: "Terminal: Command Timeline",
                leadingIcon: "clock.arrow.circlepath",
                action: handlers.toggleCommandTimeline
            ))
            options.append(option(
                id: "copy-last-command-output",
                title: localized("Terminal: Copy Last Command Output"),
                originalTitle: "Terminal: Copy Last Command Output",
                leadingIcon: "doc.on.doc",
                action: handlers.copyLastCommandOutput
            ))
        }

        guard context.workspaceAvailable else { return options }

        options.append(option(
            id: "agent-overview",
            title: localized("Workspace: Agent Overview"),
            originalTitle: "Workspace: Agent Overview",
            leadingIcon: "sparkles",
            action: handlers.showAgentOverview
        ))

        // Workspace project actions
        options.append(option(
            id: "add-project",
            title: localized("Workspace: Add Project…"),
            originalTitle: "Workspace: Add Project…",
            leadingIcon: "folder.badge.plus",
            action: handlers.addProject
        ))

        if let pwd = context.currentPWD, pwd.hasPrefix("/") {
            let normalized = URL(fileURLWithPath: pwd).standardizedFileURL.path
            let alreadyRegistered = context.projects.contains {
                URL(fileURLWithPath: $0.directoryPath).standardizedFileURL.path == normalized
            }
            if !alreadyRegistered {
                options.append(option(
                    id: "add-current-dir",
                    title: localized("Workspace: Add Current Directory as Project"),
                    originalTitle: "Workspace: Add Current Directory as Project",
                    subtitle: pwd.abbreviatedPath,
                    leadingIcon: "folder.badge.plus",
                    action: handlers.addCurrentDirectoryAsProject
                ))
            }
        }

        for project in context.projects {
            let badge = project.openSessionCount > 0 ? "\(project.openSessionCount)" : nil
            options.append(option(
                id: "switch-project:\(project.id.uuidString)",
                title: localized("Workspace: Switch to \(project.name)"),
                originalTitle: "Workspace: Switch to \(project.name)",
                subtitle: project.directoryPath.abbreviatedPath,
                leadingIcon: "folder",
                badge: badge
            ) {
                handlers.switchProject(project.id)
            })
        }

        // Active project workflows
        if let project = context.activeProject {
            options.append(option(
                id: "new-worktree-session",
                title: localized("Workspace: New Git Worktree Session…"),
                originalTitle: "Workspace: New Git Worktree Session…",
                subtitle: project.name,
                leadingIcon: "arrow.triangle.branch"
            ) {
                handlers.newSession(project.id, true)
            })

            options.append(option(
                id: "new-project-session",
                title: localized("Workspace: New Session…"),
                originalTitle: "Workspace: New Session…",
                subtitle: project.name,
                leadingIcon: "plus.rectangle.on.rectangle"
            ) {
                handlers.newSession(project.id, false)
            })

            options.append(option(
                id: "browse-files",
                title: localized("Workspace: Browse Project Files…"),
                originalTitle: "Workspace: Browse Project Files…",
                subtitle: project.name,
                leadingIcon: "doc.text.magnifyingglass"
            ) {
                handlers.browseFiles(project.id)
            })

            options.append(option(
                id: "project-commands",
                title: localized("Workspace: Project Commands…"),
                originalTitle: "Workspace: Project Commands…",
                subtitle: project.name,
                leadingIcon: "terminal"
            ) {
                handlers.openProjectCommands(project.id)
            })

            options.append(option(
                id: "assign-agent-tasks",
                title: localized("Workspace: Assign Agent Tasks…"),
                originalTitle: "Workspace: Assign Agent Tasks…",
                subtitle: project.name,
                leadingIcon: "person.2"
            ) {
                handlers.assignAgentTasks(project.id)
            })

            options.append(option(
                id: "launch-templates",
                title: localized("Workspace: Launch Templates…"),
                originalTitle: "Workspace: Launch Templates…",
                subtitle: project.name,
                leadingIcon: "play.rectangle"
            ) {
                handlers.openTemplates(project.id, nil)
            })

            options.append(option(
                id: "conversation-history",
                title: localized("Workspace: Conversation History…"),
                originalTitle: "Workspace: Conversation History…",
                subtitle: project.name,
                leadingIcon: "bubble.left.and.bubble.right"
            ) {
                handlers.openConversationHistory(project.id)
            })
        }

        // Git & Worktree cleanup actions
        if let gitDir = context.gitDirectoryPath, gitDir.hasPrefix("/") {
            options.append(option(
                id: "manage-worktrees",
                title: localized("Workspace: Manage Git Worktrees…"),
                originalTitle: "Workspace: Manage Git Worktrees…",
                subtitle: gitDir.abbreviatedPath,
                leadingIcon: "square.stack.3d.up",
                action: handlers.manageWorktrees
            ))

            options.append(option(
                id: "git-changes",
                title: localized("Workspace: View Git Changes and History"),
                originalTitle: "Workspace: View Git Changes and History",
                subtitle: gitDir.abbreviatedPath,
                leadingIcon: "arrow.triangle.branch",
                action: handlers.showGitChanges
            ))
        }

        // Snapshots
        options.append(option(
            id: "manage-snapshots",
            title: localized("Workspace: Save or Manage Snapshots…"),
            originalTitle: "Workspace: Save or Manage Snapshots…",
            leadingIcon: "square.stack.3d.up"
        ) {
            handlers.openSnapshots(nil)
        })

        for snapshot in context.snapshots {
            options.append(option(
                id: "restore-snapshot:\(snapshot.id.uuidString)",
                title: localized("Workspace: Restore Snapshot: \(snapshot.name)"),
                originalTitle: "Workspace: Restore Snapshot: \(snapshot.name)",
                subtitle: localized("\(snapshot.tabCount) tabs · \(snapshot.paneCount) panes"),
                leadingIcon: "clock.arrow.circlepath"
            ) {
                handlers.openSnapshots(snapshot.id)
            })
        }

        // Templates (apply directly into validated launch preview)
        for template in context.templates {
            options.append(option(
                id: "apply-template:\(template.id.uuidString)",
                title: localized("Workspace: Apply Template: \(template.name)"),
                originalTitle: "Workspace: Apply Template: \(template.name)",
                subtitle: "\(template.projectName) · \(localized("\(template.tabCount) tabs · \(template.serviceCount) services"))",
                leadingIcon: "play.rectangle.fill"
            ) {
                handlers.openTemplates(template.projectID, template.id)
            })
        }

        if !context.passwordInput {
            options.append(option(
                id: "send-last-command-to-agent",
                title: localized("Terminal: Send Last Command Output to Agent…"),
                originalTitle: "Terminal: Send Last Command Output to Agent…",
                leadingIcon: "sparkles",
                action: handlers.sendLastCommandOutputToAgent
            ))
        }

        return options
    }

    @MainActor
    static func options(
        for surfaceView: Ghostty.SurfaceView,
        config: Ghostty.Config
    ) -> [CommandOption] {
        guard let controller = BaseTerminalController.controller(owning: surfaceView) as? TerminalController else {
            return []
        }

        let sidebar = controller.sidebar
        var context = Context(
            sidebarAvailable: sidebar.isAvailable,
            sidebarVisible: sidebar.isVisible,
            sidebarMode: sidebar.mode,
            sessionSwitcherSymbols: config.keyboardShortcut(for: TerminalController.sessionSwitcherAction)?.keyList,
            passwordInput: surfaceView.passwordInput
        )
        guard context.workspaceAvailable else {
            return options(for: context, handlers: handlers(for: controller, surfaceView: surfaceView, gitLocation: nil))
        }

        let catalog = WorkspaceCatalog.shared
        let snapshotStore = WorkspaceSnapshotStore.shared
        let templateStore = WorkspaceTemplateStore.shared

        var openCounts: [UUID: Int] = [:]
        for terminalController in TerminalController.all {
            for surface in terminalController.surfaceTree {
                if let projectID = surface.workspaceSession.projectID {
                    openCounts[projectID, default: 0] += 1
                }
            }
        }

        context.projects = catalog.projects.map { project in
            ProjectItem(
                id: project.id,
                name: project.name,
                directoryPath: project.directory.path,
                openSessionCount: openCounts[project.id] ?? 0
            )
        }
        let projectsByID = Dictionary(uniqueKeysWithValues: catalog.projects.map { ($0.id, $0) })

        let resolvedProject = surfaceView.resolveWorkspaceProject(in: catalog)
        context.activeProject = resolvedProject.map { project in
            ProjectItem(
                id: project.id,
                name: project.name,
                directoryPath: project.directory.path,
                openSessionCount: openCounts[project.id] ?? 0
            )
        }

        let gitLocation = controller.focusedSurface === surfaceView && sidebar.current.location?.id == surfaceView.id
            ? sidebar.current.location : nil

        context.snapshots = snapshotStore.snapshots.map { snapshot in
            SnapshotItem(
                id: snapshot.id,
                name: snapshot.name,
                tabCount: snapshot.tabs.count,
                paneCount: snapshot.panes.count
            )
        }

        context.templates = templateStore.templates.compactMap { template -> TemplateItem? in
            guard let project = projectsByID[template.projectID] else { return nil }
            return TemplateItem(
                id: template.id,
                name: template.name,
                projectID: project.id,
                projectName: project.name,
                tabCount: template.layout.tabs.count,
                serviceCount: template.serviceIDs.count
            )
        }

        context.currentPWD = surfaceView.pwd
        context.gitDirectoryPath = gitLocation?.directory
        return options(
            for: context,
            handlers: handlers(for: controller, surfaceView: surfaceView, gitLocation: gitLocation)
        )
    }

    @MainActor
    private static func handlers(
        for controller: TerminalController,
        surfaceView: Ghostty.SurfaceView,
        gitLocation: WorkspaceSessionLocation?
    ) -> Handlers {
        Handlers(
            toggleSidebar: { [weak controller] in
                DispatchQueue.main.async { controller?.toggleTerminalSidebar(nil) }
            },
            switchToWorkspaceMode: { [weak controller] in
                DispatchQueue.main.async { controller?.showProjectWorkspace(nil) }
            },
            switchToCompactMode: { [weak controller] in
                DispatchQueue.main.async { controller?.showLightSidebar(nil) }
            },
            showSessionSwitcher: { [weak controller] in
                DispatchQueue.main.async { controller?.showSessionSwitcher(nil) }
            },
            showAgentOverview: { [weak controller] in
                performWorkspaceAction(in: controller) { controller in
                    controller.sidebar.overviewStart = .sessions
                    controller.sidebar.showsAgentOverview = true
                }
            },
            addProject: { [weak controller] in
                performWorkspaceAction(in: controller) { $0.sidebar.chooseDirectory() }
            },
            addCurrentDirectoryAsProject: { [weak controller, weak surfaceView] in
                performWorkspaceAction(in: controller) { controller in
                    guard let surfaceView else { return }
                    controller.sidebar.addDirectory(of: surfaceView)
                }
            },
            switchProject: { [weak controller] projectID in
                performProjectAction(projectID, in: controller) { controller, project in
                    switchToProject(project, from: controller)
                }
            },
            newSession: { [weak controller] projectID, separateWorktree in
                performProjectAction(projectID, in: controller) { controller, project in
                    controller.sidebar.newSessionRequest = .init(
                        project: project,
                        separateWorktree: separateWorktree
                    )
                }
            },
            manageWorktrees: { [weak controller] in
                DispatchQueue.main.async {
                    guard let gitLocation else { return }
                    controller?.openGitPreview(at: gitLocation, showWorktrees: true)
                }
            },
            showGitChanges: { [weak controller] in
                DispatchQueue.main.async {
                    guard let gitLocation else { return }
                    controller?.openGitPreview(at: gitLocation)
                }
            },
            openSnapshots: { [weak controller] snapshotID in
                performWorkspaceAction(in: controller) { controller in
                    controller.sidebar.toolRequest = .init(page: .snapshots(initialSelection: snapshotID))
                }
            },
            openTemplates: { [weak controller] projectID, templateID in
                performProjectAction(projectID, in: controller) { controller, project in
                    controller.sidebar.toolRequest = .init(
                        page: .templates(project, autoPreviewTemplateID: templateID)
                    )
                }
            },
            browseFiles: { [weak controller, weak surfaceView] projectID in
                performProjectAction(projectID, in: controller) { controller, project in
                    let tree = surfaceView?.workspaceCheckout?.projectID == project.id
                        ? surfaceView?.workspaceCheckout?.worktree
                        : nil
                    controller.sidebar.toolRequest = .init(page: .files(project, tree))
                }
            },
            openProjectCommands: { [weak controller, weak surfaceView] projectID in
                performProjectAction(projectID, in: controller) { controller, project in
                    let tree = surfaceView?.workspaceCheckout?.projectID == project.id
                        ? surfaceView?.workspaceCheckout?.worktree
                        : nil
                    controller.sidebar.toolRequest = .init(page: .commands(project, tree))
                }
            },
            assignAgentTasks: { [weak controller] projectID in
                performProjectAction(projectID, in: controller) { controller, project in
                    controller.sidebar.toolRequest = .init(page: .dispatch(project))
                }
            },
            openConversationHistory: { [weak controller] projectID in
                performProjectAction(projectID, in: controller) { controller, project in
                    controller.sidebar.historyProject = project
                }
            },
            toggleCommandTimeline: { [weak controller, weak surfaceView] in
                DispatchQueue.main.async {
                    guard let controller, let surfaceView, controller.focusedSurface === surfaceView else { return }
                    controller.toggleCommandTimeline()
                }
            },
            copyLastCommandOutput: { [weak surfaceView] in
                DispatchQueue.main.async { surfaceView?.copyLastCommandOutput(nil) }
            },
            sendLastCommandOutputToAgent: { [weak controller, weak surfaceView] in
                performWorkspaceAction(in: controller) { _ in surfaceView?.sendLastCommandOutputToAgent(nil) }
            }
        )
    }

    @MainActor
    private static func performWorkspaceAction(
        in controller: TerminalController?,
        action: @escaping @MainActor (TerminalController) -> Void
    ) {
        // A queued command can outlive the mode in which the palette was opened.
        DispatchQueue.main.async { [weak controller] in
            guard let controller, controller.sidebar.isAvailable, controller.sidebar.mode == .workspace else { return }
            action(controller)
        }
    }

    @MainActor
    private static func performProjectAction(
        _ projectID: UUID,
        in controller: TerminalController?,
        action: @escaping @MainActor (TerminalController, WorkspaceProject) -> Void
    ) {
        performWorkspaceAction(in: controller) { controller in
            guard let project = WorkspaceCatalog.shared.projects.first(where: { $0.id == projectID }) else { return }
            action(controller, project)
        }
    }

    @MainActor
    private static func switchToProject(_ project: WorkspaceProject, from controller: TerminalController) {
        // Prefer an open session in the current tab group, falling back to any window.
        let localTabs = controller.sidebar.windowTabs.compactMap { $0.window?.terminalController }
        let localMatch = mostRecentSession(for: project.id, in: localTabs)
        if let surface = localMatch {
            controller.sidebar.selectSession(surface)
            return
        }
        if let surface = mostRecentSession(for: project.id, in: TerminalController.all),
           let owner = BaseTerminalController.controller(owning: surface) as? TerminalController {
            owner.sidebar.selectSession(surface)
            return
        }
        controller.sidebar.openSession(in: project)
    }

    @MainActor
    private static func mostRecentSession(
        for projectID: UUID,
        in controllers: [TerminalController]
    ) -> Ghostty.SurfaceView? {
        controllers
            .flatMap { $0.surfaceTree }
            .filter { $0.workspaceSession.projectID == projectID }
            .max { lhs, rhs in
                (lhs.workspaceSession.lastFocused ?? .distantPast)
                    < (rhs.workspaceSession.lastFocused ?? .distantPast)
            }
    }

    private static func option(
        id: String,
        title: String,
        originalTitle: String,
        subtitle: String? = nil,
        symbols: [String]? = nil,
        leadingIcon: String? = nil,
        badge: String? = nil,
        action: @escaping () -> Void
    ) -> CommandOption {
        CommandOption(
            id: .workspace(id),
            title: title,
            originalTitle: title == originalTitle ? nil : originalTitle,
            subtitle: subtitle,
            symbols: symbols,
            leadingIcon: leadingIcon,
            badge: badge,
            action: action
        )
    }
}
