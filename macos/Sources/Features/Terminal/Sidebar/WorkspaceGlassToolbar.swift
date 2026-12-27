import AppKit
import SwiftUI

extension TerminalWindow {
    func syncWorkspaceToolbar(_ model: TerminalSidebarModel) -> Bool {
        // AppKit asserts on accessory changes without a titlebar. Keep the same
        // controllers until NonNativeFullscreen restores its saved accessories.
        guard styleMask.contains(.titled) else { return false }
#if compiler(>=6.2)
        guard #available(macOS 27.0, *) else { return false }
        if model.usesGlass {
            if workspaceControls == nil {
                workspaceControls = WorkspaceGlassToolbar(model: model, window: self)
            }
            titleVisibility = .hidden
            standardWindowButton(.documentIconButton)?.isHidden = true
            titlebarAppearsTransparent = true
        } else if let controls = workspaceControls {
            controls.remove(from: self)
            workspaceControls = nil
        }
#endif
        return workspaceControls != nil
    }
}

/// Use titlebar accessories so AppKit keeps the native window controls and doesn't
/// resize the entire tab group once for every tab that changes its toolbar.
@MainActor
final class WorkspaceGlassToolbar {
    private let leading = NSTitlebarAccessoryViewController()
    private let trailing = NSTitlebarAccessoryViewController()
    private let originalTransparency: Bool
    private let originalVisibility: NSWindow.TitleVisibility
    private let originalIconHidden: Bool

    @available(macOS 27.0, *)
    init(model: TerminalSidebarModel, window: NSWindow) {
        originalVisibility = window.titleVisibility
        originalTransparency = window.titlebarAppearsTransparent
        originalIconHidden = window.standardWindowButton(.documentIconButton)?.isHidden ?? false
#if compiler(>=6.2)
        leading.layoutAttribute = .left
        leading.view = Self.group([
            NSHostingView(rootView: WorkspaceSearchInset(model: model)),
            NonDraggableHostingView(rootView: WorkspaceSearchButton(model: model).interfaceLanguage()),
            NSHostingView(rootView: WorkspaceToolbarTitle(model: model, tab: model.current, context: false).interfaceLanguage()),
        ])
        trailing.layoutAttribute = .right
        let actions = Self.group([
            NSHostingView(rootView: WorkspaceToolbarTitle(model: model, tab: model.current, context: true).interfaceLanguage()),
            NonDraggableHostingView(rootView: WorkspaceToolbarActions(model: model).interfaceLanguage()),
        ])
        actions.edgeInsets.right = 12
        trailing.view = actions
        for accessory in [leading, trailing] {
            window.addTitlebarAccessoryViewController(accessory)
            accessory.view.translatesAutoresizingMaskIntoConstraints = false
        }
#endif
    }

    // SwiftUI can return the hosting view for any point in its bounds. Keep
    // non-draggable hosts tightly fitted to the buttons so the labels and
    // space beside them retain AppKit's native titlebar drag behavior.
    private static func group(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.spacing = 0
        stack.alignment = .centerY
        stack.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return stack
    }

    func remove(from window: NSWindow) {
        leading.removeFromParent()
        trailing.removeFromParent()
        window.titlebarAppearsTransparent = originalTransparency
        window.titleVisibility = originalVisibility
        // AppKit skips creating the proxy if the directory changed while the title
        // was hidden, for example when restoring focus after the command palette.
        if originalVisibility == .visible, let directory = window.representedURL,
           window.standardWindowButton(.documentIconButton) == nil {
            window.representedURL = nil
            window.representedURL = directory
        }
        window.standardWindowButton(.documentIconButton)?.isHidden = originalIconHidden
    }
}

#if compiler(>=6.2)
private struct WorkspaceSearchInset: View {
    @ObservedObject var model: TerminalSidebarModel

    var body: some View {
        Color.clear.frame(width: max(0, model.glassColumnWidth - 92 - 34), height: 32)
    }
}

@available(macOS 27.0, *)
private struct WorkspaceSearchButton: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var model: TerminalSidebarModel

    var body: some View {
        Button { model.current.window?.terminalController?.showSessionSwitcher(nil) } label: {
            Image(systemName: "magnifyingglass").frame(width: 30, height: 25).contentShape(Rectangle())
        }
        .help(model.sessionSwitcherShortcut.map { localized("Quick Switch Session (\($0))") } ?? localized("Quick Switch Session"))
        .accessibilityLabel("Quick Switch Session")
        .workspaceControlGroup()
        .disabled(model.gitPreview != nil)
        .opacity(model.gitPreview == nil ? 1 : 0)
    }
}

@available(macOS 27.0, *)
private struct WorkspaceToolbarActions: View {
    @ObservedObject var model: TerminalSidebarModel

    var body: some View {
        HStack(spacing: 2) {
            WorkspaceLayoutButton(model: model).frame(width: 30, height: 25)
            Divider().frame(height: 14)
            Button { model.current.window?.terminalController?.newTab(nil) } label: {
                Image(systemName: "plus").frame(width: 30, height: 25).contentShape(Rectangle())
            }
            .accessibilityLabel("New Tab")
            .help("New Tab")
        }
        .workspaceControlGroup()
        .disabled(model.gitPreview != nil)
        .opacity(model.gitPreview == nil ? 1 : 0)
    }
}

@available(macOS 27.0, *)
private extension View {
    func workspaceControlGroup() -> some View {
        self.buttonStyle(.plain)
            .focusable(false)
            .font(.system(size: 14, weight: .medium))
            .padding(.horizontal, 2)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 9))
    }
}

private struct WorkspaceToolbarTitle: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject var tab: TerminalSidebarTab
    let context: Bool

    var body: some View {
        let remaining = model.windowWidth - model.glassColumnWidth - 145 - TerminalDisplayOptions.accessoryWidth
        let titleWidth = min(260, remaining * 0.48)
        if context {
            let width = min(540, remaining - titleWidth)
            if let review = model.gitPreview, width >= 100 {
                WorkspaceGitPreviewTitle(review: review, width: width)
            } else if width >= 100, model.mode == .workspace, !model.tabs.isEmpty,
               !model.showsAgentOverview, let location = tab.location {
                WorkspaceContextFields(location: location, tab: tab, width: width, compactPath: true)
                    .id(location)
                    .frame(minWidth: min(210, width), maxWidth: width, alignment: .trailing)
                    .padding(.trailing, 28)
            }
        } else if titleWidth > 85 {
            HStack(spacing: 10) {
                Text(">_").font(.system(size: 14, weight: .medium, design: .monospaced))
                Text("Ghostty").fontWeight(.semibold)
                if titleWidth > 140, !model.showsAgentOverview, !tab.title.isEmpty {
                    Divider().frame(height: 14)
                    let title = model.gitPreview == nil ? tab.title : localized("Git Changes")
                    Text(verbatim: title).truncationMode(.middle).help(title)
                }
            }
            .font(.system(size: 13))
            .lineLimit(1)
            .frame(maxWidth: titleWidth, alignment: .leading)
            .padding(.leading, 36)
        }
    }
}
#endif
