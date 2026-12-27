import AppKit
import Combine

extension TerminalSidebarModel {
    func chooseDirectory(for project: WorkspaceProject? = nil) {
        guard let window = current.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        let observation = InterfaceLanguageStore.shared.observe { [weak panel] in
            panel?.prompt = project == nil ? localized("Add Project") : localized("Locate")
        }
        panel.beginSheetModal(for: window) { [weak self] response in
            observation.cancel()
            guard response == .OK, let url = panel.url, let self else { return }
            do {
                if let project {
                    try WorkspaceCatalog.shared.relocate(project.id, to: url)
                } else {
                    let added = try WorkspaceCatalog.shared.add(url)
                    WorkspaceCatalog.shared.setCollapsed(false, for: added.id)
                }
            } catch {
                presentWorkspaceError(error, directory: url)
            }
        }
    }

    func addDirectory(of surface: Ghostty.SurfaceView) {
        guard let path = surface.pwd, path.hasPrefix("/") else { return }
        let url = URL(fileURLWithPath: path)
        do {
            let project = try WorkspaceCatalog.shared.add(url)
            assign(surface, to: project.id)
        } catch {
            presentWorkspaceError(error, directory: url)
        }
    }

    func openSession(in project: WorkspaceProject, groupID: UUID? = nil) {
        do {
            try newSession(in: project, groupID: groupID)
        } catch {
            presentWorkspaceError(error, directory: project.directory, project: project, groupID: groupID)
        }
    }

    private func presentWorkspaceError(
        _ error: Error, directory: URL, project: WorkspaceProject? = nil, groupID: UUID? = nil
    ) {
        guard let window = current.window else { return }
        let sheet = LocalizedAlert(
            message: error.localizedDescription,
            detail: directory.path,
            buttons: project == nil ? ["OK"] : ["Retry", "Locate…", "Cancel"]
        )
        sheet.beginSheetModal(for: window) { [weak self] response in
            guard let project else { return }
            switch response {
            case .alertFirstButtonReturn: self?.openSession(in: project, groupID: groupID)
            case .alertSecondButtonReturn: self?.chooseDirectory(for: project)
            default: break
            }
        }
    }

    func renameProject(_ project: WorkspaceProject) {
        guard let window = current.window else { return }
        let sheet = LocalizedAlert(
            message: localized("Rename Project"),
            detail: project.directory.path,
            buttons: ["OK", "Cancel"]
        )
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = project.name
        sheet.alert.accessoryView = field
        sheet.alert.window.initialFirstResponder = field
        sheet.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            WorkspaceCatalog.shared.rename(project.id, to: field.stringValue)
        }
    }

    func removeProject(_ project: WorkspaceProject) {
        guard let window = current.window else { return }
        LocalizedAlert(
            message: localized("Remove project “\(project.name)”?"),
            detail: localized("Terminals in all windows will continue running under Ungrouped. Files on disk will be kept."),
            buttons: ["Remove Project", "Cancel"]
        ).beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            WorkspaceCatalog.shared.remove(project.id)
        }
    }
}
