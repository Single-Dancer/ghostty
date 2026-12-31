import SwiftUI

struct WorkspaceCanvasView: View {
    @ObservedObject var canvas: WorkspaceCanvas
    let sessions: [Ghostty.SurfaceView]
    let hidden: Bool
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hideOutput = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            GeometryReader { proxy in
                let size = proxy.size
                let groups = canvas.groups.filter { $0.note != nil }
                ZStack(alignment: .topLeading) {
                    grid(size)
                    ForEach(sessions) { surface in
                        tile(surface.id, in: size) { rect in
                            WorkspaceCanvasTerminal(surface: surface, size: rect.size, hidden: hidden)
                        }
                    }
                    ForEach(groups) { group in
                        tile(group.id, in: size) { _ in
                            Group {
                                if hidden {
                                    Image(systemName: "eye.slash")
                                } else {
                                    VStack(alignment: .leading, spacing: 10) {
                                        Label(group.name, systemImage: "note.text").font(.headline)
                                        Divider()
                                        Text(.init(group.note ?? "")).font(.body)
                                    }
                                    .padding(14)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .background(Color.yellow.opacity(0.12))
                        }
                    }
                    WorkspaceCanvasInput(canvas: canvas)
                        .frame(width: size.width, height: size.height)
                        .allowsHitTesting(canvas.editing == nil)
                        .zIndex(2)
                    if let id = canvas.editing, let group = groups.first(where: { $0.id == id }), !hidden {
                        WorkspaceCanvasNote(group: group) { canvas.editing = nil }
                            .id(group.id)
                            .frame(width: max(0, min(size.width - 16, 520)), height: max(0, min(size.height - 16, 360)))
                            .position(x: size.width / 2, y: size.height / 2)
                            .zIndex(3)
                    }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .clipped()
                .onAppear { canvas.update(size: size) }
                .onChange(of: size) { canvas.resizeViewport($0) }
                .onChange(of: sessions.map(\.id) + groups.map(\.id)) { _ in canvas.update(size: size) }
                .onChange(of: hidden) { if $0 { canvas.editing = nil } }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private func tile<Content: View>(_ id: UUID, in size: CGSize, @ViewBuilder content: (CGRect) -> Content) -> some View {
        if let frame = canvas.layout.frames[id] {
            let rect = canvas.layout.screen(frame, in: size)
            if rect.intersects(CGRect(origin: .zero, size: size)) {
                let selected = canvas.selection.contains(id)
                let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                content(rect)
                    .frame(width: rect.width, height: rect.height)
                    .background(Color(nsColor: .textBackgroundColor))
                    .overlay(alignment: .bottomTrailing) {
                        if rect.width > 120 {
                            Image(systemName: "arrow.down.right").font(.caption2).foregroundStyle(.secondary).padding(5)
                        }
                    }
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: selected ? 2 : 1))
                    .position(x: rect.midX, y: rect.midY)
                    .zIndex(selected ? 1 : 0)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction {
                        canvas.selection = [id]
                        canvas.enter()
                    }
            }
        }
    }

    private func grid(_ size: CGSize) -> some View {
        let layout = canvas.layout
        let origin = layout.screen(.zero, in: size).origin
        // The renderer can outlive the board. Only retain its drawing
        // data, never the view's list of live terminals.
        let marquee = canvas.marquee
        let guides = canvas.guides
        return Canvas { context, _ in
            let step = max(18, min(48, 28 * layout.scale))
            var dots = Path()
            for x in stride(from: origin.x.truncatingRemainder(dividingBy: step), to: size.width, by: step) {
                for y in stride(from: origin.y.truncatingRemainder(dividingBy: step), to: size.height, by: step) {
                    dots.addRect(CGRect(x: x, y: y, width: 1.5, height: 1.5))
                }
            }
            context.fill(dots, with: .color(.primary.opacity(0.16)))
            if let box = marquee {
                context.fill(Path(box), with: .color(.accentColor.opacity(0.16)))
                context.stroke(Path(box), with: .color(.accentColor))
            }
            for guide in guides {
                let line: CGRect
                switch guide {
                case .vertical(let x):
                    line = CGRect(x: origin.x + x * layout.scale, y: 0, width: 1, height: size.height)
                case .horizontal(let y):
                    line = CGRect(x: 0, y: origin.y + y * layout.scale, width: size.width, height: 1)
                }
                context.fill(Path(line), with: .color(.accentColor))
            }
        }
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            controls(compact: false)
            controls(compact: true)
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .disabled(canvas.editing != nil)
    }

    private func controls(compact: Bool) -> some View {
        HStack(spacing: 6) {
            tool("terminal", localized("Terminal View")) { canvas.model?.closeCanvas() }
            if !compact {
                Text(localized("Session Canvas")).font(.headline)
                Spacer(minLength: 6)
                tool("minus", localized("Zoom Out")) { zoom(0.8) }
                Text(Double(canvas.layout.scale).formatted(.percent.precision(.fractionLength(0))))
                    .font(.callout.monospacedDigit()).frame(minWidth: 42)
                tool("plus", localized("Zoom In")) { zoom(1.25) }
            } else { Spacer(minLength: 2) }
            tool("arrow.up.left.and.arrow.down.right", localized("Fit All")) {
                canvas.layout.fit(in: canvas.size)
                canvas.save()
            }
            Menu {
                if compact {
                    Button("Zoom In") { zoom(1.25) }
                    Button("Zoom Out") { zoom(0.8) }
                }
                Button(canvas.selection.count > 1 ? localized("Arrange Selection") : localized("Arrange All")) { canvas.arrange() }
                if let project = canvas.selectedSection?.project, !hidden {
                    Menu("Move to Task Group") {
                        ForEach(project.groups ?? []) { group in
                            Button(group.name) { canvas.assign(to: group.id) }
                        }
                        Button("Ungrouped") { canvas.assign(to: nil) }
                        Button("New Task Group…") {
                            canvas.model?.groupRequest = .init(project: project, selected: canvas.selection)
                        }
                    }
                }
                if !hidden, !canvas.groups.isEmpty {
                    Menu("Task Group Note") {
                        ForEach(canvas.groups) { group in Button(group.name) { canvas.editNote(group.id) } }
                    }
                }
                Divider()
                Toggle("Hide Output", isOn: $hideOutput)
            } label: { Image(systemName: "ellipsis.circle").frame(width: 28, height: 28) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Canvas Options")
            tool("arrow.turn.down.left", localized("Enter Session")) { canvas.enter() }
                .disabled(canvas.selection.count != 1)
        }
    }

    private func tool(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 28, height: 28).contentShape(Rectangle()) }
            .buttonStyle(FeedbackButtonStyle(cornerRadius: 7))
            .focusable(false)
            .accessibilityLabel(label)
            .help(label)
    }

    private func zoom(_ factor: CGFloat) {
        canvas.layout.zoom(by: factor, at: CGPoint(x: canvas.size.width / 2, y: canvas.size.height / 2), in: canvas.size)
        canvas.save()
    }
}
