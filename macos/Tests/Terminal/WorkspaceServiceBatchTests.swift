import Darwin
import Foundation
import Testing
@testable import Ghostty

@MainActor
struct WorkspaceServiceBatchTests {
    private typealias Fixture = WorkspaceServicesTests.Fixture

    private func freePort() throws -> Int {
        let listener = try WorkspaceServiceLifecycleTests().listen()
        try #require(close(listener.descriptor) == 0)
        return listener.port
    }

    private func retry(_ batch: WorkspaceServiceBatch, in fixture: Fixture) async throws -> WorkspaceTemplatePreview {
        try await WorkspaceTemplatePreview(template: batch.template, store: fixture.store, catalog: fixture.catalog,
                                           commands: fixture.commands, retrying: batch)
    }

    @Test func fullLaunchReservesLaterServicesBeforeOpeningAndReleasesThemOnCancellation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let slow = try fixture.add("Slow", port: freePort())
        let next = try fixture.add("Next")
        let first = try await fixture.preview(fixture.template([slow, next]))
        let second = try await fixture.preview(fixture.template([next]))
        let commands = fixture.commands
        var opened = 0
        let launch = Task {
            try await first.launch { _ in
                opened += 1
                #expect(commands.reservations.contains(next.key))
            }
        }
        defer { launch.cancel() }
        for _ in 0..<200 where commands.runs.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        try #require(commands.runs.count == 1)
        await #expect(throws: WorkspaceCommandsError.busy) {
            try await second.launch { _ in opened += 1 }
        }
        #expect(opened == 1)
        #expect(commands.runs.map(\.command) == [slow.command])
        first.batch?.cancelled = true
        await #expect(throws: CancellationError.self) { try await launch.value }
        #expect(commands.reservations.isEmpty)
    }

    @Test func partialWindowFailureReleasesReservations() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let service = try fixture.add("Server")
        let preview = try await fixture.preview(fixture.template([service]))
        await #expect(throws: WorkspaceSnapshotError.partialRestore) {
            try await preview.launch { _ in
                #expect(fixture.commands.reservations.contains(service.key))
                throw WorkspaceSnapshotError.partialRestore
            }
        }
        #expect(fixture.commands.reservations.isEmpty)
        #expect(fixture.commands.serviceBatches.isEmpty)
    }

    @Test func retryExcludesCompletedCommandsAndUnrelatedLiveServices() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let marker = try fixture.add("Once", text: "printf x >> ran")
        let unrelated = try fixture.add("Unrelated")
        let required = try fixture.add("Core")
        let failed = try fixture.add("Legacy", text: "exit 7")
        let template = try fixture.template([marker, unrelated, required, failed],
                                             dependencies: [failed.command.id: [required.command.id]])
        let preview = try await fixture.preview(template)
        let runs = try await preview.launchServices()
        try #require(runs.count == 4)
        for _ in 0..<200 where runs[3].state.active || runs[0].state.active {
            try await Task.sleep(for: .milliseconds(25))
        }
        let batch = try #require(preview.batch)
        #expect(runs[0].state == .exited(0))
        #expect(runs[3].state == .exited(7))
        #expect(batch.entries[0].failure == nil)
        #expect(batch.entries[3].failure != nil)
        #expect(batch.canRetry)
        var repaired = failed.command
        repaired.text = "exec /bin/sleep 120"
        try fixture.commands.change(projectID: fixture.project.id, from: failed.command, to: repaired)
        let remaining = try await retry(batch, in: fixture)
        #expect(remaining.services == [required.command, repaired])
        #expect(remaining.reuse == [required.command.id: runs[2].instanceID])
        let started = try await remaining.launchServices()
        #expect(started.map(\.command) == [repaired])
        let markerURL = fixture.project.directory.appendingPathComponent("ran")
        #expect(try String(contentsOf: markerURL, encoding: .utf8) == "x")
        let plan = batch.stopPlan(in: fixture.commands)
        #expect(plan.first { $0.id == unrelated.command.id }?.reason == nil)
        #expect(plan.first { $0.id == required.command.id }?.reason != nil)
    }

    @Test(arguments: [true, false])
    func unusedReuseClaimsDoNotProtectAnInstanceAfterCancellationOrFailure(cancel: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let existing = try fixture.add("Existing")
        let owner = try await fixture.preview(fixture.template([existing]))
        _ = try await owner.launchServices()
        let first = try fixture.add("First", text: cancel ? "exec /bin/sleep 120" : "exit 7", port: freePort())
        let template = try fixture.template([first, existing], dependencies: [existing.command.id: [first.command.id]])
        let preview = try await fixture.preview(template)
        try #require(preview.reuse[existing.command.id] != nil)
        if cancel {
            let launch = Task { try await preview.launchServices() }
            defer { launch.cancel() }
            for _ in 0..<200 where fixture.commands.runs.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
            try #require(fixture.commands.runs.count == 2)
            preview.batch?.cancelled = true
            await #expect(throws: CancellationError.self) { try await launch.value }
        } else {
            _ = try await preview.launchServices()
            #expect(preview.batch?.entries.last?.blocked == true)
        }
        let batch = try #require(preview.batch)
        #expect(batch.entries.last?.instance == nil)
        #expect(batch.canRetry)
        let original = try #require(owner.batch)
        let stop = try #require(original.stopPlan(in: fixture.commands).first)
        #expect(stop.reason == nil)
    }

    @Test func retryDoesNotRestartStoppedPrerequisitesOrOpenAWindow() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let core = try fixture.add("Core")
        let worker = try fixture.add("Worker", text: "exit 7")
        let template = try fixture.template([core, worker], dependencies: [worker.command.id: [core.command.id]])
        let original = try await fixture.preview(template)
        let runs = try await original.launchServices()
        try #require(runs.count == 2)
        for _ in 0..<200 where runs[1].state.active { try await Task.sleep(for: .milliseconds(25)) }
        let batch = try #require(original.batch)
        try #require(batch.canRetry)
        let first = try await retry(batch, in: fixture)
        try #require(first.blocked.isEmpty)
        await #expect(throws: WorkspaceTemplateError.self) {
            try await first.launch { _ in Issue.record("A retry opened a new window") }
        }
        try await runs[0].stopAndWait()
        #expect(batch.retryIDs == [worker.command.id])
        let second = try await retry(batch, in: fixture)
        #expect(Set(second.blocked.keys) == [core.command.id, worker.command.id])
        await #expect(throws: WorkspaceTemplateError.self) { try await second.launchServices() }
        #expect(fixture.commands.runs.count == 2)
    }

    @Test func changingAndRestoringBranchInvalidatesOpenAndSpawn() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let git = WorkspaceWorktreeTests()
        let directory = fixture.project.directory
        try git.git("init", "-b", "base", in: directory)
        try git.git("commit", "--allow-empty", "-m", "Base", in: directory)
        let service = try fixture.add("Worker")
        let first = try await fixture.preview(fixture.template([service]))
        try git.git("switch", "-c", "other", in: directory)
        try git.git("switch", "base", in: directory)
        await #expect(throws: WorkspaceGitError.self) {
            try await first.launch { _ in Issue.record("Opened a stale preview") }
        }
        let second = try await fixture.preview(fixture.template([service]))
        let runs = try await second.launch { _ in
            try git.git("switch", "other", in: directory)
            try git.git("switch", "base", in: directory)
        }
        #expect(runs.isEmpty)
        #expect(second.batch?.entries.first?.failure != nil)
        #expect(fixture.commands.reservations.isEmpty)
    }
}
