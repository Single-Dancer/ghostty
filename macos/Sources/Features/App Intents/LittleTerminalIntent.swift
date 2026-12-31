import AppKit
import AppIntents

struct LittleTerminalIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Little Terminal"
    static var description = IntentDescription("Open Little Terminal. If it is already open, then do nothing.")

#if compiler(>=6.2)
    @available(macOS 26.0, *)
    static var supportedModes: IntentModes = .background
#endif

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[TerminalEntity]> {
        guard await requestIntentPermission() else {
            throw GhosttyIntentError.permissionDenied
        }

        guard let delegate = NSApp.delegate as? AppDelegate else {
            throw GhosttyIntentError.appUnavailable
        }

        let wasInitialized = delegate.hasLittleTerminals

        // This is safe to call even if it is already shown.
        let controller = delegate.mostRecentLittleTerminal

        controller.animateIn()

        // Grab all our terminals
        var terminals: [TerminalEntity] = []
        for view in controller.surfaceTree.root?.leaves() ?? [] {
            if wasInitialized {
                terminals.append(TerminalEntity(view))
            } else {
                terminals.append(await TerminalEntity(view: view))
            }
        }

        return .result(value: terminals)
    }
}
