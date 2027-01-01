import AppKit

extension TerminalRestorableState {
    /// Internal State we use to perform unit tests
    ///
    /// Since we can't really change the type of `TerminalRestorableState`
    /// due to `CodableBridge<TerminalRestorableState>` supporting secure coding,
    /// we use an internal type to perform migration and tests
    struct InternalState<ViewType: AnyObject & Codable & Identifiable>: Codable {
        // MARK: - Version 5 (1.2.3)
        var focusedSurface: String?
        var surfaceTree: SplitTree<ViewType>

        // MARK: - Version 7 (1.3.0)
        let effectiveFullscreenMode: FullscreenMode?
        let tabColor: TerminalTabColor?
        let titleOverride: String?
        var sidebarVisible: Bool?
        var sidebarMode: TerminalSidebarMode?
        // Unknown positions from newer versions must not prevent window restoration.
        var lightTabPosition: String?
        var canvas: WorkspaceCanvasLayout?
    }
}

extension TerminalRestorableState.InternalState where ViewType == WorkspacePaneRecord {
    @MainActor
    init(from controller: TerminalController, forWorkspaceManifest: Bool = false) {
        // A close or move can trigger a structural save one turn before focus
        // catches up. A detached ID would invalidate the entire manifest.
        let tree = controller.surfaceTree
        let focus = tree.first { $0 === controller.focusedSurface }
            ?? tree.first { $0 === controller.window?.firstResponder }
            ?? tree.first
        self.init(
            focusedSurface: focus?.id.uuidString,
            surfaceTree: tree.mappingLeaves {
                WorkspacePaneRecord($0, workspace: forWorkspaceManifest)
            },
            effectiveFullscreenMode: controller.backgroundPresentation?.fullscreen ?? controller.fullscreenStyle?.fullscreenMode,
            tabColor: (controller.window as? TerminalWindow)?.tabColor,
            titleOverride: controller.titleOverride,
            sidebarVisible: controller.sidebar.isAvailable ? controller.sidebar.isVisible : nil,
            // A hidden/incompatible titlebar may disable the sidebar, but the
            // manifest still owns the workspace and its per-group display mode.
            sidebarMode: forWorkspaceManifest ? .workspace : controller.sidebar.mode,
            lightTabPosition: controller.sidebar.isAvailable ? controller.sidebar.lightTabPosition.rawValue : nil,
            canvas: forWorkspaceManifest ? nil : controller.sidebar.windowCanvasLayout,
        )
    }
}
