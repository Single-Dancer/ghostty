//
//  CommandPaletteTests.swift
//  GhosttyTests
//
//  Tests for command palette query filtering and match ranking.
//

import Testing
import SwiftUI
@testable import Ghostty

struct CommandPaletteFilterTests {
    private func option(
        title: String,
        subtitle: String? = nil,
        description: String? = nil,
        leadingColor: Color? = nil,
        sortKey: ObjectIdentifier? = nil
    ) -> CommandOption {
        CommandOption(
            id: .surface(UUID()),
            title: title,
            subtitle: subtitle,
            description: description,
            leadingColor: leadingColor,
            sortKey: sortKey
        ) {}
    }

    @Test func switchingLanguageKeepsTheOriginalAction() {
        let tab = CommandOption.ID.command(action: "close_tab:this", index: 0)
        let all = CommandOption.ID.command(action: "close_all_windows", index: 1)
        let chinese = [
            CommandOption(id: tab, title: "关闭标签页", originalTitle: "Close Tab") {},
            CommandOption(id: all, title: "关闭所有窗口", originalTitle: "Close All Windows") {},
        ]
        let english = [
            CommandOption(id: all, title: "Close All Windows") {},
            CommandOption(id: tab, title: "Close Tab") {},
        ]
        var selection = CommandPaletteSelection()
        selection.queryChanged("close", matches: chinese)
        #expect(selection.option(in: english)?.title == "Close Tab")
        selection.move(.down, in: english)
        #expect(selection.option(in: chinese)?.title == "关闭所有窗口")
    }

    @Test func disappearingCommandNeverFallsBackToAnotherAction() {
        let undo = option(title: "Undo")
        let redo = option(title: "Redo", description: "Restore an undone change")
        var selection = CommandPaletteSelection()
        selection.queryChanged("undo", matches: [undo, redo])
        selection.move(.down, in: [undo, redo])
        #expect(selection.option(in: [undo, redo]) == redo)
        #expect(selection.option(in: [undo]) == nil)
        selection.reconcile(with: [undo])
        #expect(selection.option(in: [undo, redo]) == nil)
        selection.move(.up, in: [undo])
        #expect(selection.option(in: [undo]) == undo)
        selection.queryChanged("", matches: [undo])
        #expect(selection.id == nil)
    }

    /// Title matches outrank subtitle matches, which outrank description
    /// matches. Options that don't match at all are dropped.
    @Test func textMatchTiers() {
        let byDescription = option(title: "Alpha", description: "make it fast")
        let bySubtitle = option(title: "Beta", subtitle: "fast scrolling")
        let byTitle = option(title: "Fast Redraw")
        let noMatch = option(title: "Quit")

        let results = [noMatch, byDescription, bySubtitle, byTitle]
            .filteredAndSorted(query: "fast")

        #expect(results == [byTitle, bySubtitle, byDescription])
    }

    /// Options with equal scores keep their original relative order.
    @Test func tiesPreserveOriginalOrder() {
        let first = option(title: "New Window")
        let second = option(title: "New Tab")

        #expect([first, second].filteredAndSorted(query: "new") == [first, second])
        #expect([second, first].filteredAndSorted(query: "new") == [second, first])
    }

    /// Equal titles use their sort keys independent of input order.
    @Test func equalTitlesUseSortKey() {
        let firstKey = NSObject()
        let secondKey = NSObject()
        let first = option(
            title: "Focus: Shell",
            subtitle: "/tmp",
            sortKey: ObjectIdentifier(firstKey)
        )
        let second = option(
            title: "Focus: Shell",
            subtitle: "/tmp",
            sortKey: ObjectIdentifier(secondKey)
        )

        let forward = sortedTerminalPaletteOptions([first, second])
        let reverse = sortedTerminalPaletteOptions([second, first])
        #expect(forward == reverse)
    }
}

