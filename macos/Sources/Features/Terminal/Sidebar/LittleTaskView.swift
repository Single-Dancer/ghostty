import SwiftUI

extension WorkspaceServicePage {
    func includes(_ row: LittleTask, hidden: Bool) -> Bool {
        guard source != .services, source != .processes else { return false }
        if source == .ended && (row.commandID == nil || row.state == .running) { return false }
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty || row.state.title.localizedCaseInsensitiveContains(term) { return true }
        guard !hidden else { return false }
        return [row.command, row.directory].compactMap { $0 }.contains { $0.localizedCaseInsensitiveContains(term) } ||
            row.ports.contains { ":\($0)".contains(term) }
    }
}

struct LittleTaskRow: View {
    let row: LittleTask
    @ObservedObject var page: WorkspaceServicePage
    let hidden: Bool

    var clipboard: NSPasteboard = .general

    var body: some View {
        let selected = page.littleSelection == row.id
        let name = hidden ? "Little Terminal" : row.command ?? "Little Terminal"
        let directory = hidden ? nil : row.directory
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: name).fontWeight(.medium)
                HStack(spacing: 6) {
                    Text(row.start, style: .time)
                    if let directory { Text(verbatim: directory) }
                }.font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            if !hidden, let port = row.ports.first {
                Button {
                    guard WorkspaceServices.shared.outputAllowed() else { return }
                    clipboard.clearContents()
                    if !clipboard.setString(String(port), forType: .string) {
                        page.error = localized("Could not copy the port number.")
                    }
                } label: {
                    Text(verbatim: ":\(port)").font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.secondary).frame(height: WorkspaceMetrics.buttonSide)
                }
                .fixedSize().buttonStyle(.feedback)
                .help("Copy to Clipboard").accessibilityHint("Copy to Clipboard")
            }
            HStack(spacing: 5) {
                Image(systemName: statusIcon).font(.system(size: row.state.rank == 0 ? 9 : 12))
                    .foregroundStyle(statusColor).frame(width: 14)
                Text(row.state.title).font(.callout).minimumScaleFactor(0.8)
                    .foregroundStyle(row.state.rank == 1 ? Color.orange : .secondary)
            }
            .frame(minWidth: 74, alignment: .leading).layoutPriority(1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .lineLimit(1).truncationMode(.middle).monospacedDigit()
        .padding(.horizontal, 12).frame(height: 50)
        .background {
            Button {
                page.selected = nil
                page.littleSelection = row.id
                page.error = nil
            } label: {
                Color.clear
            }
            .buttonStyle(FeedbackButtonStyle(cornerRadius: 7))
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue([row.state.title, row.start.formatted(date: .omitted, time: .shortened), directory]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("LittleTaskRow")
        }
        .background(Color.accentColor.opacity(selected ? 0.24 : 0), in: RoundedRectangle(cornerRadius: 7))
    }

    private var statusIcon: String {
        switch row.state {
        case .running, .jobs: return "circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .succeeded: return "checkmark.circle"
        default: return "circle"
        }
    }

    private var statusColor: Color {
        switch row.state {
        case .running, .jobs: return .green
        case .failed: return .orange
        default: return .secondary
        }
    }
}

private struct LittleDuration: View {
    let row: LittleTask

    var body: some View {
        if row.state == .running {
            Text(row.start, style: .timer)
        } else {
            Text(verbatim: row.elapsed ?? "—")
        }
    }
}

struct LittleTaskDetail: View {
    let row: LittleTask
    @ObservedObject var page: WorkspaceServicePage
    let hidden: Bool
    let split: Bool
    @ObservedObject private var tasks = LittleTasks.shared
    @State private var selection = ""
    @State private var confirmation: Confirmation?

