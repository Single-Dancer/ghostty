import AppKit
import GhosttyKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
@Suite(.serialized, .enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct LittleTerminalTests {
    @Test func toggleBindingTargetsTheMostRecentLittleTerminal() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let tasks = LittleTasks.shared
        let first = tasks.create(app)
        first.animateIn()
        defer { first.window?.close() }
        let recent = tasks.create(app)
        recent.animateIn()
        defer { recent.window?.close() }
        let surface = try #require(recent.surfaceTree.first?.surface)
        let action = "toggle_little_terminal"
        let count = tasks.windows.count
        try #require(ghostty_surface_binding_action(surface, action, UInt(action.utf8.count)))
        #expect(!recent.visible)
        try #require(ghostty_surface_binding_action(surface, action, UInt(action.utf8.count)))
        #expect(recent.visible)
        #expect(tasks.windows.count == count)
        #expect(recent.surfaceTree.first?.surface == surface)
    }

    // AppKit can keep a closed window's surface alive beyond the end of the test.
    private static let layoutApp = Result {
        let settings = try TemporaryConfig("")
        return Ghostty.App(configPath: settings.temporaryFile.path)
    }

    @Test func consecutiveWindowsOpenCenteredAtFourByThree() throws {
        let app = try Self.layoutApp.get()
        let sizes = LittleTerminalScreenStateCache()
        var config = Ghostty.SurfaceConfiguration()
        config.command = "/bin/sleep 60"
        config.workingDirectory = "/private/tmp"

        for _ in 0..<2 {
            let controller = LittleTerminalController(app, baseConfig: config, sizes: sizes)
            controller.animateIn()
            let panel = try #require(controller.window)
            defer { panel.close() }
            let area = try #require(panel.screen).visibleFrame
            let frame = panel.frame
            #expect(frame.width * 3 == frame.height * 4)
            #expect(abs(frame.midX - area.midX) <= 1)
            #expect(abs(frame.midY - area.midY) <= 1)
            #expect(area.contains(frame))
        }
    }

    @Test func transferButtonHasClearanceInTheTitlebar() throws {
        let controller = LittleTerminalController(try Self.layoutApp.get())
        let window = try #require(controller.window)
        defer { window.close() }
        let close = try #require(window.standardWindowButton(.closeButton))
        let zoom = try #require(window.standardWindowButton(.zoomButton))
        let bar = try #require(close.superview)
        let button = try littleTerminalTransferButton(in: window)
        let longPath = "/projects" + String(repeating: "/directory", count: 10)

        for size in [NSSize(width: 320, height: 240), NSSize(width: 736, height: 552)] {
            window.setFrame(NSRect(origin: .zero, size: size), display: true)
            for path in ["/tmp", longPath] {
                controller.setDirectoryTitle(path)
                window.layoutIfNeeded()
                #expect(window.frame.size == size)
                #expect(bar.bounds.width == size.width)
                // AppKit's hidden window title has the same string as the directory label.
                let title = try #require(bar.subviews.compactMap { $0 as? NSTextField }.first {
                    $0.stringValue == path && !$0.isHiddenOrHasHiddenAncestor
                })
                let alignment = title.alignmentRect(forFrame: title.frame)
                let frame = button.convert(button.bounds, to: bar)
                #expect(alignment.width > 0)
                if path != longPath {
                    #expect(alignment.width >= title.intrinsicContentSize.width - 1)
                }
                #expect(alignment.minX >= zoom.frame.maxX + 8)
                #expect(alignment.maxX + 8 <= frame.minX)
                #expect(abs(bar.bounds.maxX - frame.maxX - 12) <= 1)
                #expect(abs(frame.midY - close.frame.midY) <= 1)
                #expect(frame.width >= button.intrinsicContentSize.width - 1)
            }
        }
    }

    @Test func temporaryWindowHasNormalControlsAndOneTerminal() throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller = LittleTerminalController(app)
        controller.animateIn()
        let window = try #require(controller.window)
        defer { window.close() }
        #expect(window.styleMask.contains(.titled))
        #expect(window.styleMask.contains(.closable))
        #expect(!window.styleMask.contains(.nonactivatingPanel))
        let surface = try #require(controller.surfaceTree.first)
        controller.animateIn()
        #expect(controller.surfaceTree.first === surface)
        #expect(!controller.surfaceTree.isSplit)
    }
}

