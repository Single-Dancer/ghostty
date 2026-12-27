import SwiftUI

/// The presenter lives on the window content so ⌘P also works with the sidebar hidden.
struct WorkspaceSessionSwitcherPresenter: ViewModifier {
    @ObservedObject var model: TerminalSidebarModel
    @State private var destination: UUID?

    func body(content: Content) -> some View {
        content.sheet(item: $model.sessionSwitcher, onDismiss: finish) { search in
            WorkspaceSessionSwitcher(
                search: search,
                usesGlass: model.theme == .liquidGlass,
                windowWidth: model.current.window?.contentLayoutRect.width
            ) { target in
                destination = target
                model.sessionSwitcher = nil
            }
        }
    }

    private func finish() {
        // SwiftUI can call onDismiss while the sheet is still AppKit's key
        // window. Check ownership after AppKit has restored the responder.
        DispatchQueue.main.async { [weak model, destination] in
            model?.finishSessionSwitch(to: destination)
        }
        destination = nil
    }
}

extension TerminalSidebarModel {
    func finishSessionSwitch(to destination: UUID?) {
        // Hand off to WorkspaceFocus before allowing visibility checks again.
        // A cancelled switch stays on the source, which may now be readable.
        defer {
            isDismissingSessionSwitcher = false
            if destination == nil {
                (current.window?.firstResponder as? Ghostty.SurfaceView)?.markWorkspaceReplyReadIfVisible()
            }
        }
        guard let destination, let window = current.window, window.isKeyWindow, window.attachedSheet == nil else { return }
        for tab in windowTabs {
            if let target = tab.window?.terminalController?.surfaceTree.first(where: { $0.id == destination }) {
                selectSession(target)
                return
            }
        }
        let alert = NSAlert()
        alert.messageText = "该会话已关闭或移出当前窗口"
        alert.informativeText = "请重新打开快速切换，选择其他会话。"
        alert.beginSheetModal(for: window)
    }
}

private struct WorkspaceSessionSwitcher: View {
    @State var search: WorkspaceSessionSearch
    let usesGlass: Bool
    let windowWidth: CGFloat?
    let finish: (UUID?) -> Void
    @State private var hovered: UUID?

    private var sheetWidth: CGFloat {
        guard usesGlass, let windowWidth else { return 520 }
        return min(520, max(300, windowWidth - 24))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                SessionSearchField(
                    filter: { search.filter($0) },
                    move: { search.move($0) },
                    submit: { if let id = search.selectedID { finish(id) } },
                    cancel: { finish(nil) }
                )
                Text("\(search.matches.count) / \(search.entries.count)")
                    .monospacedDigit()
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, usesGlass ? 12 : 18)
            .frame(height: usesGlass ? 38 : 52)
            // macOS sheets are opaque. Keep the material on the search control.
            .modifier(TerminalPanelGlass(enabled: usesGlass, cornerRadius: 12))
            .padding([.horizontal, .top], usesGlass ? 10 : 0)
            if !usesGlass { Divider() }
            results
                .frame(height: CGFloat(max(2, min(search.entries.count, 7))) * 52 + 14)
            Divider()
            HStack(spacing: 16) {
                Label("选择", systemImage: "arrow.up.arrow.down")
                Label("切换", systemImage: "return")
                Spacer()
                Button("取消  esc") { finish(nil) }
                    .buttonStyle(.plain)
                    .focusable(false)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .frame(height: 34)
        }
        .frame(width: sheetWidth)
    }

    @ViewBuilder private var results: some View {
        if search.matches.isEmpty {
            Text("没有匹配的会话").foregroundStyle(.secondary)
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
        let position = entry.location.detail(directory: nil, project: nil, title: entry.title)
        return Button { finish(entry.id) } label: {
            HStack(spacing: 12) {
                Image(systemName: entry.tool == nil ? "terminal" : "sparkle")
                    .frame(width: 18)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: entry.displayTitle).fontWeight(.medium)
                    Text(verbatim: detail.compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                Spacer(minLength: 8)
                if entry.id == search.current {
                    Image(systemName: "checkmark").accessibilityLabel("当前会话")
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
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering in hovered = hovering ? entry.id : nil }
        .help(entry.directory ?? entry.worktreeDirectory.map { "工作树 · \($0)" } ?? entry.displayTitle)
    }
}

/// Handle commands after input method processing, without registering arrow
/// or Return shortcuts that would also fire while choosing Chinese candidates.
private struct SessionSearchField: NSViewRepresentable {
    let filter: (String) -> Void
    let move: (WorkspaceSessionSearch.Direction) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = "搜索会话、项目、任务组或目录"
        field.setAccessibilityLabel("快速切换会话")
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
