import SwiftUI

struct WorkspaceGitDetailToolbar: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview
    let file: GitChangeFile
    let layout: WorkspaceGitPreviewLayout
    let canSplit: Bool
    @Binding var preferSplit: Bool

    var body: some View {
        let narrow = layout.narrowDetail
        HStack(spacing: narrow ? 4 : 8) {
            fileListButton
            Text(verbatim: layout.compact ? (file.path as NSString).lastPathComponent : file.path)
                .font(.headline).lineLimit(1).truncationMode(.middle).help(file.path)
            statistics
            Spacer(minLength: 0)
            if canSplit, review.canFind {
                Picker("Comparison", selection: $preferSplit) {
                    Text("Unified").tag(false)
                    Text("Split").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 128)
            }
            if review.commentAction != nil {
                WorkspaceDiffCommentButton(navigation: review.navigation)
            }
            comparisonOptions
            if file.group == .committed {
                GitReviewedButton(review: review, file: file)
            } else {
                GitIndexButton(files: [file], review: review, placement: .toolbar)
                    .controlSize(narrow ? .small : .regular)
            }
        }
        .padding(.leading, 8).padding(.trailing, narrow ? 8 : 12).frame(height: 44)
        Divider()
    }

    private var fileListButton: some View {
        let hidden = layout.filesWidth == 0
        let title = hidden ? localized("Files") : localized("Hide File List")
        return Button {
            if hidden { review.showFileList() } else { review.hideFiles = true }
        } label: {
            Image(systemName: layout.compact ? "chevron.backward" : "sidebar.left")
                .frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .accessibilityLabel(title).help(title)
    }

    @ViewBuilder private var statistics: some View {
        if case .diff(let diff) = review.detail, diff.hunkCount > 0 || file.modeChange == nil {
            HStack(spacing: 6) {
                Text("+\(diff.additions)").foregroundStyle(.green)
                Text("−\(diff.deletions)").foregroundStyle(.red)
            }
            .font(.callout.weight(.medium)).monospacedDigit().lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(localized("\(diff.additions) lines added, \(diff.deletions) lines deleted"))
        }
    }

    @ViewBuilder private var comparisonOptions: some View {
        if review.canCompare {
            Menu {
                Button("Find…") {
                    review.search = review.search ?? ""
                    review.focus = .search
                }
                .disabled(!review.canFind)
                Divider()
                Toggle("Ignore Whitespace", isOn: $review.ignoringWhitespace)
                Picker("Highlight Changes By", selection: $review.granularity) {
                    ForEach(WorkspaceDiffGranularity.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } label: {
                Image(systemName: "slider.horizontal.3").frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Comparison Options").help("Comparison Options")
        }
    }
}

struct WorkspaceGitHunkControls: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var navigation: WorkspaceDiffNavigation
    let count: Int
    let action: WorkspaceDiffView.HunkAction?
    let filtered: Bool

    var body: some View {
        let selected = navigation.selectedHunk
        HStack(spacing: 2) {
            jump("chevron.up", label: localized("Previous Change"), offset: -1)
            jump("chevron.down", label: localized("Next Change"), offset: 1)
            Text(selected.map { "\($0 + 1) / \(count)" } ?? localized("Changes: \(count)"))
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .accessibilityLabel(selected.map { localized("Change \($0 + 1) of \(count)") } ?? localized("Changes: \(count)"))
            if let action {
                Button(action.title) {
                    if let selected = navigation.selectedHunk { action.perform(selected) }
                }
                .buttonStyle(.bordered).controlSize(.small).fixedSize()
                .disabled(selected == nil)
                .accessibilityHint("Select a changed line or use the arrows to choose a hunk.")
                .help("Select a changed line or use the arrows to choose a hunk.")
            } else if filtered {
                let reason = localized("Stage the entire file because it uses a Git filter.")
                ViewThatFits(in: .horizontal) {
                    Label(reason, systemImage: "info.circle")
                    Label("Stage File Only", systemImage: "info.circle")
                }
                .font(.callout).foregroundStyle(.secondary)
                .accessibilityLabel(reason).help(reason)
            }
        }
        .lineLimit(1)
    }

    private func jump(_ symbol: String, label: String, offset: Int) -> some View {
        Button { navigation.jump(offset) } label: {
            Image(systemName: symbol).frame(width: 28, height: 28).contentShape(Rectangle())
        }
        .help(label).accessibilityLabel(label)
    }
}

struct WorkspaceGitFindBar: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview
    @ObservedObject var navigation: WorkspaceDiffNavigation
    let focused: FocusState<WorkspaceGitPreview.Focus?>.Binding

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
            TextField("Find in Code", text: $review.searchText)
                .textFieldStyle(.plain)
                .focused(focused, equals: .search)
                .onSubmit { find(1) }
            if review.search?.isEmpty == false {
                Text(localized("Matches: \(navigation.matchCount)")).foregroundStyle(.secondary)
            }
            Button { find(-1) } label: { Image(systemName: "chevron.up") }.accessibilityLabel("Previous Match")
            Button { find(1) } label: { Image(systemName: "chevron.down") }.accessibilityLabel("Next Match")
            Button {
                review.search = nil
                review.focus = .code
            } label: { Image(systemName: "xmark") }.accessibilityLabel("Close Find")
        }
        .padding(.horizontal, 12).frame(height: 32)
        Divider()
    }

    private func find(_ direction: Int) {
        navigation.find(review.search ?? "", direction: direction)
    }
}
