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
        let data = page.source == .processes ? services.processRows : services.rows
        let rows = data.filter { page.includes($0, hidden: protected) }
        let tasks = little.rows.filter { page.includes($0, hidden: protected) }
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
                    WorkspaceTaskPanes(
                        model: model, page: page, projects: catalog.projects, rows: rows, tasks: tasks,
                        protected: protected, width: width, privacyGeneration: services.privacyGeneration
                    ).frame(maxHeight: .infinity)
                }
            }
            .frame(width: width, height: geometry.size.height, alignment: .top)
            .background(scheme == .dark ? model.background.opacity(0.87) : Color(nsColor: .textBackgroundColor))
            .clipped()
        }
        .sheet(item: $page.confirmation) { request in
            WorkspaceServiceGuard(model: model, generation: request.generation) {
                WorkspaceJobConfirmation(page: page, request: request)
            }
        }
        .onChange(of: page.source) { _ in
            if let selected = page.selected, !rows.contains(where: { $0.id == selected }) { page.selected = nil }
            if let id = page.littleSelection, !tasks.contains(where: { $0.id == id }) { page.littleSelection = nil }
            page.cancelAccess()
            services.refresh()
        }
        .onChange(of: page.hasValidConfirmation(in: page.source == .processes ? services.rows : rows)) { valid in
            if !valid { page.confirmation = nil }
        }
        .onChange(of: rows.map(\.id)) { ids in
            if let selected = page.selected, !ids.contains(selected) { page.selected = nil }
        }
        .onChange(of: tasks.map(\.id)) { ids in
            if let id = page.littleSelection, !ids.contains(id) { page.littleSelection = nil }
        }
        .onChange(of: protected) { if $0 { page.cancelAccess(); page.error = nil } }
        .onAppear { searching = page.selected == nil && page.littleSelection == nil }
        .onDisappear { page.cancelAccess() }
    }

    private func toolbar(_ width: CGFloat) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Button { model.closeServices() } label: { Image(systemName: "chevron.backward").frame(width: 28, height: 28) }
                    .buttonStyle(.feedback)
                    .help("Return to Terminal").accessibilityLabel("Return to Terminal")
                if width >= 700 { sources(width) }
                if width >= 820 { Spacer(minLength: 6) }
                if page.source == .services { filters }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(page.source == .processes ? localized("Search processes, PIDs or ports") :
                                localized("Search tasks, projects or ports"), text: $page.search)
                        .textFieldStyle(.plain).focused($searching)
                        .accessibilityIdentifier("WorkspaceServiceSearch")
                    if !page.search.isEmpty {
                        Button { page.search = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).workspaceIconFrame()
                        }.buttonStyle(.feedback).accessibilityLabel("Clear Search")
                    }
                }
                .padding(.leading, 9).padding(.trailing, page.search.isEmpty ? 9 : 0)
                .frame(maxWidth: width >= 700 ? 248 : .infinity).frame(height: 28)
                .background(.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 8))
                Menu {
                    if catalog.projects.isEmpty { Button("Add Project…") { model.chooseDirectory() } }
                    ForEach(catalog.projects) { project in
                        Button(project.name) { model.toolRequest = .init(page: .serviceEditor(project, nil)) }
                    }
                } label: { Image(systemName: "plus").frame(width: 28, height: 28) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).workspaceIconFrame()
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
                } label: { Image(systemName: "ellipsis.circle").frame(width: 28, height: 28) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).workspaceIconFrame()
                .accessibilityLabel("Service Options")
            }
            if width < 700 { sources(width) }
        }.padding(.horizontal, width < 400 ? 8 : 16).padding(.vertical, 10)
    }

    private func sources(_ width: CGFloat) -> some View {
        Picker("Source", selection: $page.source) {
            ForEach(WorkspaceServicePage.Source.allCases, id: \.self) { source in Text(source.title).tag(source) }
        }.labelsHidden().pickerStyle(.segmented).controlSize(width < 390 ? .small : .regular).frame(maxWidth: 380)
    }

    private var filters: some View {
        Menu {
            Picker("Status", selection: $page.filter) {
                ForEach(WorkspaceServiceFilter.allCases, id: \.self) { filter in Text(filter.title).tag(filter) }
            }
        } label: {
            Image(systemName: page.filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .foregroundStyle(page.filter == .all ? Color.primary : Color.accentColor)
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).workspaceIconFrame()
        .accessibilityLabel("Status").accessibilityValue(page.filter.title).help(page.filter.title)
    }

    private var empty: some View {
        VStack(spacing: 12) {
            if protected && page.source == .processes {
                Text("Terminal output is hidden.").foregroundStyle(.secondary)
            } else if services.loading {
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
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                if row.source != nil, !protected, let pid = row.processes.first?.id.pid {
                    Text(verbatim: row.name).fontWeight(.medium).minimumScaleFactor(0.85)
                    Text(verbatim: String(pid)).font(.caption).foregroundStyle(.secondary).fixedSize()
                } else {
                    Text(verbatim: name).fontWeight(.medium)
                }
            }
            .padding(.leading, 5)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 36)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            if row.isService {
                WorkspaceServicePort(model: model, row: row, protected: protected)
                    .buttonStyle(.feedback)
                    .frame(width: 56)
                    .allowsHitTesting(row.primary != nil && !protected)
            }
            HStack(spacing: 5) {
                WorkspaceServiceBadge(state: row.state)
                Text(row.state.title).font(.callout).minimumScaleFactor(0.78)
                    .foregroundStyle(row.state.abnormal ? Color.orange : Color.secondary)
            }
            .frame(width: width < 340 ? 74 : 86, alignment: .leading)
            .allowsHitTesting(false)
            Menu { WorkspaceServiceActions(model: model, row: row, protected: protected) } label: {
                Image(systemName: "ellipsis").frame(width: 28, height: 28)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).workspaceIconFrame().accessibilityLabel("Service Actions")
        }
        .lineLimit(1).truncationMode(.middle).monospacedDigit()
        .padding(.horizontal, 7)
        .background {
            // One selection target behind the cells leaves the port and menu
            // independently clickable without nesting buttons.
            Button {
                model.servicePage.littleSelection = nil
                model.servicePage.selected = row.id
            } label: {
                Color.clear.contentShape(Rectangle())
            }
            .buttonStyle(FeedbackButtonStyle(cornerRadius: 7))
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(row.state.title).accessibilityIdentifier("WorkspaceServiceRow")
        }
        .background(Color.accentColor.opacity(selected ? 0.24 : 0), in: RoundedRectangle(cornerRadius: 7))
        .contextMenu { WorkspaceServiceActions(model: model, row: row, protected: protected) }
    }
}
