import SwiftUI

struct WorkspaceGitPreviewTitle: View {
    @ObservedObject var review: WorkspaceGitPreview
    let width: CGFloat

    var body: some View {
        if let snapshot = review.snapshot {
            HStack(spacing: 18) {
                if width >= 220 { Label(snapshot.root.lastPathComponent, systemImage: "folder") }
                Label(snapshot.branch, systemImage: "arrow.triangle.branch").layoutPriority(1)
                if width >= 310 {
                    Label(review.isLinked ? "独立工作树" : "主工作树", systemImage: "square.stack.3d.up")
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
            HStack(spacing: 0) {
                if layout.filesWidth > 0 {
                    files(compact: layout.compact)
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
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .buttonStyle(.plain)
            .onChange(of: layout.compact) { compact in
                if !compact { review.hideFiles = false }
                if compact && !review.showDetail { review.showFileList() }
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
        .onChange(of: focused) { value in if let value { review.focus = value } }
        .onChange(of: review.search != nil) { active in
            if active { focused = .search }
        }
    }

    private var back: some View {
        Button {
            sidebar.current.window?.terminalController?.closeGitPreview()
        } label: {
            Label("返回终端", systemImage: "chevron.backward").fontWeight(.medium)
        }
        .help("返回终端 (Esc)")
    }

    private var refresh: some View {
        Button { review.refresh() } label: {
            Image(systemName: "arrow.clockwise").frame(width: 24, height: 26).contentShape(Rectangle())
        }
        .accessibilityLabel("刷新变更").help("刷新变更 (⌘R)")
        .disabled(review.loading)
    }

    private func files(compact: Bool) -> some View {
        VStack(spacing: 0) {
            HStack {
                back
                Spacer()
                if compact { Text("Git 变更").bold(); Spacer() }
                refresh
            }
            .padding(.horizontal, 14).frame(height: 39)
            if compact { WorkspaceGitPreviewTitle(review: review, width: 310).padding(.bottom, 10) }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("筛选文件", text: $review.filter)
                    .textFieldStyle(.plain).focused($focused, equals: .files)
                if !review.filter.isEmpty {
                    Button { review.filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("清除筛选")
                }
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 10).padding(.bottom, 8)
            if compact { refreshNotice }
            if compact && (review.loading || review.failure != nil || review.snapshot?.files.isEmpty == true) {
                status
            } else {
                WorkspaceGitFileList(review: review)
            }
            if compact {
                Divider()
                HStack {
                    Text("↩  查看变更")
                    Spacer()
                    Text("Esc  返回终端")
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
                Label(review.watchFailed ? "无法监听工作树，请手动刷新" : "工作树有更新，点击刷新", systemImage: "arrow.clockwise")
                    .font(.callout).frame(maxWidth: .infinity, minHeight: 28)
                    .background(Color.accentColor.opacity(0.12))
            }
        }
    }

    @ViewBuilder private var status: some View {
        if review.loading {
            ProgressView("正在读取 Git 变更…").controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let failure = review.failure {
            GitPreviewMessage(icon: "exclamationmark.triangle", title: "无法查看变更", detail: failure) {
                Button("重试") { review.refresh() }
            }
        } else {
            GitPreviewMessage(icon: "checkmark.circle", title: "主仓库没有未提交的变更",
                              detail: "子模块只比较提交号，不包含内部文件改动。")
        }
    }

    private func content(_ layout: WorkspaceGitPreviewLayout) -> some View {
        VStack(spacing: 0) {
            if layout.filesWidth == 0 {
                HStack(spacing: 10) {
                    Button {
                        review.showFileList()
                    } label: {
                        Label("文件列表", systemImage: "chevron.backward")
                    }
                    Spacer()
                    refresh
                    Button { sidebar.current.window?.terminalController?.closeGitPreview() } label: {
                        Image(systemName: "xmark").frame(width: 23, height: 24)
                    }.accessibilityLabel("返回终端")
                }
                .padding(.horizontal, 12).frame(height: 34)
                Divider()
            }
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
                GitPreviewMessage(icon: "doc.text.magnifyingglass", title: "选择文件查看变更")
            }
            Divider()
            HStack(spacing: 16) {
                if layout.contentWidth >= 440 {
                    Text(review.focus == .files ? "↑ ↓  切换文件" : "Tab  切换焦点")
                }
                Text("⌘R  刷新")
                Spacer()
                Text("Esc  返回终端")
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 14).frame(height: 29)
        }
    }
}

struct WorkspaceGitPreviewLayout {
    let compact: Bool
    let filesWidth: CGFloat
    let contentWidth: CGFloat

    init(width: CGFloat, detail: Bool, hideFiles: Bool) {
        compact = width < 680
        filesWidth = compact ? (detail ? 0 : width) : (hideFiles ? 0 : 236)
        contentWidth = width - filesWidth
    }
}
