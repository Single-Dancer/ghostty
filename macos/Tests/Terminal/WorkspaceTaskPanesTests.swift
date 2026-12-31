import AppKit
import SwiftUI
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceTaskPanesTests {
    private let row = WorkspaceServiceRow(
        id: .instance(UUID()), project: nil, name: "Sample", state: .stopped,
        command: nil, run: nil, target: nil, source: nil, processes: [], started: nil, reason: nil
    )

    @Test(arguments: [CGFloat(320), 739, 740, 1024])
    func returningFromDetailsPreservesFilter(width: CGFloat) throws {
        let model = TerminalSidebarModel()
        let page = model.servicePage
        page.source = .services
        page.filter = .stopped
        page.search = "Sample"
        let host = NSHostingView(rootView: WorkspaceTaskPanes(
            model: model, page: page, projects: [], rows: [row], tasks: [], protected: false, width: width, privacyGeneration: 0
        ).frame(width: width, height: 460))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        try probe.send(.leftMouseDown, x: 65, y: 58)
        try probe.send(.leftMouseUp, x: 65, y: 58)
        try probe.wait("Select the service") { page.selected == row.id }
        let back: CGFloat = width < 740 ? 26 : width - 26
        try probe.send(.leftMouseDown, x: back, y: 26)
        try probe.send(.leftMouseUp, x: back, y: 26)
        try probe.wait("Return to the list") { page.selected == nil }
        #expect(page.search == "Sample")
        #expect(page.source == .services)
        #expect(page.filter == .stopped)
    }

    @Test func clearSearchRespondsAtTheTopOfTheField() throws {
        let model = TerminalSidebarModel()
        let page = model.servicePage
        page.search = "5176"
        let host = NSHostingView(rootView: WorkspaceServicesView(model: model, page: page)
            .frame(width: 320, height: 460))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        try probe.send(.leftMouseDown, x: 228, y: 12)
        try probe.send(.leftMouseUp, x: 228, y: 12)
        try probe.wait("Clear search inside the 28-point target") { page.search.isEmpty }
    }

    @Test func temporaryPortDoesNotChangeTheSelectedTask() async throws {
        let page = WorkspaceServicePage()
        page.selected = row.id
        let task = LittleTask(id: UUID(), session: UUID(), commandID: 1, start: Date(), state: .running,
                              command: "serve", ports: [5176])
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let host = NSHostingView(rootView: LittleTaskRow(row: task, page: page, hidden: false, clipboard: clipboard)
            .frame(width: 320))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        // Other suites can put a live PTY into password mode. Copying a
        // visible port requires the app-wide privacy guard to allow output.
        let deadline = ContinuousClock.now + .seconds(10)
        while !WorkspaceServices.shared.outputAllowed() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(WorkspaceServices.shared.outputAllowed())
        try probe.send(.leftMouseDown, x: 206, y: 25)
        try probe.send(.leftMouseUp, x: 206, y: 25)
        #expect(clipboard.string(forType: .string) == "5176")
        #expect(page.selected == row.id)
        #expect(page.littleSelection == nil)
        try probe.send(.leftMouseDown, x: 206, y: 4)
        try probe.send(.leftMouseUp, x: 206, y: 4)
        try probe.wait("The space above the port selects the task") { page.littleSelection == task.id }
        #expect(page.selected == nil)
    }

    @Test func collapsingTemporaryTasksRevealsTheNextGroup() throws {
        let model = TerminalSidebarModel()
        let page = model.servicePage
        let task = LittleTask(id: UUID(), session: UUID(), commandID: 1, start: Date(), state: .running)
        let host = NSHostingView(rootView: WorkspaceTaskPanes(
            model: model, page: page, projects: [], rows: [row], tasks: [task], protected: false, width: 1024, privacyGeneration: 0
        ).frame(width: 1024, height: 460))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        func click(_ y: CGFloat) throws {
            try probe.send(.leftMouseDown, x: 60, y: y)
            try probe.send(.leftMouseUp, x: 60, y: y)
        }
        try click(64)
        try probe.wait("Select the temporary task") { page.littleSelection == task.id }
        try click(22)
        host.layoutSubtreeIfNeeded()
        try click(93)
        try probe.wait("Select service after collapse") { page.selected == row.id }
        #expect(page.littleSelection == nil)
    }
}

extension WorkspaceTaskPanesTests {
    @Test(arguments: [CGFloat(320), 390, 739, 740, 768, 1440])
    func ungroupedCollapsesSeparatelyFromExternalAndSearchRevealsJobs(width: CGFloat) throws {
        let model = TerminalSidebarModel()
        let page = model.servicePage
        let shell = WorkspaceProcessID(pid: 310, seconds: 100, microseconds: 0)
        let source = WorkspaceServiceSource(
            window: ObjectIdentifier(model), surface: UUID(), projectID: nil, foreground: 400,
            tty: 34, agentID: nil, taskID: nil, title: "Shell", checkout: nil, shell: shell
        )
        let process = WorkspaceServiceProcess(
            id: .init(pid: 400, seconds: 101, microseconds: 0), group: 400, tty: 34, foreground: 400,
            ancestors: [getpid(), shell.pid], name: "Sample", directory: nil, memory: nil, cpu: nil
        )
        let job = try #require(source.jobs([process], project: nil).first)
        let host = NSHostingView(rootView: WorkspaceTaskPanes(
            model: model, page: page, projects: [], rows: [row, job], tasks: [], protected: false, width: width, privacyGeneration: 0
        ).frame(width: width, height: 460))
        let probe = ControlFeedbackProbe(host: host)
        let window = probe.show()
        defer { window.close() }
        func click(_ y: CGFloat) throws {
            try probe.send(.leftMouseDown, x: 60, y: y)
            try probe.send(.leftMouseUp, x: 60, y: y)
        }
        try click(22)
        host.layoutSubtreeIfNeeded()
        try click(93)
        try probe.wait("The external service remains expanded") { page.selected == row.id }
        page.selected = nil
        page.search = "Sample"
        try probe.wait("Reveal matching jobs") { host.window != nil }
        try click(58)
        try probe.wait("The portless job is first again") { page.selected == job.id }
    }
}
