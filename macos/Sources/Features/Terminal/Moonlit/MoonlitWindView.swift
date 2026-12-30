import Combine
import SwiftUI

struct MoonlitWindView: NSViewRepresentable {
    let reduceMotion: Bool
    let session: MoonlitWindowSession

    func makeNSView(context: Context) -> NSView {
        guard let renderer = MoonlitRenderer.shared else { return NSView() }
        return WindView(renderer: renderer, reduceMotion: reduceMotion, session: session)
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? WindView)?.reduceMotion = reduceMotion
    }

    /// Limit only the moving layer. The static image and terminal stay sharp
    /// at the display's native resolution.
    static func drawableSize(for size: CGSize) -> CGSize {
        let scale = min(1.5, 1200 / max(1, size.width), 564 / max(1, size.height))
        return CGSize(width: ceil(size.width * scale), height: ceil(size.height * scale))
    }

    static func frameRate(
        visible: Bool, key: Bool, reduceMotion: Bool, lowPower: Bool, thermal: ProcessInfo.ThermalState
    ) -> Int {
        guard visible, !reduceMotion, thermal != .serious, thermal != .critical else { return 0 }
        if lowPower { return 6 }
        return key && thermal == .nominal ? 20 : 10
    }

    static func hasTask(
        commands: [Ghostty.SurfaceView.ID: Bool?],
        progress: [Ghostty.SurfaceView.ID: Ghostty.Action.ProgressReport?]
    ) -> Bool {
        // Some programs leave a progress bar behind after returning to the
        // prompt. Only rely on it in panes without shell integration.
        commands.contains { id, running in
            if let running { return running }
            let report = progress[id, default: nil]
            return report?.state == .set || report?.state == .indeterminate
        }
    }

    final class WindView: NSView {
        private let renderer: MoonlitRenderer
        private let session: MoonlitWindowSession
        private let frameLayer: CALayer
        private var drawableSize: CGSize = .zero
        private(set) var scene: MoonlitRenderer.Scene?
        private var output: MoonlitRenderer.Output?
        private weak var observedGroup: NSWindowTabGroup?
        private var selectionObservation: NSKeyValueObservation?
        private var playing = false

        var reduceMotion: Bool {
            didSet {
                if oldValue != reduceMotion { updatePlayback() }
            }
        }
        private var screensAsleep = false
        private var visible = false
        private var frameRate = 0
        private var activity: AnyCancellable?

        init(renderer: MoonlitRenderer, reduceMotion: Bool, session: MoonlitWindowSession) {
            self.renderer = renderer
            self.session = session
            self.frameLayer = renderer.makeLayer()
            self.reduceMotion = reduceMotion
            super.init(frame: .zero)
            layer = frameLayer
            wantsLayer = true
            for name in [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(powerChanged), name: name, object: nil)
            }
            for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
                NSWorkspace.shared.notificationCenter.addObserver(
                    self, selector: #selector(screenChanged), name: name, object: nil
                )
            }
        }

        @available(*, unavailable)
        required init(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: TerminalWindow.willSelectTab, object: nil)
            if let window {
                session.onMembershipChange = { [weak self] in self?.updatePlayback() }
                center.addObserver(self, selector: #selector(prepareFrame), name: TerminalWindow.willSelectTab, object: window)
            }
            for name in [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didBecomeKeyNotification,
                NSWindow.didResignKeyNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ] {
                center.removeObserver(self, name: name, object: nil)
                if let window {
                    center.addObserver(self, selector: #selector(updatePlayback), name: name, object: window)
                }
            }
            observeCommands()
            updatePlayback()
        }

        private func bindScene() {
            let group = window?.tabGroup
            if observedGroup !== group {
                observedGroup = group
                selectionObservation = group?.observe(\.selectedWindow, options: [.old, .new]) { [weak self, weak window] _, change in
                    guard let window, (change.oldValue ?? nil) === window || (change.newValue ?? nil) === window else { return }
                    DispatchQueue.main.async { self?.updatePlayback() }
                }
            }
            let current = window.map { session.bind(to: $0, renderer: renderer) }
            if current !== scene {
                // Unmounting at the narrow cutoff pauses playback. A tab
                // moving between groups only hands off its output.
                stopOutput(pause: current == nil)
                scene = current
            }
        }

        @objc private func prepareFrame() {
            guard !visible, !screensAsleep else { return }
            bindScene()
            guard let scene else { return }
            let incoming = output ?? scene.makeOutput(for: frameLayer, size: drawableSize)
            output = incoming
            scene.prepareFrame(on: incoming)
        }

        private func stopOutput(pause: Bool) {
            if let output { scene?.hide(output, pause: pause) }
            output = nil
            visible = false
            frameRate = 0
        }

        private func observeCommands() {
            activity = nil
            guard let controller = window?.windowController as? BaseTerminalController else {
                playing = false
                return
            }
            // Follow the window's current split tree, including transfers and
            // closure of a running pane. No polling or command text is needed.
            let commands = controller.surfaceValuesPublisher(
                valueKeyPath: \.commandRunning, publisherKeyPath: \.$commandRunning
            )
            let progress = controller.surfaceValuesPublisher(
                valueKeyPath: \.progressReport, publisherKeyPath: \.$progressReport
            )
            activity = commands.combineLatest(progress)
                .map { MoonlitWindView.hasTask(commands: $0, progress: $1) }
                .removeDuplicates()
                .sink { [weak self] running in
                    guard let self else { return }
                    playing = running
                    if visible, let output { scene?.setPlaying(running, on: output) }
                }
        }

        override func viewDidHide() {
            super.viewDidHide()
            updatePlayback()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            updatePlayback()
        }

        @objc nonisolated private func powerChanged() {
            Task { @MainActor [weak self] in self?.updatePlayback() }
        }

        @objc private func screenChanged(_ notification: Notification) {
            screensAsleep = notification.name == NSWorkspace.screensDidSleepNotification
            updatePlayback()
        }

        @objc private func updatePlayback() {
            bindScene()
            guard let window, let scene else { return }
            let selected = window.tabGroup?.selectedWindow
            let isSelected = selected == nil || selected === window
            // A restored tab can become key before AppKit marks it visible.
            // Keep its prepared frame until the visibility notification.
            let onScreen = window.isVisible && window.occlusionState.contains(.visible)
            if !visible, output != nil, isSelected, !onScreen, !screensAsleep, !window.isMiniaturized { return }
            guard isSelected, onScreen,
                  !window.isMiniaturized, !isHiddenOrHasHiddenAncestor, !screensAsleep else {
                stopOutput(pause: isSelected)
                return
            }

            let wasVisible = visible
            let wasPlaying = frameRate > 0
            visible = true
            let target = output ?? scene.makeOutput(for: frameLayer, size: drawableSize)
            output = target
            let process = ProcessInfo.processInfo
            frameRate = MoonlitWindView.frameRate(
                visible: visible, key: window.isKeyWindow, reduceMotion: reduceMotion,
                lowPower: process.isLowPowerModeEnabled, thermal: process.thermalState
            )
            target.staticFrameVisible = frameRate == 0
            scene.show(target, rate: frameRate, playing: playing, redraw: !wasVisible || (wasPlaying && frameRate == 0))
        }

        override func layout() {
            super.layout()
            let size = MoonlitWindView.drawableSize(for: bounds.size)
            guard size != drawableSize, size.width > 0, size.height > 0 else { return }
            drawableSize = size
            guard let output, let scene else { return }
            scene.resize(output, to: size)
            let selecting = (window as? TerminalWindow)?.isSelectingTab == true
            if frameRate == 0, visible || (selecting && !screensAsleep) {
                scene.prepareFrame(on: output)
            }
        }
    }
}
