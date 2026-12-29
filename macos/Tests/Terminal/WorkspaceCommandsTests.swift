import Darwin
import Foundation
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceCommandsTests {
    private let projectID = UUID()
    private let suite = "WorkspaceCommandsTests-\(UUID().uuidString)"

    @Test func commandsAreLocalAndEditsRequireTheOriginalDefinition() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceCommandsStore(defaults: defaults)
        let first = WorkspaceCommand(name: "Build", text: "printf local")
        try store.change(projectID: projectID, from: nil, to: first)
        #expect(store.commands(for: UUID()).isEmpty)
        var updated = first
        updated.text = "printf changed"
        updated.kind = .start
        try store.change(projectID: projectID, from: first, to: updated)
        #expect(throws: WorkspaceCommandsError.changed) {
            try store.change(projectID: projectID, from: first, to: nil)
        }
        let fresh = WorkspaceCommandsStore(defaults: defaults)
        #expect(fresh.commands(for: projectID) == [updated])
        try fresh.change(projectID: projectID, from: updated, to: nil)
        #expect(WorkspaceCommandsStore(defaults: defaults).commands(for: projectID).isEmpty)
        #expect(!WorkspaceCommand(name: "Empty", text: "  ").valid)
        #expect(!WorkspaceCommand(name: "Unsafe", text: "echo\0extra").valid)
    }

    @Test func invalidPreferenceDataIsPreserved() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let invalid = Data("unreadable".utf8)
        defaults.set(invalid, forKey: "TerminalWorkspaceCommands")
        let store = WorkspaceCommandsStore(defaults: defaults)
        #expect(store.storageError != nil)
        #expect(throws: WorkspaceCommandsError.storage) {
            try store.change(projectID: projectID, from: nil, to: .init(name: "Test", text: "true"))
        }
        #expect(defaults.data(forKey: "TerminalWorkspaceCommands") == invalid)
    }

    @Test func executionUsesReviewedDirectoryAndReportsOnlyMatchingTestRuns() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let fixture = try WorkspaceFilesFixture()
        defer {
            defaults.removePersistentDomain(forName: suite)
            fixture.cleanUp()
        }
        let store = WorkspaceCommandsStore(defaults: defaults)
        let root = fixture.root
        let command = WorkspaceCommand(name: "Smoke", text: "pwd; echo diagnostic >&2; exit 17", kind: .test)
        #expect(throws: WorkspaceCommandsError.changed) {
            _ = try store.run(command, projectID: projectID, root: root)
        }
        try store.change(projectID: projectID, from: nil, to: command)
        #expect(store.latestTest(projectID: projectID, directory: root.directory) == nil)
        let run = try store.run(command, projectID: projectID, root: root)
        try await waitForExit(run)
        #expect(run.output.contains(root.directory.lastPathComponent))
        #expect(run.output.contains("diagnostic"))
        #expect(run.state == .exited(17))
        #expect(store.latestTest(projectID: projectID, directory: root.directory)?.status == run.state.title)
        #expect(store.latestTest(projectID: UUID(), directory: root.directory) == nil)
        #expect(store.latestTest(projectID: projectID, directory: fixture.base) == nil)
        let old = fixture.base.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: root.directory, to: old)
        try fixture.write("replaced", "sample")
        #expect(store.latestTest(projectID: projectID, directory: root.directory) == nil)
        #expect(throws: WorkspaceLaunchError.self) { _ = try store.run(command, projectID: projectID, root: root) }
    }

    @Test func outputIsBoundedAndStartCommandsDoNotReportTests() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let fixture = try WorkspaceFilesFixture()
        defer {
            defaults.removePersistentDomain(forName: suite)
            fixture.cleanUp()
        }
        let store = WorkspaceCommandsStore(defaults: defaults)
        let command = WorkspaceCommand(name: "Start", text: "printf '%200000d' 1; printf done", kind: .start)
        try store.change(projectID: projectID, from: nil, to: command)
        let run = try store.run(command, projectID: projectID, root: fixture.root)
        try await waitForExit(run)
        #expect(run.output.hasSuffix("done"))
        #expect(run.output.utf8.count == 64 * 1_024)
        #expect(run.truncated)
        #expect(run.state == .exited(0))
        #expect(store.latestTest(projectID: projectID, directory: fixture.root.directory) == nil)
    }

    @Test func longLogsDiscardTheBackingStorageOfOldSlices() {
        let chunk = [UInt8](repeating: 65, count: 16 * 1_024)
        var log = WorkspaceCommandLog()
        for _ in 0..<512 { log.append(chunk[...]) }
        log.append(Array("done".utf8)[...])
        #expect(log.truncated)
        #expect(log.tail.count == 64 * 1_024)
        #expect(log.tail.suffix(4).elementsEqual("done".utf8))
        // A suffix can keep the entire 8 MiB allocation even though count is small.
        #expect(log.tail.startIndex < 64 * 1_024)
    }

    @Test func unavailableDirectoryKeepsStopButCannotLaunch() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let fixture = try WorkspaceFilesFixture()
        defer {
            defaults.removePersistentDomain(forName: suite)
            fixture.cleanUp()
        }
        let store = WorkspaceCommandsStore(defaults: defaults)
        let root = fixture.root
        let command = WorkspaceCommand(name: "Server", text: "printf ready; exec /bin/sleep 120", kind: .start)
        try store.change(projectID: projectID, from: nil, to: command)
        let run = try store.run(command, projectID: projectID, root: root)
        defer { run.stop(immediately: true) }
        for _ in 0..<150 where run.output.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try #require(run.output == "ready")
        try FileManager.default.moveItem(at: root.directory, to: fixture.base.appendingPathComponent("moved"))
        let destination = WorkspaceCommandDestination(directory: root.directory)
        #expect(destination.root == nil)
        #expect(destination.failure != nil)
        let active = try #require(destination.selected(in: store.runs, id: nil))
        #expect(active === run)
        active.stop()
        try await waitForExit(run)
        #expect(run.state == .stopped)
        #expect(throws: POSIXError.self) { _ = try store.run(command, projectID: projectID, root: root) }
        // A rejected Git registration must also disable Run even if the directory exists.
        let rejected = WorkspaceCommandDestination(directory: fixture.base, failure: WorkspaceLaunchError.directoryChanged)
        #expect(rejected.root == nil)
        #expect(rejected.selected(in: store.runs, id: nil) === run)
    }

    @Test func stopCancelsActiveRunWithoutReportingSuccess() async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let fixture = try WorkspaceFilesFixture()
        defer {
            defaults.removePersistentDomain(forName: suite)
            fixture.cleanUp()
        }
        let store = WorkspaceCommandsStore(defaults: defaults)
        let command = WorkspaceCommand(name: "Slow", text: "trap '' TERM; printf ready; exec /bin/sleep 120", kind: .test)
        try store.change(projectID: projectID, from: nil, to: command)
        let run = try store.run(command, projectID: projectID, root: fixture.root)
        defer { run.stop(immediately: true) }
        for _ in 0..<150 where run.output.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try #require(run.output == "ready")
        #expect(throws: WorkspaceCommandsError.busy) {
            _ = try store.run(command, projectID: projectID, root: fixture.root)
        }
        #expect(throws: WorkspaceCommandsError.busy) {
            try store.change(projectID: projectID, from: command, to: nil)
        }
        run.stop()
        try await waitForExit(run)
        #expect(run.state == .stopped)
        #expect(store.latestTest(projectID: projectID, directory: fixture.root.directory)?.status == run.state.title)
    }

    @Test(arguments: [false, true])
    func stopWaitsForChildrenAfterShellExit(immediate: Bool) async throws {
        let fixture = try WorkspaceFilesFixture()
        defer { fixture.cleanUp() }
        // The parent exits on TERM while its child survives until KILL.
        let script = #"/bin/zsh -f -c 'trap "" TERM HUP; printf "%d %d" "$$" "$PPID"; exec /bin/sleep 120' & wait"#
        let command = WorkspaceCommand(name: "Server", text: script, kind: .start)
        let run = try WorkspaceCommandRun(command: command, projectID: projectID, root: fixture.root)
        defer { run.stop(immediately: true) }
        for _ in 0..<150 where run.output.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        let identifiers = run.output.split(separator: " ").compactMap { pid_t($0) }
        try #require(identifiers.count == 2)
        let child = identifiers[0]
        let parent = identifiers[1]
        try #require(getpgid(child) == parent)
        run.stop()
        for _ in 0..<20 where kill(parent, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try #require(kill(parent, 0) == -1)
        try await Task.sleep(for: .milliseconds(130))
        #expect(kill(child, 0) == 0)
        #expect(run.state == .stopping)
        if immediate {
            run.stop(immediately: true)
            for _ in 0..<40 where kill(child, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(kill(child, 0) == -1)
        }
        try await waitForExit(run)
        #expect(run.state == .stopped)
        #expect(kill(child, 0) == -1)
    }

    @Test func ordinaryCommandsCanStillLaunchBackgroundJobs() async throws {
        let fixture = try WorkspaceFilesFixture()
        defer { fixture.cleanUp() }
        let script = "(sleep 0.5; touch finished) >/dev/null 2>&1 & exit 0"
        let command = WorkspaceCommand(name: "Server", text: script, kind: .start)
        let run = try WorkspaceCommandRun(command: command, projectID: projectID, root: fixture.root)
        try await waitForExit(run)
        #expect(run.state == .exited(0))
        let marker = fixture.root.directory.appendingPathComponent("finished")
        for _ in 0..<150 where !FileManager.default.fileExists(atPath: marker.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    private func waitForExit(_ run: WorkspaceCommandRun) async throws {
        for _ in 0..<250 where run.state.active {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!run.state.active)
    }
}
