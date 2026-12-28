import SwiftUI

enum WorkspaceFilePreviewMode: Hashable {
    case preview, source

    init(isMarkdown: Bool, initialLine: Int?) {
        self = isMarkdown && initialLine == nil ? .preview : .source
    }
}

struct WorkspaceFilesPreview: View {
    let root: WorkspaceFilesRoot
    let file: WorkspaceFilesEntry
    let initialLine: Int?
    @State private var source: String?
    @State private var markdown: AttributedString?
    @State private var mode: WorkspaceFilePreviewMode
    @State private var failure: Error?
    @State private var attempt = 0

    init(root: WorkspaceFilesRoot, file: WorkspaceFilesEntry, initialLine: Int? = nil) {
        self.root = root
        self.file = file
        self.initialLine = initialLine
        _mode = State(initialValue: .init(isMarkdown: file.isMarkdown, initialLine: initialLine))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let source {
                if file.isMarkdown {
                    Picker("View", selection: $mode) {
                        Text("Preview").tag(WorkspaceFilePreviewMode.preview)
                        Text("Source").tag(WorkspaceFilePreviewMode.source)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize().padding(8)
                    Divider()
                }
                if source.isEmpty {
                    Text("Empty file").foregroundStyle(.secondary).padding()
                } else if mode == .source {
                    WorkspaceFilesSource(text: source, initialLine: initialLine)
                } else if let markdown {
                    ScrollView {
                        Text(markdown).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                    }
                } else if failure == nil {
                    ProgressView().padding()
                }
                if mode == .preview { Spacer(minLength: 0) }
            } else if failure == nil {
                ProgressView().controlSize(.small)
            }
            if let failure, source == nil || mode == .preview {
                Text(verbatim: failure.localizedDescription).multilineTextAlignment(.center).padding()
                Button("Retry") { attempt += 1 }
            }
        }
        .task(id: attempt) {
            failure = nil
            do {
                let text = try await root.preview(file.path)
                try Task.checkCancellation()
                source = text
                if file.isMarkdown {
                    let rendered = try await Self.render(text)
                    try Task.checkCancellation()
                    markdown = rendered
                }
            } catch {
                if !Task.isCancelled { failure = error }
            }
        }
    }

    // SwiftUI Text honors inline attributes but doesn't lay out Markdown blocks.
    // Render only text. Links and images in untrusted checkouts must stay inert.
    nonisolated static func render(_ source: String) async throws -> AttributedString {
        let parsed = try AttributedString(markdown: source)
        var result = AttributedString()
        for (intent, range) in parsed.runs[\.presentationIntent] {
            try Task.checkCancellation()
            var block = AttributedString(parsed[range])
            block.link = nil
            block.imageURL = nil
            block.presentationIntent = nil
            var prefix = ""
            var separator = "\n\n"
            let components = intent?.components ?? []
            for component in components {
                switch component.kind {
                case .header(let level): block.font = level == 1 ? Font.title.bold() : Font.headline
                case .codeBlock: block.font = Font.system(.body, design: .monospaced)
                case .listItem(let index):
                    separator = "\n"
                    prefix = components.contains { $0.kind == .orderedList } ? "\(index). " : "• "
                case .blockQuote: prefix = "│ " + prefix
                default: break
                }
            }
            if !result.characters.isEmpty { result.append(AttributedString(separator)) }
            if !prefix.isEmpty { result.append(AttributedString(prefix)) }
            result.append(block)
        }
        return result
    }
}

private struct WorkspaceFilesSource: NSViewRepresentable {
    let text: String
    var initialLine: Int?

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isRichText = false
            view.isAutomaticLinkDetectionEnabled = false
            view.isAutomaticDataDetectionEnabled = false
            view.usesFindBar = true
            view.textContainerInset = NSSize(width: 10, height: 10)
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.string = text
            if let initialLine, initialLine >= 1, let range = Self.lineRange(in: text, line: initialLine) {
                view.textStorage?.addAttribute(
                    .backgroundColor,
                    value: NSColor.selectedTextBackgroundColor.withAlphaComponent(0.28),
                    range: range
                )
                DispatchQueue.main.async {
                    view.scrollRangeToVisible(range)
                    view.setSelectedRange(NSRange(location: range.location, length: 0))
                }
            }
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    static func lineRange(in text: String, line targetLine: Int) -> NSRange? {
        guard targetLine >= 1 else { return nil }
        let nsText = text as NSString
        var currentLine = 1
        var location = 0
        while location < nsText.length {
            let lineRange = nsText.lineRange(for: NSRange(location: location, length: 0))
            if currentLine == targetLine {
                return lineRange
            }
            currentLine += 1
            location = NSMaxRange(lineRange)
        }
        return nil
    }
}

/// Lightweight read-only file preview sheet opened via Cmd+click smart links.
struct WorkspaceQuickFilePreviewView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let model: TerminalSidebarModel
    let fileURL: URL
    let initialLine: Int?
    @Environment(\.dismiss) private var dismiss
    @State private var root: WorkspaceFilesRoot?
    @State private var failure: Error?

    private var fileEntry: WorkspaceFilesEntry {
        WorkspaceFilesEntry(path: fileURL.lastPathComponent, folder: false)
    }

    private var titleText: String {
        if let initialLine {
            return "\(fileURL.lastPathComponent):\(initialLine)"
        }
        return fileURL.lastPathComponent
    }

    var body: some View {
        let parent = model.current.window?.contentView?.bounds.size ?? CGSize(width: 900, height: 640)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(verbatim: titleText)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: fileURL.deletingLastPathComponent().path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help(fileURL.path)
                Spacer(minLength: 0)
                Button("Open Externally") {
                    _ = NSWorkspace.shared.open(fileURL)
                    dismiss()
                }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
                Button("Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            Divider()
            if let root {
                WorkspaceFilesPreview(root: root, file: fileEntry, initialLine: initialLine)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let failure {
                VStack(spacing: 12) {
                    Text(verbatim: failure.localizedDescription)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Open Externally") {
                        _ = NSWorkspace.shared.open(fileURL)
                        dismiss()
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(
            width: min(920, max(360, parent.width - 48)),
            height: min(680, max(300, parent.height - 64))
        )
        .onAppear {
            do {
                root = try WorkspaceFilesRoot(fileURL.deletingLastPathComponent())
            } catch {
                failure = error
            }
        }
        .interfaceLanguage()
    }
}
