import SwiftUI

/// The presenter lives on the window content so ⌘P also works with the sidebar hidden.
struct WorkspaceSessionSwitcherPresenter: ViewModifier {
    @ObservedObject var model: TerminalSidebarModel
    @State private var destination: WorkspaceSwitchTarget?

    func body(content: Content) -> some View {
        content.sheet(item: $model.sessionSwitcher, onDismiss: finish) { search in
            if model.canvas != nil {
                CanvasSearchGuard { switcher(search) }
            } else {
                switcher(search)
            }
        }
        .onChange(of: model.mode) { _ in
            // The frozen rows and search scopes belong to the original mode.
            if model.sessionSwitcher != nil { model.sessionSwitcher = nil }
        }
    }

    private func switcher(_ search: WorkspaceSessionSearch) -> some View {
        WorkspaceSessionSwitcher(
            model: model, search: search,
            usesGlass: model.theme == .liquidGlass,
            windowWidth: model.current.window?.contentLayoutRect.width
        ) { target in
            destination = target
            model.sessionSwitcher = nil
        }
        .interfaceLanguage()
    }

    private func finish() {
        // SwiftUI can call onDismiss while the sheet is still AppKit's key
        // window. Check ownership after AppKit has restored the responder.
        DispatchQueue.main.async { [weak model, destination] in
            model?.finishSessionSwitch(to: destination?.id, target: destination)
        }
        destination = nil
    }
}

/// Remove the results and cancel the search during AppKit's sheet dismissal.
private struct CanvasSearchGuard<Content: View>: View {
    @State private var protected = WorkspaceServices.shared.protected
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group {
            if !protected { content() }
        }
        .onReceive(WorkspaceServices.shared.$protected) { if $0 { protected = true } }
    }
}

extension TerminalSidebarModel {
    func finishSessionSwitch(to destination: UUID?, target: WorkspaceSwitchTarget? = nil) {
        // Hand off to WorkspaceFocus before allowing visibility checks again.
        // A cancelled switch stays on the source, which may now be readable.
        defer {
            isDismissingSessionSwitcher = false
            if destination == nil {
                (current.window?.firstResponder as? Ghostty.SurfaceView)?.markWorkspaceReplyReadIfVisible()
            }
        }
        guard let destination, let window = current.window, window.isKeyWindow, window.attachedSheet == nil else { return }
        if canvas != nil, WorkspaceServices.shared.protected { return }
        if let target, target.scope != .window {
            guard mode == .workspace else { return }
            if switchAcrossWindows(target) { return }
            LocalizedAlert(
                message: localized("The workspace is no longer available."),
                detail: localized("Open Quick Switch again to choose another session.")
            ).beginSheetModal(for: window)
            return
        }
        for tab in windowTabs {
            if let target = tab.window?.terminalController?.surfaceTree.first(where: { $0.id == destination }) {
                selectSession(target)
                return
            }
        }
        LocalizedAlert(
            message: localized("This session was closed or moved out of this window"),
            detail: localized("Open Quick Switch again to choose another session.")
        ).beginSheetModal(for: window)
    }
}

