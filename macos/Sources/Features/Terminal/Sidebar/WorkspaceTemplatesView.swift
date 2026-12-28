import SwiftUI

struct WorkspaceTemplatesView: View {
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    var autoPreviewTemplateID: UUID?
    @State var preview: WorkspaceTemplatePreview?
    @ObservedObject private var store = WorkspaceTemplateStore.shared
    @ObservedObject private var commands = WorkspaceCommandsStore.shared
    @ObservedObject private var snapshots = WorkspaceSnapshotStore.shared
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft: WorkspaceTemplateDraft?
    @State private var removing: WorkspaceTemplate?
    @State private var failure: Error?
    @State private var pending: Task<Void, Never>?
    @State private var started: [WorkspaceCommandRun] = []

    var body: some View {
        let frame = model.current.window?.contentView?.bounds.size ?? CGSize(width: 640, height: 600)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Launch Templates").font(.headline)
                Text(verbatim: project.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if pending != nil { ProgressView().controlSize(.small) }
                Button("Close") { pending?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            Group {
                if !started.isEmpty {
                    status
                } else if let preview {
                    ScrollView { WorkspaceTemplatePreviewView(preview: preview) }
                    HStack {
                        Button("Back") { self.preview = nil; failure = nil }
                        Spacer()
                        Button("Launch in New Window") { launch(preview) }
                            .buttonStyle(.borderedProminent)
                    }
                } else if let draft = Binding($draft) {
                    ScrollView {
                        WorkspaceTemplateEditor(project: project, draft: draft, snapshots: snapshots.snapshots,
                                                commands: commands.commands(for: project.id))
                    }
                    HStack {
                        Button("Cancel") { self.draft = nil; failure = nil }
                        Spacer()
                        Button("Save Template") { save(draft.wrappedValue) }
                            .disabled(draft.wrappedValue.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .keyboardShortcut(.defaultAction)
                    }
                } else {
                    library
                }
            }
            .disabled(pending != nil)
            if let failure {
                Text(verbatim: failure.localizedDescription).foregroundStyle(.red)
                    .lineLimit(4).help(failure.localizedDescription).textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(width: min(560, max(288, frame.width - 32)), height: min(520, max(300, frame.height - 60)))
        .buttonStyle(.automatic)
        .interfaceLanguage()
        .onAppear {
            if let autoPreviewTemplateID,
               preview == nil,
               let template = store.templates.first(where: { $0.id == autoPreviewTemplateID && $0.projectID == project.id }) {
                review(template)
            }
        }
        .onDisappear { pending?.cancel() }
        .alert(item: $removing) { template in
            Alert(title: Text(localized("Remove template “\(template.name)”?")),
                  message: Text("Open sessions and saved commands will be kept."),
                  primaryButton: .destructive(Text("Remove Template")) {
                      do { try store.remove(template.id) } catch { failure = error }
                  }, secondaryButton: .cancel())
        }
    }

    @ViewBuilder private var library: some View {
        let templates = store.templates.filter { $0.projectID == project.id }
        if store.unreadable {
            Text(verbatim: WorkspaceTemplateError.storage.localizedDescription).foregroundStyle(.red)
            Spacer()
        } else {
            if templates.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "play.rectangle").font(.largeTitle)
                    Text("Save a terminal layout, agents and services for this project.")
                        .multilineTextAlignment(.center).frame(maxWidth: 300)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(templates) { template in
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: template.name).fontWeight(.medium).lineLimit(1).help(template.name)
                                    Text("\(template.layout.tabs.count) tabs · \(template.serviceIDs.count) services")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                Button("Preview…") { review(template) }
                                Button { removing = template } label: {
                                    Image(systemName: "trash").frame(width: 24, height: 24)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(localized("Remove template “\(template.name)”?"))
                            }.padding(.vertical, 10)
                            Divider()
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("New Template") {
                    failure = commands.storageError
                    if snapshots.unreadable { failure = WorkspaceSnapshotError.storageUnavailable }
                    draft = WorkspaceTemplateDraft(project: project)
                }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var status: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("View service output in Project Commands.").foregroundStyle(.secondary)
                ForEach(started) { run in WorkspaceTemplateRunRow(run: run) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func save(_ draft: WorkspaceTemplateDraft) {
        do {
            let template = try WorkspaceTemplate(draft: draft, project: project, catalog: .shared)
            _ = try template.services(in: commands)
            try store.insert(template)
            failure = nil
            self.draft = nil
        } catch { failure = error }
    }

    private func review(_ template: WorkspaceTemplate) {
        guard pending == nil else { return }
        failure = nil
        pending = Task { @MainActor in
            defer { pending = nil }
            do {
                preview = try await WorkspaceTemplatePreview(template: template, store: store, catalog: .shared, commands: commands)
            } catch {
                if !Task.isCancelled { failure = error }
            }
        }
    }

    private func launch(_ plan: WorkspaceTemplatePreview) {
        guard pending == nil else { return }
        failure = nil
        pending = Task { @MainActor in
            defer { pending = nil; preview = nil }
            do {
                started = try await plan.launch { configs in
                    guard let origin = model.current.window?.terminalController else {
                        throw WorkspaceSnapshotError.windowUnavailable
                    }
                    try plan.template.layout.openWindow(from: origin, configurations: configs)
                }
                if started.isEmpty { dismiss() }
            } catch {
                if !Task.isCancelled { failure = error }
            }
        }
    }
}

private struct WorkspaceTemplateRunRow: View {
    @ObservedObject var run: WorkspaceCommandRun

    var body: some View {
        HStack {
            Text(verbatim: run.command.name).fontWeight(.medium)
            Spacer()
            Text(verbatim: run.state.title)
            if run.state.active {
                Button("Stop") { run.stop() }.disabled(run.state == .stopping)
            }
        }
    }
}
