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
