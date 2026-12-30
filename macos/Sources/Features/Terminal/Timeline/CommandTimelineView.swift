import SwiftUI

func timelineText(_ key: String.LocalizationValue) -> String {
    String(localized: key, table: "CommandTimeline", bundle: InterfaceLanguage.resources)
}

struct TimelineClock: View {
    static let width = TerminalDisplayOptions.buttonSize.width + TerminalDisplayOptions.buttonSpacing
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject var size: TerminalSidebarModel.WindowSize
    @ObservedObject private var language = InterfaceLanguageStore.shared

    var body: some View {
        // Leave the existing search, zoom and update controls reachable.
        // In a crowded titlebar the command palette remains available.
        if !model.usesGlass || size.width >= 350 { clock }
    }

    private var clock: some View {
        let size = TerminalDisplayOptions.buttonSize
        let radius = TerminalDisplayOptions.buttonRadius
        return Button {
            model.current.window?.terminalController?.toggleCommandTimeline()
        } label: {
            Image(systemName: "clock.arrow.circlepath")
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .background(model.timeline == nil ? Color.clear : Color.accentColor.opacity(0.28),
                            in: RoundedRectangle(cornerRadius: radius))
        }
        .modifier(TerminalPanelGlass(enabled: model.theme == .liquidGlass, cornerRadius: radius))
        .buttonStyle(FeedbackButtonStyle(cornerRadius: radius))
        .focusable(false)
        .font(.system(size: 14, weight: .medium))
        .help(timelineText("Command Timeline"))
        .accessibilityLabel(timelineText("Command Timeline"))
        .accessibilityIdentifier("CommandTimelineClock")
        .disabled(model.showsServices || model.gitPreview != nil || model.showsAgentOverview)
        .frame(width: Self.width, height: TerminalDisplayOptions.titleHeight, alignment: .leading)
    }
}

struct TimelinePresenter: ViewModifier {
    @ObservedObject var model: TerminalSidebarModel
    private var width: CGFloat { min(366, max(0, model.windowWidth - 16)) }
    private var docked: Bool {
        model.mode == .workspace && model.windowWidth - model.layoutWidth >= width + 380
    }

    func body(content: Content) -> some View {
        content
            .padding(.trailing, model.timeline != nil && docked ? width : 0)
            .overlay(alignment: .topTrailing) {
                if let panel = model.timeline {
                    GeometryReader { proxy in
                        TimelinePanelLayout(panel: panel, docked: docked, size: proxy.size,
                                            available: proxy.size.width - model.layoutWidth, background: model.background)
                    }
                }
            }
    }
}

private struct TimelinePanelLayout: View {
    @ObservedObject var panel: CommandTimeline
    let docked: Bool
    let size: CGSize
    let available: CGFloat
    let background: Color

    var body: some View {
        let width = min(366, max(0, size.width - 16))
        let compact = available - width < 285 && panel.selected != nil
        let detail: CGFloat = panel.selected == nil ? 0 : (width < 335 ? 215 : 148)
        let ideal = 142 + CGFloat(max(2, min(6, panel.rows.count))) * 50 + detail
        // A narrow split wraps even short output. Keep the upper part of the
        // terminal visible when the selected record moves the panel below it.
        let maximum: CGFloat = compact ? max(340, size.height * 0.55) : 475
        let height = min(max(0, size.height - 16), ideal, maximum)
        CommandTimelineView(panel: panel)
            .frame(width: width, height: docked ? size.height : height)
            .background(.regularMaterial)
            .background(background.opacity(0.8))
            .clipShape(RoundedRectangle(cornerRadius: docked ? 0 : 13))
            .overlay(alignment: .leading) {
                if docked {
                    Rectangle().fill(.primary.opacity(0.14)).frame(width: 1)
                } else {
                    RoundedRectangle(cornerRadius: 13).stroke(.primary.opacity(0.2), lineWidth: 1)
                }
            }
            .shadow(color: .black.opacity(docked ? 0 : 0.24), radius: 12, y: 4)
            .padding(docked ? 0 : 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: compact ? .bottomTrailing : .topTrailing)
    }
}

