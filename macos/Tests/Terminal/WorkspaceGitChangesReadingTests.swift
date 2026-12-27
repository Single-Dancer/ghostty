import Foundation
import Testing
@testable import Ghostty

extension WorkspaceGitChangesTests {
    @Test func submodulePointersPreviewCommitsWithoutReadingNestedChanges() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let module = Repository(folder: repo.folder, root: repo.root.appendingPathComponent("nested"))
        try repo.git("init", "-b", "main", "nested")
        func commit(_ message: String) throws -> String {
            try module.write(message, "item")
            try module.git("add", "item")
            try module.git("commit", "-m", message)
            return try String(contentsOf: module.root.appendingPathComponent(".git/refs/heads/main"), encoding: .utf8)
                .trimmingCharacters(in: .newlines)
        }
        let original = try commit("first")
        try repo.git("update-index", "--add", "--cacheinfo", "160000,\(original),nested")
        try repo.git("commit", "-m", "add gitlink")
        let staged = try commit("second")
        try repo.git("add", "nested")
        let onlyStaged = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(onlyStaged.files.count == 1)
        try await check(onlyStaged, .staged, "nested", "Subproject commit \(original)\n", "Subproject commit \(staged)\n")
        let working = try commit("third")
        try module.write("dirty", "item")
        try module.write("* filter=forbidden\n", ".gitattributes")
        try module.git("config", "filter.forbidden.clean", "touch .git/ran; cat")
        try repo.git("config", "status.submoduleSummary", "true")
        let both = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(both.files.count == 2)
        try await check(both, .unstaged, "nested", "Subproject commit \(staged)\n", "Subproject commit \(working)\n")
        try repo.git("update-index", "--cacheinfo", "160000,\(working),nested")
        try repo.git("commit", "-m", "commit only the pointer")
        let dirty = try await WorkspaceGitChanges.snapshot(in: repo.root)
        #expect(dirty.files.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: module.root.appendingPathComponent(".git/ran").path))
    }

    @Test func worktreeEncodingAndLineEndingsFollowEffectiveGitAttributes() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("""
        *.txt text eol=crlf
        plain.txt -text
        *.wide text working-tree-encoding=UTF-16LE
        *.alias text working-tree-encoding=UTF16LE
        *.utf32 text working-tree-encoding=UTF32LE
        *.marked text working-tree-encoding=UTF-16LE-BOM
        """, ".gitattributes")
        let original = "first\nsecond\nthird\nlast\n"
        let changed = "first\nnew\nthird\nlast\n"
        func write(_ text: String, plain: String) throws {
            try repo.write(text.replacingOccurrences(of: "\n", with: "\r\n"), "dos.txt")
            try repo.write(plain, "plain.txt")
            try repo.write(plain, "plain")
            let bytes = try #require(text.data(using: .utf16LittleEndian))
            try bytes.write(to: repo.root.appendingPathComponent("utf16.wide"))
            try bytes.write(to: repo.root.appendingPathComponent("utf16.alias"))
            let utf32 = try #require(text.data(using: .utf32LittleEndian))
            try utf32.write(to: repo.root.appendingPathComponent("wide.utf32"))
            try (Data([0xff, 0xfe]) + bytes).write(to: repo.root.appendingPathComponent("utf16.marked"))
        }
        try write(original, plain: original)
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        let raw = changed.replacingOccurrences(of: "\n", with: "\r\n")
        try write(changed, plain: raw)
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        try await check(snapshot, .unstaged, "dos.txt", original, changed)
        try await check(snapshot, .unstaged, "utf16.wide", original, changed)
        try await check(snapshot, .unstaged, "utf16.alias", original, changed)
        try await check(snapshot, .unstaged, "wide.utf32", original, changed)
        try await check(snapshot, .unstaged, "utf16.marked", original, changed)
        try await check(snapshot, .unstaged, "plain.txt", original, raw)
        try await check(snapshot, .unstaged, "plain", original, raw)
    }

    @Test func truncatedCodeUnitsCannotDisappearDuringWorktreeDecoding() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("odd working-tree-encoding=UTF-16LE\nshort working-tree-encoding=UTF-32LE\n", ".gitattributes")
        try Data([65, 0, 66]).write(to: repo.root.appendingPathComponent("odd"))
        try Data([65, 0, 0, 0, 66, 0]).write(to: repo.root.appendingPathComponent("short"))
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        for path in ["odd", "short"] {
            let file = try #require(snapshot.files.first { $0.path == path })
            await #expect(throws: WorkspaceGitError.self) {
                _ = try await WorkspaceGitChanges.content(of: file, in: snapshot, expanded: false)
            }
        }
    }

    @Test func identOnlyCollapsesExpandedMarkersOnTheSameLine() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.write("ident.txt ident text eol=crlf\nraw ident -text\n", ".gitattributes")
        let original = "$Id$ $Id$$Id$\nfirst\n$Id: unfinished\nnext $\n"
        let expanded = "$Id: old $ $Id:other$$Id:$\nsecond\n$Id: unfinished\nnext $\n"
        for name in ["ident.txt", "raw", "plain"] { try repo.write(original, name) }
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        try repo.write(expanded.replacingOccurrences(of: "\n", with: "\r\n"), "ident.txt")
        try repo.write(expanded, "raw")
        try repo.write(expanded, "plain")
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let canonical = original.replacingOccurrences(of: "first", with: "second")
        try await check(snapshot, .unstaged, "ident.txt", original, canonical)
        try await check(snapshot, .unstaged, "raw", original, canonical)
        try await check(snapshot, .unstaged, "plain", original, expanded)
    }

    @Test func automaticConversionRespectsExistingCRLFAndNeverRunsGlobalFilters() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let home = Repository(folder: repo.folder, root: repo.folder)
        try repo.write("base\n", "normal")
        try repo.write("base\r\n", "already")
        try repo.write("base\r\n", "forced")
        try repo.write("base\n", "same-size")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        try home.write("""
        [core]
            autocrlf = input
            attributesFile = ~/attrs
            fsmonitor = touch .git/ran
        [filter "global"]
            clean = "touch .git/ran; cat"
            required = true
        """, ".gitconfig")
        try home.write("already text=auto\nforced text\nsame-size filter=global\n", "attrs")
        for path in ["normal", "already", "forced"] { try repo.write("next\r\n", path) }
        try repo.write("next\n", "same-size")
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root, environment: ["HOME": repo.folder.path])
        try await check(snapshot, .unstaged, "normal", "base\n", "next\n")
        try await check(snapshot, .unstaged, "already", "base\r\n", "next\r\n")
        try await check(snapshot, .unstaged, "forced", "base\r\n", "next\n")
        try await check(snapshot, .unstaged, "same-size", "base\n", "next\n")
        #expect(!FileManager.default.fileExists(atPath: repo.root.appendingPathComponent(".git/ran").path))
    }

    @Test func preservesAddedAndRemovedUTF8ByteOrderMarks() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let plain = "abc\n"
        let marked = "\u{feff}" + plain
        try repo.write(plain, "add")
        try repo.write(marked, "remove")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        try repo.write(marked, "add")
        try repo.write(plain, "remove")
        let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root)
        try await check(snapshot, .unstaged, "add", plain, marked)
        try await check(snapshot, .unstaged, "remove", marked, plain)
    }

    @Test func globalIgnoreRespectsHomeIncludesDefaultAndLocalOverride() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        let home = Repository(folder: repo.folder, root: repo.folder)
        try FileManager.default.createDirectory(
            at: repo.folder.appendingPathComponent(".config/git"), withIntermediateDirectories: true
        )
        try home.write("default.local\n", ".config/git/ignore")
        try home.write("product.local\n", "custom")
        try repo.write("ignore.local\n", ".git/localIgnore")
        for path in ["default.local", "product.local", "ignore.local"] { try repo.write(path, path) }
        func visible() async throws -> [String] {
            let snapshot = try await WorkspaceGitChanges.snapshot(in: repo.root, environment: ["HOME": repo.folder.path])
            return snapshot.files.map(\.path).sorted()
        }
        #expect(try await visible() == ["ignore.local", "product.local"])
        try home.write("[include]\n path = ~/.includes\n", ".gitconfig")
        try home.write("[core]\n excludesFile = ~/custom\n", ".includes")
        #expect(try await visible() == ["default.local", "ignore.local"])
        try repo.git("config", "core.excludesFile", ".git/localIgnore")
        #expect(try await visible() == ["default.local", "product.local"])
        try repo.git("config", "core.excludesFile", "~/custom")
        #expect(try await visible() == ["default.local", "ignore.local"])
    }

    @Test func modeChangesAndNewIndexEntriesInvalidateOnlyWorkingComparisons() async throws {
        let repo = try Repository()
        defer { repo.cleanUp() }
        try repo.git("config", "core.fileMode", "true")
        try repo.write("script\n", "script")
        try repo.git("add", ".")
        try repo.git("commit", "-m", "base")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.root.appendingPathComponent("script").path)
        try repo.write("new\n", ":(glob)*")
        let first = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let unstaged = try #require(first.files.first { $0.path == "script" })
        #expect(unstaged.oldMode == "100644")
        #expect(unstaged.newMode == "100755")
        for file in first.files {
            try await WorkspaceGitChanges.validateIndex(of: file, in: first)
        }
        try repo.git("add", ".")
        for file in first.files {
            await #expect(throws: GitChangeReadError.indexChanged) {
                try await WorkspaceGitChanges.validateIndex(of: file, in: first)
            }
        }
        let second = try await WorkspaceGitChanges.snapshot(in: repo.root)
        let staged = try #require(second.files.first { $0.path == "script" })
        #expect(staged.oldMode == "100644")
        #expect(staged.newMode == "100755")
        try await check(second, .staged, "script", "script\n", "script\n")
    }
}
