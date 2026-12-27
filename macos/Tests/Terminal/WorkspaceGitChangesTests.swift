import Darwin
import Foundation
import Testing
@testable import Ghostty

struct WorkspaceGitChangesTests {
    @Test func cleanRootWithNewlineAndIntentToAdd() async throws {
        let repo = try Repository(name: "本地项目\n")
        defer { repo.cleanUp() }
        let initial = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(initial.root.path == repo.root.path)
        #expect(initial.files.isEmpty)
        try repo.write("new", "intent")
        try repo.git("add", "-N", "intent")
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(snapshot.files.count == 1)
        try await WorkspaceGitChanges.validateIndex(of: #require(snapshot.files.first), in: snapshot)
        try await check(snapshot, .unstaged, "intent", "", "new")
    }

    @Test func unbornBranchSeparatesIndexAndWorktreeWithLiteralNames() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let child = repo.root.appendingPathComponent("中文 子目录")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let path = "中文 子目录/  --file\n* [1]\t"
        try repo.write("index\n", path)
        try repo.git("add", ".")
        try repo.write("working\n", path)
        try repo.write("new\n", ":(glob)*")
        let snapshot = try await WorkspaceGitChanges.snapshot(in: child)
        #expect(snapshot.root.path == repo.root.path)
        #expect(snapshot.branch == "main")
        #expect(snapshot.files.count == 3)
        #expect(Set(snapshot.files.map(\.id)).count == 3)
        try await check(snapshot, .staged, path, "", "index\n")
        try await check(snapshot, .unstaged, path, "index\n", "working\n")
        try await check(snapshot, .untracked, ":(glob)*", "", "new\n")
    }

