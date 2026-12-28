import Foundation
import Testing
@testable import Ghostty

@Suite
struct WorkspaceSmartLinkTests {
    @Test
    func parsesLocalDevURLs() {
        #expect(
            WorkspaceSmartLink.parse("localhost:3000")
                == .localWeb(URL(string: "http://localhost:3000")!)
        )
        #expect(
            WorkspaceSmartLink.parse("localhost:8080/api/v1?ok=1")
                == .localWeb(URL(string: "http://localhost:8080/api/v1?ok=1")!)
        )
        #expect(
            WorkspaceSmartLink.parse("127.0.0.1:5173")
                == .localWeb(URL(string: "http://127.0.0.1:5173")!)
        )
        #expect(
            WorkspaceSmartLink.parse("[::1]:4000/status")
                == .localWeb(URL(string: "http://[::1]:4000/status")!)
        )
        #expect(WorkspaceSmartLink.parseLocalWeb("localhost:99999") == nil)
        #expect(WorkspaceSmartLink.parseLocalWeb("localhost:0") == nil)
    }

    @Test
    func parsesFileLocationsWithLineAndColumn() {
        #expect(
            WorkspaceSmartLink.parse("src/config/url.zig:109:5")
                == .fileLocation(path: "src/config/url.zig", line: 109, column: 5)
        )
        #expect(
            WorkspaceSmartLink.parse("/Users/dev/app.swift:42")
                == .fileLocation(path: "/Users/dev/app.swift", line: 42, column: nil)
        )
        #expect(
            WorkspaceSmartLink.parse("./lib/foo.rs(18,4)")
                == .fileLocation(path: "./lib/foo.rs", line: 18, column: 4)
        )
        #expect(
            WorkspaceSmartLink.parse("~/notes.md:7")
                == .fileLocation(path: "~/notes.md", line: 7, column: nil)
        )
        // Explicit URI schemes must not be misclassified as local paths.
        #expect(WorkspaceSmartLink.parse("https://example.com:8080/foo") == nil)
    }

    @Test
    func parsesGitCommitHashesAndRejectsNoise() {
        #expect(WorkspaceSmartLink.parse("673ee8a9b") == .commitHash("673ee8a9b"))
        #expect(
            WorkspaceSmartLink.parse("f35093ab89aff3e42e5ec202cf79073b5d40a763")
                == .commitHash("f35093ab89aff3e42e5ec202cf79073b5d40a763")
        )
        #expect(!WorkspaceSmartLink.isCommitHash("12345678"))
        #expect(!WorkspaceSmartLink.isCommitHash("decafbad"))
        #expect(!WorkspaceSmartLink.isCommitHash("a1b2c3"))
        #expect(!WorkspaceSmartLink.isCommitHash("#a1b2c3d"))
        #expect(!WorkspaceSmartLink.isCommitHash("673EE8A9B"))
    }

    @Test
    func rejectsUnsafeCharacters() {
        #expect(WorkspaceSmartLink.parse("localhost:3000\u{202E}/foo") == nil)
        #expect(WorkspaceSmartLink.parse("/tmp/foo.txt:10\n") == nil)
    }

    @Test
    func buildsExternalEditorURLs() {
        #expect(
            WorkspaceSmartLink.externalEditorURL(
                bundleIdentifier: "com.microsoft.VSCode",
                filePath: "/tmp/my file.swift",
                line: 42,
                column: 7
            )?.absoluteString == "vscode://file/tmp/my%20file.swift:42:7"
        )
        #expect(
            WorkspaceSmartLink.externalEditorURL(
                bundleIdentifier: "dev.zed.Zed",
                filePath: "/tmp/main.zig",
                line: 12,
                column: nil
            )?.absoluteString == "zed://file/tmp/main.zig:12"
        )
        #expect(
            WorkspaceSmartLink.externalEditorURL(
                bundleIdentifier: "com.apple.TextEdit",
                filePath: "/tmp/main.zig",
                line: 12,
                column: nil
            ) == nil
        )
    }

    @Test
    func localPortsRequireAWholeValidNumberAndKeepQueriesAndFragments() {
        for raw in ["localhost:8080?hello=1", "[::1]:65535#section", "localhost:8080/?key=value#part"] {
            #expect(WorkspaceSmartLink.parse(raw) == .localWeb(URL(string: "http://\(raw)")!))
        }
        for raw in ["localhost:3000abc", "localhost:123456/path", "localhost:65536", "localhost:0", "localhost:000001"] {
            #expect(WorkspaceSmartLink.parse(raw) == nil)
        }
    }

    @Test
    func editorLinksRequireConfirmationForTheFinalDestination() throws {
        for bundle in ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92",
                       "com.exafunction.windsurf", "dev.zed.Zed", "com.google.antigravity"] {
            let target = try #require(WorkspaceSmartLink.externalEditorTarget(
                bundleIdentifier: bundle, filePath: "/tmp/example.swift", line: 42, column: 7
            ))
            guard case .confirm(let url) = target.decision else {
                Issue.record("An editor link must ask for confirmation")
                continue
            }
            #expect(url.path == "/tmp/example.swift:42:7")
        }
    }

    @Test
    func markdownLineNavigationOnlyDeterminesTheInitialMode() {
        #expect(WorkspaceFilePreviewMode(isMarkdown: true, initialLine: 3) == .source)
        #expect(WorkspaceFilePreviewMode(isMarkdown: true, initialLine: nil) == .preview)
        #expect(WorkspaceFilePreviewMode(isMarkdown: false, initialLine: nil) == .source)
    }
}
