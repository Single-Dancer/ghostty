import AppKit
import CoreTransferable
import UniformTypeIdentifiers

extension UTType {
    static let ghosttyWorkspaceSession = UTType(exportedAs: "com.mitchellh.ghosttyWorkspaceSession")
}

/// A sidebar drag is local to the AppKit tab group that displayed the row.
/// Only the token travels through the provider, never a native split handle.
struct WorkspaceSessionDrag: Codable, Transferable {
    private let token: UUID

    // AppKit has one active mouse drag. A new drag invalidates any outstanding
    // load, and a cancelled drag must not keep a window or terminal alive.
    private struct Origin {
        let token: UUID
        weak var source: Ghostty.SurfaceView?
        weak var group: NSObject?
    }

    @MainActor private static var active: Origin?

    @MainActor
    init(surface: Ghostty.SurfaceView, in model: TerminalSidebarModel) {
        token = UUID()
        guard let window = model.current.window, window.contentView != nil,
              let group = Self.liveGroup(of: surface), group === Self.group(of: window) else {
            Self.active = nil
            return
        }
        Self.active = Origin(token: token, source: surface, group: group)
    }

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .ghosttyWorkspaceSession)
            .visibility(.ownProcess)
    }

    var itemProvider: NSItemProvider {
        let provider = NSItemProvider()
        provider.register(self)
        return provider
    }

    @MainActor
    static func canDrop(on destination: Ghostty.SurfaceView) -> Bool {
        guard let group = active?.group, let source = active?.source, source !== destination else { return false }
        return liveGroup(of: source) === group && liveGroup(of: destination, selected: true) === group
    }

    @MainActor
    func source(for destination: Ghostty.SurfaceView) -> Ghostty.SurfaceView? {
        guard token == Self.active?.token, Self.canDrop(on: destination) else { return nil }
        return Self.active?.source
    }

    @MainActor
    private static func liveGroup(of surface: Ghostty.SurfaceView, selected: Bool = false) -> NSObject? {
        guard let owner = TerminalController.controller(owning: surface) as? TerminalController,
              owner.isWindowLoaded, let window = owner.window, window.windowController === owner,
              window.contentView != nil else { return nil }
        if selected, let current = window.tabGroup?.selectedWindow, current !== window { return nil }
        return group(of: window)
    }

    @MainActor
    private static func group(of window: NSWindow) -> NSObject {
        // A standalone window may not have an AppKit tab group yet.
        window.tabGroup as NSObject? ?? window
    }
}
