import SwiftUI

struct WorkspaceFilesPreview: View {
    let root: WorkspaceFilesRoot
    let file: WorkspaceFilesEntry
    @State private var source: String?
    @State private var markdown: AttributedString?
    @State private var showSource = false
    @State private var failure: Error?
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 0) {
            if let source {
                if file.isMarkdown {
                    Picker("View", selection: $showSource) {
                        Text("Preview").tag(false)
                        Text("Source").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize().padding(8)
                    Divider()
                }
                if source.isEmpty {
                    Text("Empty file").foregroundStyle(.secondary).padding()
                } else if showSource || !file.isMarkdown {
                    WorkspaceFilesSource(text: source)
                } else if let markdown {
                    ScrollView {
                        Text(markdown).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                    }
                } else if failure == nil {
                    ProgressView().padding()
                }
                if file.isMarkdown && !showSource { Spacer(minLength: 0) }
            } else if failure == nil {
                ProgressView().controlSize(.small)
            }
            if let failure, source == nil || !showSource {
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
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}
}
