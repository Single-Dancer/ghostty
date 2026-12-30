import SwiftUI

struct WorkspaceLayoutButton: View {
    @ObservedObject var model: TerminalSidebarModel
    var buttonSize = CGSize(width: 24, height: 24)
    @State private var layout: WorkspaceLayout?
    @State private var selection: (WorkspaceLayout, WorkspaceLayout.Action)?

    var body: some View {
        Button {
            if let target = model.focusedSession {
                layout = WorkspaceLayout(id: target.id)
            }
        } label: {
            Image(systemName: "rectangle.split.2x1").frame(width: buttonSize.width, height: buttonSize.height)
        }
        .disabled(model.focusedSession == nil)
        .help("Show Sessions in Splits")
        .accessibilityLabel("Show Sessions in Splits")
        .sheet(item: $layout, onDismiss: applySelection) { request in
            WorkspaceLayoutPicker(model: model, layout: request) { action in
                selection = (request, action)
                layout = nil
            }
            .interfaceLanguage()
        }
    }

    private func applySelection() {
        // Let AppKit restore the parent window before moving first responder.
        guard let (request, action) = selection else { return }
        selection = nil
        request.apply(action, in: model)
    }
}

private struct WorkspaceLayoutPicker: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var model: TerminalSidebarModel
    let layout: WorkspaceLayout
    let choose: (WorkspaceLayout.Action) -> Void
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @Environment(\.dismiss) private var dismiss
    @State private var position = WorkspaceLayout.Position.right
    @State private var hovered: UUID?

    var body: some View {
        let entries = model.workspaceSections(in: catalog).flatMap { section in
            section.entries.filter { $0.id != layout.id }.map { (entry: $0, project: section.project?.name) }
        }
        VStack(alignment: .leading, spacing: 16) {
            if let target = model.focusedSession, target.id == layout.id {
                HStack {
                    Text("Split").font(.headline)
                    Text(verbatim: target.title).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Picker("Position", selection: $position) {
                        Text("Right").tag(WorkspaceLayout.Position.right)
                        Text("Below").tag(WorkspaceLayout.Position.below)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 128)
                }
                if !entries.isEmpty {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(entries, id: \.entry.id) { item in
                                row(item.entry, project: item.project)
                            }
                        }
                    }
                    .frame(height: CGFloat(min(entries.count, 6)) * 48)
                }
                Divider()
            } else {
                Text("The current session changed. Select it again.")
            }
            HStack {
                if model.focusedSession?.id == layout.id {
                    Button("New Terminal") { choose(.newShell(position)) }
                        .disabled(model.focusedSession?.surface == nil)
                    if model.current.window?.terminalController?.surfaceTree.isSplit == true {
                        Button("Move to Separate Tab") { choose(.detach(layout.id)) }
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .buttonStyle(.automatic)
        .foregroundStyle(.primary)
        .padding(20)
        .frame(width: 420)
    }

    private func row(_ entry: WorkspaceSection.Entry, project: String?) -> some View {
        let surface = entry.surface
        let title = surface.title.isEmpty ? localized("Terminal") : surface.title
        let location = entry.location.detail(directory: nil, project: project, title: title)
        let detail = [project, surface.workspaceAgent?.tool.rawValue, location].compactMap { $0 }
        return Button {
            choose(.move(entry.id, position))
        } label: {
            HStack(spacing: 10) {
                Image(systemName: surface.workspaceAgent == nil ? "terminal" : "sparkle")
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).fontWeight(.medium)
                    Text(verbatim: detail.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer()
                Image(systemName: position == .right ? "arrow.right" : "arrow.down")
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 46)
            .background(hovered == entry.id ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(FeedbackButtonStyle(cornerRadius: 7, showsHover: false))
        .onHover { hovered = $0 ? entry.id : nil }
        .help("Move this session without stopping its processes")
    }
}
