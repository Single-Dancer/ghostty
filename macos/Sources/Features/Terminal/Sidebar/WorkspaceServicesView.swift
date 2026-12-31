import SwiftUI

struct WorkspaceServicesView: View {
    let model: TerminalSidebarModel
    @ObservedObject var page: WorkspaceServicePage
    @ObservedObject private var services = WorkspaceServices.shared
    @ObservedObject private var little = LittleTasks.shared
    @ObservedObject private var catalog = WorkspaceCatalog.shared
    @ObservedObject private var commands = WorkspaceCommandsStore.shared
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @AppStorage(WorkspaceOverview.hideOutputKey) private var hidden = false
    @Environment(\.colorScheme) private var scheme
    @FocusState private var searching: Bool

    private var protected: Bool { hidden || services.protected }

    var body: some View {
        let rows = services.rows.filter {
            page.source != .temporary && (page.source != .ended || [.failed, .stopped, .startFailed].contains($0.state)) &&
                $0.matches(page.source == .services ? page.filter : .all, search: page.search)
        }
        let tasks = little.rows.filter { page.includes($0, hidden: protected) }
        let chosen = tasks.first { $0.id == page.littleSelection }
        let selection = rows.first { $0.id == page.selected }
        GeometryReader { geometry in
            let width = geometry.size.width
            VStack(spacing: 0) {
                toolbar(width)
                Divider()
                if let issue = page.error ?? commands.storageError?.localizedDescription ?? catalog.storageError ?? services.error {
                    HStack {
                        Text(verbatim: issue).lineLimit(3).font(.callout).foregroundStyle(.orange)
                        Spacer()
                        Button("Refresh") { page.error = nil; services.refresh() }
                    }.padding(8)
                }
                if rows.isEmpty && tasks.isEmpty {
                    empty
                } else {
                    table(rows, tasks: tasks, width: width)
                        .frame(maxHeight: selection == nil && chosen == nil ? .infinity : max(95, geometry.size.height * 0.41))
                    if let chosen {
                        Divider()
                        LittleTaskDetail(row: chosen, page: page, hidden: protected)
                            .id(chosen.id).id(services.privacyGeneration).frame(maxHeight: .infinity)
                    } else if let selection {
                        Divider()
                        WorkspaceServiceDetail(model: model, row: selection, protected: protected, width: width)
                            .id(selection.id).id(services.privacyGeneration).frame(maxHeight: .infinity)
                    }
                }
            }
            .frame(width: width, height: geometry.size.height, alignment: .top)
            .background(scheme == .dark ? model.background.opacity(0.87) : Color(nsColor: .textBackgroundColor))
            .clipped()
        }
        .onChange(of: rows.map(\.id)) { ids in
            if let selected = page.selected, !ids.contains(selected) { page.selected = nil }
        }
        .onChange(of: tasks.map(\.id)) { ids in
            if let id = page.littleSelection, !ids.contains(id) { page.littleSelection = nil }
        }
        .onChange(of: page.selected) { selected in
            if selected != nil { page.littleSelection = nil }
            page.cancelAccess()
            page.error = nil
        }
        .onChange(of: protected) { if $0 { page.cancelAccess(); page.error = nil } }
        .onAppear { searching = page.selected == nil && page.littleSelection == nil }
        .onDisappear { page.cancelAccess() }
    }

    private func toolbar(_ width: CGFloat) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button { model.closeServices() } label: { Image(systemName: "chevron.backward") }
                    .help("Return to Terminal").accessibilityLabel("Return to Terminal")
                if width >= 590 { sources }
                TextField("Search tasks", text: $page.search)
                    .textFieldStyle(.roundedBorder).focused($searching)
                    .frame(maxWidth: width >= 590 ? 270 : .infinity)
                    .accessibilityIdentifier("WorkspaceServiceSearch")
                Menu {
                    if catalog.projects.isEmpty { Button("Add Project…") { model.chooseDirectory() } }
                    ForEach(catalog.projects) { project in
                        Button(project.name) { model.toolRequest = .init(page: .serviceEditor(project, nil)) }
                    }
                } label: { Image(systemName: "plus") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Add Service").disabled(protected)
                Menu {
                    Toggle("Hide Terminal Output", isOn: $hidden)
                    Button("Refresh") { services.refresh() }
                    Divider()
                    ForEach(catalog.projects) { project in
                        Button(localized("Launch Templates") + " · " + project.name) {
                            model.toolRequest = .init(page: .templates(project))
                        }.disabled(protected)
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("Service Options")
            }
            if width < 590 { sources }
            if page.source == .services { filters }
        }.padding(.horizontal, width < 400 ? 8 : 16).padding(.vertical, 10)
    }

    private var sources: some View {
        Picker("Source", selection: $page.source) {
            ForEach(WorkspaceServicePage.Source.allCases, id: \.self) { source in Text(source.title).tag(source) }
        }.labelsHidden().pickerStyle(.segmented)
    }

    private var filters: some View {
        Picker("Status", selection: $page.filter) {
            ForEach(WorkspaceServiceFilter.allCases, id: \.self) { filter in Text(filter.title).tag(filter) }
        }.labelsHidden().pickerStyle(.segmented)
    }

