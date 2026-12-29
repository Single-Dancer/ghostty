import SwiftUI

struct WorkspaceServiceDetail: View {
    let model: TerminalSidebarModel
    let row: WorkspaceServiceRow
    let protected: Bool
    let width: CGFloat
    @State private var showDetails = false
    @ObservedObject private var services = WorkspaceServices.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if protected {
                Text("Terminal output is hidden.").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let expected = row.command?.expectedEndpoint, row.state.abnormal, !showDetails {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let reason = row.reason,
                           reason != WorkspaceServiceError.occupied(expected.port).localizedDescription || !services.occupied(expected) {
                            Text(verbatim: reason).foregroundStyle(.red)
                        }
                        conflict(expected)
                        if let run = row.run {
                            Divider()
                            WorkspaceServiceLogView(model: model, run: run, width: width).frame(height: 210)
                        }
                    }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let run = row.run, !showDetails {
                if let reason = row.reason { Text(verbatim: reason).foregroundStyle(.red).padding(.top, 8) }
                WorkspaceServiceLogView(model: model, run: run, width: width)
            } else {
                details
            }
        }
    }

    private var header: some View {
        VStack(spacing: 8) {
            HStack {
                WorkspaceServiceBadge(state: row.state)
                Text(verbatim: row.name).font(.headline).lineLimit(1).truncationMode(.middle)
                if !protected, width >= 500, let endpoint = row.primary, let url = row.webURL(endpoint) {
                    Button(url.absoluteString) { model.servicePage.use(row, endpoint: endpoint, action: .open, from: model) }
                        .buttonStyle(.link).lineLimit(1)
                }
                Spacer(minLength: 0)
                if row.run?.state.active == true {
                    if !protected && width >= 360 {
                        Button("Restart…") { model.toolRequest = .init(page: .serviceStart(row)) }.disabled(row.state == .stopping)
                    }
                    Button("Stop") { model.servicePage.stop(row) }.disabled(row.state == .stopping)
                } else if row.command != nil && !protected {
                    Button(row.state.abnormal ? localized("Retry…") : localized("Start…")) {
                        model.toolRequest = .init(page: .serviceStart(row))
                    }
                }
            }
            if !protected && (row.run != nil || row.state.abnormal) {
                HStack {
                    Picker("Service View", selection: $showDetails) {
                        Text("Logs").tag(false)
                        Text("Details").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 170)
                    Spacer()
                    if !showDetails, row.state == .notReady {
                        Text("Not ready").foregroundStyle(.orange)
                    }
                }
            }
        }.padding(.horizontal, 12).padding(.vertical, 9)
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: row.source?.title ?? (row.command == nil ? localized("External") : localized("Project Commands")))
                    .font(.headline)
                if let directory = row.directory { Label(directory, systemImage: "folder") }
                if let tree = row.checkout { Label(tree, systemImage: "arrow.triangle.branch") }
                if let command = row.command {
                    Text(verbatim: command.text).font(.system(.callout, design: .monospaced))
                    if let endpoint = command.expectedEndpoint {
                        Text(localized("Expected port") + " · " + endpoint.address)
                    }
                }
                Text(verbatim: "CPU \(row.cpu)   ·   \(row.memory)   ·   \(row.uptime)").monospacedDigit()
                ForEach(row.processes, id: \.id) { process in
                    Text(verbatim: "\(process.name) · PID \(process.id.pid)")
                    if let cwd = process.directory, cwd != row.directory { Text(verbatim: cwd).foregroundStyle(.secondary) }
                }
                ForEach(row.endpoints, id: \.self) { endpoint in
                    HStack {
                        Text(verbatim: endpoint.address).monospaced()
                        if row.webURL(endpoint) != nil {
                            Button("Open") { model.servicePage.use(row, endpoint: endpoint, action: .open, from: model) }
                        }
                        Button("Copy") { model.servicePage.use(row, endpoint: endpoint, action: .copy, from: model) }
                    }
                }
                if row.source != nil, let endpoint = row.primary {
                    Button("Go to Original Terminal") { model.servicePage.use(row, endpoint: endpoint, action: .visit, from: model) }
                }
                if row.command == nil {
                    Text("Read-only. Logs are available only for managed services.").foregroundStyle(.secondary)
                } else if row.run == nil {
                    Text("No logs for this run.").foregroundStyle(.secondary)
                }
            }
            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(14)
        }
    }

    @ViewBuilder
    private func conflict(_ expected: WorkspaceServiceEndpoint) -> some View {
        let matches = services.conflicts(for: row)
        if services.occupied(expected) && !matches.isEmpty {
            Label(WorkspaceServiceError.occupied(expected.port).localizedDescription, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).font(.headline)
            ForEach(matches) { owner in
                if let endpoint = owner.endpoints.first(where: expected.conflicts) {
                    let source = owner.source?.title ?? (owner.command == nil ? localized("External") : localized("Project Commands"))
                    Text(verbatim: "\(owner.name) · \(source) · \(owner.uptime)")
                    ForEach(owner.processes.filter { $0.endpoints.contains(endpoint) }, id: \.id) { process in
                        Text(verbatim: "\(process.name) · PID \(process.id.pid) · \(endpoint.address)").monospaced()
                    }
                    if let directory = owner.checkout ?? owner.directory { Label(directory, systemImage: "folder") }
                    if owner.source != nil {
                        Button("Go to Original Terminal") { model.servicePage.use(owner, endpoint: endpoint, action: .visit, from: model) }
                    }
                    if owner.webURL(endpoint) != nil {
                        Button("Open Existing Service") { model.servicePage.use(owner, endpoint: endpoint, action: .open, from: model) }
                    }
                    if owner.run?.state == .running, row.run?.state.active != true, matches.count == 1 {
                        Button("Stop and Start Again…") { model.toolRequest = .init(page: .serviceStart(row, occupant: owner)) }
                    }
                }
            }
        } else if services.occupied(expected) {
            Text("Port in use. Ownership could not be verified.").foregroundStyle(.orange)
        } else if services.error == nil {
            Text("No conflicting listener is currently visible.").foregroundStyle(.secondary)
        }
    }
}