private struct CommandTimelineView: View {
    @ObservedObject var panel: CommandTimeline
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @FocusState private var searching: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(timelineText("Command Timeline")).font(.title3.weight(.semibold))
                Spacer()
                if panel.loading || panel.busy { ProgressView().controlSize(.small) }
                Button { panel.close() } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
                }
                .buttonStyle(.feedback).accessibilityLabel(localized("Close"))
            }
            if panel.protected {
                Text(timelineText("Terminal output is unavailable or protected.")).foregroundStyle(.secondary)
                Spacer()
            } else {
                search
                if let message = panel.message {
                    Text(message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                records
                if let selected = panel.selected {
                    Divider()
                    detail(selected)
                }
            }
        }
        .padding(14)
        .task {
            panel.refresh()
            // Finish the titlebar click before requesting keyboard focus.
            await Task.yield()
            guard !Task.isCancelled else { return }
            searching = !panel.protected
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { break }
                panel.refresh()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)) { _ in
            panel.refreshProtection()
        }
        .onChange(of: searching) { panel.searchFocused = $0 }
        .onChange(of: panel.protected) { if !$0 { searching = true } }
    }

    private var search: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(timelineText("Search command or output"), text: $panel.query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .accessibilityIdentifier("CommandTimelineSearch")
                    .onSubmit { panel.move(by: 0) }
                if !panel.query.isEmpty {
                    Button { panel.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.feedback).accessibilityLabel(timelineText("Clear Search"))
                }
            }
            .padding(.horizontal, 9).frame(height: 30)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .stroke(searching ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: searching ? 2 : 1)
            }
            HStack(spacing: 2) {
                ForEach([false, true], id: \.self) { failed in
                    Button { panel.failedOnly = failed } label: {
                        Text(failed ? timelineText("Failed") : timelineText("All"))
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .background(panel.failedOnly == failed ? Color.primary.opacity(0.18) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.feedback)
                    .accessibilityAddTraits(panel.failedOnly == failed ? .isSelected : [])
                    .accessibilityIdentifier(failed ? "CommandTimelineFailed" : "CommandTimelineAll")
                }
            }
            .padding(2)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
        }
    }

    @ViewBuilder private var records: some View {
        if panel.rows.isEmpty {
            VStack(spacing: 10) {
                if !panel.loading {
                    Text(emptyText).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    if panel.failedOnly || !panel.query.isEmpty {
                        Button(timelineText("Clear Filters")) { panel.query = ""; panel.failedOnly = false }
                    } else {
                        Button(localized("Retry")) { panel.reload(filterChanged: true) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(panel.rows) { record in
                            TimelineRow(record: record, selected: panel.selection == record.id) { panel.select(record) }
                        }
                    }
                }
                .onChange(of: panel.selection) { if let id = $0 { proxy.scrollTo(id) } }
            }
        }
    }

    private var emptyText: String {
        if !panel.integrated { return timelineText("No command boundaries found. Check shell integration.") }
        if !panel.query.isEmpty || panel.failedOnly { return timelineText("No matching commands.") }
        return timelineText("No commands yet.")
    }

    @ViewBuilder private func detail(_ record: TimelineRecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: record.command).font(.body.monospaced()).textSelection(.enabled)
                if let path = record.cwd {
                    Text(verbatim: path).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    if let current = panel.source.view?.pwd, current != path {
                        Text(timelineText("Current directory: \(current)")).font(.caption).textSelection(.enabled)
                    }
                }
                if record.incomplete { Text(timelineText("Command may be incomplete.")).font(.caption) }
                if record.running { Text(timelineText("Still running. Only current output is included.")).font(.caption) }
                if !record.hasOutput { Text(timelineText("No output to copy.")).font(.caption) }
                if let reason = panel.fillReason { Text(reason).font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxHeight: 78)
        if panel.confirmingCopy {
            Text(timelineText("Only the last 256 KiB will be copied.")).font(.callout)
            HStack {
                Button(localized("Cancel")) { panel.cancelAction() }
                Button(timelineText("Copy Tail")) { panel.confirmCopy() }.buttonStyle(.borderedProminent)
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) { actions(record) }.fixedSize()
                VStack(spacing: 6) { actions(record) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .disabled(panel.busy)
        }
    }

    @ViewBuilder private func actions(_ record: TimelineRecord) -> some View {
        Button(timelineText("Copy Output")) { panel.copy() }
            .disabled(!record.hasOutput)
            .accessibilityIdentifier("CommandTimelineCopy")
        if panel.source.mode == .workspace {
            Button(timelineText("Send to Agent")) { panel.handoff() }
                .accessibilityIdentifier("CommandTimelineAgent")
        }
        Button(timelineText("Insert in Terminal")) { panel.fill() }
            .buttonStyle(.borderedProminent)
            .disabled(panel.fillReason != nil)
            .accessibilityIdentifier("CommandTimelineFill")
    }
}

private struct TimelineRow: View {
    let record: TimelineRecord
    let selected: Bool
    let select: () -> Void

    private var icon: (String, Color) {
        if record.running { return ("clock", .accentColor) }
        if record.exitCode == nil { return ("questionmark.circle", .secondary) }
        return record.failed ? ("xmark.circle", .red) : ("checkmark.circle", .green)
    }

    var body: some View {
        let time = record.started.formatted(date: .omitted, time: .standard)
        Button(action: select) {
            HStack(spacing: 10) {
                Image(systemName: icon.0).foregroundStyle(icon.1).font(.system(size: 16, weight: .medium))
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: record.command).font(.body.monospaced()).truncationMode(.middle)
                    HStack(spacing: 7) {
                        Text(verbatim: time + "  ·  " + record.elapsed).foregroundStyle(.secondary)
                        if record.failed { Text(record.status).foregroundStyle(.red) }
                    }.font(.caption.monospacedDigit())
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.23) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.feedback)
        .accessibilityLabel([record.command, time, record.elapsed, record.status].joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
