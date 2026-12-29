import Combine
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
    @State private var editing = false
    @State private var removing: WorkspaceTemplate?
    @State private var failure: Error?
    @State private var pending: Task<Void, Never>?
    @State private var batch: WorkspaceServiceBatch?
    @State private var servicesOnly = false
    @State private var parentSize: CGSize?

    var body: some View {
        let frame = parentSize ?? model.current.window?.contentView?.bounds.size ?? CGSize(width: 640, height: 600)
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
                if let batch = batch ?? preview?.batch {
                    WorkspaceServiceBatchView(batch: batch, commands: commands) {
                        self.batch = nil
                        failure = nil
                    } retry: {
                        self.batch = nil
                        review(batch.template, servicesOnly: true, retrying: batch)
                    }
                } else if let preview {
                    ScrollView { WorkspaceTemplatePreviewView(preview: preview, servicesOnly: servicesOnly) }
                    HStack {
                        Button("Back") { self.preview = nil; failure = nil }
                        Spacer()
                        Button(servicesOnly ? localized("Start Services") : localized("Launch in New Window")) { launch(preview) }
                            .buttonStyle(.borderedProminent).disabled(!preview.blocked.isEmpty)
                    }
                } else if editing {
                    WorkspaceTemplateForm(project: project, snapshots: snapshots.snapshots,
                                          commands: commands.commands(for: project.id),
                                          draft: WorkspaceTemplateDraft(project: project),
                                          cancel: { editing = false; failure = nil }, save: save)
                } else {
                    library
                }
            }
            .disabled(pending != nil && preview?.batch == nil)
            if let failure {
                Text(verbatim: failure.localizedDescription).foregroundStyle(.red)
                    .lineLimit(4).help(failure.localizedDescription).textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(width: min(560, max(288, frame.width - 32)), height: min(520, max(300, frame.height - 60)))
        .buttonStyle(.automatic)
        .interfaceLanguage()
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification, object: model.current.window)) { _ in
            parentSize = model.current.window?.contentView?.bounds.size
        }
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
        let batches = commands.serviceBatches.filter { $0.template.projectID == project.id }
        if !batches.isEmpty {
            Menu("Recent Launches") {
                ForEach(batches) { item in
                    Button(item.template.name + " · " + item.date.formatted(date: .omitted, time: .standard)) {
                        batch = item
                    }
                }
            }
        }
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
                                if !template.serviceIDs.isEmpty {
                                    Button("Services Only…") { review(template, servicesOnly: true) }
                                }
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
                    editing = true
                }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func save(_ draft: WorkspaceTemplateDraft) {
        do {
            let template = try WorkspaceTemplate(draft: draft, project: project, catalog: .shared)
            _ = try template.services(in: commands)
            try store.insert(template)
            failure = nil
            editing = false
        } catch { failure = error }
    }

    private func review(_ template: WorkspaceTemplate, servicesOnly: Bool = false, retrying: WorkspaceServiceBatch? = nil) {
        guard pending == nil else { return }
        self.servicesOnly = servicesOnly
        failure = nil
        pending = Task { @MainActor in
            defer { pending = nil }
            do {
                preview = try await WorkspaceTemplatePreview(template: template, store: store, catalog: .shared,
                                                            commands: commands, retrying: retrying)
            } catch {
                if !Task.isCancelled { failure = error }
            }
        }
    }

    private func launch(_ plan: WorkspaceTemplatePreview) {
        guard pending == nil else { return }
        failure = nil
        pending = Task { @MainActor in
            defer { pending = nil; preview = nil; batch = plan.batch }
            do {
                if servicesOnly {
                    _ = try await plan.launchServices()
                } else {
                    _ = try await plan.launch { configs in
                        guard let origin = model.current.window?.terminalController else {
                            throw WorkspaceSnapshotError.windowUnavailable
                        }
                        try plan.template.layout.openWindow(from: origin, configurations: configs)
                    }
                }
                if plan.batch == nil { dismiss() }
            } catch {
                if !Task.isCancelled { failure = error }
            }
        }
    }
}

// Menu bindings may outlive the click that dismisses the editor. Keep the
// draft alive until SwiftUI releases the entire form and its menu items.
private struct WorkspaceTemplateForm: View {
    let project: WorkspaceProject
    let snapshots: [WorkspaceSnapshot]
    let commands: [WorkspaceCommand]
    @State var draft: WorkspaceTemplateDraft
    let cancel: () -> Void
    let save: (WorkspaceTemplateDraft) -> Void

    var body: some View {
        ScrollView {
            WorkspaceTemplateEditor(project: project, draft: $draft, snapshots: snapshots, commands: commands)
        }
        HStack {
            Button("Cancel", action: cancel)
            Spacer()
            Button("Save Template") { save(draft) }
                .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
        }
    }
}