@MainActor
struct LittleTaskHistoryTests {
    @Test func littleTerminalSettingsReachTheWindow() throws {
        let config = try TemporaryConfig("""
        little-terminal-size = 60%,420px
        little-terminal-screen = mouse
        little-terminal-space-behavior = remain
        """)
        #expect(config.littleTerminalScreen == .mouse)
        #expect(config.littleTerminalSpaceBehavior == .remain)
        let size = config.littleTerminalSize
        #expect(size.calculate(screenDimensions: .init(width: 1000, height: 800)) == .init(width: 600, height: 420))
        #expect(size.calculate(screenDimensions: .init(width: 800, height: 1000)) == .init(width: 420, height: 600))
    }

    @Test func evictionNeverRemovesTheCurrentSessionOrReassignsItsActions() throws {
        let tasks = LittleTasks()
        let session = UUID()
        let failure = LittleTask(id: UUID(), session: session, commandID: 1, start: Date(), state: .failed(7))
        tasks.update(failure)
        tasks.archive(failure)
        tasks.archive(failure)
        #expect(tasks.rows.count == 1)
        for index in 2...101 {
            tasks.archive(.init(id: UUID(), session: UUID(), commandID: UInt64(index), start: Date(), state: .succeeded))
        }
        #expect(tasks.history.count == 100)
        #expect(!tasks.history.contains(failure))
        #expect(tasks.rows.contains(failure))
        let retry = LittleTask(id: UUID(), session: session, commandID: 2, start: Date(), state: .running)
        tasks.update(retry)
        #expect(!tasks.rows.contains(failure))
        #expect(tasks.rows.first == retry)
    }

    @Test func taskFiltersAreWindowLocalAndCannotSearchProtectedFields() {
        let first = WorkspaceServicePage()
        let second = WorkspaceServicePage()
        let task = LittleTask(id: UUID(), session: UUID(), commandID: 1, start: Date(), state: .running,
                              command: "serve", directory: "/tmp/fixture", ports: [7452])
        first.source = .temporary
        for needle in ["serve", "fixture", "7452", ":7452"] {
            first.search = needle
            #expect(first.includes(task, hidden: false))
            #expect(!first.includes(task, hidden: true))
        }
        first.source = .ended
        #expect(!first.includes(task, hidden: false))
        #expect(second.includes(task, hidden: false))
        first.source = .services
        #expect(!first.includes(task, hidden: false))
    }

    @Test func explicitBindingsOverrideLittleTerminalDefaults() throws {
        let config = try TemporaryConfig("""
        keybind = super+n=new_window
        keybind = super+o=ignore
        keybind = super+alt+o=move_to_workspace
        """)
        #expect(config.keyboardShortcut(for: "new_little_terminal") == nil)
        #expect(config.keyboardShortcut(for: "new_window") == .init("n", modifiers: [.command]))
        #expect(config.keyboardShortcut(for: "move_to_workspace") == .init("o", modifiers: [.command, .option]))
    }
}

extension LittleTerminalTests {
    private func waitFor(_ step: String, _ condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        try #require(condition(), "Timed out waiting for \(step)")
    }

