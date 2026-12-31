import SwiftUI

/// Per-surface shell command lifecycle state driven by OSC 133 events.
struct SurfaceCommandState: Equatable, Sendable {
    private(set) var submissions: UInt64 = 0
    var isRunning = false
    var startedAt: Date?
    var lastExitCode: Int32?
    var lastDuration: Duration?
    var finishedAt: Date?
    var hasUnreadFailure = false

    var failedExitCode: Int32? {
        guard !isRunning, let code = lastExitCode, code != 0 else { return nil }
        return code
    }

    mutating func markStarted(at now: Date = Date()) {
        submissions += 1
        isRunning = true
        startedAt = now
        // Keep badge history across a reset, but the new command has no result yet.
        finishedAt = nil
        hasUnreadFailure = false
    }

    mutating func markReset() {
        isRunning = false
        startedAt = nil
    }

    mutating func markFinished(
        exitCode: Int32,
        duration: Duration,
        focused: Bool,
        at now: Date = Date()
    ) {
        isRunning = false
        startedAt = nil
        lastDuration = duration
        lastExitCode = exitCode >= 0 ? exitCode : nil
        finishedAt = now
        hasUnreadFailure = exitCode > 0 && !focused
    }

    mutating func markRead() {
        if hasUnreadFailure { hasUnreadFailure = false }
    }

    func summary(now: Date = Date()) -> String? {
        if isRunning {
            if let startedAt {
                let seconds = max(0, Int(now.timeIntervalSince(startedAt)))
                return localized("Running · \(Self.compactElapsed(seconds: seconds))")
            }
            return localized("Running")
        }
        guard let code = lastExitCode, code != 0 else { return nil }
        if let lastDuration {
            return localized("Exited with code \(code) · \(Self.compactDuration(lastDuration))")
        }
        return localized("Exited with code \(code)")
    }

    static func compactElapsed(seconds: Int) -> String {
        let total = max(0, seconds)
        if total < 60 { return "\(total)s" }
        let minutes = total / 60
        let remSeconds = total % 60
        if minutes < 60 {
            return String(format: "%dm%02ds", minutes, remSeconds)
        }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        return String(format: "%dh%02dm", hours, remMinutes)
    }

    static func compactDuration(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        if seconds <= 0 {
            let ms = duration.components.attoseconds / 1_000_000_000_000_000
            if ms < 1000 { return "<1s" }
        }
        return compactElapsed(seconds: seconds)
    }
}

struct WorkspaceCommandBadge: View {
    let state: SurfaceCommandState
    var compact = false

    var body: some View {
        if state.isRunning {
            if let startedAt = state.startedAt {
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    runningBadge(elapsed: max(0, Int(context.date.timeIntervalSince(startedAt))))
                }
            } else {
                runningBadge(elapsed: nil)
            }
        } else if let code = state.failedExitCode {
            HStack(spacing: 4) {
                if state.hasUnreadFailure {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("Command Failed")
                }
                HStack(spacing: 2) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: compact ? 10 : 11, weight: .semibold))
                    Text(verbatim: "\(code)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                }
                .foregroundStyle(.red)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(localized("Exited with code \(code)"))
            }
        }
    }

    private func runningBadge(elapsed: Int?) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(Color.green)
                .frame(width: compact ? 7 : 6, height: compact ? 7 : 6)
                .accessibilityHidden(true)
            if let elapsed {
                Text(verbatim: SurfaceCommandState.compactElapsed(seconds: elapsed))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            elapsed.map { localized("Running · \(SurfaceCommandState.compactElapsed(seconds: $0))") }
                ?? localized("Running")
        )
    }
}
