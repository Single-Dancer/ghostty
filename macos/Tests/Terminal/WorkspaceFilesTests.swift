import Darwin
import Foundation
import Testing
@testable import Ghostty

struct WorkspaceFilesFixture {
    let base: URL
    let root: WorkspaceFilesRoot

    init() throws {
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let project = staging.appendingPathComponent("Sample project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        base = staging.resolvingSymlinksInPath()
        root = try WorkspaceFilesRoot(project.resolvingSymlinksInPath())
    }

    func write(_ path: String, _ contents: String) throws {
        let destination = root.directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: destination, atomically: true, encoding: .utf8)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: base)
    }
}

struct WorkspaceFilesTests {
    @Test func immediateChildrenAndBoundedRecursiveSearch() async throws {
        let fixture = try WorkspaceFilesFixture()
        defer { fixture.cleanUp() }
        try fixture.write("Sources/Café.swift", "let first = 1")
        try fixture.write("Sources/App.swift", "let second = 2")
        try fixture.write(".git/internal.swift", "ignored")
        try fixture.write("README.MD", "# Sample project")
        let top = try await fixture.root.list("")
        #expect(top.entries.map(\.name) == ["Sources", "README.MD"])
        #expect(top.entries.first?.folder == true)
        #expect(top.entries.last?.isMarkdown == true)
        let matches = try await fixture.root.list("", query: "sources/", limit: 1)
        #expect(matches.entries.count == 1)
        #expect(matches.partial)
        let all = try await fixture.root.list("", query: ".SWIFT")
        #expect(all.entries.count == 2)
        #expect(!all.partial)
        #expect(try await fixture.root.preview("Sources/App.swift") == "let second = 2")
    }

    @Test func cancelledSearchStopsBeforeReading() async throws {
        let fixture = try WorkspaceFilesFixture()
        defer { fixture.cleanUp() }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.root.list("", query: "not present")
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test func linksAndReplacedRootCannotChangePreviewBoundary() async throws {
        let fixture = try WorkspaceFilesFixture()
        defer { fixture.cleanUp() }
        let manager = FileManager.default
        try fixture.write("child/note", "sample")
        let child = fixture.root.directory.appendingPathComponent("child")
        let entry = try #require(try await fixture.root.list("child").entries.first)
        let other = fixture.base.appendingPathComponent("other")
        try manager.moveItem(at: child, to: other)
        try manager.createSymbolicLink(at: child, withDestinationURL: other)
        await #expect(throws: POSIXError.self) { _ = try await fixture.root.preview(entry.path) }
        #expect(throws: POSIXError.self) { _ = try fixture.root.checkedPath(entry) }
        await #expect(throws: WorkspaceLaunchError.self) { _ = try await fixture.root.preview("../other/note") }
        let files = try await fixture.root.list("", query: "note")
        #expect(files.entries.isEmpty)
        try manager.moveItem(at: fixture.root.directory, to: fixture.base.appendingPathComponent("old"))
        try fixture.write("child/note", "replaced")
        await #expect(throws: WorkspaceLaunchError.self) { _ = try await fixture.root.preview(entry.path) }
    }

    @Test func unsafePathsAndBinaryOrOversizedFiles() async throws {
        let fixture = try WorkspaceFilesFixture()
        defer { fixture.cleanUp() }
        let root = fixture.root
        try fixture.write("code\nexit", "sample")
        try fixture.write("not-text", "foo\0bar")
        try fixture.write("large", String(repeating: "a", count: 1_024 * 1_024 + 1))
        let fifo = root.directory.appendingPathComponent("fifo")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        #expect(throws: WorkspaceFilesError.unsafePath) {
            _ = try root.checkedPath(.init(path: "code\nexit", folder: false))
        }
        for path in ["not-text", "large", "fifo"] {
            await #expect(throws: WorkspaceFilesError.self) { _ = try await root.preview(path) }
        }
    }

    @Test func renderedMarkdownPreservesHeadingsAndListsWithoutActiveLinksOrImages() async throws {
        let rendered = try await WorkspaceFilesPreview.render("""
        # Sample

        - [Link](https://example.invalid)
        - ![Image](https://example.invalid/image.png)
        """)
        #expect(String(rendered.characters).contains("Sample\n• Link\n• Image"))
        #expect(rendered.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
    }
}
