import SwiftUI

struct WorkspaceTemplateEditor: View {
    let project: WorkspaceProject
    @Binding var draft: WorkspaceTemplateDraft
    let snapshots: [WorkspaceSnapshot]
    let commands: [WorkspaceCommand]

    private var layouts: [WorkspaceSnapshot] {
        snapshots.filter { snapshot in
            snapshot.panes.contains { $0.session.projectID == project.id }
        }
    }

    var body: some View {
        let services = commands.filter { $0.kind == .start }
        VStack(alignment: .leading, spacing: 12) {
            TextField("Template Name", text: $draft.name)
                .textFieldStyle(.roundedBorder)
            Picker("Layout", selection: Binding(
                get: { draft.source },
                set: { id in
                    var updated = WorkspaceTemplateDraft(project: project, snapshot: layouts.first { $0.id == id })
                    updated.name = draft.name
                    updated.services = draft.services
                    updated.dependencies = draft.dependencies
                    draft = updated
                }
            )) {
                Text("New Terminal").tag(UUID?.none)
                ForEach(layouts) { Text(verbatim: $0.name).tag(Optional($0.id)) }
            }
            Text("Save a workspace snapshot to reuse this project’s tabs and splits.")
                .font(.callout).foregroundStyle(.secondary)
            WorkspaceTemplatePanes(layout: draft.layout) { pane in
                Text(verbatim: pane.directory.path).lineLimit(1).truncationMode(.middle).help(pane.directory.path)
                Picker("Agent", selection: $draft.agents[pane.id]) {
                    Text("New Shell").tag(WorkspaceAgent?.none)
                    ForEach(WorkspaceAgent.allCases, id: \.self) { Text(verbatim: $0.rawValue).tag(Optional($0)) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            Divider()
            Text("Services").font(.headline)
            if services.isEmpty {
                Text("Add Start commands in Project Commands to launch services.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text(verbatim: project.directory.path).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(project.directory.path)
                ForEach(services) { service in
                    Toggle(isOn: Binding(
                        get: { draft.services.contains(service.id) },
                        set: { enabled in
                            draft.services.removeAll { $0 == service.id }
                            if enabled { draft.services.append(service.id) }
                            if !enabled {
                                draft.dependencies[service.id] = nil
                                for id in draft.services { draft.dependencies[id]?.removeAll { $0 == service.id } }
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: service.name)
                            Text(verbatim: service.text).font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary).lineLimit(2).help(service.text)
                        }
                    }
                    if draft.services.contains(service.id), draft.services.count > 1 {
                        Menu {
                            ForEach(services.filter { $0.id != service.id && draft.services.contains($0.id) }) { other in
                                Toggle(other.name, isOn: Binding(
                                    get: { draft.dependencies[service.id]?.contains(other.id) == true },
                                    set: { enabled in
                                        draft.dependencies[service.id]?.removeAll { $0 == other.id }
                                        if enabled { draft.dependencies[service.id, default: []].append(other.id) }
                                    }
                                ))
                            }
                        } label: {
                            let names = services.filter { draft.dependencies[service.id]?.contains($0.id) == true }
                            Text(names.isEmpty ? localized("Dependencies…") :
                                 localized("Wait for \(names.map(\.name).joined(separator: ", "))"))
                        }.fixedSize(horizontal: false, vertical: true).padding(.leading, 20)
                    }
                }
            }
        }
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WorkspaceTemplatePreviewView: View {
    let preview: WorkspaceTemplatePreview
    var servicesOnly = false

    var body: some View {
        let template = preview.template
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: template.name).font(.title3.weight(.semibold))
            if !servicesOnly && !template.agents.isEmpty {
                Text("Agents open new conversations without sending a prompt.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !servicesOnly {
                WorkspaceTemplatePanes(layout: template.layout) { pane in
                    Text(verbatim: template.agents[pane.id]?.rawValue ?? localized("New Shell")).fontWeight(.medium)
                    directory(pane.directory)
                }
            }
            if !preview.services.isEmpty {
                Divider()
                Text("Services").font(.headline)
                directory(template.directory)
                ForEach(preview.services) { command in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(verbatim: command.name).fontWeight(.medium)
                            Spacer()
                            if let reason = preview.blocked[command.id] {
                                Text(localized("Blocked") + " · " + reason).foregroundStyle(.orange)
                            } else {
                                Text(preview.reuse[command.id] == nil ? localized("Start New") : localized("Reuse"))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        let dependencies = preview.services.filter { preview.prerequisites(command).contains($0.id) }
                        if !dependencies.isEmpty {
                            Text(localized("Wait for \(dependencies.map(\.name).joined(separator: ", "))"))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        if let expected = command.expectedEndpoint { Text(verbatim: expected.address) }
                        Text(verbatim: command.text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func directory(_ directory: URL) -> some View {
        let path = directory.path
        Text(verbatim: path).foregroundStyle(.secondary).textSelection(.enabled)
        if let branch = preview.repositories[path]?.head {
            if let saved = preview.template.layout.repositories[path]?.head, saved != branch {
                Label("\(saved) → \(branch)", systemImage: "arrow.triangle.branch").foregroundStyle(.orange)
            } else {
                Label(branch, systemImage: "arrow.triangle.branch").foregroundStyle(.secondary)
            }
        }
    }
}

private struct WorkspaceTemplatePanes<Content: View>: View {
    let layout: WorkspaceSnapshot
    @ViewBuilder let content: (WorkspaceSnapshot.Pane) -> Content

    var body: some View {
        ForEach(layout.tabs.indices, id: \.self) { index in
            let tab = layout.tabs[index]
            let panes = tab.root.panes
            ForEach(Array(panes.enumerated()), id: \.element.id) { offset, pane in
                let position = panes.count > 1
                    ? localized("Tab \(index + 1) · Split \(offset + 1)")
                    : localized("Tab \(index + 1)")
                let title = [tab.title, pane.title].compactMap { $0 }.joined(separator: " › ")
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(verbatim: position).font(.headline).fixedSize()
                        Text(verbatim: title).lineLimit(1).truncationMode(.middle).help(title)
                    }
                    content(pane)
                }
            }
        }
    }
}
