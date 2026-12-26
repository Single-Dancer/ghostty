import Foundation
import Testing
@testable import Ghostty

// Only the observations need the UI actor. Run Git fixtures off the host's event loop.
@Suite(.serialized)
struct WorkspaceGitContextTests {
    private let fixture = WorkspaceWorktreeTests()

    @Test func missingDirectoryCanRecoverAsAnOrdinaryFolder() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("missing")
        let observation = Observation()
        let task = observation.start(folder)
        defer { task.cancel() }
        try await observation.wait(for: .unavailable)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try await observation.wait(for: .plain)
    }

    @Test func liveHeadSurvivesAtomicReplacementAndDistinguishesLinkedWorktrees() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("目录 with spaces")
        let linked = root.appendingPathComponent("review")
        let child = repo.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try fixture.git("init", "-b", "main", in: repo)
        let main = Observation()
        let watch = main.start(child)
        defer { watch.cancel() }
        try await main.wait(for: .branch("main"), in: repo)
        try fixture.git("commit", "--allow-empty", "-m", "initial", in: repo)
        try fixture.git("worktree", "add", "-b", "review/并行", linked.path, in: repo)
        let peer = Observation()
        let second = peer.start(linked)
        defer { second.cancel() }
        try await peer.wait(for: .branch("review/并行"), in: linked, linked: true)

        try fixture.git("switch", "-c", "feature/one", in: repo)
        try await main.wait(for: .branch("feature/one"), in: repo)
        try fixture.git("switch", "--detach", "HEAD", in: repo)
        let revision = try await WorkspaceGit.read(in: repo, "rev-parse", "--short", "HEAD")
        try await main.wait(for: .detached(revision), in: repo)
        try await peer.wait(for: .branch("review/并行"), in: linked, linked: true)
        watch.cancel()
        second.cancel()
        _ = await (watch.result, second.result)
    }

    @Test func discoversRepositoriesCreatedAndRemovedWithoutChangingDirectory() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let child = root.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let observation = Observation()
        let task = observation.start(child)
        defer { task.cancel() }
        try await observation.wait(for: .plain)
        try fixture.git("init", "-b", "outer", in: root)
        try await observation.wait(for: .branch("outer"), in: root)
        try fixture.git("init", "-b", "inner", in: child)
        try await observation.wait(for: .branch("inner"), in: child)
        try FileManager.default.moveItem(at: child.appendingPathComponent(".git"), to: root.appendingPathComponent("saved"))
        try await observation.wait(for: .branch("outer"), in: root)
        try FileManager.default.removeItem(at: root.appendingPathComponent(".git"))
        try await observation.wait(for: .plain)
    }

    @Test func brokenRegistrationIsUnavailableAndRepairRestartsObservation() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        let peer = root.appendingPathComponent("peer", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try fixture.git("init", "-b", "main", in: repo)
        try fixture.git("commit", "--allow-empty", "-m", "initial", in: repo)
        try fixture.git("worktree", "add", "-b", "review", peer.path, in: repo)
        let registration = peer.appendingPathComponent(".git")
        let valid = try Data(contentsOf: registration)
        try Data("gitdir: ../missing\n".utf8).write(to: registration, options: .atomic)
        let observation = Observation()
        let task = observation.start(peer)
        defer { task.cancel() }
        try await observation.wait(for: .unavailable)
        try valid.write(to: registration, options: .atomic)
        try await observation.wait(for: .branch("review"), in: peer, linked: true)
    }

    @Test func movingBackMainCheckoutRepairsUnchangedRegistrationAfterRetries() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo")
        let peer = root.appendingPathComponent("peer")
        let moved = root.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try fixture.git("init", "-b", "main", in: repo)
        try fixture.git("commit", "--allow-empty", "-m", "initial", in: repo)
        try fixture.git("worktree", "add", "-b", "review", peer.path, in: repo)
        let observation = Observation()
        let task = observation.start(peer)
        defer { task.cancel() }
        try await observation.wait(for: .branch("review"), in: peer, linked: true)
        try FileManager.default.moveItem(at: repo, to: moved)
        try await observation.wait(for: .unavailable)
        // Wait past both transient-error retries. Neither moving the main tree
        // nor putting it back modifies the linked checkout's .git file.
        try await Task.sleep(for: .milliseconds(1800))
        try FileManager.default.moveItem(at: moved, to: repo)
        try await observation.wait(for: .branch("review"), in: peer, linked: true)
    }

    @Test(arguments: ["config", "HEAD"])
    func recoversAfterInvalidMetadataAndContinuesWatching(_ file: String) async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try fixture.git("init", "-b", "main", in: root)
        let observation = Observation()
        let task = observation.start(root)
        defer { task.cancel() }
        try await observation.wait(for: .branch("main"), in: root)
        let metadata = root.appendingPathComponent(".git/\(file)")
        let valid = try Data(contentsOf: metadata)
        try Data("[invalid\n".utf8).write(to: metadata, options: .atomic)
        try await observation.wait(for: .unavailable)
        try await Task.sleep(for: .milliseconds(1800))
        try valid.write(to: metadata, options: .atomic)
        try await observation.wait(for: .branch("main"), in: root)
        try fixture.git("switch", "-c", "recovered", in: root)
        try await observation.wait(for: .branch("recovered"), in: root)
    }

    @Test(.enabled(if: supportsReftable, "Requires Git with reftable support"))
    func reftableTracksBranchAndDetachedHeadInBothWorktrees() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = root.appendingPathComponent("peer", isDirectory: true)
        try fixture.git("init", "--ref-format=reftable", "-b", "main", in: root)
        try fixture.git("commit", "--allow-empty", "-m", "initial", in: root)
        try fixture.git("worktree", "add", "-b", "review", peer.path, in: root)
        let revision = try await WorkspaceGit.read(in: root, "rev-parse", "--short", "HEAD")
        for (folder, branch, linked) in [(root, "main", false), (peer, "review", true)] {
            let observation = Observation()
            let task = observation.start(folder)
            defer { task.cancel() }
            try await observation.wait(for: .branch(branch), in: folder, linked: linked)
            try fixture.git("switch", "-c", "next/\(branch)", in: folder)
            try await observation.wait(for: .branch("next/\(branch)"), in: folder, linked: linked)
            try fixture.git("switch", "--detach", "HEAD", in: folder)
            try await observation.wait(for: .detached(revision), in: folder, linked: linked)
        }
    }

    private static var supportsReftable: Bool {
        let help = Process()
        help.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        help.arguments = ["init", "-h"]
        let output = Pipe()
        help.standardOutput = output
        help.standardError = output
        do {
            try help.run()
        } catch {
            return false
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        help.waitUntilExit()
        return String(data: data, encoding: .utf8)?.contains("--ref-format") == true
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder.resolvingSymlinksInPath()
    }

    @MainActor
    private final class Observation {
        typealias State = WorkspaceGitContext.State
        private var latest: State?

        nonisolated init() {}

        nonisolated func start(_ folder: URL) -> Task<Void, Never> {
            Task { await WorkspaceGitContext.observe(at: folder.path) { self.latest = $0 } }
        }

        func wait(for head: WorkspaceGitContext.Head, in root: URL, linked: Bool = false) async throws {
            try await wait {
                guard case .repository(let context) = $0 else { return false }
                return context.head == head && context.root.path == root.path && context.linked == linked
            }
        }

        func wait(for state: State) async throws {
            try await wait { $0 == state }
        }

        private func wait(until matches: (State) -> Bool) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            while clock.now < deadline {
                if let latest, matches(latest) { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(latest.map(matches) == true, "Last value: \(String(describing: latest))")
        }
    }
}
