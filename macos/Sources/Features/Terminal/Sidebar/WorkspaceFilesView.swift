import SwiftUI

struct WorkspaceFilesView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let model: TerminalSidebarModel
    let project: WorkspaceProject
    let directory: URL
    @Environment(\.dismiss) private var dismiss
    @State private var source: UUID?
    @State private var root: WorkspaceFilesRoot?
    @State private var query = ""
    @State private var expanded = Set<Data>()
    @State private var selected: WorkspaceFilesEntry?
    @State private var failure: Error?
    @State private var copied = false
    @State private var revision = 0

    var body: some View {
        let parent = model.current.window?.contentView?.bounds.size ?? CGSize(width: 900, height: 640)
        let width = min(1_040, max(288, parent.width - 32))
        let compact = width < 630
        VStack(spacing: 0) {
            HStack {
                if compact && selected != nil {
                    Button { selected = nil } label: { Label("Back", systemImage: "chevron.left") }
                } else {
                    Text("Project Files").font(.headline)
                }
                Text(verbatim: selected?.path ?? project.name)
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    .help(selected?.path ?? directory.path)
                Spacer(minLength: 0)
                Button(action: refresh) { Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
                    .keyboardShortcut("r")
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            if let root {
                HStack(spacing: 0) {
                    if !compact || selected == nil {
                        VStack(spacing: 6) {
                            TextField("Find files by path", text: $query)
                                .textFieldStyle(.roundedBorder)
                                .padding([.horizontal, .top], 10)
                            ScrollView {
                                WorkspaceFilesList(root: root, folder: "", query: query, expanded: $expanded, selected: $selected)
                                    .padding(.horizontal, 8).padding(.bottom, 10)
                            }
                        }
                        .frame(width: compact ? nil : min(320, width * 0.34))
                    }
                    if !compact { Divider() }
                    if let selected {
                        WorkspaceFilesPreview(root: root, file: selected)
                            .id(selected.id)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if !compact {
                        Text("Select a file to preview").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .id(revision)
                Divider()
                HStack {
                    if let selected {
                        Button { use(root, selected, paste: false) } label: {
                            StableButtonTitle(title: localized("Copy Path"), alternate: localized("Copied"), showAlternate: copied)
                        }
                        Button("Insert Path in Terminal") { use(root, selected, paste: true) }
                            .disabled(source == nil)
                    } else {
                        Text(verbatim: directory.path).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary).help(directory.path)
                    }
                    Spacer(minLength: 0)
                }.padding(10)
            }
            if let failure {
                Text(verbatim: failure.localizedDescription).foregroundStyle(.red).padding(10)
                if root == nil { Spacer() }
            }
        }
        .frame(width: width, height: min(720, max(300, parent.height - 48)))
        .onAppear {
            source = model.focusedSession?.id
            refresh()
        }
        .onChange(of: query) { _ in selected = nil }
        .onChange(of: selected) { _ in
            copied = false
            failure = nil
        }
        .interfaceLanguage()
    }

    private func refresh() {
        selected = nil
        failure = nil
        revision += 1
        do {
            let current = try WorkspaceFilesRoot(directory)
            guard root == nil || root == current else { throw WorkspaceLaunchError.directoryChanged }
            root = current
        } catch {
            failure = error
        }
    }

    private func use(_ root: WorkspaceFilesRoot, _ entry: WorkspaceFilesEntry, paste: Bool) {
        do {
            failure = nil
            let path = try root.checkedPath(entry)
            if paste {
                guard let session = model.focusedSession, source == session.id,
                      !session.readonly, !session.processExited, let surface = session.surfaceModel,
                      session.workspaceAgent.map({ $0.status.phase == .idle }) ?? true else {
                    throw WorkspaceFilesError.sessionChanged
                }
                surface.pasteText(Ghostty.Shell.escape(path))
                dismiss()
            } else {
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.setString(path, forType: .string) else { throw WorkspaceFilesError.clipboard }
                copied = true
            }
        } catch {
            failure = error
        }
    }
}

private struct WorkspaceFilesList: View {
    let root: WorkspaceFilesRoot
    let folder: String
    let query: String
    @Binding var expanded: Set<Data>
    @Binding var selected: WorkspaceFilesEntry?
    @State private var listing: WorkspaceFilesRoot.Listing?
    @State private var failure: Error?
    @State private var attempt = 0

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            if let listing {
                if listing.partial {
                    Text("Partial results. Narrow your search or check permissions.")
                        .font(.caption).foregroundStyle(.secondary).padding(6)
                }
                if listing.entries.isEmpty {
                    Text(query.isEmpty ? localized("Empty folder") : localized("No matching files"))
                        .foregroundStyle(.secondary).padding(6)
                }
                ForEach(listing.entries) { item in
                    row(item)
                    if item.folder, expanded.contains(item.id) {
                        WorkspaceFilesList(root: root, folder: item.path, query: "", expanded: $expanded, selected: $selected)
                            .padding(.leading, item.path.filter { $0 == "/" }.count < 6 ? 12 : 0)
                    }
                }
            } else if let failure {
                Text(verbatim: failure.localizedDescription).foregroundStyle(.secondary)
                Button("Retry") { attempt += 1 }
            } else {
                ProgressView().controlSize(.small).padding(8)
            }
        }
        // Sibling folders share retry counts. Keep ForEach's path identity and restart only the load.
        .task(id: "\(attempt)-\(query)") {
            failure = nil
            listing = nil
            do {
                if !query.isEmpty { try await Task.sleep(for: .milliseconds(170)) }
                let result = try await root.list(folder, query: query)
                try Task.checkCancellation()
                listing = result
            } catch {
                if !Task.isCancelled { failure = error }
            }
        }
    }

    private func row(_ item: WorkspaceFilesEntry) -> some View {
        let open = expanded.contains(item.id)
        let active = selected?.id == item.id
        return Button {
            if !item.folder {
                selected = item
            } else if open {
                expanded.remove(item.id)
            } else {
                expanded.insert(item.id)
            }
        } label: {
            HStack(spacing: 6) {
                if item.folder {
                    Image(systemName: "chevron.right").font(.caption2)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 10)
                    Image(systemName: "folder").foregroundStyle(Color.accentColor)
                } else {
                    Image(systemName: item.isMarkdown ? "doc.richtext" : "doc.text").foregroundStyle(.secondary)
                }
                Text(verbatim: query.isEmpty ? item.name : item.path)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).frame(minHeight: 27)
            .contentShape(Rectangle())
            .background(Color.accentColor.opacity(active ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.feedback)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(item.path)
    }
}
