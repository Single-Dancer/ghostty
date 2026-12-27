import SwiftUI

struct WorkspaceGitDetailToolbar: View {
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
                        .accessibilityLabel("收起文件列表").help("收起文件列表")
                }
                Text(verbatim: layout.compact ? (file.path as NSString).lastPathComponent : file.path)
                    .lineLimit(1).truncationMode(.head).help(file.path)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if layout.contentWidth >= 530 { controls }
            }
            .padding(.horizontal, 12).frame(height: 39)
            if layout.contentWidth < 530 {
                HStack(spacing: 10) {
                    Text(file.group.rawValue).foregroundStyle(.secondary)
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
                Picker("对比方式", selection: $preferSplit) {
                    Text("单栏").tag(false)
                    Text("双栏").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 118)
            }
            HStack(spacing: 8) {
                Text("+\(diff.additions)").foregroundStyle(.green)
                Text("−\(diff.deletions)").foregroundStyle(.red)
            }
            .monospacedDigit().fontWeight(.medium)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("新增 \(diff.additions) 行，删除 \(diff.deletions) 行")
            HStack(spacing: 2) {
                jump("chevron.up", label: "上一处差异", offset: -1)
                jump("chevron.down", label: "下一处差异", offset: 1)
            }
            .disabled(diff.hunkCount == 0)
        }
        if review.canCompare {
            Menu {
                Button("查找…") {
                    review.search = review.search ?? ""
                    review.focus = .search
                }
                .disabled(!review.canFind)
                Divider()
                Toggle("忽略空白字符", isOn: $review.ignoringWhitespace)
                Picker("高亮粒度", selection: $review.granularity) {
                    ForEach(WorkspaceDiffGranularity.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("对比选项").help("对比选项")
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
    @ObservedObject var review: WorkspaceGitPreview
    @ObservedObject var navigation: WorkspaceDiffNavigation
    let focused: FocusState<WorkspaceGitPreview.Focus?>.Binding

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
            TextField("查找代码", text: $review.searchText)
                .textFieldStyle(.plain)
                .focused(focused, equals: .search)
                .onSubmit { find(1) }
            if review.search?.isEmpty == false {
                Text("\(navigation.matchCount) 处").foregroundStyle(.secondary)
            }
            Button { find(-1) } label: { Image(systemName: "chevron.up") }.accessibilityLabel("上一个匹配")
            Button { find(1) } label: { Image(systemName: "chevron.down") }.accessibilityLabel("下一个匹配")
            Button {
                review.search = nil
                review.focus = .code
            } label: { Image(systemName: "xmark") }.accessibilityLabel("关闭查找")
        }
        .padding(.horizontal, 12).frame(height: 32)
        Divider()
    }

    private func find(_ direction: Int) {
        navigation.find(review.search ?? "", direction: direction)
    }
}
