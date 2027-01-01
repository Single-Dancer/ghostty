import AppKit

@MainActor
final class WorkspaceMemoryPressure {
    static let shared = WorkspaceMemoryPressure()
    private var source: DispatchSourceMemoryPressure?

    func start() {
        guard source == nil else { return }
        let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        monitor.setEventHandler { [weak self] in
            guard let self, let level = self.source?.data else { return }
            self.handlePressure(level: level)
        }
        source = monitor
        monitor.activate()
    }

    func handlePressure(level: DispatchSource.MemoryPressureEvent) {
        guard !level.isDisjoint(with: [.warning, .critical]) else { return }
        for controller in TerminalController.all {
            controller.evictUnstartedRestoredContent()
        }
    }
}
