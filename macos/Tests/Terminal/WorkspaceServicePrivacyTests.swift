import AppKit
import Testing
@testable import Ghostty

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct WorkspaceServicePrivacyTests {
    @Test func aPasswordPromptAfterFocusLossRevokesPriorLogAccess() async throws {
        let files = try WorkspaceFilesFixture()
        defer { files.cleanUp() }
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = files.root.directory.path
        config.command = """
        /bin/sh -c 'stty icanon echo && echo service-open
        while [ ! -f prompt ]; do sleep 0.05; done
        stty icanon -echo && echo service-private
        exec /bin/sleep 120'
        """
        let owner = TerminalController(app, withBaseConfig: config)
        let window = try #require(owner.window)
        defer { window.close() }
        owner.sidebar.setMode(.workspace)
        let surface = try #require(owner.surfaceTree.first)
        let services = WorkspaceServices()
        services.attach(owner.sidebar)
        defer { services.detach(owner.sidebar) }
        for _ in 0..<125 where !surface.cachedVisibleContents.get().contains("service-open") {
            try await Task.sleep(for: .milliseconds(40))
        }
        try #require(surface.cachedVisibleContents.get().contains("service-open"))
        owner.sidebar.openServices()
        services.updateProtection()
        try #require(!services.protected)
        let generation = services.privacyGeneration
        let log = WorkspaceServiceLogTextView()
        log.string = "fixture"
        log.selectAll(nil)
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        try Data().write(to: files.root.directory.appendingPathComponent("prompt"))
        for _ in 0..<125 where !surface.cachedVisibleContents.get().contains("service-private") {
            try await Task.sleep(for: .milliseconds(40))
        }
        try #require(surface.cachedVisibleContents.get().contains("service-private"))
        // An unfocused terminal's cached notification can still say "ordinary input".
        surface.passwordInput = false
        for _ in 0..<30 where !services.protected { try await Task.sleep(for: .milliseconds(40)) }
        #expect(services.protected)
        #expect(!services.outputAllowed())
        #expect(!log.writeSelection(to: clipboard, type: .string))
        #expect(clipboard.string(forType: .string) == nil)
        #expect(services.privacyGeneration != generation)
        services.detach(owner.sidebar)
        #expect(!services.protected)
        #expect(!services.outputAllowed(since: generation))
    }
}