private struct WorkspaceSessionSwitcher: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let model: TerminalSidebarModel
    @State var search: WorkspaceSessionSearch
    let usesGlass: Bool
    let windowWidth: CGFloat?
    let finish: (WorkspaceSwitchTarget?) -> Void
    @State private var hovered: UUID?
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hidden = false
    @State private var scope = WorkspaceSearchScope.window
    @State private var query = ""
    @State private var searching = false
    @State private var outputError: String?

    private var placeholder: String {
        switch scope {
        case .output: return localized("Search terminal output across workspaces")
        case .history: return localized("Search tasks, branches or files")
        case .window, .all:
            if model.mode == .workspace && sheetWidth < 420 { return localized("Search sessions") }
            return localized("Search sessions, projects, groups, or directories")
        }
    }

    private func choose(_ id: UUID) {
        guard !searching, scope != .history, scope != .output || !hidden,
              let entry = search.matches.first(where: { $0.id == id }),
              let target = WorkspaceSwitchTarget(entry: entry, scope: scope, query: query) else { return }
        finish(target)
    }

    private func update(_ value: String) {
        query = value
        switch scope {
        case .window, .all: search.filter(value)
        case .history: break
        case .output:
            outputError = nil
            search = .init(entries: [], current: nil)
            searching = !value.isEmpty
        }
    }

    private func changeScope(_ next: WorkspaceSearchScope) {
        searching = false
        switch next {
        case .window: search = model.sessionSearch(in: .shared)
        case .all: search = model.workspaceSearch(in: .shared)
        case .history, .output: search = .init(entries: [], current: nil)
        }
        update(query)
    }

    private func searchOutput() async {
        guard scope == .output, !hidden, !query.isEmpty, model.mode == .workspace else { return }
        let requested = query
        do {
            try await Task.sleep(for: .milliseconds(200))
            let global = model.workspaceSearch(in: .shared)
            let rows = try await WorkspaceOutputSearch.find(requested, in: global.entries)
            guard !Task.isCancelled, !hidden, scope == .output, requested == query else { return }
            search = .init(entries: rows, current: global.current)
            searching = false
        } catch {
            guard !Task.isCancelled, !hidden, scope == .output, requested == query else { return }
            outputError = error.localizedDescription
            searching = false
        }
    }

    private var sheetWidth: CGFloat {
        guard let windowWidth, usesGlass || model.mode == .workspace else { return 520 }
        return min(520, max(300, windowWidth - 24))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                SessionSearchField(
                    placeholder: placeholder, filter: update,
                    move: { search.move($0) },
                    submit: { if let id = search.selectedID { choose(id) } },
                    cancel: { finish(nil) }
                )
                if scope == .window || scope == .all {
                    Text("\(search.matches.count) / \(search.entries.count)")
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, usesGlass ? 12 : 18)
            .frame(height: usesGlass ? 38 : 52)
            // macOS sheets are opaque. Keep the material on the search control.
            .modifier(TerminalPanelGlass(enabled: usesGlass, cornerRadius: 12))
            .padding([.horizontal, .top], usesGlass ? 10 : 0)
            if !usesGlass { Divider() }
            if model.mode == .workspace {
                Picker("Search in", selection: $scope) {
                    ForEach(WorkspaceSearchScope.available(hidden: hidden), id: \.self) { item in
                        Text(verbatim: item.title).tag(item)
                    }
                }
                .labelsHidden()
                .modifier(WorkspaceScopePicker(compact: sheetWidth < 440))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .onChange(of: scope, perform: changeScope)
                .onChange(of: hidden) { value in
                    if value && (scope == .history || scope == .output) {
                        scope = .window
                    } else {
                        changeScope(scope)
                    }
                }
            }
            if scope == .history && !hidden {
                WorkspaceTaskHistoryView(filter: query).frame(height: 320)
            } else if scope == .output, let outputError {
                Text(verbatim: outputError).foregroundStyle(.secondary).frame(height: 170)
            } else if scope == .output && (searching || query.isEmpty || hidden) {
                Group {
                    if searching {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Enter text to search terminal output").foregroundStyle(.secondary)
                    }
                }.frame(height: 170)
            } else {
                results
                    .frame(height: CGFloat(max(2, min(search.entries.count, 7))) * 52 + 14)
            }
            Divider()
            HStack(spacing: 16) {
                if scope != .history {
                    Label("Select", systemImage: "arrow.up.arrow.down")
                    Label("Switch", systemImage: "return")
                }
                Spacer()
                Button("Cancel  esc") { finish(nil) }
                    .buttonStyle(.feedback)
                    .focusable(false)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .frame(height: 34)
        }
        .frame(width: sheetWidth)
        .task(id: scope == .output && !hidden ? query : nil) { await searchOutput() }
        .onReceive(language.didChange) { search.refreshLanguage() }
    }

    @ViewBuilder private var results: some View {
        if search.matches.isEmpty {
            Text("No matching sessions").foregroundStyle(.secondary)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(search.matches) { entry in row(entry) }
                    }
                    .padding(.horizontal, 8)
                }
                .padding(.vertical, 8)
                .onAppear { if let id = search.selectedID { proxy.scrollTo(id) } }
                .onChange(of: search.scrollTarget) { target in
                    if let target { proxy.scrollTo(target.id) }
                }
            }
        }
    }

    private func row(_ entry: WorkspaceSessionSearch.Entry) -> some View {
        let selected = entry.id == search.selectedID
        let directory = TerminalSidebarTab.directoryName(entry.directory)
        let detail = [entry.project, entry.group, directory == entry.project ? nil : directory, entry.toolName]
        let tab = entry.location.detail(directory: nil, project: nil, title: entry.title)
        let position = entry.newProject != nil ? localized("New Session") : entry.windowNumber.map {
            localized("Window \($0)") + (sheetWidth >= 440 ? " · " + tab : "")
        } ?? tab
        return Button { choose(entry.id) } label: {
            HStack(spacing: 12) {
                Image(systemName: entry.newProject != nil ? "folder" : entry.tool == nil ? "terminal" : "sparkle")
                    .frame(width: 18)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: entry.displayTitle).fontWeight(.medium)
                    Text(verbatim: entry.snippet ?? detail.compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 8)
                if entry.id == search.current {
                    Image(systemName: "checkmark").accessibilityLabel("Current Session")
                }
                Text(verbatim: position).font(.caption).foregroundStyle(.secondary).fixedSize()
            }
            .padding(.horizontal, 12)
            .frame(height: 50)
            .background(
                selected ? Color.accentColor.opacity(0.2) : Color.primary.opacity(hovered == entry.id ? 0.06 : 0),
                in: RoundedRectangle(cornerRadius: 7)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(FeedbackButtonStyle(cornerRadius: 7, showsHover: false))
        .focusable(false)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering in hovered = hovering ? entry.id : nil }
        .help(entry.directory ?? entry.worktreeDirectory.map { localized("Worktree · \($0)") } ?? entry.displayTitle)
    }
}

/// Handle commands after input method processing, without registering arrow
/// or Return shortcuts that would also fire while choosing Chinese candidates.
private struct SessionSearchField: NSViewRepresentable {
    let placeholder: String
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let filter: (String) -> Void
    let move: (WorkspaceSessionSearch.Direction) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBezeled = false
        field.focusRingType = .none
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.font = .systemFont(ofSize: 16)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        field.placeholderString = placeholder
        field.setAccessibilityLabel(localized("Quick Switch Session"))
        context.coordinator.actions = self
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var actions: SessionSearchField

        init(_ actions: SessionSearchField) { self.actions = actions }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            actions.filter(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): actions.move(.up)
            case #selector(NSResponder.moveDown(_:)): actions.move(.down)
            case #selector(NSResponder.insertNewline(_:)): actions.submit()
            case #selector(NSResponder.cancelOperation(_:)): actions.cancel()
            default: return false
            }
            return true
        }
    }
}

private struct WorkspaceScopePicker: ViewModifier {
    let compact: Bool

    func body(content: Content) -> some View {
        if compact { content.pickerStyle(.menu) } else { content.pickerStyle(.segmented) }
    }
}
