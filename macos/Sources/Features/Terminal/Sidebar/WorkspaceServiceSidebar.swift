import SwiftUI

struct WorkspaceServiceBadge: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let state: WorkspaceServiceState

    private var symbol: String {
        switch state {
        case .starting, .stopping: return "hourglass"
        case .failed, .startFailed: return "exclamationmark.circle.fill"
        case .unreadable, .notReady: return "exclamationmark.triangle.fill"
        case .stopped: return "circle"
        case .running, .listening: return "circle.fill"
        }
    }

    var body: some View {
        Image(systemName: symbol).font(.system(size: state.live ? 9 : 12, weight: .medium))
            .foregroundColor(state.live ? .green : (state.abnormal ? .red : (state == .stopped ? .secondary : .orange)))
            .frame(width: 14).accessibilityLabel(state.title)
    }
}

struct WorkspaceServiceLink: View {
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject var page: WorkspaceServicePage
    @ObservedObject private var little = LittleTasks.shared
    // Every native tab has a sidebar. A refresh with the same count
    // should not invalidate the link in every tab.
    @State private var serviceCount = WorkspaceServices.shared.rows.lazy.filter { $0.state.live }.count

    var body: some View {
        Button { model.openServices() } label: {
            WorkspaceRowLabel(glass: model.usesGlass, icon: Image(systemName: "server.rack")) {
                Text("Local Tasks").lineLimit(1)
                Spacer(minLength: 0)
                let count = serviceCount +
                    little.current.values.filter { $0.state == .running || $0.state == .jobs || !$0.ports.isEmpty }.count
                if count > 0 { Text(verbatim: String(count)).monospacedDigit().foregroundStyle(.secondary) }
            }
            .background(model.foreground.opacity(model.showsServices ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 7))
        }
        .accessibilityAddTraits(model.showsServices ? .isSelected : [])
        .accessibilityIdentifier("WorkspaceLocalServices")
        .onReceive(WorkspaceServices.shared.$rows) { rows in
            let count = rows.lazy.filter { $0.state.live }.count
            if count != serviceCount { serviceCount = count }
        }
        .padding(.horizontal, model.workspaceRowInset)
        .padding(.vertical, 5)
        if let error = page.error, !model.showsServices {
            Text(verbatim: error).font(.caption).foregroundStyle(.red).padding(.horizontal, 12)
        }
        Divider().padding(.horizontal, model.usesGlass ? 15 : 10)
    }
}

struct WorkspaceServiceSidebar: View {
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    let page: WorkspaceServicePage
    @ObservedObject private var services = WorkspaceServices.shared
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hidden = false

    var body: some View {
        let rows = services.rows.filter { $0.project?.id == project.id && $0.isService && ($0.source == nil || !(hidden || services.protected)) }
        if !rows.isEmpty {
            WorkspaceServiceGroup(
                model: model, projectID: project.id, page: page, rows: rows, protected: hidden || services.protected
            )
        }
    }
}

struct WorkspaceServiceGroup: View {
    @Environment(\.workspaceMetrics) private var metrics
    let model: TerminalSidebarModel
    let projectID: UUID
    @ObservedObject var page: WorkspaceServicePage
    let rows: [WorkspaceServiceRow]
    let protected: Bool

    private var indent: CGFloat { model.contentWidth > 200 ? 22 : 8 }

    var body: some View {
        let expanded = page.expanded.contains(projectID)
        let count = rows.filter { $0.state.live }.count
        return VStack(spacing: 0) {
            Button {
                if expanded { page.expanded.remove(projectID) } else { page.expanded.insert(projectID) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: metrics.labelSize - 4, weight: .semibold)).frame(width: 14)
                    Text("Services").lineLimit(1)
                    Spacer(minLength: 0)
                    Text(verbatim: "\(count)/\(rows.count)").monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.system(size: metrics.labelSize - 1, weight: .medium))
                .padding(.leading, indent)
                .padding(.trailing, 7)
                .frame(minHeight: metrics.rowHeight)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("WorkspaceServiceDisclosure")
            .accessibilityValue(expanded ? localized("Expanded") : localized("Collapsed"))
            if expanded {
                ForEach(rows) { row in
                    serviceRow(row)
                }
            }
        }
    }

    private func serviceRow(_ row: WorkspaceServiceRow) -> some View {
        let name = row.displayName(hidden: protected)
        return HStack(spacing: 6) {
            WorkspaceServiceBadge(state: row.state)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            Text(verbatim: name)
                .lineLimit(1).truncationMode(.middle)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            WorkspaceServicePort(model: model, row: row, protected: protected)
                .allowsHitTesting(row.primary != nil && !protected)
        }
        .font(.system(size: metrics.labelSize - 1))
        .padding(.leading, indent + (model.contentWidth > 200 ? 16 : 0))
        .padding(.trailing, 7)
        .frame(maxWidth: .infinity, minHeight: metrics.rowHeight, alignment: .leading)
        .background {
            // Keep one row target behind the label without nesting the port button.
            Button { model.openServices(row) } label: {
                Color.clear.contentShape(Rectangle())
            }
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue(row.state.title)
            .help(row.state.title)
        }
        .modifier(ServiceRowFeedback(color: model.foreground))
        .contextMenu { WorkspaceServiceActions(model: model, row: row, protected: protected) }
    }
}

