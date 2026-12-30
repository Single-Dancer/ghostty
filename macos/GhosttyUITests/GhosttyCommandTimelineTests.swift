import XCTest

final class GhosttyCommandTimelineTests: GhosttyCustomConfigCase {
    @MainActor private func launch(_ mode: String) throws -> XCUIApplication {
        try updateConfig("""
        window-save-state = never
        macos-titlebar-style = native
        command = /bin/zsh -f
        shell-integration = none
        """)
        let app = try ghosttyApplication(defaultsSuite: UUID().uuidString)
        app.launchArguments += ["-TerminalSidebarMode", mode, "-TerminalLightTabPosition", "top"]
        app.launch()
        XCTAssertTrue(app.groups["Terminal pane"].firstMatch.waitForExistence(timeout: 5))
        return app
    }

    @MainActor func testLightClockPreservesDraftAndConsumesReturn() throws {
        let app = try launch("light")
        app.typeText("echo DRAFT")
        let clock = app.buttons["CommandTimelineClock"].firstMatch
        XCTAssertTrue(clock.waitForExistence(timeout: 5))
        clock.click()
        let search = app.textFields["CommandTimelineSearch"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        app.typeText("unmatched")
        XCTAssertEqual(search.value as? String, "unmatched")
        app.typeKey(.enter, modifierFlags: [])
        XCTAssertTrue(search.exists)
        XCTAssertFalse(app.buttons["CommandTimelineAgent"].exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(search.waitForNonExistence(timeout: 3))
        app.typeText("-intact")
        let terminal = app.textViews.matching(NSPredicate(format: "value CONTAINS 'DRAFT-intact'")).firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 3))
        XCTAssertFalse((terminal.value as? String)?.contains("unmatched") == true)
    }

    @MainActor func testPaletteOpensWorkspaceTimeline() throws {
        let app = try launch("workspace")
        app.typeKey("p", modifierFlags: [.command, .shift])
        app.typeText("Command Timeline")
        let action = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Command Timeline'")).firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        action.click()
        let search = app.textFields["CommandTimelineSearch"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        app.buttons["CommandTimelineClock"].firstMatch.click()
        XCTAssertTrue(search.waitForNonExistence(timeout: 3))
    }
}
