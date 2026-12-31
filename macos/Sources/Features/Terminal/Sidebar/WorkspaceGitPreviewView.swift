import SwiftUI

struct WorkspaceGitPreviewTitle: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview
    let width: CGFloat

    var body: some View {
        if let snapshot = review.snapshot {
            HStack(spacing: 18) {
                if width >= 220 { Label(snapshot.root.lastPathComponent, systemImage: "folder") }
                Label(snapshot.branch, systemImage: "arrow.triangle.branch").layoutPriority(1)
                if width >= 310 {
                    Label(review.isLinked ? localized("Linked Worktree") : localized("Main Worktree"), systemImage: "square.stack.3d.up")
                }
            }
            .font(.system(size: 13))
            .lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: width, alignment: .trailing)
            .padding(.trailing, 12)
            .help(snapshot.root.path)
        }
    }
}

struct WorkspaceGitPreviewView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview
    @ObservedObject var sidebar: TerminalSidebarModel
    @Environment(\.colorScheme) private var scheme
    @FocusState private var focused: WorkspaceGitPreview.Focus?
    @AppStorage("WorkspaceGitSplit", store: .ghostty) private var preferSplit = true

    private var background: Color {
        scheme == .dark ? Color(red: 0.118, green: 0.118, blue: 0.18) : Color(nsColor: .textBackgroundColor)
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = WorkspaceGitPreviewLayout(
                width: geometry.size.width, detail: review.showDetail, hideFiles: review.hideFiles
            )
            VStack(spacing: 0) {
                header(geometry.size, compact: layout.compact)
                    .background(background)
                Divider()
                    .background(background)
                if review.showingHistory {
                    history(width: geometry.size.width)
                        .background(background)
                } else {
                    changes(layout)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .buttonStyle(.feedback)
            .onChange(of: layout.compact) { compact in
                if !compact { review.hideFiles = false }
                if compact && !review.showDetail { review.showFileList() }
            }
        }
        .sheet(item: $review.notesSheet, onDismiss: {
            guard review.returnToAgent, sidebar.gitPreview === review else { return }
            sidebar.current.window?.terminalController?.closeGitPreview()
        }, content: { sheet in
            WorkspaceReviewNotesView(review: review, sidebar: sidebar, sheet: sheet)
        })
        .alert("Git operation failed", isPresented: Binding(
            get: { review.operationError != nil },
            set: { if !$0 { review.operationError = nil } }
        )) {
            Button("Close", role: .cancel) {}
        } message: {
            Text(verbatim: review.operationError?.localizedDescription ?? "")
        }
        .interfaceLanguage()
        .onAppear {
            // AppKit picks the first text field while installing the window.
            // Set the initial focus once, without overriding later clicks in the draft.
            guard review.focus == .files else { return }
            DispatchQueue.main.async {
                guard sidebar.gitPreview === review,
                      sidebar.current.window?.terminalController?.terminalViewContainer?.focusedGitPreviewHost != nil else { return }
                focused = .files
            }
        }
        .onChange(of: review.focus) { focus in
            if focus == .code {
                // Give AppKit one turn to release the dismissed field editor.
                DispatchQueue.main.async {
                    if sidebar.gitPreviewWantsCodeFocus { review.navigation.focus() }
                }
            } else {
                focused = focus
            }
        }
        .onChange(of: focused) { value in
            if let value {
                review.focus = value
            } else if review.focus == .commit {
                review.focus = .files
            }
        }
        .onChange(of: review.search != nil) { active in
            if active { focused = .search }
        }
        .onChange(of: review.showingHistory) { active in
            focused = active ? nil : .files
        }
    }

    private var backHint: String {
        if review.comparison == nil { return localized("Esc  Back to Terminal") }
        return review.section == .history ? localized("Esc  Commit History") : localized("Esc  Git Changes")
    }

    private func back(toFiles: Bool) -> some View {
        let comparing = review.comparison != nil
        let destination = comparing ? review.section.title : localized("Back to Terminal")
        let title = toFiles ? localized("Files") : destination
        return Button {
            if toFiles {
                review.showFileList()
            } else if comparing {
                review.showWorktree()
            } else {
                sidebar.current.window?.terminalController?.closeGitPreview()
            }
        } label: {
            Image(systemName: "chevron.backward").frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .help(toFiles || review.showingHistory ? title : backHint)
    }

    private var closePreview: some View {
        Button { sidebar.current.window?.terminalController?.closeGitPreview() } label: {
            Image(systemName: "xmark").frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .accessibilityLabel("Back to Terminal").help("Back to Terminal")
    }

    private var refresh: some View {
        Button { review.refresh() } label: {
            Image(systemName: "arrow.clockwise").frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .accessibilityLabel("Refresh").help("⌘R  Refresh")
        .disabled(review.loading || review.busy)
    }

    private func header(_ size: CGSize, compact: Bool) -> some View {
        HStack(spacing: 4) {
            back(toFiles: compact && review.showDetail && !review.showingHistory)
            Spacer(minLength: 0)
            refresh
            if review.comparison == nil {
                GitRepositoryMenu(review: review, availableSize: size)
            } else {
                closePreview
            }
        }
        .padding(.horizontal, 8).frame(height: 44)
        .overlay {
            // Center navigation on the window, independently of either pane's controls.
            Group {
                if review.comparison == nil {
                    let hint = localized("⌘[  Changes    ⌘]  History")
                    Picker("Git", selection: Binding(get: { review.section }, set: review.selectSection)) {
                        Text("Changes").tag(WorkspaceGitPreview.Section.changes)
                        Text("History").tag(WorkspaceGitPreview.Section.history)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    .accessibilityHint(hint).help(hint)
                    .disabled(review.operations == nil)
                } else {
                    Text("Review Changes").font(.headline).lineLimit(1)
                }
            }
            .padding(.horizontal, 72)
        }
    }

    private func history(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            GitHistoryControls(review: review, history: review.history)
                .padding(.horizontal, 14).frame(height: 44)
            Divider()
            GitOperationNotice(review: review)
            refreshNotice
            if review.loading || review.failure != nil {
                status
            } else {
                GitHistoryView(review: review, history: review.history, width: width)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func changes(_ layout: WorkspaceGitPreviewLayout) -> some View {
        HStack(spacing: 0) {
            if layout.filesWidth > 0 {
                files(layout)
                    .padding(.top, 10)
                    .frame(width: layout.filesWidth)
                    .background {
                        if sidebar.usesGlass && !layout.compact {
                            Color.clear
                        } else if sidebar.theme == .liquidGlass {
                            Rectangle().fill(.regularMaterial)
                                .overlay(Color.indigo.opacity(scheme == .dark ? 0.30 : 0.11))
                        } else {
                            Color.primary.opacity(0.05).background(background)
                        }
                    }
            }
            if layout.contentWidth > 0 {
                content(layout)
                    .frame(width: layout.contentWidth)
                    .background(background)
                    .overlay(alignment: .leading) { Divider() }
            }
        }
    }

    private func files(_ layout: WorkspaceGitPreviewLayout) -> some View {
        let compact = layout.compact
        return VStack(spacing: 0) {
            if compact {
                WorkspaceGitPreviewTitle(review: review, width: layout.filesWidth - 24)
                    .padding(.bottom, 10)
            }
            if let target = review.reviewTarget {
                WorkspaceReviewNotesButton(review: review, notes: target.notes, target: target)
            }
            if review.comparison != nil {
                GitReviewHeader(review: review)
            } else if review.showsCommitPanel {
                GitCommitPanel(review: review, focused: $focused)
                Divider().padding(.bottom, 10)
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter files", text: $review.filter, prompt: Text("Filter files").foregroundColor(.secondary))
                    .textFieldStyle(.plain).focused($focused, equals: .files)
                if !review.filter.isEmpty {
                    Button { review.filter = "" } label: { Image(systemName: "xmark.circle.fill").frame(width: 20, height: 24) }
                        .accessibilityLabel("Clear Filter")
                }
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 10).padding(.bottom, 5)
            if compact {
                GitOperationNotice(review: review)
                refreshNotice
            }
            if compact && (review.loading || review.failure != nil || review.snapshot?.files.isEmpty == true) {
                status
            } else {
                WorkspaceGitFileList(review: review)
            }
            if compact {
                Divider()
                HStack {
                    if review.focus == .commit {
                        Text("⌘↩  Commit")
                        Spacer()
                        Text("Esc  Files")
                    } else {
                        Text("↩  View Changes")
                        Spacer()
                        Text(backHint)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 14).frame(height: 29)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var refreshNotice: some View {
        if review.stale || review.watchFailed {
            Button { review.refresh() } label: {
                Label(review.watchFailed ? localized("Cannot watch the worktree. Refresh manually.") : localized("Worktree changed. Click to refresh."), systemImage: "arrow.clockwise")
                    .font(.callout).frame(maxWidth: .infinity, minHeight: 28)
                    .background(Color.accentColor.opacity(0.12))
            }
        }
    }

    @ViewBuilder private var status: some View {
        if review.loading {
            ProgressView("Reading Git changes…").controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let failure = review.failure {
            GitPreviewMessage(icon: "exclamationmark.triangle", title: localized("Cannot view changes"), detail: failure) {
                Button("Retry") { review.refresh() }
            }
        } else if review.comparison != nil {
            GitPreviewMessage(icon: "equal", title: localized("No changes between revisions"))
        } else {
            GitPreviewMessage(icon: "checkmark.circle", title: localized("No uncommitted changes in the main repository"),
                              detail: localized("Only submodule commit IDs are compared. Changes inside submodules are excluded."))
        }
    }

    private func content(_ layout: WorkspaceGitPreviewLayout) -> some View {
        VStack(spacing: 0) {
            if !layout.compact && layout.filesWidth == 0 && (review.selected == nil || review.loading || review.failure != nil) {
                HStack {
                    Button { review.showFileList() } label: {
                        Label("Files", systemImage: "sidebar.left").frame(minHeight: 28)
                    }
                    Spacer()
                }
                .padding(.horizontal, 12).frame(height: 44)
                Divider()
            }
            GitOperationNotice(review: review)
            refreshNotice
            if review.loading || review.failure != nil || review.snapshot?.files.isEmpty == true {
                status
            } else if let file = review.selected {
                let canSplit = layout.contentWidth >= 820 && !["A", "D", "?"].contains(file.status)
                WorkspaceGitDetailToolbar(review: review, file: file, layout: layout,
                                          canSplit: canSplit, preferSplit: $preferSplit)
                if review.search != nil, review.canFind {
                    WorkspaceGitFindBar(review: review, navigation: review.navigation, focused: $focused)
                }
                WorkspaceGitDetail(review: review, file: file, split: canSplit && preferSplit) { [weak sidebar] in
                    sidebar?.gitPreviewWantsCodeFocus == true
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GitPreviewMessage(icon: "doc.text.magnifyingglass", title: localized("Select a file to view changes"))
            }
            Divider()
            HStack(spacing: layout.narrowDetail ? 2 : 6) {
                if review.canFind, case .diff(let diff) = review.detail {
                    WorkspaceGitHunkControls(navigation: review.navigation, count: diff.hunkCount,
                                             action: review.hunkAction,
                                             filtered: review.selected?.supportsHunks == true && !review.canApplyHunks)
                }
                Spacer(minLength: 0)
                if layout.compact && review.comparison == nil {
                    closePreview
                } else {
                    ViewThatFits(in: .horizontal) {
                        shortcuts(width: layout.contentWidth).fixedSize()
                        EmptyView()
                    }
                }
            }
            .padding(.horizontal, layout.narrowDetail ? 6 : 10).frame(height: 36)
        }
    }

    private func shortcuts(width: CGFloat) -> some View {
        HStack(spacing: 16) {
            if review.focus == .commit {
                Text("⌘↩  Commit")
                Text("Esc  Files")
            } else {
                if width >= 610 {
                    Text(review.focus == .files ? localized("↑ ↓  Switch File") : localized("Tab  Switch Focus"))
                    Text("⌘R  Refresh")
                }
                Text(backHint)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }
}

struct WorkspaceGitPreviewLayout {
    static let splitFilesWidth: CGFloat = 236
    let compact: Bool
    let filesWidth: CGFloat
    let contentWidth: CGFloat
    var narrowDetail: Bool { contentWidth < 390 }

    init(width: CGFloat, detail: Bool, hideFiles: Bool) {
        compact = width < 680
        filesWidth = compact ? (detail ? 0 : width) : (hideFiles ? 0 : Self.splitFilesWidth)
        contentWidth = width - filesWidth
    }
}
