import AppKit
import Testing
@testable import Ghostty

@MainActor
struct NativeMenuLanguageTests {
    @MainActor
    private final class HistoryDelegate: NSObject, NSWindowDelegate {
        let manager: ExpiringUndoManager

        init(language: InterfaceLanguageStore) {
            manager = ExpiringUndoManager(language: language)
            super.init()
        }

        func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { manager }
    }

    private func makeWindow() -> TerminalWindow {
        let window = TerminalWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    @Test func undoTitlesFollowLanguageDuringWindowValidation() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let language = InterfaceLanguageStore(defaults: defaults, systemLanguages: ["en"])
        let history = HistoryDelegate(language: language)
        let window = makeWindow()
        window.delegate = history
        defer { withExtendedLifetime(history) { window.close() } }

        let menu = NSMenu()
        let undo = menu.addItem(withTitle: "Undo", action: #selector(AppDelegate.undo(_:)), keyEquivalent: "z")
        let redo = menu.addItem(withTitle: "Redo", action: #selector(AppDelegate.redo(_:)), keyEquivalent: "Z")
        undo.target = window
        redo.target = window
        let manager = history.manager
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: history) { [weak manager] target in
            manager?.registerUndo(withTarget: target) { _ in }
        }
        manager.setActionName(key: "New Tab")
        manager.endUndoGrouping()

        menu.update()
        #expect(undo.title == "Undo New Tab")
        language.select(.traditionalChinese)
        menu.update()
        #expect(undo.title == "還原新增標籤頁")
        #expect(redo.title == "重做")
        manager.undo()
        menu.update()
        #expect(undo.title == "還原")
        #expect(redo.title == "重做新增標籤頁")
        language.select(.simplifiedChinese)
        menu.update()
        #expect(redo.title == "重做新建标签页")
    }

    @Test func tabValidationReplacesStaleTitlesUsingTargetWindowState() {
        let window = makeWindow()
        defer { window.close() }
        let menu = NSMenu()
        let bar = menu.addItem(withTitle: "Stale", action: #selector(NSWindow.toggleTabBar(_:)), keyEquivalent: "")
        let overview = menu.addItem(withTitle: "Stale", action: #selector(NSWindow.toggleTabOverview(_:)), keyEquivalent: "")
        bar.target = window
        overview.target = window
        menu.update()

        func title(_ key: String) -> String {
            InterfaceLanguage.resources.localizedString(forKey: key, value: key, table: "SystemMenu")
        }
        #expect(bar.title == title(window.tabGroup?.isTabBarVisible == true ? "Hide Tab Bar" : "Show Tab Bar"))
        #expect(overview.title == title(window.tabGroup?.isOverviewVisible == true ? "Exit Tab Overview" : "Show All Tabs"))
        let initialTitle = bar.title
        window.toggleTabBar(nil)
        menu.update()
        #expect(bar.title != initialTitle)
        window.toggleTabBar(nil)
        menu.update()
        #expect(bar.title == initialTitle)
    }

    @Test func tabContextMenuKeepsTargetsShortcutsAndUserTitles() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let language = InterfaceLanguageStore(defaults: defaults, systemLanguages: ["en"])
        let controller = InterfaceLanguageMenu(store: language)
        let window = makeWindow()
        defer { window.close() }
        let menu = NSMenu()
        let actions = [
            #selector(NSWindow.performClose(_:)),
            NSSelectorFromString("performCloseOtherTabs:"),
            #selector(NSWindow.moveTabToNewWindow(_:)),
            #selector(NSWindow.toggleTabOverview(_:)),
            #selector(NSWindow.makeKeyAndOrderFront(_:))
        ]
        for action in actions {
            menu.addItem(withTitle: "Close Tab", action: action, keyEquivalent: "w").target = window
        }

        language.select(.traditionalChinese)
        controller.localizeTabContextMenu(menu, for: window)
        #expect(menu.items.map(\.title) == ["關閉標籤頁", "關閉其他標籤頁", "將標籤頁移到新視窗", "顯示所有標籤頁", "Close Tab"])
        language.select(.english)
        controller.localizeTabContextMenu(menu, for: window)
        #expect(menu.items.map(\.title) == ["Close Tab", "Close Other Tabs", "Move Tab to New Window", "Show All Tabs", "Close Tab"])
        #expect(menu.items.compactMap(\.action) == actions)
        #expect(menu.items.allSatisfy { $0.target === window && $0.keyEquivalent == "w" })
    }
}
