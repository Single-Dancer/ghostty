import SwiftUI

struct GitHistoryControls: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview
    @ObservedObject var history: WorkspaceGitHistory

    var body: some View {
        HStack(spacing: 10) {
            Text("Git Graph").font(.headline)
            Picker("Branches", selection: Binding(
                get: { history.allBranches },
                set: { if let operations = review.operations { history.load(operations, allBranches: $0) } }
            )) {
                Text("All Branches").tag(true)
                Text("Current Branch").tag(false)
            }
            .pickerStyle(.menu).buttonStyle(.automatic).controlSize(.small).labelsHidden().fixedSize()
            Spacer(minLength: 0)
            Button { history.comparing.toggle() } label: {
                ViewThatFits(in: .horizontal) {
                    Label("Compare", systemImage: "arrow.left.arrow.right").fixedSize()
                    Image(systemName: "arrow.left.arrow.right").frame(width: 28)
                }
                .frame(minHeight: 28).contentShape(Rectangle())
            }
            .foregroundStyle(history.comparing ? Color.accentColor : .primary)
            .accessibilityLabel("Compare").help("Compare")
        }
        .disabled(review.operations == nil)
    }
}

struct GitHistoryView: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var review: WorkspaceGitPreview
    @ObservedObject var history: WorkspaceGitHistory
    let width: CGFloat

    var body: some View {
        VStack(spacing: 0) {
            if history.comparing {
                GitHistoryComparison(open: review.showComparison, from: $history.from, to: $history.to)
                    .disabled(review.operations == nil)
                Divider()
            }
            if history.graph.rows.isEmpty {
                if let error = history.error {
                    GitPreviewMessage(icon: "exclamationmark.triangle", title: localized("Cannot read commit history"),
                                      detail: error.localizedDescription) {
                        Button("Retry") { review.refresh() }
                    }
                } else if history.loading {
                    ProgressView("Reading commit history…").controlSize(.small)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    GitPreviewMessage(icon: "clock", title: localized("No commits yet"))
                }
            } else {
                list
            }
            Divider()
            HStack(spacing: 14) {
                if !review.stale, review.snapshot?.files.isEmpty == true {
                    Label("Working tree clean", systemImage: "checkmark.circle")
                        .help("Only submodule commit IDs are compared. Changes inside submodules are excluded.")
                }
                Spacer(minLength: 0)
                if width >= 560 {
                    if !history.graph.rows.isEmpty { Text("↩  View Changes") }
                    Text("⌘R  Refresh")
                }
                Text(history.comparing ? localized("Esc  Close Comparison") : localized("Esc  Back to Terminal"))
            }
            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 14).frame(height: 32)
        }
    }

    private var list: some View {
        // Give unusually wide histories a horizontal scroll axis instead of
        // folding multiple branches onto an indistinguishable line.
        let graphWidth = CGFloat(history.graph.columnCount) * 16 + 24
        let rowWidth = max(width, graphWidth + 244)
        return ScrollViewReader { proxy in
            ScrollView(rowWidth > width ? [.horizontal, .vertical] : .vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(history.graph.rows) { row in
                        GitHistoryRow(row: row, graphWidth: graphWidth, wide: rowWidth - graphWidth >= 660,
                                      selected: history.selection == row.id, history: history) {
                            history.selection = row.id
                            review.showComparison(.commit(row.id))
                        }
                    }
                    if history.loading {
                        ProgressView().controlSize(.small).padding()
                    } else if let error = history.error {
                        Text(verbatim: error.localizedDescription).foregroundStyle(.secondary).padding()
                        Button("Refresh") { review.refresh() }.buttonStyle(.bordered).padding(.bottom)
                    } else if history.graph.hasMore {
                        Button("Load More") {
                            guard let operations = review.operations else { return }
                            history.load(operations, allBranches: history.allBranches, more: true)
                        }
                        .buttonStyle(.bordered).padding()
                    }
                }
                .frame(width: rowWidth)
                .disabled(review.operations == nil)
            }
            .onAppear { if let id = history.selection { proxy.scrollTo(id, anchor: .center) } }
            .onChange(of: history.selection) { id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }
}
