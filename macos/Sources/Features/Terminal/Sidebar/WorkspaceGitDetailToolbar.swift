import SwiftUI

struct WorkspaceGitDetailToolbar: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview
    let file: GitChangeFile
    let layout: WorkspaceGitPreviewLayout
    let canSplit: Bool
    @Binding var preferSplit: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if layout.filesWidth > 0 {
                    Button { review.hideFiles = true } label: { Image(systemName: "sidebar.left") }
                        .accessibilityLabel("Hide File List").help("Hide File List")
                }
                Text(verbatim: layout.compact ? (file.path as NSString).lastPathComponent : file.path)
                    .lineLimit(1).truncationMode(.head).help(file.path)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if layout.contentWidth >= 530 { controls }
            }
            .padding(.horizontal, 12).frame(height: 39)
            if layout.contentWidth < 530 {
                HStack(spacing: 10) {
                    Text(file.group.title).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    controls
                }
                .padding(.horizontal, 12).frame(height: 30)
            }
            Divider()
        }
    }

    @ViewBuilder private var controls: some View {
        if case .diff(let diff) = review.detail, diff.hunkCount > 0 || file.modeChange == nil {
            if canSplit {
                Picker("Comparison", selection: $preferSplit) {
                    Text("Unified").tag(false)
                    Text("Split").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 118)
            }
            HStack(spacing: 8) {
                Text("+\(diff.additions)").foregroundStyle(.green)
                Text("−\(diff.deletions)").foregroundStyle(.red)
            }
            .monospacedDigit().fontWeight(.medium)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(localized("\(diff.additions) lines added, \(diff.deletions) lines deleted"))
            HStack(spacing: 2) {
                jump("chevron.up", label: localized("Previous Change"), offset: -1)
                jump("chevron.down", label: localized("Next Change"), offset: 1)
            }
            .disabled(diff.hunkCount == 0)
        }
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
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Comparison Options").help("Comparison Options")
        }
    }

    private func jump(_ symbol: String, label: String, offset: Int) -> some View {
        Button { review.navigation.jump(offset) } label: {
            Image(systemName: symbol).frame(width: 25, height: 23)
                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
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
