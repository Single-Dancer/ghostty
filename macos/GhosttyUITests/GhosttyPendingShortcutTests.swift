import XCTest

final class GhosttyPendingShortcutTests: GhosttyCustomConfigCase {
    @MainActor func testExistingBindingWinsAndAnAlternativeShortcutSurvivesRestart() throws {
        let app = try launch(mode: "workspace", extra: "keybind = super+alt+u=toggle_command_palette")
        let settings = app.buttons["WorkspacePendingSettings"]
        app.typeKey("u", modifierFlags: [.command, .option])
        let clear = app.buttons.containing(NSPredicate(format: "label CONTAINS[c] 'Clear Screen'")).firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 3))
        XCTAssertFalse(settings.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(clear.waitForNonExistence(timeout: 3))

        app.buttons["Pending, 0"].firstMatch.click()
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        settings.click()
        let preferences = app.windows["Pending Center Settings"]
        XCTAssertTrue(preferences.waitForExistence(timeout: 3))
        let recorder = preferences.buttons["WorkspacePendingShortcut.open"]
        XCTAssertTrue(recorder.waitForExistence(timeout: 3))
        recorder.click()
        app.typeKey("j", modifierFlags: [.command, .option])
        let warning = preferences.staticTexts.element(matching: NSPredicate(format: "value CONTAINS 'already in use'"))
        XCTAssertTrue(warning.waitForExistence(timeout: 3))
        recorder.click()
        app.typeKey("u", modifierFlags: [.command, .option, .shift])
        XCTAssertTrue(warning.waitForNonExistence(timeout: 3))
        preferences.buttons[XCUIIdentifierCloseWindow].click()
        XCTAssertTrue(preferences.waitForNonExistence(timeout: 3))

        app.terminate()
        app.launch()
        XCTAssertTrue(app.groups["Terminal pane"].firstMatch.waitForExistence(timeout: 5))
        app.typeKey("u", modifierFlags: [.command, .option, .shift])
        XCTAssertTrue(settings.waitForExistence(timeout: 3))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(settings.waitForNonExistence(timeout: 3))
    }

    @MainActor func testLightModeDoesNotHandlePendingShortcuts() throws {
        let app = try launch(mode: "light")
        app.typeKey("u", modifierFlags: [.command, .option])
        XCTAssertFalse(app.buttons["WorkspacePendingSettings"].waitForExistence(timeout: 1))
        XCTAssertFalse(app.buttons["Pending, 0"].firstMatch.exists)
    }

    @MainActor private func launch(mode: String, extra: String = "") throws -> XCUIApplication {
        try updateConfig("""
        window-save-state = never
        macos-titlebar-style = native
        \(extra)
        """)
        let suite = "GHOSTTY_PENDING_SHORTCUTS_\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let app = try ghosttyApplication(defaultsSuite: suite)
        app.launchArguments += ["-TerminalSidebarMode", mode, "-WorkspacePendingShowMenuBar", "NO"]
        app.launch()
        XCTAssertTrue(app.groups["Terminal pane"].firstMatch.waitForExistence(timeout: 5))
        return app
    }
}
