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
                            section(group, count: files.count)
                            if !review.collapsed.contains(group) {
                                ForEach(files) { file in
                                    row(file).id(file.id)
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
                Image(systemName: collapsed ? "chevron.right" : "chevron.down").font(.system(size: 10)).frame(width: 12)
                Text(group.title)
                Spacer()
                Text("\(count)").monospacedDigit()
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7).frame(height: 30).contentShape(Rectangle())
        }
        .accessibilityHint(collapsed ? localized("Expand") : localized("Collapse"))
    }

    private func row(_ file: GitChangeFile) -> some View {
        let selected = review.selected?.id == file.id
        let path = file.path as NSString
        let directory = path.deletingLastPathComponent
        return Button {
            if !selected { review.select(file) }
            review.showDetail = true
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "doc").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: path.lastPathComponent).truncationMode(.middle)
                    if let previous = file.oldPath {
                        Text(verbatim: "← " + previous).font(.caption).foregroundStyle(.secondary)
                            .truncationMode(.head)
                    } else if !directory.isEmpty {
                        Text(verbatim: directory).font(.caption).foregroundStyle(.secondary)
                            .truncationMode(.head)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Text(verbatim: file.status).font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(statusColor(file.status))
            }
            .font(.system(size: 13, weight: selected ? .medium : .regular))
            .padding(.horizontal, 8)
            .frame(minHeight: 41)
            .background(Color.accentColor.opacity(selected ? 0.36 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .help([file.oldPath, file.path].compactMap { $0 }.joined(separator: " → "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "A": return .green
        case "D": return .red
        case "U": return .orange
        default: return .primary
        }
    }
}
