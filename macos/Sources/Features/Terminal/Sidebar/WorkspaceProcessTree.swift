import SwiftUI

extension WorkspaceServiceSnapshot {
    func processRows(
        origins live: [WorkspaceProcessIndex.Root: WorkspaceProcessOrigin], projects: [WorkspaceProject]
    ) -> [WorkspaceServiceRow] {
        origins.compactMap { id, root in
            guard let process = processes[id] else { return nil }
            let origin: WorkspaceProcessOrigin
            if let current = live[root], id == root.id || process.ancestors.contains(root.id.pid) {
                origin = current
            } else {
                origin = .init(root: root, kind: .detached, title: localized("Detached Processes"))
            }
            return WorkspaceServiceRow(
                id: .process(id), project: projects.first { $0.id == origin.projectID }, name: process.name,
                state: process.endpoints.isEmpty ? .running : .listening, command: nil, run: nil, target: nil,
                source: nil, processes: [process], started: id.start, reason: nil, processOrigin: origin
            )
        }.sorted { ($0.started ?? .distantPast) < ($1.started ?? .distantPast) }
    }
}

/// Build the visible forest after filtering. A match stays reachable even if
/// the search removed its parent or the original group leader has exited.
struct WorkspaceProcessTree: View {
    let rows: [WorkspaceServiceRow]
    @ObservedObject var page: WorkspaceServicePage

    struct Node: Identifiable {
        let row: WorkspaceServiceRow
        let process: WorkspaceServiceProcess
        let depth: Int
        let hasChildren: Bool
        var id: WorkspaceProcessID { process.id }
    }

    static func nodes(_ rows: [WorkspaceServiceRow], collapsed: Set<WorkspaceProcessID>) -> [Node] {
        let members = rows.compactMap { row in row.processes.first.map { ($0, row) } }
        let byPID = Dictionary(members.map { ($0.0.id.pid, $0.0.id) }, uniquingKeysWith: { first, _ in first })
        let children = Dictionary(grouping: members) { pair -> WorkspaceProcessID? in
            guard let parent = pair.0.parent.flatMap({ byPID[$0] }), parent.start <= pair.0.id.start else { return nil }
            return parent
        }
        var result: [Node] = []
        func append(_ parent: WorkspaceProcessID?, depth: Int) {
            for (process, row) in children[parent] ?? [] {
                result.append(Node(row: row, process: process, depth: depth, hasChildren: children[process.id] != nil))
                if !collapsed.contains(process.id) { append(process.id, depth: depth + 1) }
            }
        }
        append(nil, depth: 0)
        return result
    }

    var body: some View {
        let groups = Dictionary(grouping: rows) { $0.processOrigin?.root }
        let roots = groups.keys.compactMap { $0 }.sorted { $0.id.start < $1.id.start }
        ForEach(roots, id: \.self) { root in
            let members = groups[root] ?? []
            let attached = members.filter { $0.processOrigin?.kind != .detached }
            if let first = attached.first {
                section(first, rows: attached)
            }
        }
        let detached = rows.filter { $0.processOrigin?.kind == .detached }
        if let first = detached.first { section(first, rows: detached) }
    }

    @ViewBuilder private func section(_ first: WorkspaceServiceRow, rows: [WorkspaceServiceRow]) -> some View {
        let name = first.processOrigin?.title ?? ""
        HStack(spacing: 6) {
            Image(systemName: first.groupIcon).accessibilityHidden(true)
            Text(verbatim: first.project.map { $0.name + " · " + name } ?? name).lineLimit(1).truncationMode(.middle)
            Text(verbatim: String(rows.count)).monospacedDigit()
            Spacer(minLength: 0)
        }
        .font(.callout.weight(.semibold)).foregroundStyle(.secondary)
        .padding(.horizontal, 8).frame(height: 34)
        ForEach(Self.nodes(rows, collapsed: page.search.isEmpty ? page.collapsedProcesses : [])) { node in
            line(node).id(node.row.id)
        }
    }

    private func line(_ node: Node) -> some View {
        let selected = page.selected == node.row.id
        let closed = page.collapsedProcesses.contains(node.id)
        return HStack(spacing: 0) {
            if node.hasChildren && page.search.isEmpty {
                Button {
                    if closed { page.collapsedProcesses.remove(node.id) } else { page.collapsedProcesses.insert(node.id) }
                } label: {
                    Image(systemName: closed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 10, weight: .bold)).workspaceIconFrame()
                }
                .accessibilityLabel(closed ? localized("Expand") : localized("Collapse"))
                .buttonStyle(.feedback)
            } else {
                Color.clear.frame(width: 28)
            }
            Button {
                page.selected = node.row.id
            } label: {
                HStack(spacing: 7) {
                    Text(verbatim: node.row.name).fontWeight(.medium).truncationMode(.middle)
                    Text(verbatim: String(node.id.pid)).font(.caption).foregroundStyle(.secondary).fixedSize()
                    Spacer(minLength: 0)
                    if let port = node.row.port {
                        Text(verbatim: ":\(port)").font(.callout.monospaced()).foregroundStyle(.secondary).fixedSize()
                    }
                }.lineLimit(1).monospacedDigit().padding(.trailing, 8).frame(height: 36).contentShape(Rectangle())
            }
            .buttonStyle(.feedback).accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("WorkspaceProcessRow")
        }
        .padding(.leading, CGFloat(min(node.depth, 5)) * 12)
        .background(Color.accentColor.opacity(selected ? 0.24 : 0), in: RoundedRectangle(cornerRadius: 7))
    }
}
