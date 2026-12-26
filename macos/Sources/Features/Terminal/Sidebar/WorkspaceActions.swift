import AppKit

extension TerminalSidebarModel {
    func chooseDirectory(for project: WorkspaceProject? = nil) {
        guard let window = current.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = project == nil ? "添加项目" : "重新定位"
        panel.beginSheetModal(for: window) { [weak self] response in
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
        let alert = NSAlert()
        alert.messageText = error.localizedDescription
        alert.informativeText = directory.path
        guard let project else {
            alert.addButton(withTitle: "好")
            alert.beginSheetModal(for: window)
            return
        }
        alert.addButton(withTitle: "重试")
        alert.addButton(withTitle: "重新定位…")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn: self?.openSession(in: project, groupID: groupID)
            case .alertSecondButtonReturn: self?.chooseDirectory(for: project)
            default: break
            }
        }
    }

    func renameProject(_ project: WorkspaceProject) {
        guard let window = current.window else { return }
        let alert = NSAlert()
        alert.messageText = "重命名项目"
        alert.informativeText = project.directory.path
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = project.name
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.addButton(withTitle: "确定")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            WorkspaceCatalog.shared.rename(project.id, to: field.stringValue)
        }
    }

    func removeProject(_ project: WorkspaceProject) {
        guard let window = current.window else { return }
        let alert = NSAlert()
        alert.messageText = "移除项目“\(project.name)”？"
        alert.informativeText = "所有窗口中的相关终端都会移至「未分组」并继续运行。磁盘文件会保留。"
        alert.addButton(withTitle: "移除项目")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            WorkspaceCatalog.shared.remove(project.id)
        }
    }
}