    @Test func failureAndRetryKeepSeparateResultsAndOnlyReleaseAnIdleShell() async throws {
        let files = try WorkspaceFilesFixture()
        defer { files.cleanUp() }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let tasks = LittleTasks.shared
        let controller = tasks.create(app, directory: files.root.directory.path)
        controller.animateIn()
        let window = try #require(controller.window)
        defer { window.close() }
        // Other suites can take key focus while we await the PTY. Pin only
        // across awaits so each explicit hide still exercises normal release.
        let originalLevel = window.level
        window.level = .floating
        let session = controller.sessionID
        try await waitFor("integrated prompt") { controller.execution.safeToRelease }
        let group = try #require(controller.surfaceTree.first?.surfaceModel?.foregroundPID)
        let shell = try #require(WorkspaceProcessID.read(pid_t(group)))
        func type(_ text: String) {
            controller.surfaceTree.first?.surfaceModel?.sendText(text)
        }
        func submit() {
            controller.surfaceTree.first?.surfaceModel?.sendKeyEvent(.init(key: .enter))
        }

        type("echo failed-marker && false")
        try await waitFor("draft") { tasks.current[session]?.state == .draft }
        window.level = originalLevel
        controller.toggle()
        #expect(!controller.execution.safeToRelease)
        controller.animateIn()
        window.level = .floating
        submit()
        try await waitFor("failure") { tasks.current[session]?.state == .failed(1) }
        let original = try #require(tasks.current[session])
        #expect(original.output?.contains("failed-marker") == true)
        window.level = originalLevel
        controller.toggle()
        #expect(!controller.execution.safeToRelease)
        controller.animateIn()
        window.level = .floating
        #expect(WorkspaceProcessID.read(shell.pid) == shell)
        controller.surfaceTree.first?.passwordInput = true
        #expect(tasks.current[session]?.state == .hidden)
        #expect(tasks.current[session]?.directory == nil)
        controller.surfaceTree.first?.passwordInput = false
        type("echo retry-marker")
        submit()
        try await waitFor("retry") {
            guard let result = tasks.current[session], result.commandID != nil else { return false }
            return result.id != original.id && result.state != .running
        }
        let retry = try #require(tasks.current[session])
        #expect(retry.command == "echo retry-marker")
        try #require(retry.state == .succeeded)
        #expect(original.id != retry.id)
        #expect(retry.output?.contains("retry-marker") == true)
        #expect(retry.output?.contains("failed-marker") == false)
        window.level = originalLevel
        #expect(controller.window?.isVisible == true)
        controller.toggle()
        try await waitFor("idle window release") { tasks.current[session] == nil }
        try await waitFor("PTY release") { WorkspaceProcessID.read(shell.pid) != shell }
        #expect(tasks.history.filter { $0.session == session }.map(\.id) == [retry.id, original.id])
    }

