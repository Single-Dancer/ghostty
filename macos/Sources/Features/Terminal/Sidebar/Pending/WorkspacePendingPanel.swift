import AppKit
import Combine
import SwiftUI

@MainActor
final class WorkspacePendingPanel: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = WorkspacePendingPanel()
    @Published private(set) var state = WorkspacePendingPanelState(snapshot: .init())

    private var window: WorkspacePendingWindow?
    private var outsideClick: Any?
    private var observation: AnyCancellable?
    private var inputMonitor: AnyCancellable?
    private var previewTask: Task<Void, Never>?
    var isVisible: Bool { window?.isVisible == true }

    func show() {
        guard window == nil else { return }
        let center = WorkspacePendingCenter.shared
        center.checkInputModes()
        state = .init(snapshot: center.snapshot)
        guard let frame = panelFrame() else { return }
        WorkspacePendingNavigation.shared.beginPanel()
        let panel = WorkspacePendingWindow(frame: frame, controller: self)
        window = panel
        panel.delegate = self
        panel.makeKeyAndOrderFront(nil)
        WorkspacePendingStatus.shared.button?.highlight(true)
        observation = center.$snapshot.dropFirst().sink { [weak self] snapshot in
            self?.change { $0.update(snapshot) }
        }
        // Match the foreground termios cadence. This never reads terminal text.
        inputMonitor = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()
            .sink { [weak center] _ in center?.checkInputModes() }
        // A nonactivating panel can be key while another application is
        // frontmost. Clicking there need not deactivate Ghostty again.
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            self?.close()
        }
    }

    func close() {
        guard let panel = window else { return }
        window = nil
        panel.delegate = nil
        observation = nil
        inputMonitor = nil
        previewTask?.cancel()
        previewTask = nil
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
        outsideClick = nil
        panel.orderOut(nil)
        WorkspacePendingStatus.shared.button?.highlight(false)
        state = .init(snapshot: .init())
        WorkspacePendingNavigation.shared.endPanel()
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }

    func windowWillClose(_ notification: Notification) {
        close()
    }

    func showMessage(_ message: String) {
        show()
        change { $0.message = message }
    }

    func toggleSnoozed() {
        change { $0.toggleSnoozed() }
    }

    func togglePreview() {
        change { $0.togglePreview() }
    }

    static func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let window = shared.window,
              (event.window ?? NSApp.keyWindow) === window,
              event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) else { return false }
        switch event.keyCode {
        case Ghostty.Input.Key.arrowUp.keyCode:
            shared.change { $0.move(-1) }
        case Ghostty.Input.Key.arrowDown.keyCode:
            shared.change { $0.move(1) }
        case Ghostty.Input.Key.space.keyCode:
            if !event.isARepeat { shared.togglePreview() }
        case Ghostty.Input.Key.enter.keyCode, Ghostty.Input.Key.numpadEnter.keyCode:
            if !event.isARepeat, let row = shared.state.selected {
                WorkspacePendingCenter.shared.visit(row)
            }
        case Ghostty.Input.Key.escape.keyCode:
            guard !event.isARepeat else { return true }
            if shared.state.previewID != nil {
                shared.togglePreview()
            } else {
                shared.close()
            }
        default: return false
        }
        return true
    }

    private func change(_ action: (inout WorkspacePendingPanelState) -> Void) {
        let previousPreview = state.previewID
        action(&state)
        if previousPreview != state.previewID {
            previewTask?.cancel()
            previewTask = nil
            if let id = state.previewID { readPreview(id) }
        }
        if let window, let frame = panelFrame(), frame != window.frame {
            window.setFrame(frame, display: true)
        }
    }

    private func readPreview(_ id: UUID) {
        previewTask = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, state.previewID == id, let row = state.selected, !row.isPrivate {
                let output = WorkspacePendingCenter.shared.preview(row)
                if state.output != output { state.acceptPreview(output, for: id) }
                // Count from the completed read. Missed ticks during sleep
                // must not produce a burst of viewport reads on wake.
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func panelFrame() -> NSRect? {
        let button = WorkspacePendingStatus.shared.button
        guard let screen = button?.window?.screen ?? window?.screen ?? NSScreen.main else { return nil }
        let anchor = button.flatMap { $0.window?.convertToScreen($0.convert($0.bounds, to: nil)) }
        let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let width = min(374, bounds.width)
        let center = anchor?.midX ?? bounds.midX
        let left = min(max(bounds.minX, center - width / 2), bounds.maxX - width)
        let height = min(bounds.height, state.idealHeight)
        let top = min(bounds.maxY, (anchor?.minY ?? screen.visibleFrame.maxY) - 8)
        return NSRect(x: left.rounded(), y: max(bounds.minY, top - height), width: width, height: height)
    }
}

final class WorkspacePendingWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(frame: NSRect, controller: WorkspacePendingPanel) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = localized("Pending")
        identifier = .init("WorkspacePendingPanel")
        setAccessibilityIdentifier("WorkspacePendingPanel")
        setAccessibilitySubrole(.floatingWindow)
        isReleasedWhenClosed = false
        isRestorable = false
        isMovable = false
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let host = NSHostingView(rootView: WorkspacePendingPanelView(panel: controller).interfaceLanguage())
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: frame.size)
        host.autoresizingMask = [.width, .height]
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: host.frame)
            glass.cornerRadius = 23
            // The glass rounds its material, but the window shadow also sees
            // the backing layer outside those corners unless we clip it.
            glass.wantsLayer = true
            glass.layer?.cornerRadius = glass.cornerRadius
            glass.layer?.cornerCurve = .continuous
            glass.layer?.masksToBounds = true
            glass.contentView = host
            contentView = glass
            return
        }
#endif
        let material = NSVisualEffectView(frame: host.frame)
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 23
        material.layer?.masksToBounds = true
        material.addSubview(host)
        contentView = material
    }
}