@MainActor
@Suite(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
struct CommandPaletteInputTests {
    private final class TerminalInput: Ghostty.SurfaceView {
        var received: [NSEvent.EventType] = []
        override func keyDown(with event: NSEvent) { received.append(event.type) }
        override func keyUp(with event: NSEvent) { received.append(event.type) }
    }

    private func presentPalette(little: Bool) throws -> (BaseTerminalController, NSWindow, TerminalInput) {
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let controller: BaseTerminalController = little
            ? LittleTerminalController(app)
            : TerminalController(app, withSurfaceTree: .init())
        let frame = NSRect(x: 0, y: 0, width: 540, height: 300)
        let window: NSWindow = little
            ? LittleTerminalWindow(contentRect: frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            : TerminalWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.window = window
        // Use the real surface's responder and Command-key release monitor without starting a shell.
        var config = Ghostty.SurfaceConfiguration()
        config.workspaceSession.projectID = UUID()
        config.workingDirectory = "/dev/null"
        let input = TerminalInput(try #require(app.app), baseConfig: config)
        try #require(input.surface == nil)
        window.contentView?.addSubview(input)
        controller.focusedSurface = input
        try #require(window.makeFirstResponder(input))
        controller.toggleCommandPalette(nil)
        try #require(controller.commandPaletteIsShowing && window.firstResponder === input)
        return (controller, window, input)
    }

    private func escape(
        _ type: NSEvent.EventType, in window: NSWindow, repeating: Bool = false, flags: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
            isARepeat: repeating, keyCode: 53
        ))
    }

    @Test(arguments: [false, true], [false, true])
    func escapeConsumesTheEntirePressAcrossFocusChanges(little: Bool, queryFocused: Bool) throws {
        let (controller, window, input) = try presentPalette(little: little)
        defer { window.close() }
        if queryFocused {
            let field = NSTextField(frame: window.contentView?.bounds ?? .zero)
            window.contentView?.addSubview(field)
            try #require(window.makeFirstResponder(field))
            try #require(window.firstResponder is NSTextView)
        }

        window.sendEvent(try escape(.keyDown, in: window))
        #expect(!controller.commandPaletteIsShowing)
        try #require(window.makeFirstResponder(input))
        window.sendEvent(try escape(.keyDown, in: window, repeating: true))
        window.sendEvent(try escape(.keyUp, in: window))
        #expect(input.received.isEmpty)

        window.sendEvent(try escape(.keyDown, in: window))
        window.sendEvent(try escape(.keyDown, in: window, repeating: true))
        window.sendEvent(try escape(.keyUp, in: window))
        #expect(input.received == [.keyDown, .keyDown, .keyUp])
    }

    @Test(arguments: [false, true])
    func deferredQueryFocusRequiresAnOpenPalette(dismissImmediately: Bool) async throws {
        let (controller, window, input) = try presentPalette(little: false)
        defer { window.close() }
        let content = try #require(window.contentView)
        let host = NSHostingView(rootView: CommandPaletteView(
            isPresented: Binding(
                get: { controller.commandPaletteIsShowing },
                set: { controller.commandPaletteIsShowing = $0 }
            ),
            options: [CommandOption(id: .installUpdate, title: "Update") {}]
        ))
        host.frame = content.bounds
        content.addSubview(host)
        defer { host.removeFromSuperview() }
        content.layoutSubtreeIfNeeded()
        try #require(window.firstResponder === input)
        if dismissImmediately {
            window.sendEvent(try escape(.keyDown, in: window))
            window.sendEvent(try escape(.keyUp, in: window))
        }

        // Keep the query mounted until its queued focus request runs, as during dismissal.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        content.layoutSubtreeIfNeeded()
        #expect(controller.commandPaletteIsShowing == !dismissImmediately)
        #expect(input.received.isEmpty)
        if dismissImmediately {
            #expect(window.firstResponder === input)
        } else {
            #expect(window.firstResponder is NSTextView)
        }
    }

    @Test(arguments: [false, true])
    func escapeKeyEquivalentConsumesReleaseWithCommandHeld(little: Bool) throws {
        let (controller, window, input) = try presentPalette(little: little)
        defer { window.close() }
        try #require(window.performKeyEquivalent(with: try escape(.keyDown, in: window)))
        #expect(!controller.commandPaletteIsShowing)
        window.sendEvent(try escape(.keyDown, in: window, repeating: true, flags: .shift))
        // Holding Command when lifting Escape routes key-up through SurfaceView's local monitor.
        let release = try escape(.keyUp, in: window, flags: .command)
        NSApp.sendEvent(release)
        #expect(input.received.isEmpty)
        let target = try #require(window as? TerminalShortcutWindow)
        #expect(!target.consumeShortcutKeyContinuation(release))
    }

    @Test(arguments: [false, true])
    func escapeRespectsMarkedTextAndModifiers(little: Bool) throws {
        let (controller, window, input) = try presentPalette(little: little)
        defer { window.close() }
        input.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(input.hasMarkedText())
        window.sendEvent(try escape(.keyDown, in: window))
        window.sendEvent(try escape(.keyUp, in: window))
        input.unmarkText()
        window.sendEvent(try escape(.keyDown, in: window, flags: .shift))
        window.sendEvent(try escape(.keyUp, in: window, flags: .shift))
        #expect(controller.commandPaletteIsShowing)
        #expect(input.received == [.keyDown, .keyUp, .keyDown, .keyUp])
    }
}