    @Test func linkedWorktreeCapturesRenamesDeletesAndBothVersionsOfAnEdit() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("original", "旧文件\n")
        try repo.write("tracked", "edit")
        try repo.write("index delete", "removed")
        try repo.write("local delete", "missing")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        let linked = repo.folder.appendingPathComponent("linked checkout")
        try repo.git("worktree", "add", "--detach", linked.path)
        let tree = Repository(folder: repo.folder, root: linked)
        try tree.git("mv", "旧文件\n", " 新文件")
        try tree.git("rm", "removed")
        try tree.write("staged", "edit")
        try tree.git("add", "edit")
        try tree.write("working", "edit")
        try tree.write("renamed and changed", " 新文件")
        try FileManager.default.removeItem(at: linked.appendingPathComponent("missing"))
        let snapshot = try await WorkspaceGitChanges.snapshot(in: linked)
        #expect(snapshot.root.path == linked.path)
        #expect(snapshot.branch.hasPrefix("HEAD · "))
        #expect(snapshot.files.count == 6)
        let rename = try #require(snapshot.files.first { $0.status == "R" })
        #expect(rename.oldPath == "旧文件\n")
        for file in snapshot.files {
            try await WorkspaceGitChanges.validateIndex(of: file, in: snapshot)
        }
        try tree.git("add", ".")
        try tree.git("commit", "-m", "move HEAD after snapshot")
        try await check(snapshot, .staged, " 新文件", "original", "original")
        try await check(snapshot, .unstaged, " 新文件", "original", "renamed and changed")
        try await check(snapshot, .staged, "edit", "tracked", "staged")
        try await check(snapshot, .unstaged, "edit", "staged", "working")
        try await check(snapshot, .staged, "removed", "index delete", "")
        try await check(snapshot, .unstaged, "missing", "local delete", "")
    }

    @Test func conflictsCompareOursWithTheUnresolvedWorkingFile() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("base\n", "both")
        try repo.write("base\n", "deleted")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        try repo.git("checkout", "-b", "other")
        try repo.write("theirs\n", "both")
        try repo.write("theirs\n", "deleted")
        try repo.git("commit", "-am", "other")
        try repo.git("checkout", "main")
        try repo.write("ours\n", "both")
        try repo.git("rm", "deleted")
        try repo.git("commit", "-am", "ours")
        try repo.git("merge", "other", status: 1)
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(snapshot.files.count == 2)
        let markers = try String(contentsOf: repo.root.appendingPathComponent("both"), encoding: .utf8)
        #expect(markers.contains("<<<<<<<"))
        try await check(snapshot, .conflict, "both", "ours\n", markers)
        try await check(snapshot, .conflict, "deleted", "", "theirs\n")
        for file in snapshot.files {
            try await WorkspaceGitChanges.validateIndex(of: file, in: snapshot)
        }
        try repo.git("add", ".")
        for file in snapshot.files {
            await #expect(throws: GitChangeReadError.indexChanged) {
                try await WorkspaceGitChanges.validateIndex(of: file, in: snapshot)
            }
        }
    }

    @Test func previewDoesNotRunConfiguredCommandsOrRefreshIndex() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("old\n", "same-size")
        try repo.write("other\n", "other")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        try repo.write("new\n", "same-size")
        try repo.write("other\n", "other")
        try repo.write("* filter=Driver diff=Driver\nother filter=Pipe\n", ".gitattributes")
        try repo.write("""
        [filter "Driver"]
            clean = "touch .git/ran; cat"
            required = true
        [filter "Pipe"]
            process = "touch .git/ran; exit 1"
            required = true
        [diff "Driver"]
            textconv = "touch .git/ran; cat"
            command = "touch .git/ran"
        """, ".git/custom")
        try repo.git("config", "include.path", "custom")
        try repo.git("config", "core.fsmonitor", "touch .git/ran")
        try repo.git("config", "diff.external", "touch .git/ran")
        try repo.git("config", "status.verbose", "true")
        let index = repo.root.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: index)
        let modified = try index.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        try await check(snapshot, .unstaged, "same-size", "old\n", "new\n")
        for file in snapshot.files {
            try await WorkspaceGitChanges.validateIndex(of: file, in: snapshot)
        }
        #expect(!snapshot.files.contains { $0.path == "other" })
        #expect(!FileManager.default.fileExists(atPath: repo.root.appendingPathComponent(".git/ran").path))
        #expect(try Data(contentsOf: index) == before)
        #expect(try index.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == modified)
    }

    @Test func rejectsLinksAtAnyDepthAndFilesReplacedByPipes() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let files = FileManager.default
        let folder = repo.root.appendingPathComponent("dir")
        let outside = repo.folder.appendingPathComponent("outside")
        let pipe = repo.root.appendingPathComponent("pipe")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try repo.write("outside", "dir/file")
        try repo.write("regular", "pipe")
        try files.createSymbolicLink(at: repo.root.appendingPathComponent("link"), withDestinationURL: outside.appendingPathComponent("file"))
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(snapshot.files.count == 3)
        try files.moveItem(at: folder, to: outside)
        try files.createSymbolicLink(at: folder, withDestinationURL: outside)
        try files.removeItem(at: pipe)
        try #require(mkfifo(pipe.path, 0o600) == 0)
        for file in snapshot.files {
            await #expect(throws: WorkspaceGitError.self) {
                _ = try await WorkspaceGitChanges.content(of: file, in: snapshot, expanded: true)
            }
        }
    }

    @Test func binaryImageAndLargeFilesUseSeparateBoundedPreviews() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let pixel = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try pixel.write(to: repo.root.appendingPathComponent("pixel"))
        try Data([0, 1, 2]).write(to: repo.root.appendingPathComponent("binary"))
        let size = 1_024 * 1_024 + 1
        try Data(repeating: 97, count: size).write(to: repo.root.appendingPathComponent("large"))
        try repo.git("add", ".")
        try Data(repeating: 97, count: 8 * 1_024 * 1_024 + 1).write(to: repo.root.appendingPathComponent("huge"))
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        func content(_ path: String, expanded: Bool = false) async throws -> GitChangeContent {
            let file = try #require(snapshot.files.first { $0.path == path })
            return try await WorkspaceGitChanges.content(of: file, in: snapshot, expanded: expanded)
        }
        guard case .image(nil, let data) = try await content("pixel"),
              case .binary(0, 3) = try await content("binary"),
              case .large(0, let bytes) = try await content("large"),
              case .text("", let expanded) = try await content("large", expanded: true) else {
            Issue.record("Incorrect file preview kind")
            return
        }
        #expect(data == pixel)
        #expect(bytes == size)
        #expect(expanded.utf8.count == size)
        let failure = await #expect(throws: WorkspaceGitError.self) { _ = try await content("huge", expanded: true) }
        #expect(failure?.localizedDescription.contains("8 MiB") == true)
    }

    @Test func boundedGitOutputNeverReturnsPartialData() async throws {
        let directory = FileManager.default.temporaryDirectory
        await #expect(throws: WorkspaceGitError.self) {
            _ = try await WorkspaceGit.preview(in: directory, ["--version"], maxBytes: 2)
        }
        let result = try await WorkspaceGit.preview(in: directory, ["--version"], maxBytes: 128)
        #expect(result.count > 2)
    }

    func check(
        _ snapshot: GitChangeSnapshot, _ group: GitChangeGroup, _ path: String, _ old: String, _ new: String
    ) async throws {
        let file = try #require(snapshot.files.first { $0.group == group && $0.path == path })
        guard case .text(let left, let right) = try await WorkspaceGitChanges.content(of: file, in: snapshot, expanded: false) else {
            Issue.record("Expected text for \(path)")
            return
        }
        #expect(left == old)
        #expect(right == new)
    }

    struct Repository {
        let folder: URL
        let root: URL

        init(name: String = "project") throws {
            let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            folder = directory.appendingPathComponent(UUID().uuidString)
            root = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try git("init", "-b", "main")
        }

        init(folder: URL, root: URL) {
            self.folder = folder
            self.root = root
        }

        func cleanUp() { try? FileManager.default.removeItem(at: folder) }

        func write(_ text: String, _ path: String) throws {
            try text.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }

        func git(_ arguments: String..., status: Int32 = 0) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", root.path, "-c", "user.name=Workspace", "-c", "user.email=test@example.invalid",
                                 "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"] + arguments
            process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == status)
        }
    }
}
