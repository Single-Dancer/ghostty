import SwiftUI

extension GitChangeFile {
    var modeChange: (title: String, detail: String)? {
        guard let oldMode, let newMode, oldMode != newMode else { return nil }
        let title: String
        switch (oldMode, newMode) {
        case ("100644", "100755"): title = "已添加执行权限"
        case ("100755", "100644"): title = "已移除执行权限"
        default: title = "文件模式已变更"
        }
        return (title, "\(oldMode) → \(newMode)")
    }
}

struct WorkspaceGitDetail: View {
    @ObservedObject var review: WorkspaceGitPreview
    let file: GitChangeFile
    let split: Bool
    let wantsFocus: () -> Bool

    private var labels: (old: String, new: String) {
        switch file.group {
        case .unstaged: return ("暂存区", "工作目录")
        case .staged: return ("HEAD", "暂存区")
        case .untracked: return ("空", "工作目录")
        case .conflict: return ("我方版本", "工作目录（冲突）")
        }
    }

    var body: some View {
        if let mode = file.modeChange, case .diff(let diff) = review.detail,
           diff.hunkCount == 0, !review.ignoringWhitespace {
            GitPreviewMessage(icon: "terminal", title: mode.title, detail: mode.detail)
        } else {
            VStack(spacing: 0) {
                if let mode = file.modeChange {
                    notice("\(mode.title)  \(mode.detail)", icon: "terminal")
                }
                content
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch review.detail {
        case .loading:
            ProgressView().controlSize(.small)
        case .indexChanged:
            GitPreviewMessage(icon: "arrow.clockwise", title: "文件状态已变更", detail: "刷新后可查看最新的差异。") {
                Button("刷新变更") { review.refresh() }
            }
        case .failed(let message):
            GitPreviewMessage(icon: "exclamationmark.triangle", title: "无法预览文件", detail: message) {
                Button("重试") { review.select(file) }
            }
        case .diff(let diff):
            VStack(spacing: 0) {
                if let change = review.byteOrderMarkChange {
                    notice(change, icon: "doc.text")
                }
                if diff.usedLineFallback {
                    notice("行内差异过于复杂，已按行显示", icon: "info.circle")
                }
                if split {
                    HStack(spacing: WorkspaceDiffView.columnGap) {
                        column(labels.old)
                        column(labels.new)
                    }
                }
                if diff.hunkCount == 0 {
                    GitPreviewMessage(icon: "equal", title: review.ignoringWhitespace ? "忽略空白后没有差异" : "没有文本差异")
                } else {
                    WorkspaceDiffView(
                        diff: diff, split: split, filename: file.path, navigation: review.navigation,
                        wantsFocus: wantsFocus
                    )
                    .id(review.revision)
                }
            }
        case .binary(let old, let new):
            GitPreviewMessage(icon: "doc", title: "二进制文件", detail: sizes(old, new))
        case .large(let old, let new):
            GitPreviewMessage(icon: "doc", title: "文件较大", detail: sizes(old, new)) {
                Button("继续加载") { review.select(file, expanded: true) }
            }
        case .image(let old, let new):
            HStack(spacing: 1) {
                if let old { image(old, label: labels.old) }
                if let new { image(new, label: labels.new) }
            }
        }
    }

    private func notice(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.callout)
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .background(Color.accentColor.opacity(0.12))
    }

    private func sizes(_ old: Int, _ new: Int) -> String {
        func size(_ count: Int) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
        }
        return "\(labels.old)  \(size(old))   →   \(labels.new)  \(size(new))"
    }

    private func column(_ title: String) -> some View {
        Label(title, systemImage: "doc").font(.callout).padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .background(Color.primary.opacity(0.06))
    }

    private func image(_ bytes: Data, label: String) -> some View {
        VStack {
            column(label)
            GitPreviewImage(bytes: bytes)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct GitPreviewImage: View {
    let bytes: Data
    @State private var thumbnail: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1).resizable().scaledToFit()
                    .padding(12)
            } else if failed {
                Text("无法解码图片")
            } else {
                ProgressView()
            }
        }
        .task {
            let image = await Self.decode(bytes)
            guard !Task.isCancelled else { return }
            thumbnail = image
            failed = image == nil
        }
    }

    // Encoded size is a poor bound on the memory required for a full bitmap.
    private nonisolated static func decode(_ bytes: Data) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ] as CFDictionary)
    }
}

struct GitPreviewMessage<Actions: View>: View {
    let icon: String
    let title: String
    var detail: String?
    @ViewBuilder var actions: () -> Actions

    init(icon: String, title: String, detail: String? = nil, @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }) {
        self.icon = icon
        self.title = title
        self.detail = detail
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 26)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            if let detail {
                Text(verbatim: detail).foregroundStyle(.secondary).lineLimit(5).multilineTextAlignment(.center)
            }
            actions().buttonStyle(.bordered)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
