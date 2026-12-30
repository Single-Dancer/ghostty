import AppKit

/// AppKit gives each tab an NSWindow. Keep the scene alive across SwiftUI
/// removing the Metal view at the narrow-window cutoff, but not across close.
@MainActor
final class MoonlitWindowSession {
    private static let scenes = NSMapTable<NSWindowTabGroup, MoonlitRenderer.Scene>.weakToWeakObjects()
    private(set) var currentScene: MoonlitRenderer.Scene?
    var onMembershipChange: (() -> Void)?
    private var renderer: MoonlitRenderer?
    private weak var group: NSWindowTabGroup?
    private var windowsObservation: NSKeyValueObservation?

    @discardableResult
    func bind(to window: NSWindow, renderer: MoonlitRenderer) -> MoonlitRenderer.Scene {
        let current = window.tabGroup
        if let currentScene, current === group { return currentScene }
        self.renderer = renderer
        group = current
        // A narrow tab can detach while its Metal view is gone. Copy its
        // state once AppKit has finished moving it, before the view returns.
        windowsObservation = current?.observe(\.windows) { [weak self, weak window] _, _ in
            DispatchQueue.main.async {
                guard let self, let window, let renderer = self.renderer else { return }
                self.bind(to: window, renderer: renderer)
                self.onMembershipChange?()
            }
        }
        if let current, let existing = Self.scenes.object(forKey: current) {
            currentScene = existing
            return existing
        }

        // A newly detached window continues from the old group's last frame.
        let created = MoonlitRenderer.Scene(renderer: renderer, copying: currentScene)
        if let current { Self.scenes.setObject(created, forKey: current) }
        currentScene = created
        return created
    }
}
