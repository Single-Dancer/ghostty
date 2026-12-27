import SwiftUI

struct WorkspaceGitFileList: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(WorkspaceGitPreview.order, id: \.self) { group in
                        if let files = review.groups[group], !files.isEmpty {
                            HStack(spacing: 0) {
                                section(group, count: files.count)
                                if group == .staged || group == .unstaged {
                                    GitIndexButton(files: files, review: review, placement: .group)
                                }
                            }
                            .padding(.trailing, 8)
                            if !review.collapsed.contains(group) {
                                ForEach(files) { file in
                                    HStack(spacing: 0) {
                                        if group == .committed {
                                            GitReviewedButton(review: review, file: file)
                                        }
                                        GitFileRow(file: file, review: review)
                                    }
                                    .id(file.id)
                                }
                            }
                        }
                    }
                    if review.groups.isEmpty && !review.filter.isEmpty {
                        Text("No matching files").foregroundStyle(.secondary).padding()
                    }
                }
                .padding(.horizontal, 9).padding(.bottom, 10)
            }
            .onAppear { if let selected = review.selected { proxy.scrollTo(selected.id) } }
            .onChange(of: review.selected?.id) { if let id = $0 { proxy.scrollTo(id) } }
        }
    }

    private func section(_ group: GitChangeGroup, count: Int) -> some View {
        let collapsed = review.collapsed.contains(group)
        return Button {
            if collapsed { review.collapsed.remove(group) } else { review.collapsed.insert(group) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: collapsed ? "chevron.forward" : "chevron.down")
                    .font(.caption.weight(.semibold)).frame(width: 12)
                Text(group.title)
                Text("\(count)").monospacedDigit().fontWeight(.regular)
                Spacer(minLength: 0)
            }
            .font(.callout.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7).frame(height: 30).contentShape(Rectangle())
        }
        .accessibilityHint(collapsed ? localized("Expand") : localized("Collapse"))
    }
}

private struct GitFileRow: View {
    let file: GitChangeFile
    @ObservedObject var review: WorkspaceGitPreview
    @State private var hovering = false

    private var selected: Bool { review.selected?.id == file.id }
    private var highlighted: Bool { selected && review.focus == .files }
    private var foreground: Color { highlighted ? Color(nsColor: .alternateSelectedControlTextColor) : .primary }
    private var secondary: Color { highlighted ? foreground.opacity(0.85) : .secondary }

    var body: some View {
        let path = file.path as NSString
        let directory = path.deletingLastPathComponent
        let showAction = hovering && file.canChangeIndex
        return Button {
            if !selected { review.select(file) }
            review.showDetail = true
        } label: {
            HStack(spacing: 7) {
                if file.group != .committed {
                    Image(systemName: selected ? "doc.text.fill" : "doc.text")
                        .foregroundStyle(secondary)
                        .frame(width: 16).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: path.lastPathComponent)
                        .fontWeight(selected ? .medium : .regular).truncationMode(.middle)
                    if let previous = file.oldPath {
                        Text(verbatim: "← " + previous).font(.caption).foregroundStyle(secondary)
                            .truncationMode(.head)
                    } else if !directory.isEmpty {
                        Text(verbatim: directory).font(.caption).foregroundStyle(secondary)
                            .truncationMode(.head)
                    }
                }
                Spacer(minLength: 0)
                Text(verbatim: file.status).font(.system(.callout, design: .monospaced).weight(.medium))
                    .foregroundStyle(highlighted ? foreground : statusColor)
                    .frame(width: 28).opacity(showAction ? 0 : 1).accessibilityHidden(true)
            }
            .lineLimit(1)
            .padding(.leading, 8)
            .frame(minHeight: 36)
            .contentShape(Rectangle())
        }
        .help([file.oldPath, file.path].compactMap { $0 }.joined(separator: " → "))
        .accessibilityValue(statusDescription)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .overlay(alignment: .trailing) {
            if showAction {
                GitIndexButton(files: [file], review: review, placement: .row)
            }
        }
        .padding(.vertical, 2).padding(.trailing, 2)
        .foregroundStyle(foreground)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color(nsColor: highlighted ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor))
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var statusDescription: Text {
        switch file.status {
        case "A": return Text("Added")
        case "D": return Text("Deleted")
        case "M": return Text("Modified")
        case "R": return Text("Renamed")
        case "C": return Text("Copied")
        case "T": return Text("File type changed")
        case "U": return Text("Conflict")
        case "?": return Text("Untracked")
        default: return Text(verbatim: file.status)
        }
    }

    private var statusColor: Color {
        switch file.status {
        case "A": return .green
        case "D": return .red
        case "U": return .orange
        default: return .primary
        }
    }
}