    private enum Confirmation: Identifiable {
        case stop(WorkspaceProcessID), replay
        var id: String { title }
        var title: String {
            switch self {
            case .stop: return localized("Interrupt foreground process group?")
            case .replay: return localized("Run Again…")
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                if !split { WorkspaceTaskBackButton(page: page, split: false) }
                Text(row.state.title).font(.headline)
                Text(row.start.formatted(date: .abbreviated, time: .standard)).foregroundStyle(.secondary)
                Spacer()
                LittleDuration(row: row)
                if split { WorkspaceTaskBackButton(page: page, split: true) }
            }
            .lineLimit(1)
            if !hidden {
                if let command = row.command { Text(verbatim: command).font(.body.monospaced()).lineLimit(2) }
                if let directory = row.directory { Text(verbatim: directory).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary) }
                if !row.ports.isEmpty { Text(verbatim: row.ports.map { ":\($0)" }.joined(separator: "  ")) }
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions }
                VStack(alignment: .leading) { actions }
            }
            if !hidden, let output = row.output {
                if row.truncated { Text("Showing the last 64 KiB").font(.caption) }
                WorkspaceServiceText(output: output, search: "", errors: false, follow: true, selection: $selection)
            } else {
                Text(hidden || row.state == .hidden ? localized("Terminal output is hidden.") : localized("Output unavailable"))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .alert(item: $confirmation) { action in
            let detail = [row.command, row.directory].compactMap { $0 }.joined(separator: "\n")
            switch action {
            case .stop(let process):
                return Alert(title: Text(action.title), message: Text(verbatim: detail + "\nPGID \(process.pid)"),
                             primaryButton: .destructive(Text("Stop")) { interrupt(process) }, secondaryButton: .cancel())
            case .replay:
                return Alert(title: Text(action.title), message: Text(verbatim: detail),
                             primaryButton: .default(Text("Run")) { replay() }, secondaryButton: .cancel())
            }
        }
    }

    @ViewBuilder private var actions: some View {
        if let owner = tasks.owner(row) {
            Button("Restore Terminal") { tasks.owner(row)?.animateIn() }
                .accessibilityIdentifier("LittleRestore")
            Button("Move to Workspace") { tasks.owner(row)?.transfer() }
                .accessibilityIdentifier("LittleTransfer")
            if !hidden && row.state == .running {
                Button("Stop") {
                    if let process = owner.execution.stoppable(row) {
                        confirmation = .stop(process)
                    } else {
                        page.error = localized("Restore the terminal to stop this task safely.")
                    }
                }
            }
        }
        if !hidden, row.replayable, row.state != .running {
            Button("Run Again…") { confirmation = .replay }
        }
    }

    private func interrupt(_ process: WorkspaceProcessID) {
        guard page.littleSelection == row.id, page.includes(row, hidden: hidden), WorkspaceServices.shared.outputAllowed(),
              tasks.owner(row)?.execution.interrupt(row, process: process) == true else {
            page.error = localized("Restore the terminal to stop this task safely.")
            return
        }
    }

    private func replay() {
        guard page.littleSelection == row.id, page.includes(row, hidden: hidden), WorkspaceServices.shared.outputAllowed(),
              let saved = LittleTasks.shared.history.first(where: { $0.id == row.id }), saved.replayable,
              let command = saved.command, let path = saved.directory,
              let directory = try? WorkspaceCatalog.checkedDirectory(URL(fileURLWithPath: path)),
              let delegate = NSApp.delegate as? AppDelegate else {
            page.error = localized("Command or directory unavailable.")
            return
        }
        let owner = LittleTasks.shared.create(delegate.ghostty, directory: directory.path)
        owner.animateIn()
        Task { @MainActor in
            for _ in 0..<50 {
                guard owner.window?.isKeyWindow == true, let view = owner.surfaceTree.first,
                      view.commandState.finishedAt == nil, view.commandRunning != true,
                      tasks.current[owner.sessionID]?.commandID == nil,
                      WorkspaceServices.shared.outputAllowed() else { break }
                if owner.execution.safeToRelease, LittleExecution.localDirectory(view) == directory.path {
                    view.surfaceModel?.sendText(command)
                    view.surfaceModel?.sendKeyEvent(.init(key: .enter))
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            page.error = localized("Command or directory unavailable.")
        }
    }
}
