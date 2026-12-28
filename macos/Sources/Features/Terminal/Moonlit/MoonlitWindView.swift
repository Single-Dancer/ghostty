import Combine
import SwiftUI

struct MoonlitWindView: NSViewRepresentable {
    let reduceMotion: Bool
    let progress: MoonlitPerformance.Progress

    func makeNSView(context: Context) -> NSView {
        guard let renderer = MoonlitRenderer.shared else { return NSView() }
        return WindView(renderer: renderer, reduceMotion: reduceMotion, progress: progress)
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
        private let scene: MoonlitRenderer.Scene
        var reduceMotion: Bool {
            didSet {
                if oldValue != reduceMotion { updatePlayback() }
            }
        }
        private var screensAsleep = false
        private var visible = false
        private var frameRate = 0
        private var activity: AnyCancellable?

        init(renderer: MoonlitRenderer, reduceMotion: Bool, progress: MoonlitPerformance.Progress) {
            self.scene = MoonlitRenderer.Scene(renderer: renderer, progress: progress)
            self.reduceMotion = reduceMotion
            super.init(frame: .zero)
            layer = scene.layer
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
            updatePlayback()
            observeCommands()
        }

        @objc private func prepareFrame() {
            // A restored tab can reach the screen before its occlusion notification.
            // Draw once without starting its animation timer.
            guard !visible, !screensAsleep else { return }
            scene.prepareFrame()
        }

        private func observeCommands() {
            activity = nil
            guard let controller = window?.windowController as? BaseTerminalController else {
                scene.setPlaying(false)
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
                .sink { [weak scene] in scene?.setPlaying($0) }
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
            let wasVisible = visible
            let wasPlaying = frameRate > 0
            visible = window?.isVisible == true && window?.occlusionState.contains(.visible) == true &&
                window?.isMiniaturized == false && !isHiddenOrHasHiddenAncestor && !screensAsleep
            let process = ProcessInfo.processInfo
            frameRate = MoonlitWindView.frameRate(
                visible: visible, key: window?.isKeyWindow == true, reduceMotion: reduceMotion,
                lowPower: process.isLowPowerModeEnabled, thermal: process.thermalState
            )
            scene.staticFrameVisible = visible && frameRate == 0
            scene.schedule(rate: frameRate, redraw: visible && (!wasVisible || (wasPlaying && frameRate == 0)))
        }

        override func layout() {
            super.layout()
            let size = MoonlitWindView.drawableSize(for: bounds.size)
            guard size != scene.layer.drawableSize, size.width > 0, size.height > 0 else { return }
            scene.layer.drawableSize = size
            let selecting = (window as? TerminalWindow)?.isSelectingTab == true
            if frameRate == 0 && (visible || (selecting && !screensAsleep)) {
                scene.schedule(rate: 0, redraw: true)
            }
        }
    }
}
