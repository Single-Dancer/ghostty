import Foundation
import Testing
@testable import Ghostty

struct WorkspaceGitProcessTests {
    @Test func cancelledReadStopsBeforeLaunchButWriteStillCompletes() async throws {
        let directory = FileManager.default.temporaryDirectory
        let read = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WorkspaceGit.read(in: directory, "--version")
        }
        await #expect(throws: CancellationError.self) { _ = try await read.value }
        try await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await WorkspaceGit.write(in: directory, "--version")
        }.value
    }

    @Test func cancellingQueuedAndRunningReadsReleasesSlotAndReapsChild() async throws {
        let runner = WorkspaceGitRunner(limit: 1, timeout: .seconds(10))
        let first = command("/bin/sleep", "15")
        let running = Task { try await runner.read(first) }
        defer { running.cancel() }
        for _ in 0..<250 {
            if first.isRunning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(first.isRunning)
        let next = command("/bin/sleep", "15")
        let queued = Task { try await runner.read(next) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!next.isRunning)
        queued.cancel()
        await #expect(throws: CancellationError.self) { _ = try await queued.value }
        #expect(first.isRunning)
        running.cancel()
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        #expect(!first.isRunning)
        let result = try await runner.read(command("/bin/echo", "ready"))
        #expect(result == Data("ready\n".utf8))
    }

    @Test func timeoutReapsAChildThatIgnoresTermination() async throws {
        let runner = WorkspaceGitRunner(limit: 1, timeout: .milliseconds(350))
        let slow = command("/bin/sh", "-c", "trap '' TERM; exec /bin/sleep 15")
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await runner.read(slow)
            Issue.record("Read should have timed out")
        } catch WorkspaceGitError.gitMessage(let message) {
            #expect(String(localized: message, bundle: InterfaceLanguage.english.bundle) == "Timed out reading Git information.")
            #expect(String(localized: message, bundle: InterfaceLanguage.simplifiedChinese.bundle) == "读取 Git 信息超时。")
        }
        #expect(clock.now - start < .seconds(5))
        #expect(!slow.isRunning)
    }

    @Test func timedOutWriteStopsHookAndReturnsEvenWhenAChildKeepsStderrOpen() async throws {
        let runner = WorkspaceGitRunner(limit: 1, timeout: .milliseconds(350))
        let slow = command("/bin/sh", "-c", "(trap '' TERM; exec /bin/sleep 6) & wait")
        let clock = ContinuousClock()
        let start = clock.now
        do {
            try await runner.write(slow)
            Issue.record("Write should have timed out")
        } catch WorkspaceGitError.gitMessage(let message) {
            let text = String(localized: message, bundle: InterfaceLanguage.english.bundle)
            #expect(text == "Git operation timed out. Check the repository before retrying.")
        }
        #expect(clock.now - start < .seconds(4))
        #expect(!slow.isRunning)
        try await runner.write(command("/usr/bin/true"))
    }

    @Test func completedWriteDoesNotWaitForDetachedHookDiagnostics() async throws {
        let runner = WorkspaceGitRunner(limit: 1, timeout: .milliseconds(350))
        let clock = ContinuousClock()
        let start = clock.now
        try await runner.write(command("/bin/sh", "-c", "/bin/sleep 3 & exit 0"))
        #expect(clock.now - start < .seconds(2))
    }

    @Test func rawGitDiagnosticsRemainVerbatimEvenWhenTheyMatchTranslationKeys() async throws {
        let runner = WorkspaceGitRunner(limit: 1, timeout: .seconds(5))
        let diagnostic = "Timed out reading Git information."
        do {
            _ = try await runner.read(command("/bin/sh", "-c", "echo '\(diagnostic)' >&2; exit 1"))
            Issue.record("Expected Git to fail")
        } catch WorkspaceGitError.git(let message) {
            #expect(message == diagnostic)
        }
    }

    @Test func launchFailureReleasesSlotAndBothPipesDrainConcurrently() async throws {
        let runner = WorkspaceGitRunner(limit: 1, timeout: .seconds(5))
        await #expect(throws: (any Error).self) {
            _ = try await runner.read(command("/nonexistent/\(UUID().uuidString)"))
        }
        let output = try await runner.read(command("/bin/sh", "-c", "printf '%200000d' 1; printf '%200000d' 2 >&2"))
        #expect(output.count == 200_000)
    }

    private func command(_ executable: String, _ arguments: String...) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        return process
    }
}
