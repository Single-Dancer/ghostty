import AppKit
import Combine
import SwiftUI

extension TerminalWindow {
    func syncWorkspaceToolbar(_ model: TerminalSidebarModel) -> Bool {
        // AppKit asserts on accessory changes without a titlebar. Keep the same
        // controllers until NonNativeFullscreen restores its saved accessories.
        guard styleMask.contains(.titled) else { return false }
#if compiler(>=6.2)
        guard #available(macOS 27.0, *) else { return false }
        if model.theme == .liquidGlass { syncCompactToolbar(enabled: true) }
        // Changing material makes AppKit detach and reattach the native tab
        // strip. Use the same material even for tabs created while collapsed.
        let needsTransparency = model.usesGlass || (
            self is TransparentTitlebarTerminalWindow && model.mode == .workspace && model.theme == .liquidGlass
        )
        let originalTransparency = titlebarTransparencyBeforeGlass
        if needsTransparency, originalTransparency == nil {
            titlebarTransparencyBeforeGlass = titlebarAppearsTransparent
        }
        if model.usesGlass {
            if workspaceControls == nil {
                workspaceControls = WorkspaceGlassToolbar(model: model, window: self)
            }
            workspaceControls?.observeGroupPositions()
            titleVisibility = .hidden
            standardWindowButton(.documentIconButton)?.isHidden = true
        } else if let controls = workspaceControls {
            controls.remove(from: self)
            workspaceControls = nil
        }
        if model.theme != .liquidGlass { syncCompactToolbar(enabled: false) }
        if needsTransparency {
            if !titlebarAppearsTransparent { titlebarAppearsTransparent = true }
        } else if let originalTransparency {
            titlebarTransparencyBeforeGlass = nil
            if titlebarAppearsTransparent != originalTransparency { titlebarAppearsTransparent = originalTransparency }
        }
        if originalTransparency != titlebarTransparencyBeforeGlass { syncWorkspaceTabTitle() }
#endif
        return workspaceControls != nil
    }

    // Let AppKit center the traffic lights in the compact bar. Keep it installed
    // across sidebar toggles and leave windows with native titlebar tabs alone.
    private func syncCompactToolbar(enabled: Bool) {
        let originalFrame = frame
        if enabled, toolbar == nil {
            let compact = WorkspaceCompactToolbar(identifier: "WorkspaceCompactToolbar")
            compact.previousStyle = toolbarStyle
            compact.previousIconHidden = standardWindowButton(.documentIconButton)?.isHidden ?? false
            toolbarStyle = .unifiedCompact
            toolbar = compact
        } else if !enabled, let compact = toolbar as? WorkspaceCompactToolbar {
            toolbar = nil
            toolbarStyle = compact.previousStyle
            standardWindowButton(.documentIconButton)?.isHidden = compact.previousIconHidden
        } else {
            return
        }
        // Installing a toolbar can grow the entire tab group once per tab.
        if frame != originalFrame { setFrame(originalFrame, display: false) }
    }
}

private final class WorkspaceCompactToolbar: NSToolbar {
    var previousStyle: NSWindow.ToolbarStyle = .automatic
    var previousIconHidden = false
}

/// Titlebar accessories align the controls with the two workspace columns.
@MainActor
final class WorkspaceGlassToolbar {
    private let leading = NSTitlebarAccessoryViewController()
    private let trailing = NSTitlebarAccessoryViewController()
    private let searchInset: NSHostingView<WorkspaceSearchInset>
    private let originalVisibility: NSWindow.TitleVisibility
    private let originalIconHidden: Bool
    private var positionObservers: Set<AnyCancellable> = []
    private var pendingObservation: AnyCancellable?
    private lazy var availableWidth = leading.view.widthAnchor.constraint(lessThanOrEqualToConstant: 0)
    private var updateWidth: NSLayoutConstraint?
    private var controlsWidth: CGFloat = 0

