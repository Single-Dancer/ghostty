import SwiftUI
import GhosttyKit

func sortedTerminalPaletteOptions(_ options: [CommandOption]) -> [CommandOption] {
    options.sorted { lhs, rhs in
        let lhsTitle = lhs.title.replacingOccurrences(of: ":", with: "\t")
        let rhsTitle = rhs.title.replacingOccurrences(of: ":", with: "\t")
        let comparison = lhsTitle.localizedCaseInsensitiveCompare(rhsTitle)
        if comparison != .orderedSame {
            return comparison == .orderedAscending
        }
        if let lhsKey = lhs.sortKey, let rhsKey = rhs.sortKey {
            return lhsKey < rhsKey
        }
        return false
    }
}

struct TerminalCommandPaletteView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    /// The surface that this command palette represents.
    let surfaceView: Ghostty.SurfaceView

    /// Set this to true to show the view, this will be set to false if any actions
    /// result in the view disappearing.
    @Binding var isPresented: Bool

    /// The configuration so we can lookup keyboard shortcuts.
    @ObservedObject var ghosttyConfig: Ghostty.Config

    /// The update view model for showing update commands.
    var updateViewModel: UpdateViewModel?

    /// The callback when an action is submitted.
    var onAction: ((String) -> Void)

    var body: some View {
        ZStack {
            if isPresented {
                GeometryReader { geometry in
                    VStack {
                        Spacer().frame(height: geometry.size.height * 0.05)

                        ResponderChainInjector(responder: surfaceView)
                            .frame(width: 0, height: 0)

                        CommandPaletteView(
                            isPresented: $isPresented,
                            backgroundColor: ghosttyConfig.backgroundColor,
                            options: commandOptions
                        )
                        .zIndex(1) // Ensure it's on top

                        Spacer()
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                }
            }
        }
        .onChange(of: isPresented) { newValue in
            // When the command palette disappears we need to send focus back to the
            // surface view we were overlaid on top of, unless a palette action has
            // opened a sheet, preview, or switched focus elsewhere.
            if !newValue {
                // Has to be on queue because onChange happens on a user-interactive
                // thread and Xcode is mad about this call on that.
                DispatchQueue.main.async { [weak previous = surfaceView.window?.firstResponder] in
                    guard !isPresented, shouldRestoreFocus, let window = surfaceView.window else { return }
                    // A new responder may have taken focus since the palette closed.
                    if let current = window.firstResponder, current !== previous, current !== window { return }
                    window.makeFirstResponder(surfaceView)
                }
            }
        }
    }

    private var shouldRestoreFocus: Bool {
        guard let window = surfaceView.window, window.attachedSheet == nil, window.isKeyWindow else { return false }
        if let controller = BaseTerminalController.controller(owning: surfaceView) as? TerminalController {
            let sidebar = controller.sidebar
            if sidebar.toolRequest != nil || sidebar.newSessionRequest != nil ||
                sidebar.groupRequest != nil || sidebar.historyProject != nil ||
                sidebar.showsAgentOverview || sidebar.gitPreview != nil || sidebar.timeline != nil ||
                sidebar.isSessionSwitcherActive {
                return false
            }
            if let focused = controller.focusedSurface, focused !== surfaceView {
                return false
            }
        }
        return true
    }

    /// All commands available in the command palette, combining update, workspace, and terminal options.
    private var commandOptions: [CommandOption] {
        var options: [CommandOption] = []
        // Updates always appear first
        options.append(contentsOf: updateOptions)

        // Sort the rest. We replace ":" with a character that sorts before space
        // so that "Foo:" sorts before "Foo Bar:". Use sortKey as a tie-breaker
        // for stable ordering when titles are equal.
        let workspaceOptions = WorkspaceCommandPalette.options(for: surfaceView, config: ghosttyConfig)
        options.append(contentsOf: sortedTerminalPaletteOptions(workspaceOptions + jumpOptions + terminalOptions))
        return options
    }

    /// Commands for installing or canceling available updates.
    private var updateOptions: [CommandOption] {
        var options: [CommandOption] = []

        guard let updateViewModel else {
            return options
        }

        if updateViewModel.state.isInstallable {
            // We override the update available one only because we want to properly
            // convey it'll go all the way through.
            let title: String
            if case .updateAvailable = updateViewModel.state {
                title = localized("Update Ghostty and Restart")
            } else {
                title = updateViewModel.text
            }

            options.append(CommandOption(
                id: .installUpdate,
                title: title,
                description: updateViewModel.description,
                leadingIcon: updateViewModel.iconName ?? "shippingbox.fill",
                badge: updateViewModel.badge,
                emphasis: true
            ) {
                (NSApp.delegate as? AppDelegate)?.updateController.viewModel.state.confirm()
            })
        }

        if updateViewModel.state.isCancellable {
            options.append(CommandOption(
                id: .cancelUpdate,
                title: localized("Cancel or Skip Update"),
                description: localized("Dismiss the current update process")
            ) {
                updateViewModel.state.cancel()
            })
        }

        return options
    }

    /// Custom commands from the command-palette-entry configuration.
    private var terminalOptions: [CommandOption] {
        guard let appDelegate = NSApp.delegate as? AppDelegate else { return [] }
        return appDelegate.ghostty.config.commandPaletteEntries
            .filter { command in
                guard command.isSupported else { return false }
                if let little = surfaceView.window?.windowController as? LittleTerminalController {
                    if command.actionKey == "move_to_workspace" { return little.canTransfer }
                    return !["new_tab", "new_split", "toggle_split_zoom"].contains(command.actionKey)
                }
                return command.actionKey != "move_to_workspace"
            }
            .enumerated()
            .map { index, command in
                let symbols = appDelegate.ghostty.config.keyboardShortcut(for: command.action)?.keyList
                let text = command.paletteText(in: language.resources)
                return CommandOption(
                    id: .command(action: command.action, index: index),
                    title: text.title,
                    originalTitle: text.title == command.title ? nil : command.title,
                    description: text.description,
                    symbols: symbols
                ) {
                    onAction(command.action)
                }
            }
    }

    /// Commands for jumping to other terminal surfaces.
    private var jumpOptions: [CommandOption] {
        TerminalController.all.flatMap { controller -> [CommandOption] in
            guard let window = controller.window else { return [] }

            let color = (window as? TerminalWindow)?.tabColor
            let displayColor = color != TerminalTabColor.none ? color : nil

            return controller.surfaceTree.map { surface in
                let terminalTitle = surface.title.isEmpty ? window.title : surface.title
                let displayTitle: String
                if let override = controller.titleOverride, !override.isEmpty {
                    displayTitle = override
                } else if !terminalTitle.isEmpty {
                    displayTitle = terminalTitle
                } else {
                    displayTitle = localized("Untitled")
                }
                let pwd = surface.pwd?.abbreviatedPath
                let subtitle: String? = if let pwd, !displayTitle.contains(pwd) {
                    pwd
                } else {
                    nil
                }

                return CommandOption(
                    id: .surface(surface.id),
                    title: localized("Focus: \(displayTitle)"),
                    subtitle: subtitle,
                    leadingIcon: "rectangle.on.rectangle",
                    leadingColor: displayColor?.displayColor.map { Color($0) },
                    sortKey: ObjectIdentifier(surface)
                ) {
                    NotificationCenter.default.post(
                        name: Ghostty.Notification.ghosttyPresentTerminal,
                        object: surface
                    )
                }
            }
        }
    }

}

/// This is done to ensure that the given view is in the responder chain.
private struct ResponderChainInjector: NSViewRepresentable {
    let responder: NSResponder

    func makeNSView(context: Context) -> NSView {
        let dummy = NSView()
        DispatchQueue.main.async {
            dummy.nextResponder = responder
        }
        return dummy
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
