import Darwin
import Foundation
import SwiftUI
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
    @MainActor
    @Test func expandingEarlierFoldersKeepsSelectedFileUnderItsParent() async throws {
        let fixture = try WorkspaceFilesFixture()
        defer { fixture.cleanUp() }
        for path in ["Alpha/shared.txt", "Beta/shared.txt", "Gamma/selected.txt"] {
            try fixture.write(path, path)
        }

        let directory = fixture.root.directory
        let project = WorkspaceProject(id: UUID(), directory: directory, name: "Sample project")
        let host = NSHostingView(rootView: WorkspaceFilesView(
            model: TerminalSidebarModel(), project: project, directory: directory
        ).environment(\.accessibilityEnabled, true))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: host.fittingSize),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func scrollViews() -> [NSScrollView] {
            host.accessibilityChildren()?.compactMap { $0 as? NSScrollView } ?? []
        }

        // SwiftUI exposes lazy rows through hit testing. Group hits by frame
        // so duplicate paths in different rows stay visible to the assertion.
        func rows() -> [(path: String, button: AnyObject)] {
            guard let tree = scrollViews().first(where: { !($0.documentView is NSTextView) }) else { return [] }
            let bounds = tree.accessibilityFrame()
            var result: [(String, AnyObject)] = []
            var previous: NSRect?
            for rowY in stride(from: bounds.maxY, to: bounds.minY, by: -8) {
                let point = NSPoint(x: bounds.midX, y: rowY)
                guard let button = host.accessibilityHitTest(point) as AnyObject?,
                      let path = button.accessibilityHelp?(),
                      let frame = button.accessibilityFrame?(), frame != previous else { continue }
                result.append((path, button))
                previous = frame
            }
            return result
        }

        func check(_ paths: [String], preview: String? = nil, press: String? = nil) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while true {
                host.layoutSubtreeIfNeeded()
                let visible = rows()
                let actual = visible.map(\.path)
                let text = scrollViews().compactMap { $0.documentView as? NSTextView }.first?.string
                if (actual != paths || text != preview) && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                    continue
                }
                try #require(actual == paths)
                try #require(text == preview)
                // The help string identifies the path even when the visible name is missing.
                let labels = visible.compactMap { $0.button.accessibilityLabel?() }
                let selectedPaths = visible.filter { $0.button.isAccessibilitySelected?() == true }.map(\.path)
                #expect(labels == paths.map { ($0 as NSString).lastPathComponent })
                #expect(selectedPaths == (preview.map { [$0] } ?? []))
                guard let press else { return }
                let button = try #require(visible.first { $0.path == press }?.button)
                try #require(button.accessibilityPerformPress?() == true)
                return
            }
        }

        // Insert siblings *above* the selected row to expose reused child lists.
        let selected = "Gamma/selected.txt"
        let gamma = ["Alpha", "Beta", "Gamma", selected]
        let betaAndGamma = ["Alpha", "Beta", "Beta/shared.txt", "Gamma", selected]
        let all = ["Alpha", "Alpha/shared.txt", "Beta", "Beta/shared.txt", "Gamma", selected]
        try await check(["Alpha", "Beta", "Gamma"], press: "Gamma")
        try await check(gamma, press: selected)
        try await check(gamma, preview: selected, press: "Beta")
        try await check(betaAndGamma, preview: selected, press: "Alpha")
        try await check(all, preview: selected, press: "Alpha/shared.txt")
        try await check(all, preview: "Alpha/shared.txt", press: "Beta/shared.txt")
        try await check(all, preview: "Beta/shared.txt", press: "Alpha")
        try await check(betaAndGamma, preview: "Beta/shared.txt", press: "Alpha")
        try await check(all, preview: "Beta/shared.txt")
    }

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

    @MainActor
    @Test func markdownOpenedAtLineCanSwitchToPreviewAndBack() async throws {
        let fixture = try WorkspaceFilesFixture()
        defer { fixture.cleanUp() }
        try fixture.write("README.md", "# Title\n\nBody")
        let file = WorkspaceFilesEntry(path: "README.md", folder: false)
        let host = NSHostingView(rootView: WorkspaceFilesPreview(root: fixture.root, file: file, initialLine: 3))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 320),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func find<ViewType: NSView>(_ type: ViewType.Type, in view: NSView) -> ViewType? {
            if let match = view as? ViewType { return match }
            return view.subviews.lazy.compactMap { find(type, in: $0) }.first
        }
        func waitForSource(_ visible: Bool) async throws {
            for _ in 0..<100 {
                window.displayIfNeeded()
                if (find(NSTextView.self, in: host) != nil) == visible { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("Unexpected Markdown source visibility")
        }
        try await waitForSource(true)
        let picker = try #require(find(NSSegmentedControl.self, in: host))
        #expect(picker.selectedSegment == 1)
        for segment in [0, 1] {
            picker.selectedSegment = segment
            try #require(picker.sendAction(picker.action, to: picker.target))
            try await waitForSource(segment == 1)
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