    @available(macOS 27.0, *)
    init(model: TerminalSidebarModel, window: TerminalWindow) {
        originalVisibility = window.titleVisibility
        originalIconHidden = window.standardWindowButton(.documentIconButton)?.isHidden ?? false
        searchInset = NSHostingView(rootView: WorkspaceSearchInset(model: model))
#if compiler(>=6.2)
        leading.layoutAttribute = .left
        searchInset.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let search = NonDraggableHostingView(rootView: WorkspaceSearchButton(model: model).interfaceLanguage())
        leading.view = Self.group([
            pendingArea(model), search,
            NSHostingView(rootView: WorkspaceToolbarTitle(model: model, tab: model.current, size: model.windowSize, context: false).interfaceLanguage()),
        ])
        trailing.layoutAttribute = .right
        let actions = NonDraggableHostingView(rootView: WorkspaceToolbarActions(model: model).interfaceLanguage())
        trailing.view = Self.group([
            NSHostingView(rootView: WorkspaceToolbarTitle(model: model, tab: model.current, size: model.windowSize, context: true).interfaceLanguage()),
            actions,
        ])
        for accessory in [leading, trailing] {
            window.addTitlebarAccessoryViewController(accessory)
            accessory.view.translatesAutoresizingMaskIntoConstraints = false
        }
        controlsWidth = search.fittingSize.width + actions.fittingSize.width
        availableWidth.priority = .defaultHigh
        if let update = window.updateAccessory.viewIfLoaded {
            updateWidth = update.widthAnchor.constraint(lessThanOrEqualToConstant: 0)
            updateWidth?.priority = .init(999)
        }
#endif
    }

#if compiler(>=6.2)
    // The bell uses only the existing search spacer. Its badge and visibility
    // must never move search or compress the controls on the right.
    @available(macOS 27.0, *)
    private func pendingArea(_ model: TerminalSidebarModel) -> NSView {
        let area = NSView()
        let pending = NonDraggableHostingView(rootView: WorkspacePendingAccessory(model: model).interfaceLanguage())
        let gap: CGFloat = 6
        for view in [searchInset as NSView, pending] {
            area.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            searchInset.leadingAnchor.constraint(equalTo: area.leadingAnchor),
            searchInset.trailingAnchor.constraint(equalTo: area.trailingAnchor),
            searchInset.topAnchor.constraint(equalTo: area.topAnchor),
            searchInset.bottomAnchor.constraint(equalTo: area.bottomAnchor),
            pending.trailingAnchor.constraint(equalTo: area.trailingAnchor, constant: -gap),
            pending.centerYAnchor.constraint(equalTo: area.centerYAnchor),
        ])
        area.postsFrameChangedNotifications = true
        pendingObservation = NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: area)
            .map { [weak area] _ in (area?.bounds.width ?? 0) >= WorkspaceMetrics.buttonSide + gap }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak model] fits in
                if model?.pendingFitsInTitlebar != fits { model?.pendingFitsInTitlebar = fits }
            }
        return area
    }
