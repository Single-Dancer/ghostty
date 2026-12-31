import Combine
import SwiftUI

extension TerminalWindow {
    func installWorkspaceContext(_ model: TerminalSidebarModel) {
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        let title = WorkspaceContextTitle(model: model, tab: model.current)
        accessory.view = NSHostingView(rootView: title.interfaceLanguage())
        addTitlebarAccessoryViewController(accessory)
        accessory.view.translatesAutoresizingMaskIntoConstraints = false
        workspaceContextView = accessory.view
        syncWindowTitleAppearance()
    }
}

private struct WorkspaceContextTitle: View {
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject var tab: TerminalSidebarTab
    @State private var width: CGFloat?

    var body: some View {
        // Only the selected tab has a populated sidebar. Remove the observer
        // and all path text when entering the privacy-sensitive overview.
        if let review = model.gitPreview, !model.usesGlass {
            WorkspaceGitPreviewTitle(review: review, width: availableWidth)
                .onReceive(windowResizes) { width = $0 }
        } else if model.isVisible, !model.usesGlass, model.mode == .workspace, !model.tabs.isEmpty,
           !model.showsAgentOverview, !model.coversTerminal, let location = tab.location {
            WorkspaceContextFields(location: location, tab: tab, width: availableWidth)
                .id(location)
                .padding(.trailing, 12)
                .frame(maxWidth: availableWidth, alignment: .trailing)
                .frame(height: titleHeight)
                .onAppear { width = tab.window?.frame.width }
                .onReceive(windowResizes) { width = $0 }
        }
    }

    private var windowResizes: some Publisher<CGFloat, Never> {
        NotificationCenter.default.publisher(for: NSWindow.didResizeNotification, object: tab.window)
            .compactMap { ($0.object as? NSWindow)?.frame.width }
    }

    private var availableWidth: CGFloat {
        let reserved = model.isAvailable ? TerminalDisplayOptions.accessoryWidth : 0
        let windowWidth = max(0, (width ?? tab.window?.frame.width ?? 0) - reserved)
        // Keep room for the window controls, proxy icon and a short task title.
        return min(680, max(0, windowWidth - 164), windowWidth * 0.65)
    }

    private var titleHeight: CGFloat {
        if #available(macOS 26.0, *) { return 32 }
        return 28
    }
}

struct WorkspaceContextFields: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let location: WorkspaceSessionLocation
    let tab: TerminalSidebarTab
    let width: CGFloat
    var compactPath = false
    @State private var git: WorkspaceGitContext.State = .plain
    @State private var refresh = 0

    var body: some View {
        HStack(spacing: width < 320 ? 9 : compactPath ? 26 : 14) {
            if let directory = location.directory {
                if case .repository(let context) = git {
                    if width >= 180 {
                        let path = pathLabel(directory)
                        field("folder", text: path).truncationMode(.head)
                    }
                    WorkspaceBranchButton(name: context.head.label, compact: compactPath) {
                        tab.window?.terminalController?.openGitPreview(at: location, root: context.root)
                    }
                    .layoutPriority(1)
                    if width >= 245 {
                        field("square.stack.3d.up", text: treeLabel(context))
                    }
                } else {
                    field("folder", text: compactPath ? pathLabel(directory) : WorkspaceSessionLocation.shortPath(directory))
                        .truncationMode(.head)
                    if git == .unavailable { Text("Git information unavailable") }
                }
            } else {
                Text(location.pending ? localized("Waiting to start") : localized("No directory reported"))
            }
        }
        .font(.system(size: compactPath ? 13 : 12))
        .foregroundStyle(compactPath ? .primary : .secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .help(details)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: details))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard let window = note.object as? NSWindow, window === tab.window else { return }
            refresh += 1
        }
        .task(id: refresh) {
            guard let path = location.directory else { return }
            // Don't start Git processes for tabs merely passed through with the keyboard.
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch { return }
            await WorkspaceGitContext.observe(at: path) { value in
                guard !Task.isCancelled else { return }
                git = value
            }
        }
    }

    private func pathLabel(_ directory: String) -> String {
        if compactPath || width < 320 { return (directory as NSString).lastPathComponent }
        return WorkspaceSessionLocation.shortPath(directory)
    }

    private func treeLabel(_ context: WorkspaceGitContext) -> String {
        guard context.linked else { return localized("Main Worktree") }
        let name = context.root.lastPathComponent
        return width < 320 ? name : localized("Worktree · \(name)")
    }

    private func field(_ symbol: String, text: String) -> some View {
        HStack(spacing: compactPath && width >= 320 ? 9 : 5) {
            Image(systemName: symbol)
            Text(verbatim: text)
        }
    }

    private var details: String {
        guard let directory = location.directory else {
            return location.pending ? localized("Waiting for session to start") : localized("The terminal has not reported a working directory")
        }
        var lines = [localized("Current directory  \(directory)")]
        if case .repository(let context) = git {
            let label = context.linked ? localized("Linked Worktree") : localized("Main Worktree")
            lines += [localized("Local Git  \(context.head.label)"), "\(label)  \(context.root.path)"]
        } else if git == .unavailable {
            lines.append(localized("Cannot read Git information for the current directory"))
        }
        return lines.joined(separator: "\n")
    }
}

/// Give only the branch a non-draggable titlebar hit area. The folder, worktree
/// and spaces between them remain available for dragging the window.
private struct WorkspaceBranchButton: NSViewRepresentable {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let name: String
    let compact: Bool
    let open: () -> Void

    func makeNSView(context: Context) -> BranchButton {
        let button = BranchButton()
        button.target = button
        button.action = #selector(BranchButton.showChanges)
        button.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.bezelStyle = .accessoryBarAction
        button.showsBorderOnlyWhileMouseInside = true
        button.lineBreakMode = .byTruncatingMiddle
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: BranchButton, context: Context) {
        button.open = open
        button.title = name
        button.font = .systemFont(ofSize: compact ? 13 : 12)
        button.toolTip = localized("View Git Changes and History (\(name))")
        button.setAccessibilityLabel(button.toolTip)
    }

    final class BranchButton: NSButton {
        var open: (() -> Void)?
        override var mouseDownCanMoveWindow: Bool { false }
        @objc func showChanges() { open?() }
    }
}