    @Test func retainedViewDoesNotKeepAReleasedShellAlive() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let tasks = LittleTasks.shared
        let owner = tasks.create(app, directory: "/private/tmp")
        owner.animateIn()
        defer { owner.window?.close() }
        try await waitFor("integrated prompt") { owner.execution.safeToRelease }
        // AppKit and SwiftUI can outlive a closed window. Retain the view
        // explicitly so the test never depends on their cleanup order.
        let view = try #require(owner.surfaceTree.first)
        let group = try #require(view.surfaceModel?.foregroundPID)
        let shell = try #require(WorkspaceProcessID.read(pid_t(group)))
        owner.toggle()
        try await waitFor("idle window release") { !tasks.windows.contains(owner) }
        #expect(owner.surfaceTree.isEmpty)
        #expect(BaseTerminalController.controller(owning: view) == nil)
        try await waitFor("PTY release") { WorkspaceProcessID.read(shell.pid) != shell }
        #expect(view.surfaceModel == nil)
    }

    @Test func moveShortcutPreservesTheRunningProcessAndTerminal() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let tasks = LittleTasks.shared
        let files = try WorkspaceFilesFixture()
        defer { files.cleanUp() }
        let source = tasks.create(app, directory: files.root.directory.path)
        source.animateIn()
        defer { source.window?.close() }
        try await waitFor("integrated prompt") { source.execution.safeToRelease }
        let view = try #require(source.surfaceTree.first)
        let terminal = try #require(view.surfaceModel)
        let tty = try #require(terminal.ttyName)
        let shell = try #require(terminal.foregroundPID)
        terminal.sendText("/bin/sleep 10")
        terminal.sendKeyEvent(.init(key: .enter))
        try await waitFor("running child") {
            tasks.current[source.sessionID]?.state == .running && terminal.foregroundPID != shell
        }
        let process = try #require(terminal.foregroundPID.flatMap { WorkspaceProcessID.read(pid_t($0)) })
        terminal.sendKeyEvent(.init(key: .o, mods: .super, unshiftedCodepoint: 111))
        defer { (view.window?.windowController as? TerminalController)?.window?.close() }
        try await waitFor("workspace transfer") { !tasks.windows.contains(source) }
        let target = try #require(view.window?.windowController as? TerminalController)
        #expect(target.sidebar.mode == .workspace)
        #expect(target.window?.firstResponder === view)
        #expect(view.workspaceSession.projectID == nil)
        #expect(view.surfaceModel?.ttyName == tty)
        #expect(view.surfaceModel?.foregroundPID == Int(process.pid))
        #expect(WorkspaceProcessID.read(process.pid) == process)
        #expect(tasks.current[source.sessionID] == nil)
    }

    @Test func finderRejectsMissingDirectoriesAndOpensTheSelectedDirectory() async throws {
        let tasks = LittleTasks.shared
        let initial = Set(tasks.windows.map(\.sessionID))
        defer {
            for owner in tasks.windows where !initial.contains(owner.sessionID) { owner.window?.close() }
        }
        let files = try WorkspaceFilesFixture()
        defer { files.cleanUp() }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        func open(_ directory: URL) -> String {
            pasteboard.clearContents()
            #expect(pasteboard.writeObjects([directory as NSURL]))
            var error: NSString = ""
            ServiceProvider().openLittleTerminal(pasteboard, userData: nil, error: &error)
            return error as String
        }
        let directory = files.root.directory
        #expect(!open(directory.appendingPathComponent("missing", isDirectory: false)).isEmpty)
        #expect(tasks.windows.count == initial.count)
        #expect(open(directory).isEmpty)
        let owner = try #require(tasks.windows.first)
        try #require(!initial.contains(owner.sessionID))
        try await waitFor("Finder directory") {
            owner.surfaceTree.first.flatMap(LittleExecution.localDirectory) == directory.path
        }
    }
}