#endif

    // AppKit moves the accessory containers when zoom or update controls change
    // width, even without a window resize. Fullscreen can replace the containers.
    fileprivate func observeGroupPositions() {
        positionObservers.removeAll()
        for container in [leading.view, trailing.view].compactMap(\.superview) {
            container.postsFrameChangedNotifications = true
            NotificationCenter.default.publisher(for: NSView.frameDidChangeNotification, object: container)
                .sink { [weak self] _ in self?.updateAvailableWidth() }
                .store(in: &positionObservers)
        }
        updateAvailableWidth()
    }

    private func updateAvailableWidth() {
        guard let window = leading.view.window, trailing.view.window === window,
              let group = trailing.view as? NSStackView else { return }
        // AppKit reclaims the traffic lights' space in native fullscreen.
        // Measure from the current titlebar window, including when it is detached.
        let origin = leading.view.convert(leading.view.bounds, to: nil).minX
        if searchInset.rootView.leadingOrigin != origin {
            searchInset.rootView.leadingOrigin = origin
        }
        let frame = group.convert(group.bounds, to: leading.view)
        let width = max(0, frame.minX - 2)
        if availableWidth.constant != width || !availableWidth.isActive {
            availableWidth.constant = width
            availableWidth.isActive = true
        }
        // Once the search spacer is empty, borrow only the necessary space
        // from the gap between the actions and the display controls.
        let spare = frame.maxX - 2 - controlsWidth
        let padding = min(12, max(0, spare))
        if group.edgeInsets.right != padding { group.edgeInsets.right = padding }
        // The hosting view also owns the hit area. Keep it button-sized
        // when the full update label would push the controls into each other.
        guard let updateWidth, let update = updateWidth.firstItem as? NSView else { return }
        let available = max(0, update.frame.width + spare)
        let limit = available < update.intrinsicContentSize.width ? min(30, available) : available
        guard updateWidth.constant != limit || !updateWidth.isActive else { return }
        updateWidth.constant = limit
        updateWidth.isActive = true
        // AppKit can finish the current accessory layout using the previous
        // width when a new update label appears without a window resize.
        if update.frame.width > limit {
            DispatchQueue.main.async { [weak update] in
                guard let update, update.frame.width > limit else { return }
                update.invalidateIntrinsicContentSize()
                update.superview?.needsLayout = true
            }
        }
    }

    // SwiftUI can return the hosting view for any point in its bounds. Keep
    // non-draggable hosts tightly fitted to the buttons so the labels and
    // space beside them retain AppKit's native titlebar drag behavior.
    private static func group(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.spacing = 0
        stack.alignment = .centerY
        stack.heightAnchor.constraint(equalToConstant: TerminalDisplayOptions.glassTitleHeight).isActive = true
        return stack
    }

    func remove(from window: NSWindow) {
        positionObservers.removeAll()
        updateWidth?.isActive = false
        leading.removeFromParent()
        trailing.removeFromParent()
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

private struct WorkspaceSearchInset: View {
    @ObservedObject var model: TerminalSidebarModel
    var leadingOrigin: CGFloat = 0

    var body: some View {
        let inset = max(0, model.glassColumnWidth - 11 - WorkspaceMetrics.buttonSide - leadingOrigin)
        Color.clear.frame(minWidth: 0, idealWidth: inset, maxWidth: inset).frame(height: TerminalDisplayOptions.glassTitleHeight)
    }
}

#if compiler(>=6.2)
@available(macOS 27.0, *)
private struct WorkspacePendingAccessory: View {
    @ObservedObject var model: TerminalSidebarModel

    var body: some View {
        if model.mode == .workspace, model.pendingFitsInTitlebar, model.gitPreview == nil {
            WorkspacePendingButton()
                .terminalToolbarControl(glass: false)
                .focusable(false)
                .font(.system(size: 14, weight: .medium))
        }
    }
}

@available(macOS 27.0, *)
private struct WorkspaceSearchButton: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var model: TerminalSidebarModel

    var body: some View {
        Button { model.current.window?.terminalController?.showSessionSwitcher(nil) } label: {
            Image(systemName: "magnifyingglass").workspaceIconFrame()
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
        HStack(spacing: 0) {
            WorkspaceLayoutButton(model: model)
            Divider().frame(height: 14)
            Button { model.current.window?.terminalController?.newTab(nil) } label: {
                Image(systemName: "plus").workspaceIconFrame()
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
        self.terminalToolbarControl(glass: true)
            .focusable(false)
            .font(.system(size: 14, weight: .medium))
    }
}

private struct WorkspaceToolbarTitle: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject var tab: TerminalSidebarTab
    @ObservedObject var size: TerminalSidebarModel.WindowSize
    let context: Bool

    var body: some View {
        let remaining = size.width - model.glassColumnWidth - 145 - TerminalDisplayOptions.accessoryWidth - TimelineClock.width
        let titleWidth = min(260, remaining * 0.48)
        if context {
            let width = min(540, remaining - titleWidth)
            if let review = model.gitPreview, width >= 100 {
                WorkspaceGitPreviewTitle(review: review, width: width)
            } else if width >= 100, model.mode == .workspace, !model.tabs.isEmpty, !model.coversTerminal,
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
                if titleWidth > 140, !model.showsAgentOverview, model.canvas == nil, !tab.title.isEmpty {
                    Divider().frame(height: 14)
                    let title = model.showsServices ? localized("Local Tasks") : (model.gitPreview == nil ? tab.title : "Git")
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
