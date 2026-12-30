import SwiftUI

struct GitHistoryRow: View {
    let row: GitCommitGraph.Row
    let graphWidth: CGFloat
    let wide: Bool
    let selected: Bool
    let history: WorkspaceGitHistory
    let open: () -> Void
    @State private var hovering = false

    private var commit: GitHistoryEntry { row.commit }
    private var height: CGFloat { wide ? 38 : commit.references.isEmpty ? 52 : 72 }
    private var parentLabel: String {
        guard !commit.parents.isEmpty else { return "" }
        let parents = commit.parents.map { String($0.prefix(8)) }.joined(separator: ", ")
        return localized("Parent commits \(parents)")
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: open) {
                HStack(spacing: 0) {
                    GitGraphCell(row: row).frame(width: graphWidth)
                    if wide {
                        HStack(spacing: 12) {
                            HStack(spacing: 8) {
                                subject
                                references.frame(maxWidth: 200, alignment: .leading).layoutPriority(1)
                                Spacer(minLength: 0)
                            }
                            author.frame(width: 116, alignment: .leading)
                            date
                            hash
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            if !commit.references.isEmpty { references }
                            subject.frame(maxWidth: .infinity, alignment: .leading)
                            HStack(spacing: 8) {
                                hash
                                author
                                Spacer(minLength: 0)
                                date
                            }
                        }
                    }
                }
                .frame(height: height).contentShape(Rectangle())
            }
            .buttonStyle(FeedbackButtonStyle(showsHover: false))
            .accessibilityHint("View Commit Changes")
            .accessibilityValue(parentLabel)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help([commit.subject, commit.references, commit.author, commit.id].filter { !$0.isEmpty }.joined(separator: "\n"))
            Menu {
                Button("Use as Base") { history.from = commit.id; history.comparing = true }
                Button("Use as Tip") { history.to = commit.id; history.comparing = true }
                Divider()
                Button("Copy Commit ID") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(commit.id, forType: .string)
                }
            } label: { Image(systemName: "ellipsis.circle").frame(width: 28, height: 28) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Commit Actions")
        }
        .padding(.trailing, 10)
        .frame(height: height)
        .lineLimit(1)
        .overlay(alignment: .bottom) { Divider().padding(.leading, graphWidth) }
        .background(selected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(hovering ? 0.055 : 0))
        .onHover { hovering = $0 }
    }

    @ViewBuilder private var references: some View {
        if !commit.references.isEmpty {
            let labels = commit.references.components(separatedBy: ", ")
            let first = labels[0]
            let tagged = first.hasPrefix("tag: ")
            let current = first == "HEAD" || first.hasPrefix("HEAD -> ")
            let tint: Color = current ? .accentColor : tagged ? .orange : .secondary
            HStack(spacing: 4) {
                Image(systemName: tagged ? "tag" : "arrow.triangle.branch")
                Text(verbatim: first.replacingOccurrences(of: " -> ", with: " → "))
                    .truncationMode(.middle)
                if labels.count > 1 { Text(verbatim: "+\(labels.count - 1)").fixedSize() }
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(commit.references)
            .help(commit.references)
        }
    }

    private var subject: some View {
        Text(verbatim: commit.subject.isEmpty ? String(commit.id.prefix(8)) : commit.subject)
            .fontWeight(.medium)
    }

    private var author: some View {
        Text(verbatim: commit.author).truncationMode(.middle).font(.callout).foregroundStyle(.secondary)
    }

    private var date: some View {
        Text(verbatim: commit.date).font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
    }

    private var hash: some View {
        Text(verbatim: String(commit.id.prefix(8)))
            .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).fixedSize()
    }
}

private struct GitGraphCell: View {
    let row: GitCommitGraph.Row
    private static let palette: [Color] = [.blue, .purple, .green, .orange, .pink, .teal, .indigo]

    var body: some View {
        Canvas { context, size in
            func point(_ column: Int, _ height: CGFloat) -> CGPoint {
                CGPoint(x: 20 + CGFloat(column) * 16, y: height)
            }
            func connect(_ start: CGPoint, _ end: CGPoint, lane: Int) {
                let middle = (start.y + end.y) / 2
                var path = Path()
                path.move(to: start)
                path.addCurve(to: end, control1: CGPoint(x: start.x, y: middle), control2: CGPoint(x: end.x, y: middle))
                context.stroke(path, with: .color(Self.palette[lane % Self.palette.count]), lineWidth: 2)
            }
            let center = point(row.column, size.height / 2)
            for lane in row.passing { connect(point(lane, 0), point(lane, size.height), lane: lane) }
            for lane in row.incoming { connect(point(lane, 0), center, lane: lane) }
            for lane in row.outgoing { connect(center, point(lane, size.height), lane: lane) }
            let color = Self.palette[row.column % Self.palette.count]
            let bounds = CGRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9)
            context.fill(Path(ellipseIn: bounds), with: .color(color))
            if row.outgoing.count > 1 {
                context.fill(Path(ellipseIn: bounds.insetBy(dx: 2.5, dy: 2.5)), with: .color(.white))
            }
        }
        .accessibilityHidden(true)
    }
}
