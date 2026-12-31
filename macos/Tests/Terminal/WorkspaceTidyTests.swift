import AppKit
import GhosttyKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceTidyTests {
    private typealias Surface = Ghostty.SurfaceView

    private func waitFor(_ step: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        try #require(condition(), "Timed out waiting for \(step)")
    }

    private func editable(_ view: Surface) -> Bool {
        var status = ghostty_timeline_status_s()
        guard let handle = view.surface else { return false }
        return ghostty_surface_timeline_status(handle, 0, &status) && status.integrated && status.editable
    }

    private func child(of view: Surface) throws -> WorkspaceProcessID {
        let shell = try #require(view.surfaceModel?.foregroundPID)
        var pid: pid_t = 0
        let count = proc_listchildpids(pid_t(shell), &pid, Int32(MemoryLayout.size(ofValue: pid)))
        try #require(count == 1)
        return try #require(WorkspaceProcessID.read(pid))
    }

    private func output(_ view: Surface) throws -> String {
        let handle = try #require(view.surface)
        let reader = try #require(ghostty_surface_output_reader_new(handle))
        defer { ghostty_output_reader_free(reader) }
        var page = ghostty_string_s()
        try #require(ghostty_output_reader_next(reader, &page))
        defer { ghostty_string_free(page) }
        return String(cString: try #require(page.ptr))
    }

    private func submit(_ line: String, in view: Surface) {
        view.surfaceModel?.sendText(line)
        view.surfaceModel?.sendKeyEvent(.init(key: .enter))
    }

    private final class AgentSurface: Ghostty.SurfaceView {
        var agent: WorkspaceAgentSession?
        override var workspaceAgent: WorkspaceAgentSession? { agent }
    }

    @MainActor
    private final class Tabs {
        let files: WorkspaceFilesFixture
        let delegate: AppDelegate
        let manager = ExpiringUndoManager()
        var tabs = [TerminalController]()

        init() throws {
            files = try WorkspaceFilesFixture()
            delegate = try #require(NSApp.delegate as? AppDelegate)
            manager.groupsByEvent = false
        }

        // Other host suites can run on the main actor during any suspension.
        func withHistory(_ action: () throws -> Void) rethrows {
            let saved = delegate.undoManager
            delegate.undoManager = manager
            defer { delegate.undoManager = saved }
            try action()
        }

        func cleanUp() {
            manager.removeAllActions(withTarget: delegate.ghostty)
            for tab in tabs { manager.removeAllActions(withTarget: tab) }
            let surfaces = tabs.flatMap { Array($0.surfaceTree) }
            for owner in TerminalController.all where owner.surfaceTree.contains(where: { surfaces.contains($0) }) {
                owner.window?.close()
            }
            files.cleanUp()
        }

        func tab(_ title: String, split: Bool = false, separate: Bool = false, agent: Bool = false) async throws -> Surface {
            let app = delegate.ghostty
            let handle = try #require(app.app)
            var config = Ghostty.SurfaceConfiguration()
            config.workingDirectory = files.root.directory.path
            config.workspaceTitle = title
            // Keep real Ghostty integration but isolate user prompt plug-ins and history.
            config.environmentVariables["GHOSTTY_ZSH_ZDOTDIR"] = files.root.directory.path
            let view: Surface
            if agent {
                let session = AgentSurface(handle, baseConfig: config)
                session.agent = try WorkspaceAgentSession(.codex, surface: session, config: &config)
                let route = try #require(config.environmentVariables[WorkspaceAgentHook.route])
                let executable = try #require(Bundle.main.executablePath)
                // Exercise the real local event channel without a networked CLI.
                try files.write("approval", """
                export \(WorkspaceAgentHook.route)=\(route)
                echo '{"hook_event_name":"PermissionRequest","tool_use_id":"example"}' | \(Ghostty.Shell.quote(executable)) +workspace-event
                """)
                view = session
            } else {
                view = Surface(handle, baseConfig: config)
            }
            var tree = SplitTree(view: view)
            if split {
                tree = try tree.inserting(view: Surface(handle, baseConfig: config), at: view, direction: .right)
            }
            let controller = TerminalController(app, withSurfaceTree: tree)
            controller.sidebar.applyLayout(mode: .workspace, visible: true, lightTabPosition: nil)
            let window = try #require(controller.window)
            controller.focusedSurfaceDidChange(to: view)
            if !separate, let parent = tabs.first?.window {
                window.tabbingIdentifier = parent.tabbingIdentifier
                try #require(parent.addTabbedWindowSafely(window, ordered: .above))
            } else {
                window.tabbingIdentifier = UUID().uuidString
            }
            tabs.append(controller)
            // Give AppKit a turn to attach each tab before opening the next PTY.
            await Task.yield()
            return view
        }
    }

    @Test func tidyFromFileMenuClosesOnlyIdleBackgroundTabs() async throws {
        let fixture = try Tabs()
        defer { fixture.cleanUp() }
        let active = try await fixture.tab("Workspace")
        let home = try #require(fixture.tabs.first)
        let window = try #require(home.window)
        let empty = try await fixture.tab("Empty shell")
        let success = try await fixture.tab("Build passed")
        let failure = try await fixture.tab("Tests failed")
        let running = try await fixture.tab("Running")
        let agent = try await fixture.tab("Waiting for approval", agent: true)
        let jobs = try await fixture.tab("Background job")
        let draft = try await fixture.tab("Draft")
        let safeSplit = try await fixture.tab("Idle split", split: true)
        let idlePanes = try #require(fixture.tabs.last?.surfaceTree)
        _ = try await fixture.tab("Mixed split", split: true)
        let mixed = try #require(fixture.tabs.last)
        let mixedDraft = try #require(Array(mixed.surfaceTree).last)
        let other = try await fixture.tab("Other window", separate: true)
        let group = try #require(window.tabGroup)
        group.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        let surfaces = fixture.tabs.flatMap { Array($0.surfaceTree) }
        try await waitFor("integrated prompts") { surfaces.allSatisfy(editable) }
        let shells = try surfaces.map { view in
            try #require(WorkspaceProcessID.read(pid_t(view.surfaceModel?.foregroundPID ?? 0)))
        }
        let project = UUID()
        success.workspaceSession.projectID = project
        failure.workspaceSession.projectID = project
        submit("sh approval", in: agent)
        submit("echo build-ok", in: success)
        submit("true", in: failure)
        submit("sleep 60", in: running)
        submit("while [[ ! -e done && $SECONDS -lt 60 ]]; do sleep 0.1; done &", in: jobs)
        draft.surfaceModel?.sendText("echo keep-this")
        mixedDraft.surfaceModel?.sendText("echo unsubmitted")
        try await waitFor("first commands") {
            agent.workspaceAgent?.status.phase == .approval && editable(agent) &&
                success.commandState.lastExitCode == 0 && editable(success) &&
                failure.commandState.lastExitCode == 0 && editable(failure) &&
                jobs.commandState.lastExitCode == 0 && editable(jobs) &&
                running.commandState.isRunning && !editable(draft) && !editable(mixedDraft)
        }
        draft.surfaceModel?.sendKeyEvent(.init(key: .a, mods: .ctrl, unshiftedCodepoint: 97))
        submit("echo test-error && false", in: failure)
        let firstJob = jobs.commandState.finishedAt
        submit("true", in: jobs)
        try await waitFor("failure and background job") {
            failure.commandState.failedExitCode == 1 && editable(failure) &&
                jobs.commandState.finishedAt != firstJob && jobs.commandState.lastExitCode == 0 && editable(jobs)
        }
        failure.commandState.markRead()
        let process = try #require(WorkspaceProcessID.read(pid_t(running.surfaceModel?.foregroundPID ?? 0)))
        let pending = try #require(agent.workspaceAgent?.status.pendingRequests.first?.id)
        let background = try child(of: jobs)
        let original = group.windows
        let file = try #require(NSApp.mainMenu?.items.compactMap(\.submenu).first {
            $0.indexOfItem(withTarget: nil, andAction: #selector(TerminalController.closeTab(_:))) >= 0
        })
        let focus = window.firstResponder
        let index = file.indexOfItem(withTarget: nil, andAction: #selector(TerminalController.tidyTerminals(_:)))
        try #require(index >= 0, "Tidy is missing from the File menu")
        let item = try #require(file.item(at: index))
        #expect(item.keyEquivalent.isEmpty)
        #expect(item.title == localized("Tidy"))
        func tidy() throws {
            // A headless test host has no key window for AppKit's responder chain.
            let originalTarget = item.target
            if !window.isKeyWindow {
                NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
                item.target = home
            }
            defer { item.target = originalTarget }
            file.update()
            try #require(!item.isHidden && item.isEnabled)
            fixture.withHistory { file.performActionForItem(at: index) }
        }
        func excluding(_ views: [Surface]) -> [NSWindow] {
            original.filter { candidate in
                !fixture.tabs.contains { tab in tab.window === candidate && views.contains { tab.surfaceTree.contains($0) } }
            }
        }
        let survivors = excluding([empty, success, safeSplit])
        let final = excluding([empty, success, safeSplit, failure, jobs])
        try tidy()
        #expect(group.windows == survivors)
        #expect(group.selectedWindow === window && window.firstResponder === focus)
        #expect(window.firstResponder === active)
        #expect(mixed.surfaceTree.isSplit && !editable(mixedDraft))
        #expect(!editable(draft))
        #expect(try output(draft).contains("echo keep-this"))
        #expect(try output(failure).contains("test-error"))
        #expect(WorkspaceProcessID.read(background.pid) == background)
        #expect(!other.processExited)
        #expect(failure.workspaceSession.projectID == project)
        #expect(agent.workspaceAgent?.status.pendingRequests.first?.id == pending)
        #expect(WorkspaceProcessID.read(process.pid) == process)
        for (view, shell) in zip(surfaces, shells) where view !== success && view !== empty && !idlePanes.contains(view) {
            #expect(WorkspaceProcessID.read(shell.pid) == shell)
        }
        try tidy()
        #expect(group.windows == survivors)
        submit("true", in: failure)
        // Let the job exit without changing the foreground command result.
        try fixture.files.write("done", "")
        try await waitFor("retry and job completion") {
            failure.commandState.lastExitCode == 0 && editable(failure) &&
                WorkspaceProcessID.read(background.pid) != background && editable(jobs)
        }
        #expect(group.windows == survivors)
        try tidy()
        #expect(group.windows == final)
        #expect(WorkspaceProcessID.read(background.pid) != background)
        submit("echo focus-ok", in: active)
        try await waitFor("input after Tidy") { active.commandState.lastExitCode == 0 && editable(active) }
    }

    @Test(arguments: [true, false])
    func rechecksEveryPaneAndLimitsRedoToUnchangedRestorations(selectRestored: Bool) async throws {
        let fixture = try Tabs()
        defer { fixture.cleanUp() }
        let active = try await fixture.tab("Active")
        let home = try #require(fixture.tabs.first)
        let window = try #require(home.window)
        #expect(!home.canTidyTerminals)
        let draft = try await fixture.tab("New input")
        let changed = try await fixture.tab("New success")
        let protected = try await fixture.tab("Protected")
        let composing = try await fixture.tab("IME")
        let confirmation = try await fixture.tab("Read-only")
        _ = try await fixture.tab("Changed split")
        let changedTab = try #require(fixture.tabs.last)
        let incoming = try await fixture.tab("Source", separate: true)
        let source = try #require(fixture.tabs.last)
        let moved = try await fixture.tab("Moved")
        let movedWindow = try #require(fixture.tabs.last?.window)
        let unchanged = try await fixture.tab("Unchanged")
        let unchangedWindow = try #require(fixture.tabs.last?.window)
        let safe = try await fixture.tab("Idle")
        let safeWindow = try #require(fixture.tabs.last?.window)
        let group = try #require(window.tabGroup)
        group.selectedWindow = window
        try await waitFor("prompts") { fixture.tabs.allSatisfy { $0.surfaceTree.allSatisfy(editable) } }
        home.sidebar.setMode(.light)
        #expect(!home.canTidyTerminals)
        home.sidebar.setMode(.workspace)
        home.sidebar.setVisible(false)
        let pass = try #require(WorkspaceTidy(home))
        movedWindow.moveTabToNewWindow(nil)
        let added = try await fixture.tab("New tab")
        group.selectedWindow = window
        submit("true", in: changed)
        try await waitFor("new execution and new tab") {
            editable(added) && changed.commandState.lastExitCode == 0 && editable(changed)
        }
        source.surfaceTree = .init()
        changedTab.surfaceTree = try changedTab.surfaceTree.inserting(
            view: incoming, at: #require(changedTab.surfaceTree.first), direction: .right
        )
        confirmation.toggleReadonly(nil)
        try #require(confirmation.needsConfirmQuit)
        protected.passwordInput = true
        composing.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0),
                                replacementRange: NSRange(location: NSNotFound, length: 0))
        let before = group.windows
        draft.surfaceModel?.sendText("pending")
        fixture.withHistory { pass.perform() }
        #expect(group.windows == before.filter { $0 !== safeWindow && $0 !== unchangedWindow })
        #expect(group.selectedWindow === window)
        #expect(movedWindow.tabGroup !== group && !moved.processExited)
        #expect(composing.hasMarkedText())
        #expect(!active.processExited)
        let manager = fixture.manager
        try #require(manager.canUndo)
        fixture.withHistory { manager.undo() }
        try await waitFor("restored tab") {
            group.windows.count == before.count && group.selectedWindow === window && group.windows.contains {
                ($0.windowController as? TerminalController)?.surfaceTree.contains(safe) == true
            }
        }
        let restored = group.windows
        let selected = try #require(restored.first {
            ($0.windowController as? TerminalController)?.surfaceTree.contains(safe) == true
        })
        if selectRestored { selected.makeKeyAndOrderFront(nil) }
        let unchangedTab = try #require(restored.first {
            ($0.windowController as? TerminalController)?.surfaceTree.contains(unchanged) == true
        })
        submit("sleep 30", in: safe)
        try await waitFor("new work") { safe.commandState.isRunning }
        let expectedSelection = selectRestored ? selected : window
        try #require(group.selectedWindow === expectedSelection)
        try #require(manager.canRedo)
        fixture.withHistory { manager.redo() }
        #expect(group.windows == restored.filter { $0 !== unchangedTab })
        #expect(group.selectedWindow === expectedSelection)
        #expect(safe.commandState.isRunning)
    }

    @Test func redoSurvivesClosingAndRestoringTheInitiatingTab() async throws {
        let fixture = try Tabs()
        defer { fixture.cleanUp() }
        let active = try await fixture.tab("Active")
        let home = try #require(fixture.tabs.first)
        let window = try #require(home.window)
        let idle = try await fixture.tab("Idle")
        let remaining = try await fixture.tab("Remaining")
        let group = try #require(window.tabGroup)
        group.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        try await waitFor("idle shells") { [active, idle, remaining].allSatisfy(editable) }
        remaining.surfaceModel?.sendText("keep")
        try await waitFor("draft") { !editable(remaining) }
        let manager = fixture.manager
        fixture.withHistory { home.tidyTerminals(nil) }
        try #require(group.windows.count == 2)
        fixture.withHistory {
            manager.beginUndoGrouping()
            home.closeTabImmediately()
            manager.endUndoGrouping()
            manager.undo()
        }
        let replacement = try #require(TerminalController.controller(owning: active)?.window)
        try #require(replacement !== window && replacement.tabGroup === group)
        fixture.withHistory { manager.undo() }
        try #require(group.windows.count == 3)
        try #require(manager.canRedo)
        try await waitFor("original selection") { group.selectedWindow === replacement }
        fixture.withHistory { manager.redo() }
        #expect(group.windows.count == 2 && group.selectedWindow === replacement)
        #expect(TerminalController.controller(owning: idle) == nil)
        #expect(!editable(remaining))
    }

    @Test func reparentedJobStillOwnsItsTerminalUntilItExits() async throws {
        let fixture = try Tabs()
        defer { fixture.cleanUp() }
        _ = try await fixture.tab("Active")
        let home = try #require(fixture.tabs.first)
        let window = try #require(home.window)
        let view = try await fixture.tab("Reparented job")
        let group = try #require(window.tabGroup)
        group.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        try await waitFor("idle shell") { editable(view) }
        let shell = pid_t(try #require(view.surfaceModel?.foregroundPID))
        submit("sh -c 'sleep 30 </dev/null >/dev/null 2>&1 & echo $! > job.pid'", in: view)
        try await waitFor("intermediate shell exit") { view.commandState.lastExitCode == 0 && editable(view) }
        let file = fixture.files.root.directory.appendingPathComponent("job.pid")
        let contents = try String(contentsOf: file, encoding: .utf8)
        let pid = try #require(pid_t(contents.trimmingCharacters(in: .whitespacesAndNewlines)))
        let job = try #require(WorkspaceProcessID.read(pid))
        defer { if WorkspaceProcessID.read(pid) == job { kill(pid, SIGTERM) } }
        try #require(getsid(pid) == getsid(shell) && getsid(shell) > 1)
        var child: pid_t = 0
        let size = Int32(MemoryLayout.size(ofValue: child))
        try #require(proc_listchildpids(shell, &child, size) == 0)
        let original = group.windows
        fixture.withHistory { home.tidyTerminals(nil) }
        try #require(group.windows == original)
        #expect(WorkspaceProcessID.read(pid) == job)
        try #require(kill(pid, SIGTERM) == 0)
        try await waitFor("job exit") { WorkspaceProcessID.read(pid) != job }
        fixture.withHistory { home.tidyTerminals(nil) }
        #expect(group.windows == [window])
    }

    @Test(arguments: [true, false])
    func hoveringProjectTidiesOnlyWholeTabsInThatProject(removeProject: Bool) async throws {
        let fixture = try Tabs()
        defer { fixture.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(fixture.files.root.directory)
        let other = UUID()
        let active = try await fixture.tab("Selected")
        let home = try #require(fixture.tabs.first)
        let window = try #require(home.window)
        let idle = try await fixture.tab("Project split", split: true)
        let eligible = try #require(fixture.tabs.last)
        let eligibleWindow = try #require(eligible.window)
        for pane in eligible.surfaceTree { pane.workspaceSession.projectID = project.id }
        let mixed = try await fixture.tab("Mixed", split: true)
        mixed.workspaceSession.projectID = project.id
        let outside = try await fixture.tab("Other project")
        outside.workspaceSession.projectID = other
        _ = try await fixture.tab("Ungrouped")
        let group = try #require(window.tabGroup)
        group.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        home.sidebar.refresh()
        try await waitFor("idle shells") { fixture.tabs.allSatisfy { $0.surfaceTree.allSatisfy(editable) } }
        let original = group.windows
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: home.sidebar, catalog: catalog)
            .interfaceLanguage()
            .frame(width: 236, height: 400)
            .environment(\.sidebarRowSize, .medium))
        let probe = ControlFeedbackProbe(host: host)
        let panel = probe.show()
        defer { panel.close() }
        let row: CGFloat = home.sidebar.usesGlass ? 47 : 51
        let button: CGFloat = home.sidebar.usesGlass ? 146 : 155
        try probe.hover(true, x: 55, y: row)
        host.layoutSubtreeIfNeeded()
        try probe.hover(true, x: button, y: row)
        host.layoutSubtreeIfNeeded()
        try probe.send(.leftMouseDown, x: button, y: row)
        try fixture.withHistory { try probe.send(.leftMouseUp, x: button, y: row) }
        try #require(group.windows == original.filter { $0 !== eligibleWindow })
        #expect(group.selectedWindow === window && window.firstResponder === active)
        #expect(home.sidebar.newSessionRequest == nil)
        #expect(catalog.projects.first?.isCollapsed == false)
        fixture.withHistory { fixture.manager.undo() }
        try await waitFor("project tab restored") {
            group.windows.count == original.count && group.selectedWindow === window
        }
        if removeProject {
            catalog.remove(project.id)
        } else {
            idle.workspaceSession.projectID = other
        }
        try #require(fixture.manager.canRedo)
        fixture.withHistory { fixture.manager.redo() }
        #expect(group.windows.count == original.count)
        #expect(!idle.processExited)
    }

    @Test func ungroupedTidyPreservesProjectSessionsWhenCatalogIsUnreadable() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("broken".utf8), forKey: "TerminalWorkspaceProjects")
        let catalog = WorkspaceCatalog(defaults: defaults)
        try #require(catalog.storageError != nil)
        let ungrouped = WorkspaceTidy.Scope.section(id: nil, catalog: catalog)
        let restored = WorkspaceSession(projectID: UUID())
        #expect(!ungrouped.includes(restored))
        #expect(ungrouped.includes(WorkspaceSession()))
        #expect(WorkspaceTidy.Scope.all.includes(restored))
    }

    @Test func ungroupedTidyChecksEverySplitAndRechecksMembershipOnRedo() async throws {
        let fixture = try Tabs()
        defer { fixture.cleanUp() }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let catalog = WorkspaceCatalog(defaults: defaults)
        let project = try catalog.add(fixture.files.root.directory)
        catalog.setCollapsed(true, for: project.id)
        let active = try await fixture.tab("Selected")
        let home = try #require(fixture.tabs.first)
        let window = try #require(home.window)
        let idle = try await fixture.tab("Ungrouped", split: true)
        let idleWindow = try #require(fixture.tabs.last?.window)
        let orphan = try await fixture.tab("Removed project")
        orphan.workspaceSession.projectID = UUID()
        let orphanWindow = try #require(fixture.tabs.last?.window)
        let mixed = try await fixture.tab("Mixed", split: true)
        mixed.workspaceSession.projectID = project.id
        let grouped = try await fixture.tab("Project")
        grouped.workspaceSession.projectID = project.id
        let group = try #require(window.tabGroup)
        group.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        home.sidebar.refresh()
        try await waitFor("idle shells") { fixture.tabs.allSatisfy { $0.surfaceTree.allSatisfy(editable) } }
        let original = group.windows
        let host = NSHostingView(rootView: TerminalWorkspaceView(model: home.sidebar, catalog: catalog)
            .interfaceLanguage()
            .environment(\.accessibilityEnabled, true)
            .environment(\.sidebarRowSize, .medium)
            .frame(width: 236, height: 400))
        let probe = ControlFeedbackProbe(host: host)
        let panel = probe.show()
        defer { panel.close() }
        // The collapsed project leaves one header above Ungrouped.
        let row: CGFloat = home.sidebar.usesGlass ? 81 : 89
        let button: CGFloat = home.sidebar.usesGlass ? 206 : 215
        let point = panel.convertPoint(toScreen: host.convert(CGPoint(x: 45, y: row), to: nil))
        let title = try #require(host.accessibilityHitTest(point) as AnyObject?)
        let name = localized("Ungrouped")
        let actions = title.accessibilityCustomActions?() ?? []
        #expect(actions.contains { $0.name == localized("Tidy terminals in \(name)") })
        let region = CGRect(x: button - 11, y: row - 11, width: 22, height: 22)
        let hidden = try probe.snapshot(in: region)
        try probe.hover(true, x: 45, y: row)
        try probe.wait("Expected the Tidy icon on the Ungrouped header") {
            try !probe.changedBounds(from: hidden, to: probe.snapshot(in: region)).isNull
        }
        try probe.move(x: button, y: row)
        try probe.send(.leftMouseDown, x: button, y: row)
        try fixture.withHistory { try probe.send(.leftMouseUp, x: button, y: row) }
        #expect(group.selectedWindow === window && window.firstResponder === active)
        if UserDefaults.standard.bool(forKey: WorkspaceOverview.hideOutputKey) {
            #expect(group.windows == original)
            #expect(!fixture.manager.canUndo)
            return
        }
        try #require(group.windows == original.filter { $0 !== idleWindow && $0 !== orphanWindow })
        fixture.withHistory { fixture.manager.undo() }
        try await waitFor("ungrouped tabs restored") {
            group.windows.count == original.count && group.selectedWindow === window
        }
        idle.workspaceSession.projectID = project.id
        let restored = try #require(TerminalController.controller(owning: orphan)?.window)
        let beforeRedo = group.windows
        try #require(fixture.manager.canRedo)
        fixture.withHistory { fixture.manager.redo() }
        #expect(group.windows == beforeRedo.filter { $0 !== restored })
        #expect(!idle.processExited)
    }

    @Test func parseErrorsAndPendingInputInvalidatePriorSuccess() async throws {
        let fixture = try Tabs()
        defer { fixture.cleanUp() }
        _ = try await fixture.tab("Active")
        let home = try #require(fixture.tabs.first)
        let window = try #require(home.window)
        let initial = try await fixture.tab("First parse error")
        let retry = try await fixture.tab("Success then parse error")
        let typing = try await fixture.tab("Typeahead")
        let alternate = try await fixture.tab("Alternate screen")
        let group = try #require(window.tabGroup)
        group.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        let original = group.windows
        let pending = try #require(typing.window)
        let shells = [initial, retry, typing, alternate]
        try await waitFor("shell prompts") { shells.allSatisfy(editable) }
        submit("true", in: retry)
        // Hold the foreground command and the next character's echo independently.
        // zselect runs inside zsh so no child process masks the pending input.
        submit("""
        zmodload zsh/zselect
        hold() { : > waiting; while [[ ! -f release && $SECONDS -lt 40 ]]; do zselect -t 2; done }
        delayed() { : > entered; while [[ ! -f echo-now && $SECONDS -lt 40 ]]; do zselect -t 2; done; zle self-insert }
        zle -N delayed; bindkey x delayed; hold; true
        """, in: typing)
        submit(#"printf '\e[?1049h\e]133;C\a\e]133;D;0\a\e[?1049l'"#, in: alternate)
        let waiting = fixture.files.root.directory.appendingPathComponent("waiting")
        try await waitFor("command start and return from alternate screen") {
            FileManager.default.fileExists(atPath: waiting.path) &&
                typing.commandState.isRunning && retry.commandState.lastExitCode == 0 && editable(retry) &&
                alternate.commandState.submissions >= 2 && editable(alternate)
        }
        typing.surfaceModel?.sendKeyEvent(.init(key: .x, text: "x", unshiftedCodepoint: 120))
        try fixture.files.write("release", "")
        submit("echo )", in: initial)
        submit("echo )", in: retry)
        let entered = fixture.files.root.directory.appendingPathComponent("entered")
        try await waitFor("empty prompts after parse errors and before key echo") {
            FileManager.default.fileExists(atPath: entered.path) && shells.allSatisfy(editable) &&
                [initial, retry].allSatisfy { (try? output($0).contains("parse error")) == true }
        }
        fixture.withHistory { home.tidyTerminals(nil) }
        #expect(group.windows == original)
        try fixture.files.write("echo-now", "")
        try await waitFor("draft echo") { !editable(typing) }
        for view in [initial, retry, alternate] { submit("true", in: view) }
        try await waitFor("new primary screen successes") {
            initial.commandState.submissions == 1 && retry.commandState.submissions == 2 &&
                alternate.commandState.submissions >= 3 && [initial, retry, alternate].allSatisfy {
                    $0.commandState.lastExitCode == 0 && editable($0)
                }
        }
        fixture.withHistory { home.tidyTerminals(nil) }
        #expect(group.windows == original.filter { $0 === window || $0 === pending })
    }

    @Test func menuFollowsInterfaceLanguage() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let language = InterfaceLanguageStore(defaults: defaults, systemLanguages: ["en"])
        let translator = InterfaceLanguageMenu(store: language)
        let item = NSMenuItem(title: "Tidy", action: #selector(TerminalController.tidyTerminals(_:)), keyEquivalent: "")
        translator.register(item)
        #expect(item.title == "Tidy")
        language.select(.simplifiedChinese)
        #expect(item.title == "整理终端")
        language.select(.traditionalChinese)
        #expect(item.title == "整理終端")
        language.select(.english)
        #expect(item.title == "Tidy")
    }

    @Test func stoppedJobAndNestedShellSurviveWhileTransferredLittleTerminalIsEligible() async throws {
        let fixture = try Tabs()
        defer { fixture.cleanUp() }
        _ = try await fixture.tab("Workspace")
        let home = try #require(fixture.tabs.first)
        let window = try #require(home.window)
        window.makeKeyAndOrderFront(nil)
        let stopped = try await fixture.tab("Stopped")
        let nested = try await fixture.tab("Nested shell")
        let group = try #require(window.tabGroup)
        group.selectedWindow = window
        let tasks = LittleTasks.shared
        tasks.didFocus(window)
        let little = tasks.create(home.ghostty, directory: fixture.files.root.directory.path)
        defer { little.window?.close() }
        little.animateIn()
        let view = try #require(little.surfaceTree.first)
        try await waitFor("initial prompts") { editable(stopped) && editable(nested) && little.execution.safeToRelease }
        let shell = try #require(nested.surfaceModel?.foregroundPID)
        submit("sleep 60 & job=$!; kill -STOP $job", in: stopped)
        submit("zsh -f", in: nested)
        try await waitFor("stopped job and nested shell") {
            stopped.commandState.lastExitCode == 0 && editable(stopped) &&
                nested.surfaceModel?.foregroundPID != shell && nested.commandState.isRunning
        }
        let job = try child(of: stopped)
        defer { submit("kill -CONT $job; kill $job", in: stopped) }
        let original = group.windows
        fixture.withHistory { home.tidyTerminals(nil) }
        #expect(group.windows == original)
        #expect(!fixture.manager.canUndo)
        #expect(little.surfaceTree.first === view && !view.processExited)
        tasks.didFocus(window)
        tasks.transfer(little)
        defer { (view.window?.windowController as? TerminalController)?.window?.close() }
        try await waitFor("transfer") {
            !tasks.windows.contains(little) && view.window?.tabGroup === group
        }
        group.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        try #require(group.windows.count == original.count + 1)
        fixture.withHistory { home.tidyTerminals(nil) }
        #expect(group.windows == original)
        #expect(WorkspaceProcessID.read(job.pid) == job)
        #expect(!nested.processExited && nested.surfaceModel?.foregroundPID != shell)
    }
}
