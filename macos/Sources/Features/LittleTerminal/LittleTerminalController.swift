import Cocoa
import Combine
import GhosttyKit
import SwiftUI

/// Owns one temporary window and its interactive shell until release or transfer.
final class LittleTerminalController: BaseTerminalController {
    override var windowNibName: NSNib.Name? { "LittleTerminal" }

    let sessionID = UUID()
    lazy var execution = LittleExecution(owner: self)
    private let configuration: Ghostty.SurfaceConfiguration
    private let sizes: LittleTerminalScreenStateCache
    private var previousApp: NSRunningApplication?
    private var titleObserver: AnyCancellable?
    private var appearanceObserver: AnyCancellable?
    private static let transferButtonInset: CGFloat = 12
    private let transferButton = NSButton()
    private var titleTrailing: NSLayoutConstraint?
    private let directoryTitle = NSTextField(labelWithString: "")
    private(set) var visible = false
    var transferring = false
    var canTransfer: Bool {
        !transferring && !surfaceTree.isSplit && surfaceTree.first?.processExited == false &&
            window?.attachedSheet == nil
    }

    init(
        _ ghostty: Ghostty.App,
        baseConfig: Ghostty.SurfaceConfiguration = .init(),
        sizes: LittleTerminalScreenStateCache = .init()
    ) {
        self.sizes = sizes
        var config = baseConfig
        config.environmentVariables["GHOSTTY_LITTLE_TERMINAL"] = "1"
        configuration = config
        super.init(ghostty, baseConfig: config, surfaceTree: .init())
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(configChanged), name: .ghosttyConfigDidChange, object: nil)
        center.addObserver(self, selector: #selector(closeRequested), name: .ghosttyCloseWindow, object: nil)
        center.addObserver(self, selector: #selector(checkFocus), name: NSApplication.didResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(checkFocus), name: NSWindow.didBecomeKeyNotification, object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func windowWillLoad() {
        // AppKit would otherwise offset the centered frame on subsequent opens.
        shouldCascadeWindows = false
    }

    override func windowDidLoad() {
        super.windowDidLoad()
        guard let window = window as? LittleTerminalWindow else { return }
        window.isRestorable = false
        window.delegate = self
        window.minSize = LittleTerminalSize.minimumSize
        if let screen = ghostty.config.littleTerminalScreen.screen ?? NSScreen.main {
            let frame = screen.visibleFrame
            let size = ghostty.config.littleTerminalSize.calculate(
                screenDimensions: frame.size,
                remembered: sizes.frame(for: screen)?.size
            )
            let origin = NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2)
            window.setFrame(NSRect(origin: origin, size: size), display: false)
        }
        window.initialFrame = window.frame
        window.contentView = TerminalViewContainer {
            TerminalView(ghostty: ghostty, viewModel: self, delegate: self)
                .modifier(TerminalWallpaper(ghostty: ghostty))
        }
        window.initialFrame = nil
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        transferButton.bezelStyle = .accessoryBarAction
        transferButton.target = self
        transferButton.action = #selector(transfer)
        let controls = NSStackView(views: [transferButton])
        controls.alignment = .centerY
        controls.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: Self.transferButtonInset)
        let titlebarHeight = window.frame.height - window.contentLayoutRect.height
        controls.heightAnchor.constraint(equalToConstant: titlebarHeight).isActive = true
        accessory.view = controls
        window.addTitlebarAccessoryViewController(accessory)
        controls.translatesAutoresizingMaskIntoConstraints = false
        if let zoom = window.standardWindowButton(.zoomButton), let bar = zoom.superview {
            directoryTitle.translatesAutoresizingMaskIntoConstraints = false
            directoryTitle.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
            directoryTitle.lineBreakMode = .byTruncatingMiddle
            directoryTitle.alignment = .center
            // Truncate long paths before AppKit grows the window to fit them.
            let compression = NSLayoutConstraint.Priority.windowSizeStayPut.rawValue - 1
            directoryTitle.setContentCompressionResistancePriority(.init(compression), for: .horizontal)
            bar.addSubview(directoryTitle)
            // Allow the title to shift before truncating it on narrow windows.
            let centered = directoryTitle.centerXAnchor.constraint(equalTo: bar.centerXAnchor)
            centered.priority = .defaultLow
            let trailing = directoryTitle.rightAnchor.constraint(lessThanOrEqualTo: bar.rightAnchor)
            titleTrailing = trailing
            NSLayoutConstraint.activate([
                centered,
                directoryTitle.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
                directoryTitle.leftAnchor.constraint(greaterThanOrEqualTo: zoom.rightAnchor, constant: 8),
                trailing
            ])
        } else {
            window.titleVisibility = .visible
        }
        syncAppearance()
    }

    override func windowDidResize(_ notification: Notification) {
        super.windowDidResize(notification)
        guard visible, let window, let screen = window.screen, !window.styleMask.contains(.fullScreen) else { return }
        sizes.save(frame: window.frame, for: screen)
    }

    override func windowDidBecomeKey(_ notification: Notification) {
        super.windowDidBecomeKey(notification)
        execution.cancelRelease()
        LittleTasks.shared.didFocus(window)
    }

    override func windowDidResignKey(_ notification: Notification) {
        super.windowDidResignKey(notification)
        checkFocus()
    }

    @objc private func checkFocus() {
        guard visible else { return }
        DispatchQueue.main.async { [weak self] in self?.hideIfAway() }
    }

    private func hideIfAway() {
        guard visible, !transferring, let window, !window.isKeyWindow, window.level != .floating,
              !window.isMiniaturized, window.attachedSheet == nil, NSApp.modalWindow == nil,
              !commandPaletteIsShowing else { return }
        if NSApp.isActive {
            guard let next = NSApp.keyWindow, next !== window, next.parent !== window,
                  next.sheetParent !== window, !(next is NSPanel && !(next is LittleTerminalWindow)) else { return }
        }
        hide()
    }

    func toggle() {
        if visible && window?.isMiniaturized != true {
            hide()
            previousApp?.activate(options: [])
        } else {
            animateIn()
        }
    }

    func animateIn() {
        guard !transferring, let window, let app = ghostty.app else { return }
        previousApp = NSApp.isActive ? nil : NSWorkspace.shared.frontmostApplication
        execution.cancelRelease()
        if surfaceTree.isEmpty {
            let view = Ghostty.SurfaceView(app, baseConfig: configuration)
            surfaceTree = .init(view: view)
            bindFocusedSurface(view)
            titleObserver = view.$pwd.sink { [weak self] path in self?.setDirectoryTitle(path) }
            appearanceObserver = view.$derivedConfig.combineLatest(view.$backgroundColor)
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.syncAppearance() }
            execution.start()
        }
        visible = true
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        syncAppearance()
        if let view = surfaceTree.first {
            window.contentView?.layoutSubtreeIfNeeded()
            window.makeFirstResponder(view)
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, self.visible, self.window?.isKeyWindow == true,
                      self.surfaceTree.contains(view), !self.commandPaletteIsShowing else { return }
                self.window?.makeFirstResponder(view)
            }
        }
        NotificationCenter.default.post(name: .littleTerminalDidChangeVisibility, object: self)
    }

    private func hide() {
        visible = false
        window?.orderOut(nil)
        NotificationCenter.default.post(name: .littleTerminalDidChangeVisibility, object: self)
        execution.refresh()
    }

    override func focusSurface(_ view: Ghostty.SurfaceView) {
        guard surfaceTree.contains(view) else { return }
        if !visible { animateIn() }
        super.focusSurface(view)
    }

    override func surfaceTreeDidChange(from: SplitTree<Ghostty.SurfaceView>, to: SplitTree<Ghostty.SurfaceView>) {
        super.surfaceTreeDidChange(from: from, to: to)
        if to.isEmpty && !transferring && visible { window?.close() }
    }

    override func closeSurface(_ node: SplitTree<Ghostty.SurfaceView>.Node, withConfirmation: Bool = true) {
        guard !transferring, surfaceTree.root == node else { return }
        if surfaceTree.first?.processExited == true { window?.close() } else { window?.performClose(nil) }
    }

    override func windowCanBeClosedWithoutConfirmation() -> Bool {
        if transferring { return false }
        return surfaceTree.isEmpty || surfaceTree.first?.processExited == true ||
            (super.windowCanBeClosedWithoutConfirmation() && execution.safeToRelease)
    }

    override func windowShouldClose(_ sender: NSWindow) -> Bool {
        !transferring && super.windowShouldClose(sender)
    }

    override func confirmCloseAsync(
        messageText: String.LocalizationValue,
        informativeText: String.LocalizationValue,
        confirmButtonTitle: String.LocalizationValue = "Close"
    ) async -> NSApplication.ModalResponse? {
        if !visible { animateIn() }
        return await super.confirmCloseAsync(messageText: messageText, informativeText: informativeText,
                                             confirmButtonTitle: confirmButtonTitle)
    }

    override func windowWillClose(_ notification: Notification) {
        visible = false
        titleObserver = nil
        appearanceObserver = nil
        execution.finish(transferred: transferring)
        LittleTasks.shared.remove(self)
        super.windowWillClose(notification)
        let closing = transferring ? nil : surfaceTree.first
        surfaceTree = .init()
        closing?.releaseClosedLittleTerminal()
        NotificationCenter.default.post(name: .littleTerminalDidChangeVisibility, object: self)
    }

    override func newSplit(
        at oldView: Ghostty.SurfaceView,
        direction: SplitTree<Ghostty.SurfaceView>.NewDirection,
        baseConfig config: Ghostty.SurfaceConfiguration? = nil
    ) -> Ghostty.SurfaceView? { nil }

    @objc func transfer() {
        guard canTransfer else { return }
        LittleTasks.shared.transfer(self)
    }

    @objc private func closeRequested(_ notification: Notification) {
        guard ownedSurface(for: notification) != nil else { return }
        window?.performClose(nil)
    }

    @objc private func configChanged(_ notification: Notification) {
        if notification.object == nil { syncAppearance() }
    }

    func setDirectoryTitle(_ path: String?) {
        let directory = (path as NSString?)?.abbreviatingWithTildeInPath
        let title = execution.protected ? "Little Terminal" : directory ?? "Little Terminal"
        directoryTitle.stringValue = title
        window?.title = title
    }

    override func pwdDidChange(to: URL?) { setDirectoryTitle(to?.path) }

    override func syncAppearance() {
        guard let window else { return }
        let config = ghostty.config
        window.collectionBehavior = config.littleTerminalSpaceBehavior.collectionBehavior
        let shortcut = config.keyboardShortcut(for: "move_to_workspace")?.keyList.joined() ?? ""
        transferButton.title = [localized("Move to Workspace"), shortcut].filter { !$0.isEmpty }.joined(separator: "  ")
        // AppKit owns the accessory's origin, so constrain the title within its own bar.
        titleTrailing?.constant = -(transferButton.intrinsicContentSize.width + Self.transferButtonInset + 8)
        setDirectoryTitle(surfaceTree.first?.pwd)
        let surface = surfaceTree.first
        let style = surface?.derivedConfig ?? Ghostty.SurfaceView.DerivedConfig(config)
        let color = NSColor(surface?.backgroundColor ?? style.backgroundColor)
        let preferred = color.withAlphaComponent(style.backgroundOpacity.clamped(to: 0.001...1))
        window.appearance = style.windowAppearance
        window.isOpaque = isBackgroundOpaque || (style.backgroundOpacity >= 1 && !style.backgroundBlur.isGlassStyle)
        window.backgroundColor = window.isOpaque ? color.withAlphaComponent(1) : .white.withAlphaComponent(0.001)
        if !window.isOpaque && !style.backgroundBlur.isGlassStyle {
            ghostty_set_window_background_blur(ghostty.app, Unmanaged.passUnretained(window).toOpaque())
        }
        terminalViewContainer?.ghosttyConfigDidChange(config, preferredBackgroundColor: preferred)
        updateColorSchemeForSurfaceTree()
    }
}

extension Notification.Name {
    static let littleTerminalDidChangeVisibility = Notification.Name("LittleTerminalDidChangeVisibility")
}