/// Hover spans the row, but only the button being pressed draws feedback during a click.
private struct ServiceRowFeedback: ViewModifier {
    let color: Color
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .buttonStyle(ServiceButtonStyle(color: color))
            .onHover { hovered = $0 }
            .overlayPreferenceValue(Pressed.self) { pressed in
                if !pressed {
                    ButtonFeedbackOverlay(pressed: false, hovered: hovered, style: FeedbackButtonStyle(color: color))
                }
            }
    }

    private struct ServiceButtonStyle: ButtonStyle {
        let color: Color

        func makeBody(configuration: Configuration) -> some View {
            FeedbackButtonStyle(showsHover: false, color: color)
                .makeBody(configuration: configuration)
                .preference(key: Pressed.self, value: configuration.isPressed)
        }
    }

    private struct Pressed: PreferenceKey {
        static var defaultValue: Bool { false }

        static func reduce(value: inout Bool, nextValue: () -> Bool) {
            value = value || nextValue()
        }
    }
}

extension WorkspaceServiceRow {
    func displayName(hidden: Bool) -> String {
        if source != nil {
            guard !hidden, let pid = processes.first?.id.pid else { return localized("Terminal") }
            return name + " · " + String(pid)
        }
        if let checkout, !hidden { return name + " · " + (checkout as NSString).lastPathComponent }
        return name
    }
}

struct WorkspaceServicePort: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let model: TerminalSidebarModel
    let row: WorkspaceServiceRow
    let protected: Bool

    var body: some View {
        Group {
            if let endpoint = row.primary, !protected {
                let web = row.webURL(endpoint) != nil
                Button {
                    model.servicePage.use(row, endpoint: endpoint, action: web ? .open : .copy, from: model)
                } label: {
                    Text(verbatim: ":\(endpoint.port)").foregroundColor(web ? .accentColor : .secondary)
                        .frame(minHeight: WorkspaceMetrics.buttonSide)
                }
                .help(web ? localized("Open Local Address") : localized("Copy Address"))
            } else {
                Text(verbatim: row.port.map { ":\($0)" } ?? "—").foregroundStyle(.secondary)
                    .help(row.primary == nil ? localized("Expected port") : row.state.title)
            }
        }.font(.system(.callout, design: .monospaced)).fixedSize()
    }
}

struct WorkspaceServiceActions: View {
    let model: TerminalSidebarModel
    let row: WorkspaceServiceRow
    let protected: Bool

    var body: some View {
        Button("Show Details") { model.openServices(row) }
        if let project = row.project, let command = row.command {
            if row.run?.state.active == true {
                Button("Restart…") { model.toolRequest = .init(page: .serviceStart(row)) }
                    .disabled(protected || row.state == .stopping)
                Button("Stop") { model.servicePage.stop(row) }.disabled(row.state == .stopping)
            } else if !protected {
                Button("Start…") { model.toolRequest = .init(page: .serviceStart(row)) }
                Button("Edit…") { model.toolRequest = .init(page: .serviceEditor(project, command)) }
            }
        }
        if row.source != nil && !protected {
            Button("Go to Original Terminal") { model.servicePage.use(row, action: .visit, from: model) }
            if row.interruptRequest(generation: WorkspaceServices.shared.privacyGeneration) != nil {
                Button("Stop…") { model.servicePage.requestInterrupt(row) }
            }
        }
        if let endpoint = row.primary, !protected {
            if row.webURL(endpoint) != nil {
                Button("Open Local Address") { model.servicePage.use(row, endpoint: endpoint, action: .open, from: model) }
            }
            Button("Copy Address") { model.servicePage.use(row, endpoint: endpoint, action: .copy, from: model) }
        }
    }
}
