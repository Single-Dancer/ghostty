import AppKit
import SwiftUI

extension TerminalController {
    func toggleCommandTimeline() {
        if let panel = sidebar.timeline {
            panel.close()
            return
        }
        guard let view = focusedSurface, window?.attachedSheet == nil else { return }
        let source = CommandTimelineSource(view, owner: self)
        guard source.current else { return }
        commandPaletteIsShowing = false
        sidebar.showsDisplayOptions = false
        sidebar.timeline = CommandTimeline(source: source)
        // Stop key delivery to the PTY while the search field is mounting.
        window?.makeFirstResponder(nil)
    }
}

extension TerminalWindow {
    func installTimelineClock(_ model: TerminalSidebarModel) {
        guard styleMask.contains(.titled), !(self is HiddenTitlebarTerminalWindow) else { return }
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        accessory.view = TitlebarButtonsHostingView(rootView: TimelineClock(model: model, size: model.windowSize).interfaceLanguage())
        addTitlebarAccessoryViewController(accessory)
        accessory.view.translatesAutoresizingMaskIntoConstraints = false
    }

    func handleTimelineKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, attachedSheet == nil,
              let panel = terminalController?.sidebar.timeline, panel.source.current,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              (firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
        // AppKit shares its field editor with the tab title and other inputs.
        // The window itself has focus until the timeline search field mounts.
        let navigating = firstResponder === self || (panel.searchFocused && firstResponder is NSTextView)
        switch event.keyCode {
        case Ghostty.Input.Key.escape.keyCode:
            guard navigating || firstResponder is Ghostty.SurfaceView else { return false }
            if panel.confirmingCopy { panel.cancelAction() } else { panel.close() }
        case Ghostty.Input.Key.arrowDown.keyCode, Ghostty.Input.Key.arrowUp.keyCode:
            guard navigating else { return false }
            panel.move(by: event.keyCode == Ghostty.Input.Key.arrowDown.keyCode ? 1 : -1)
        case Ghostty.Input.Key.enter.keyCode:
            guard navigating else { return false }
            panel.move(by: 0)
        default: return false
        }
        consumeShortcutPress(event)
        return true
    }
}