extension LittleTerminalTests {
    private func withShell(_ run: (LittleTerminalController, Ghostty.Surface) async throws -> Void) async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let owner = LittleTasks.shared.create(app, directory: "/private/tmp")
        owner.animateIn()
        defer { owner.window?.close() }
        try await waitFor("integrated prompt") { owner.execution.safeToRelease }
        let terminal = try #require(owner.surfaceTree.first?.surfaceModel)
        try await run(owner, terminal)
    }

    @Test func backgroundJobBlocksReleaseButPreservesForegroundResult() async throws {
        try await withShell { owner, terminal in
            let tasks = LittleTasks.shared
            terminal.sendText("/bin/sleep 4 &")
            terminal.sendKeyEvent(.init(key: .enter))
            try await waitFor("background job") { tasks.current[owner.sessionID]?.state == .jobs }
            terminal.sendText("false")
            terminal.sendKeyEvent(.init(key: .enter))
            try await waitFor("archived foreground failure") {
                tasks.history.contains { $0.session == owner.sessionID && $0.command == "false" }
            }
            let result = tasks.history.first { $0.session == owner.sessionID && $0.command == "false" }
            #expect(result?.state == .failed(1))
            #expect(result?.replayable == true)
            terminal.sendText("true")
            terminal.sendKeyEvent(.init(key: .enter))
            try await waitFor("archived foreground success") {
                tasks.history.contains { $0.session == owner.sessionID && $0.command == "true" }
            }
            #expect(!owner.execution.safeToRelease)
            try await waitFor("background job exits") { owner.execution.safeToRelease }
        }
    }

    @Test func ignoredInterruptDoesNotMaskEventualFailure() async throws {
        try await withShell { owner, terminal in
            let execution = owner.execution
            let tasks = LittleTasks.shared
            terminal.sendText("/bin/sh -c 'trap \"\" INT; sleep 2; exit 7'")
            terminal.sendKeyEvent(.init(key: .enter))
            try await waitFor("stoppable process") {
                tasks.current[owner.sessionID].flatMap(execution.stoppable) != nil
            }
            let row = try #require(tasks.current[owner.sessionID])
            let process = try #require(execution.stoppable(row))
            try await Task.sleep(for: .milliseconds(150))
            try #require(execution.interrupt(row, process: process))
            try await waitFor("natural exit") { tasks.history.contains { $0.id == row.id } }
            #expect(tasks.history.first { $0.id == row.id }?.state == .failed(7))
        }
    }

    @Test func interruptExitConfirmsStoppedWithoutReleasingShell() async throws {
        try await withShell { owner, terminal in
            let tasks = LittleTasks.shared
            let execution = owner.execution
            terminal.sendText("/bin/sleep 30")
            terminal.sendKeyEvent(.init(key: .enter))
            try await waitFor("foreground sleep") {
                tasks.current[owner.sessionID].flatMap(execution.stoppable) != nil
            }
            let row = try #require(tasks.current[owner.sessionID])
            let process = try #require(execution.stoppable(row))
            try #require(execution.interrupt(row, process: process))
            try await waitFor("confirmed interrupt") { tasks.history.contains { $0.id == row.id } }
            #expect(tasks.history.first { $0.id == row.id }?.state == .stopped)
            #expect(!execution.safeToRelease)
        }
    }

    @Test func largeOutputKeepsTheOriginalFailureAndBoundedTail() async throws {
        try await withShell { owner, terminal in
            let tasks = LittleTasks.shared
            // The core test forces scrollback eviction with a small buffer.
            // Here exceed the host's 64 KiB limit without requiring 100k debug redraws.
            terminal.sendText(#"/bin/sleep 1; /usr/bin/seq -f "%080g" 1 1000; echo end-marker; false"#)
            terminal.sendKeyEvent(.init(key: .enter))
            try await waitFor("running command") { tasks.current[owner.sessionID]?.state == .running }
            let original = try #require(tasks.current[owner.sessionID])
            try await waitFor("long command result") { tasks.history.contains { $0.id == original.id } }
            let result = try #require(tasks.history.first { $0.id == original.id })
            #expect(result.state == .failed(1))
            #expect(result.truncated)
            let output = try #require(result.output)
            #expect(output.utf8.count <= 65536)
            #expect(output.hasSuffix("end-marker"))
            #expect(!owner.execution.safeToRelease)
        }
    }

    @Test func nestedPromptCannotOfferLocalReplay() async throws {
        try await withShell { owner, terminal in
            let tasks = LittleTasks.shared
            let nested = #"printf '\033]7;file://remote.invalid/tmp\007\033]133;A\007> \033]133;B\007echo remote\r\n\033]133;C\007remote\r\n\033]133;D;0\007'"#
            terminal.sendText(nested)
            terminal.sendKeyEvent(.init(key: .enter))
            try await waitFor("nested OSC 133 execution") {
                tasks.history.contains { $0.session == owner.sessionID && $0.command == "echo remote" }
            }
            let result = tasks.history.first { $0.session == owner.sessionID && $0.command == "echo remote" }
            #expect(result?.replayable == false)
        }
    }

    @Test func newLittleTerminalInheritsForcedOpacityFromItsParent() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let config = try TemporaryConfig("background-opacity = 0.8")
        let source = TerminalController(app)
        let window = try #require(source.window)
        defer { window.close() }
        source.isBackgroundOpaque = true

        let little = LittleTasks.shared.create(app, from: source)
        defer { little.window?.close() }
        #expect(little.isBackgroundOpaque)
        little.animateIn()
        let panel = try #require(little.window)
        let surface = try #require(little.surfaceTree.first)
        NotificationCenter.default.post(
            name: .ghosttyConfigDidChange,
            object: surface,
            userInfo: [SwiftUI.Notification.Name.GhosttyConfigChangeKey: config]
        )
        try await waitFor("transparent surface config") {
            surface.derivedConfig.backgroundOpacity == config.backgroundOpacity
        }
        little.syncAppearance()
        #expect(panel.isOpaque)
        #expect(panel.backgroundColor.alphaComponent == 1)
    }
}
