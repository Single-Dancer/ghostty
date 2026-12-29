import XCTest

final class GhosttyLocalServicesTests: GhosttyCustomConfigCase {
    @MainActor private func launch(_ mode: String) throws -> XCUIApplication {
        try updateConfig("""
        window-save-state = never
        macos-titlebar-style = native
        command = /bin/zsh -f
        """)
        let app = try ghosttyApplication(defaultsSuite: UUID().uuidString)
        app.launchArguments += ["-TerminalSidebarMode", mode]
        app.launch()
        XCTAssertTrue(app.groups["Terminal pane"].firstMatch.waitForExistence(timeout: 5))
        return app
    }

    @MainActor func testSearchDoesNotReachTheUnderlyingTerminal() throws {
        let app = try launch("workspace")
        let entry = app.buttons["WorkspaceLocalServices"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        app.typeText("echo DRAFT")
        entry.click()
        let search = app.textFields["WorkspaceServiceSearch"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.click()
        search.typeText("no-service-with-this-name")
        XCTAssertTrue(app.buttons["Clear Filters"].firstMatch.waitForExistence(timeout: 3))
        XCTAssertFalse(app.textViews.matching(NSPredicate(format: "value CONTAINS 'DRAFT'")).firstMatch.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(search.waitForNonExistence(timeout: 3))
        let terminal = app.textViews.element(matching: NSPredicate(format: "value CONTAINS 'DRAFT'"))
        XCTAssertTrue(terminal.waitForExistence(timeout: 3))
        XCTAssertFalse((terminal.value as? String)?.contains("no-service-with-this-name") == true)
    }

    @MainActor func testLightWindowHasNoServicesEntry() throws {
        let app = try launch("light")
        XCTAssertFalse(app.buttons["WorkspaceLocalServices"].firstMatch.exists)
        XCTAssertFalse(app.buttons["WorkspaceServiceDisclosure"].firstMatch.exists)
    }
}
