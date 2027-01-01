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
            let batches = canvas.sections.flatMap(\.canvasGroups)
            let groups = batches.compactMap(\.task).filter { $0.note != nil }
            Board(viewport: canvas.viewport) { size, layout in
                ZStack(alignment: .topLeading) {
                    grid(size, layout: layout)
                    if !hidden {
                        ForEach(layout.regions(for: batches, in: size)) { region in
                            WorkspaceCanvasGroupBackdrop(region: region)
                                .allowsHitTesting(false)
                        }
                    }
                    Tiles(canvas: canvas, sessions: sessions, groups: groups, hidden: hidden,
                          size: size, layout: layout.visibleTiles(in: size))
                        .offset(x: -layout.center.x * layout.scale, y: -layout.center.y * layout.scale)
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
                .onChange(of: hidden) { hidden in
                    if hidden {
                        canvas.endInline()
                        canvas.editing = nil
                    }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("Inline input is unavailable", isPresented: $canvas.inlineUnavailable) {
            Button("Open in Full Terminal") { canvas.openFullTerminal() }
            Button("Cancel", role: .cancel) { canvas.restoreBrowsingFocus() }
        } message: {
            Text("Show the whole card at a readable size. Protected output cannot be displayed on the canvas.")
        }
    }

    private struct Board<Content: View>: View {
        @ObservedObject var viewport: WorkspaceCanvas.Viewport
        @ViewBuilder let content: (CGSize, WorkspaceCanvasLayout) -> Content

        var body: some View {
            GeometryReader { proxy in content(proxy.size, viewport.layout) }
        }
    }

    // A pan changes the offset alone until a tile crosses the viewport edge.
    private struct Tiles: View {
        @ObservedObject var canvas: WorkspaceCanvas
        let sessions: [Ghostty.SurfaceView]
        let groups: [WorkspaceTaskGroup]
        let hidden: Bool
        let size: CGSize
        let layout: WorkspaceCanvasLayout

        var body: some View {
            ZStack(alignment: .topLeading) {
                ForEach(sessions) { surface in
                    tile(surface.id) { rect in
                        WorkspaceCanvasTerminal(surface: surface, size: rect.size, hidden: hidden,
                                                live: canvas.inline?.surface === surface)
                    }
                }
                ForEach(groups) { group in
                    tile(group.id) { _ in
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
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }

        @ViewBuilder
        private func tile<Content: View>(
            _ id: UUID, @ViewBuilder content: (CGRect) -> Content
        ) -> some View {
            if let frame = layout.frames[id] {
                let rect = layout.screen(frame, in: size)
                let selected = canvas.selection.contains(id)
                let endpoint = canvas.selection.count > 1 && canvas.endpoint == id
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
                    .overlay(shape.strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: endpoint ? 4 : selected ? 2 : 1))
                    .modifier(CompactCardLayer(size: rect.size))
                    .position(x: rect.midX, y: rect.midY)
                    .zIndex(endpoint ? 1.5 : selected ? 1 : 0)
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(endpoint ? localized("Keyboard Target") : "")
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { canvas.activateCard(id) }
            }
        }
    }

    // Flatten only small cards. Panning can then move one layer per card
    // without allocating viewport-sized textures for larger tiles.
    private struct CompactCardLayer: ViewModifier {
        let size: CGSize

        @ViewBuilder
        func body(content: Content) -> some View {
            let minimum = WorkspaceCanvasInline.minimumCardSize
            if size.width < minimum.width && size.height < minimum.height {
                content.drawingGroup()
            } else {
                content
            }
        }
    }

    private func grid(_ size: CGSize, layout: WorkspaceCanvasLayout) -> some View {
        let origin = layout.screen(.zero, in: size).origin
        let scale = layout.scale
        let step = max(18, min(48, 28 * scale))
        let marquee = canvas.marquee
        let guides = canvas.guides

        // Allow one cell of overscan. Panning only translates the dot pattern.
        return Dots(step: step)
            .equatable()
            .frame(width: size.width + step, height: size.height + step)
            .offset(x: origin.x.truncatingRemainder(dividingBy: step),
                    y: origin.y.truncatingRemainder(dividingBy: step))
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .overlay {
                if marquee != nil || !guides.isEmpty {
                    Canvas { context, _ in
                        if let box = marquee {
                            context.fill(Path(box), with: .color(.accentColor.opacity(0.16)))
                            context.stroke(Path(box), with: .color(.accentColor))
                        }
                        for guide in guides {
                            let line: CGRect
                            switch guide {
                            case .vertical(let x):
                                line = CGRect(x: origin.x + x * scale, y: 0, width: 1, height: size.height)
                            case .horizontal(let y):
                                line = CGRect(x: 0, y: origin.y + y * scale, width: size.width, height: 1)
                            }
                            context.fill(Path(line), with: .color(.accentColor))
                        }
                    }
                }
            }
    }

    private struct Dots: View, Equatable {
        let step: CGFloat

        var body: some View {
            Canvas { context, size in
                var dots = Path()
                for x in stride(from: CGFloat.zero, to: size.width, by: step) {
                    for y in stride(from: CGFloat.zero, to: size.height, by: step) {
                        dots.addRect(CGRect(x: x, y: y, width: 1.5, height: 1.5))
                    }
                }
                context.fill(dots, with: .color(.primary.opacity(0.16)))
            }
        }
    }

    private var toolbar: some View {
        ViewThatFits(in: .horizontal) {
            if canvas.inline != nil {
                inlineControls
            } else {
                controls(compact: false)
                controls(compact: true)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .disabled(canvas.editing != nil)
    }

    private var inlineControls: some View {
        HStack(spacing: 6) {
            Button { canvas.endInline() } label: {
                Label("Back to Browsing", systemImage: "arrow.uturn.backward")
                    .lineLimit(1).frame(minHeight: 28)
            }
            .buttonStyle(.plain)
            .help(canvas.model?.canvasTitle ?? localized("Back to Browsing"))
            Spacer(minLength: 4)
            tool("eye.slash", localized("Hide Output")) { hideOutput = true }
            tool("arrow.up.left.and.arrow.down.right", localized("Open in Full Terminal")) { canvas.openFullTerminal() }
        }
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
                let groups = canvas.sections.flatMap(\.canvasGroups)
                canvas.layout.fit(in: canvas.size, groups: groups)
                canvas.save()
            }
            Menu {
                if compact {
                    Button("Zoom In") { zoom(1.25) }
                    Button("Zoom Out") { zoom(0.8) }
                }
                if canvas.selected != nil {
                    Button("Open in Full Terminal") { canvas.openFullTerminal() }
                    if !hidden {
                        Button("New Shell Beside Session") { canvas.newNeighbor() }
                            .disabled(canvas.creatingNeighbor)
                        if canvas.selected?.workspaceSession.groupID != nil {
                            Button("Select Task Group") { canvas.selectGroup() }
                        }
                    }
                    Divider()
                }
                let subset = canvas.selection.count > 1
                Button(subset ? localized("Arrange Selection Compactly") : localized("Arrange All Compactly")) {
                    canvas.arrange()
                }
                Button(subset ? localized("Arrange Selection by Task Group") : localized("Arrange All by Task Group")) {
                    canvas.arrange(.taskGroups)
                }
                Button(subset ? localized("Arrange Selection in Grid") : localized("Arrange All in Grid")) {
                    canvas.arrange(.grid)
                }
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
                        ForEach(canvas.groups) { group in
                            let project = catalog.projects.first { $0.group(group.id) != nil }
                            Button([project?.name, group.name].compactMap { $0 }.joined(separator: " / ")) {
                                canvas.editNote(group.id)
                            }
                        }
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

extension WorkspaceCanvasLayout {
    /// Cull in screen space but keep the visible geometry independent of the camera.
    func visibleTiles(in size: CGSize) -> Self {
        let bounds = CGRect(origin: .zero, size: size)
        let visible = frames.filter { screen($0.value, in: size).intersects(bounds) }
        return Self(frames: visible, scale: scale)
    }
}
