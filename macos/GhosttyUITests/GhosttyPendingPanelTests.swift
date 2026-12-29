import XCTest

final class GhosttyPendingPanelTests: GhosttyCustomConfigCase {
    @MainActor func testSidebarShortcutAndSnoozedListWithoutMenuBarItem() throws {
        let app = try launchWorkspace(menuBar: false)
        let sidebar = app.buttons["Pending, 0"].firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5))
        sidebar.click()
        let empty = app.staticTexts.element(matching: NSPredicate(format: "value == 'Nothing Pending'"))
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        app.buttons["WorkspacePendingSnoozed"].click()
        let snoozed = app.staticTexts.element(matching: NSPredicate(format: "value == 'No Snoozed Sessions'"))
        XCTAssertTrue(snoozed.waitForExistence(timeout: 3))
        app.buttons["Back"].firstMatch.click()
        XCTAssertTrue(empty.waitForExistence(timeout: 3))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(empty.waitForNonExistence(timeout: 3))

        app.typeKey("u", modifierFlags: [.command, .option])
        XCTAssertTrue(empty.waitForExistence(timeout: 3))
        for key in [XCUIKeyboardKey.downArrow, .upArrow, .space, .return] {
            app.typeKey(key, modifierFlags: [])
        }
        XCTAssertTrue(empty.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(empty.waitForNonExistence(timeout: 3))
    }

    @MainActor func testSettingsAndClickOutsideDismissThePanel() throws {
        let app = try launchWorkspace(menuBar: true)
        let terminal = app.groups["Terminal pane"].firstMatch
        app.typeKey("u", modifierFlags: [.command, .option])
        let settings = app.buttons["WorkspacePendingSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        terminal.coordinate(withNormalizedOffset: .init(dx: 0.25, dy: 0.75)).click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 3))

        app.typeKey("u", modifierFlags: [.command, .option])
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        settings.click()
        XCTAssertTrue(settings.waitForNonExistence(timeout: 3))
        XCTAssertTrue(app.windows["Pending Center Settings"].firstMatch.waitForExistence(timeout: 3))
    }

    @MainActor private func launchWorkspace(menuBar: Bool) throws -> XCUIApplication {
        try updateConfig("""
        window-save-state = never
        macos-titlebar-style = native
        """)
        let app = try ghosttyApplication(defaultsSuite: "GHOSTTY_PENDING_UI_TESTS")
        app.launchArguments += ["-TerminalSidebarMode", "workspace", "-WorkspacePendingShowMenuBar", menuBar ? "1" : "0"]
        app.launch()
        XCTAssertTrue(app.groups["Terminal pane"].firstMatch.waitForExistence(timeout: 5))
        return app
    }
}
