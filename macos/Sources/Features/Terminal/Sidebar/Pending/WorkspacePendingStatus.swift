import AppKit
import Combine

@MainActor
final class WorkspacePendingStatus: NSObject {
    static let shared = WorkspacePendingStatus()

    private var item: NSStatusItem?
    private var count = 0
    private var animation: AnyCancellable?
    private var language: AnyCancellable?

    var button: NSStatusBarButton? { item?.button }

    func update(visible: Bool, count: Int) {
        let previous = self.count
        self.count = count
        guard visible else {
            animation = nil
            language = nil
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }

        let installing = item == nil
        if installing {
            item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            button?.target = self
            button?.action = #selector(toggle)
            button?.sendAction(on: .leftMouseDown)
            button?.imageScaling = .scaleNone
            button?.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
            button?.setAccessibilityIdentifier("WorkspacePendingStatus")
            language = InterfaceLanguageStore.shared.observe { [weak self] in self?.updateLabel() }
        } else if previous == count {
            return
        }

        button?.title = count == 0 ? "" : String(count)
        updateLabel()
        guard installing || (previous == 0) != (count == 0) else { return }
        button?.imagePosition = count == 0 ? .imageOnly : .imageLeading

        if !installing, let motion = WorkspacePendingMoon.transition(
            from: previous, to: count, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        ) {
            animate(motion)
        } else {
            finishAnimation()
        }
    }

    @objc private func toggle() {
        WorkspacePendingCenter.shared.togglePanel()
    }

    private func updateLabel() {
        button?.toolTip = localized("Pending sessions: \(count)")
        button?.setAccessibilityLabel(localized("Pending, \(count)"))
    }

    private func finishAnimation() {
        animation = nil
        button?.image = NSImage(named: count == 0 ? "AgentIdle" : "AgentPending")
    }

    private func animate(_ motion: WorkspacePendingMoon) {
        animation = nil
        guard let button,
              let source = motion == .illuminate ? NSImage(named: "AgentPending") : button.image else {
            finishAnimation()
            return
        }
        let start = ProcessInfo.processInfo.systemUptime
        if motion == .illuminate { button.image = NSImage(named: "AgentIdle") }
        animation = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()
            .sink { [weak self, weak button] _ in
                guard let self, let button else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                guard elapsed < motion.duration, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                    finishAnimation()
                    return
                }
                button.effectiveAppearance.performAsCurrentDrawingAppearance {
                    let scale = button.window?.backingScaleFactor ?? 2
                    if let frame = motion.frame(from: source, scale: scale, elapsed: elapsed) {
                        button.image = frame
                    } else {
                        self.finishAnimation()
                    }
                }
            }
    }
}
