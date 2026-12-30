import Foundation
import Testing
@testable import Ghostty

@Suite
struct WorkspaceCommandPaletteTests {
    @Test(arguments: [TerminalSidebarMode.light, .workspace])
    func timelineIsAvailableWithTheSidebarClosed(mode: TerminalSidebarMode) {
        let context = WorkspaceCommandPalette.Context(
            sidebarAvailable: true, sidebarVisible: false, sidebarMode: mode,
            sessionSwitcherSymbols: nil, passwordInput: false
        )
        let options = WorkspaceCommandPalette.options(for: context, handlers: .init())
        #expect(options.filteredAndSorted(query: "command timeline").contains { $0.id == .workspace("command-timeline") })
    }

    @Test
    func buildsAllCoreWorkspaceActionsAndRoutesHandlers() {
        let projectA = WorkspaceCommandPalette.ProjectItem(
            id: UUID(),
            name: "ghostty",
            directoryPath: "/tmp/ghostty",
            openSessionCount: 2
        )
        let projectB = WorkspaceCommandPalette.ProjectItem(
            id: UUID(),
            name: "backend",
            directoryPath: "/tmp/backend",
            openSessionCount: 0
        )
        let snapshot = WorkspaceCommandPalette.SnapshotItem(
            id: UUID(),
            name: "Release Prep",
            tabCount: 3,
            paneCount: 5
        )
        let template = WorkspaceCommandPalette.TemplateItem(
            id: UUID(),
            name: "Full Stack",
            projectID: projectA.id,
            projectName: projectA.name,
            tabCount: 2,
            serviceCount: 1
        )

        let context = WorkspaceCommandPalette.Context(
            sidebarAvailable: true,
            sidebarVisible: true,
            sidebarMode: .workspace,
            sessionSwitcherSymbols: ["⌘", "P"],
            passwordInput: false,
            currentPWD: "/tmp/scratch",
            gitDirectoryPath: "/tmp/ghostty",
            activeProject: projectA,
            projects: [projectA, projectB],
            snapshots: [snapshot],
            templates: [template]
        )

        var switchedProject: UUID?
        var createdWorktree: (UUID, Bool)?
        var restoredSnapshot: UUID?
        var appliedTemplate: (UUID, UUID?)?
        var switchedToCompact = false
        var managedWorktrees = false
        var copiedLastOutput = false

        let handlers = WorkspaceCommandPalette.Handlers(
            switchToCompactMode: { switchedToCompact = true },
            switchProject: { switchedProject = $0 },
            newSession: { createdWorktree = ($0, $1) },
            manageWorktrees: { managedWorktrees = true },
            openSnapshots: { restoredSnapshot = $0 },
            openTemplates: { appliedTemplate = ($0, $1) },
            copyLastCommandOutput: { copiedLastOutput = true }
        )

        let options = WorkspaceCommandPalette.options(for: context, handlers: handlers)

        func find(_ id: String) -> CommandOption? {
            options.first { $0.id == .workspace(id) }
        }

        // Mode switch
        #expect(find("mode-compact") != nil)
        #expect(find("mode-workspace") == nil)
        #expect(find("agent-overview") != nil)
        #expect(find("send-last-command-to-agent") != nil)
        find("mode-compact")?.action()
        #expect(switchedToCompact)

        // Add current directory shown because /tmp/scratch is not a registered project
        #expect(find("add-current-dir") != nil)

        // Switch project with open session count badge
        let switchA = find("switch-project:\(projectA.id.uuidString)")
        #expect(switchA?.badge == "2")
        switchA?.action()
        #expect(switchedProject == projectA.id)

        let switchB = find("switch-project:\(projectB.id.uuidString)")
        #expect(switchB?.badge == nil)

        // New Git worktree session
        find("new-worktree-session")?.action()
        #expect(createdWorktree?.0 == projectA.id)
        #expect(createdWorktree?.1 == true)

        // Manage Git worktrees
        find("manage-worktrees")?.action()
        #expect(managedWorktrees)

        // Restore specific snapshot directly
        find("restore-snapshot:\(snapshot.id.uuidString)")?.action()
        #expect(restoredSnapshot == snapshot.id)

        // Apply specific template directly
        find("apply-template:\(template.id.uuidString)")?.action()
        #expect(appliedTemplate?.0 == projectA.id)
        #expect(appliedTemplate?.1 == template.id)

        // Command block copy
        find("copy-last-command-output")?.action()
        #expect(copiedLastOutput)

        // Searchability by English keywords via CommandPalette filter
        #expect(!options.filteredAndSorted(query: "worktree").isEmpty)
        #expect(!options.filteredAndSorted(query: "Release Prep").isEmpty)
        #expect(!options.filteredAndSorted(query: "Full Stack").isEmpty)
        #expect(!options.filteredAndSorted(query: "compact").isEmpty)
    }

    @Test(arguments: [true, false], [true, false])
    func limitsActionsOutsideWorkspace(sidebarAvailable: Bool, passwordInput: Bool) {
        let project = WorkspaceCommandPalette.ProjectItem(
            id: UUID(),
            name: "ghostty",
            directoryPath: "/tmp/ghostty",
            openSessionCount: 1
        )
        // Even a previously populated workspace must not leak into a compact or unavailable sidebar.
        let context = WorkspaceCommandPalette.Context(
            sidebarAvailable: sidebarAvailable,
            sidebarVisible: false,
            sidebarMode: sidebarAvailable ? .light : .workspace,
            sessionSwitcherSymbols: nil,
            passwordInput: passwordInput,
            currentPWD: "/tmp/scratch",
            gitDirectoryPath: project.directoryPath,
            activeProject: project,
            projects: [project],
            snapshots: [.init(id: UUID(), name: "Snapshot", tabCount: 1, paneCount: 1)],
            templates: [.init(
                id: UUID(), name: "Template", projectID: project.id, projectName: project.name,
                tabCount: 1, serviceCount: 0
            )]
        )

        let options = WorkspaceCommandPalette.options(for: context, handlers: .init())
        var expected: Set<CommandOption.ID> = []
        if sidebarAvailable {
            expected = [.workspace("toggle-sidebar"), .workspace("mode-workspace"), .workspace("quick-switch-session")]
        }
        if !passwordInput {
            expected.insert(.workspace("copy-last-command-output"))
            expected.insert(.workspace("command-timeline"))
        }
        #expect(Set(options.map(\.id)) == expected)
    }

    @Test
    func hidesSensitiveAndUnavailableContextActions() {
        let project = WorkspaceCommandPalette.ProjectItem(
            id: UUID(),
            name: "ghostty",
            directoryPath: "/tmp/ghostty",
            openSessionCount: 1
        )
        let context = WorkspaceCommandPalette.Context(
            sidebarAvailable: true,
            sidebarVisible: false,
            sidebarMode: .workspace,
            sessionSwitcherSymbols: nil,
            passwordInput: true,
            currentPWD: "/tmp/ghostty",
            gitDirectoryPath: nil,
            activeProject: nil,
            projects: [project],
            snapshots: [],
            templates: []
        )

        let options = WorkspaceCommandPalette.options(for: context, handlers: .init())
        let ids = Set(options.map(\.id))

        #expect(ids.contains(.workspace("mode-compact")))
        #expect(!ids.contains(.workspace("add-current-dir")))
        #expect(!ids.contains(.workspace("copy-last-command-output")))
        #expect(!ids.contains(.workspace("send-last-command-to-agent")))
        #expect(!ids.contains(.workspace("manage-worktrees")))
        #expect(!ids.contains(.workspace("new-worktree-session")))
    }
}