    private var empty: some View {
        VStack(spacing: 12) {
            if services.loading {
                ProgressView()
            } else if !page.search.isEmpty || page.filter != .all || page.source != .all {
                Text("No matching tasks")
                Button("Clear Filters") { page.resetFilter() }
            } else if let project = catalog.projects.first {
                Text("No services")
                Button("Add Service…") { model.toolRequest = .init(page: .serviceEditor(project, nil)) }.disabled(protected)
            } else {
                Button("Add Project…") { model.chooseDirectory() }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func table(_ rows: [WorkspaceServiceRow], tasks: [LittleTask], width: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Task").frame(maxWidth: .infinity, alignment: .leading)
                Text("Port").frame(width: 56)
                Text("Status").frame(width: width < 360 ? 62 : 92, alignment: .leading)
                if width >= 650 {
                    Text("CPU").frame(width: 66, alignment: .leading)
                    Text("Memory").frame(width: 88, alignment: .leading)
                    Text("Uptime").frame(width: 82, alignment: .leading)
                }
                Color.clear.frame(width: 22, height: 1)
            }
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, 12).frame(height: 29)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        if !tasks.isEmpty && page.source != .temporary {
                            Label("Temporary Tasks", systemImage: "terminal")
                                .fontWeight(.medium).padding(.horizontal, 9)
                                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 5))
                        }
                        ForEach(tasks) { task in
                            LittleTaskRow(row: task, page: page, hidden: protected, width: width)
                        }
                        if page.source != .temporary {
                            ForEach(catalog.projects) { project in
                                group(project, rows: rows, width: width)
                            }
                            group(nil, rows: rows, width: width)
                        }
                    }.padding(.horizontal, 5)
                }
                .onAppear {
                    if let id = page.selected { proxy.scrollTo(id, anchor: .center) }
                    if let id = page.littleSelection { proxy.scrollTo(id, anchor: .center) }
                }
                .onChange(of: page.littleSelection) { if let id = $0 { proxy.scrollTo(id) } }
                .onChange(of: page.selected) { if let id = $0 { proxy.scrollTo(id) } }
            }
        }
    }

    @ViewBuilder
    private func group(_ project: WorkspaceProject?, rows: [WorkspaceServiceRow], width: CGFloat) -> some View {
        let members = rows.filter { $0.project?.id == project?.id }
        if !members.isEmpty || (project != nil && page.source != .ended && page.filter == .all && page.search.isEmpty) {
            HStack {
                Label(project?.name ?? localized("External"), systemImage: project == nil ? "desktopcomputer" : "folder")
                    .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                if let project, !protected {
                    Button { model.toolRequest = .init(page: .templates(project)) } label: {
                        Image(systemName: "play.rectangle")
                    }.help("Launch Templates").accessibilityLabel("Launch Templates")
                }
            }
            .padding(.horizontal, 9).frame(height: 30).buttonStyle(.feedback)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 5))
            ForEach(members) { row in
                WorkspaceServiceTableRow(model: model, row: row, width: width, protected: protected, selected: page.selected == row.id)
                    .id(row.id)
            }
        }
    }
}

struct WorkspaceServiceTableRow: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    let model: TerminalSidebarModel
    let row: WorkspaceServiceRow
    let width: CGFloat
    let protected: Bool
    let selected: Bool

    var body: some View {
        let name = row.displayName(hidden: protected)
        HStack(spacing: 8) {
            Text(verbatim: name)
                .fontWeight(.medium).padding(.leading, width > 400 ? 21 : 0)
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 32)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            WorkspaceServicePort(model: model, row: row, protected: protected)
                .buttonStyle(.feedback)
                .frame(width: 56)
                .allowsHitTesting(row.primary != nil && !protected)
            Group {
                HStack(spacing: 5) {
                    WorkspaceServiceBadge(state: row.state)
                    Text(row.state.title).minimumScaleFactor(0.78)
                }.frame(width: width < 360 ? 62 : 92, alignment: .leading)
                if width >= 650 {
                    Text(verbatim: row.cpu).frame(width: 66, alignment: .leading)
                    Text(verbatim: row.memory).frame(width: 88, alignment: .leading)
                    Text(verbatim: row.uptime).frame(width: 82, alignment: .leading)
                }
            }
            .allowsHitTesting(false)
            Menu { WorkspaceServiceActions(model: model, row: row, protected: protected) } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 22).accessibilityLabel("Service Actions")
        }
        .lineLimit(1).truncationMode(.middle).monospacedDigit()
        .padding(.horizontal, 7)
        .background {
            // One selection target behind the cells leaves the port and menu
            // independently clickable without nesting buttons.
            Button { model.servicePage.selected = row.id } label: {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(FeedbackButtonStyle(cornerRadius: 5))
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(row.state.title).accessibilityIdentifier("WorkspaceServiceRow")
        }
        .background(Color.accentColor.opacity(selected ? 0.24 : 0), in: RoundedRectangle(cornerRadius: 5))
        .contextMenu { WorkspaceServiceActions(model: model, row: row, protected: protected) }
    }
}
