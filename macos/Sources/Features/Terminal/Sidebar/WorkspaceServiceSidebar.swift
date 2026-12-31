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
    @ObservedObject private var services = WorkspaceServices.shared

    var body: some View {
        Button { model.openServices() } label: {
            HStack(spacing: model.usesGlass ? 12 : 9) {
                Image(systemName: "server.rack").frame(width: 16)
                Text("Local Tasks").lineLimit(1)
                Spacer(minLength: 0)
                let count = services.rows.filter { $0.state.live }.count +
                    little.current.values.filter { $0.state == .running || $0.state == .jobs || !$0.ports.isEmpty }.count
                if count > 0 { Text(verbatim: String(count)).monospacedDigit().foregroundStyle(.secondary) }
            }
            .padding(.horizontal, model.usesGlass ? 7 : 8)
            .font(.system(size: model.usesGlass ? 14 : 13, weight: .medium))
            .frame(minHeight: 30).contentShape(Rectangle())
            .background(model.foreground.opacity(model.showsServices ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 7))
        }
        .accessibilityAddTraits(model.showsServices ? .isSelected : [])
        .accessibilityIdentifier("WorkspaceLocalServices")
        .padding(.horizontal, model.usesGlass && model.contentWidth >= 200 ? 14 : 7)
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
    @ObservedObject var page: WorkspaceServicePage
    @ObservedObject private var services = WorkspaceServices.shared
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hidden = false

    var body: some View {
        let rows = services.rows.filter { $0.project?.id == project.id }
        if !rows.isEmpty {
            serviceGroup(rows)
        }
    }

    private func serviceGroup(_ rows: [WorkspaceServiceRow]) -> some View {
        let expanded = page.expanded.contains(project.id)
        let count = rows.filter { $0.state.live }.count
        return VStack(spacing: 0) {
            Button {
                if expanded { page.expanded.remove(project.id) } else { page.expanded.insert(project.id) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).frame(width: 14)
                    Text("Services")
                    Spacer(minLength: 0)
                    Text(verbatim: "\(count)/\(rows.count)").monospacedDigit().foregroundStyle(.secondary)
                }.font(.system(size: 12, weight: .medium)).frame(minHeight: 27).contentShape(Rectangle())
            }
            .accessibilityIdentifier("WorkspaceServiceDisclosure")
            .accessibilityValue(expanded ? localized("Expanded") : localized("Collapsed"))
            if expanded {
                ForEach(rows) { row in
                    HStack(spacing: 5) {
                        Button { model.openServices(row) } label: {
                            HStack(spacing: 6) {
                                WorkspaceServiceBadge(state: row.state)
                                Text(verbatim: row.displayName(hidden: hidden || services.protected))
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                            }.contentShape(Rectangle())
                        }
                        .accessibilityHint(row.state.title)
                        .help(row.state.title)
                        WorkspaceServicePort(model: model, row: row, protected: hidden || services.protected)
                    }
                    .font(.system(size: 12)).frame(minHeight: 25)
                    .padding(.leading, model.contentWidth > 200 ? 16 : 0)
                    .contextMenu { WorkspaceServiceActions(model: model, row: row, protected: hidden || services.protected) }
                }
            }
        }.padding(.leading, model.contentWidth > 200 ? 22 : 8).padding(.trailing, 7)
    }
}

extension WorkspaceServiceRow {
    func displayName(hidden: Bool) -> String {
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
                }
                .buttonStyle(.feedback)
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
        if let endpoint = row.primary, !protected {
            if row.source != nil {
                Button("Go to Original Terminal") { model.servicePage.use(row, endpoint: endpoint, action: .visit, from: model) }
            }
            if row.webURL(endpoint) != nil {
                Button("Open Local Address") { model.servicePage.use(row, endpoint: endpoint, action: .open, from: model) }
            }
            Button("Copy Address") { model.servicePage.use(row, endpoint: endpoint, action: .copy, from: model) }
        }
    }
}
