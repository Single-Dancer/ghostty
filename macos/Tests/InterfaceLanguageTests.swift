import AppKit
import AppIntents
import Combine
import Testing
@testable import Ghostty

struct InterfaceLanguageTests {
    @Test(arguments: [
        (["zh-CN"], InterfaceLanguage.simplifiedChinese),
        (["zh-SG"], .simplifiedChinese),
        (["zh-Hant-HK"], .traditionalChinese),
        (["zh-TW"], .traditionalChinese),
        (["fr", "zh-HK"], .traditionalChinese),
        (["en-GB", "zh-Hans"], .english),
        (["ja-JP"], .english),
        ([], .english),
    ])
    func languagePriority(preferences: [String], expected: InterfaceLanguage) {
        #expect(InterfaceLanguage.system.resolved(preferences: preferences) == expected)
    }

    @Test func appKitLanguageRestoresOnlyItsOwnOverride() {
        var override = AppKitLanguageOverride()
        var arguments: [String: Any] = ["AppleLanguages": ["fr"], "OtherArgument": true]
        #expect(!override.apply(.system, to: &arguments))
        #expect(override.apply(.traditionalChinese, to: &arguments))
        #expect(arguments["AppleLanguages"] as? [String] == ["zh-Hant"])
        #expect(override.apply(.english, to: &arguments))
        arguments["OtherArgument"] = false
        #expect(override.apply(.system, to: &arguments))
        #expect(arguments["AppleLanguages"] as? [String] == ["fr"])
        #expect(arguments["OtherArgument"] as? Bool == false)

        arguments.removeValue(forKey: "AppleLanguages")
        #expect(override.apply(.simplifiedChinese, to: &arguments))
        #expect(override.apply(.system, to: &arguments))
        #expect(arguments["AppleLanguages"] == nil)

        #expect(override.apply(.english, to: &arguments))
        arguments["AppleLanguages"] = ["zh-TW"]
        #expect(!override.apply(.system, to: &arguments))
        #expect(arguments["AppleLanguages"] as? [String] == ["zh-TW"])
    }

    @MainActor
    @Test func followsLatestPreferencesOnlyWhenUsingSystemLanguage() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let notifications = NotificationCenter()
        var languages = ["en-GB"]
        let store = InterfaceLanguageStore(defaults: defaults, systemLanguages: { languages }, notifications: notifications)
        var changes: [InterfaceLanguage] = []
        let observation = store.observe { changes.append(store.current) }
        defer { observation.cancel() }

        func notify(_ name: Notification.Name) async {
            notifications.post(name: name, object: nil)
            // The store delivers locale changes on the main queue.
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        languages = ["zh-TW"]
        await notify(NSLocale.currentLocaleDidChangeNotification)
        #expect(store.current == .traditionalChinese)
        store.select(.english)
        languages = ["zh-CN"]
        await notify(NSLocale.currentLocaleDidChangeNotification)
        #expect(store.current == .english)
        store.select(.system)
        #expect(store.current == .simplifiedChinese)
        #expect(store.selection == .system)
        languages = ["fr", "zh-HK"]
        await notify(NSApplication.didBecomeActiveNotification)
        await notify(NSLocale.currentLocaleDidChangeNotification)
        #expect(changes == [.english, .traditionalChinese, .english, .simplifiedChinese, .traditionalChinese])
        #expect(defaults.persistentDomain(forName: suite)?.isEmpty != false)
    }

    @MainActor
    @Test func languageMenuChangesImmediatelyAndPersistsOnlyExplicitChoices() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = InterfaceLanguageStore(defaults: defaults, systemLanguages: ["zh-TW"])
        let controller = InterfaceLanguageMenu(store: store)
        let view = NSMenu()
        let anchor = view.addItem(withTitle: "Anchor", action: nil, keyEquivalent: "")
        controller.install(after: anchor)
        let menu = try #require(view.item(at: 1)?.submenu)
        let items = menu.items.filter { $0.representedObject is InterfaceLanguage }
        #expect(items.compactMap { $0.representedObject as? InterfaceLanguage } == InterfaceLanguage.allCases)
        #expect(items.filter { $0.state == .on } == [items[0]])
        #expect(InterfaceLanguage.selection(in: defaults) == .system)
        #expect(menu.items.count == InterfaceLanguage.allCases.count)
        for language in [InterfaceLanguage.traditionalChinese, .english, .simplifiedChinese, .system] {
            let item = try #require(items.first { $0.representedObject as? InterfaceLanguage == language })
            menu.performActionForItem(at: menu.index(of: item))
            #expect(items.filter { $0.state == .on } == [item])
            let next = InterfaceLanguage.selection(in: defaults)
            #expect(next == language)
            #expect(next.resolved(preferences: ["zh-TW"]) == (language == .system ? .traditionalChinese : language))
            let expected = language.resolved(preferences: ["zh-TW"]).bundle
            #expect(store.resources == expected)
            let title = String(localized: "Interface Language", bundle: expected)
            #expect(menu.title == title)
            #expect(view.item(at: 1)?.title == title)
            #expect(items[0].title == String(localized: "Follow System", bundle: expected))
        }
        #expect(defaults.persistentDomain(forName: suite)?.isEmpty != false)
    }

    @MainActor
    @Test func existingMenuItemsAndNativeCommandsUpdateInPlace() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        InterfaceLanguage.simplifiedChinese.save(to: defaults)
        let store = InterfaceLanguageStore(defaults: defaults, systemLanguages: ["en-GB"])
        let controller = InterfaceLanguageMenu(store: store)
        let main = NSMenu()
        let parent = main.addItem(withTitle: "View", action: nil, keyEquivalent: "")
        let view = NSMenu(title: "View")
        parent.submenu = view
        let newTab = view.addItem(withTitle: "New Tab", action: nil, keyEquivalent: "t")
        let window = view.addItem(withTitle: "New Tab", action: #selector(NSWindow.makeKeyAndOrderFront(_:)), keyEquivalent: "")
        controller.install(mainMenu: main)
        #expect(newTab.title == "新建标签页")
        #expect(window.title == "New Tab")

        let toggle = view.addItem(withTitle: "显示标签页栏", action: #selector(NSWindow.toggleTabBar(_:)), keyEquivalent: "")
        store.select(.system)
        #expect(store.current == .english)
        #expect(newTab.title == "New Tab")
        #expect(toggle.title == "Show Tab Bar")
        store.select(.traditionalChinese)
        #expect(parent.title == "顯示方式")
        #expect(view.title == parent.title)
        #expect(newTab.title == "新增標籤頁")
        #expect(toggle.title == "顯示標籤頁列")
        toggle.title = "Hide Tab Bar"
        #expect(toggle.title == "隱藏標籤頁列")
        #expect(window.title == "New Tab")
        #expect(view.item(at: 0) === newTab)
        #expect(newTab.keyEquivalent == "t")
        store.select(.english)
        #expect(toggle.title == "Hide Tab Bar")
    }

    @MainActor
    @Test func openAlertKeepsItsAccessoryAndButtonOrder() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = InterfaceLanguageStore(defaults: defaults, systemLanguages: ["zh-CN"])
        let sheet = LocalizedAlert(
            message: String(localized: "Rename Project", bundle: store.resources),
            detail: "/tmp/New Tab",
            buttons: ["OK", "Cancel"],
            language: store
        )
        let field = NSTextField(string: "Draft 项目")
        sheet.alert.accessoryView = field
        sheet.alert.window.initialFirstResponder = field
        sheet.alert.layout()
        let buttons = sheet.alert.buttons
        #expect(sheet.alert.messageText == "重命名项目")
        #expect(buttons.map(\.title) == ["好", "取消"])

        store.select(.english)
        #expect(sheet.alert.messageText == "Rename Project")
        #expect(sheet.alert.informativeText == "/tmp/New Tab")
        #expect(sheet.alert.buttons == buttons)
        #expect(buttons.map(\.title) == ["OK", "Cancel"])
        #expect(sheet.alert.accessoryView === field)
        #expect(sheet.alert.window.initialFirstResponder === field)
        #expect(field.stringValue == "Draft 项目")
    }

    @MainActor
    @Test func undoHistoryKeepsTheActionKeyAcrossLanguageChanges() {
        let manager = ExpiringUndoManager()
        let target = NSObject()
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: target) { _ in }
        manager.setActionName(key: "New Tab")
        manager.endUndoGrouping()

        #expect(manager.undoActionName == "New Tab")
        let bundle = InterfaceLanguage.traditionalChinese.bundle
        let action = bundle.localizedString(forKey: manager.undoActionName, value: nil, table: nil)
        #expect(String(localized: "Undo \(action)", bundle: bundle) == "還原新增標籤頁")
    }

    @Test func translationBundles() {
        for (language, viewMenu, title, position) in [
            (InterfaceLanguage.english, "View", "New Tab", "Tab 2 · Split 3"),
            (.simplifiedChinese, "显示", "新建标签页", "标签 2 · 分屏 3"),
            (.traditionalChinese, "顯示方式", "新增標籤頁", "標籤頁 2 · 分割窗格 3"),
        ] {
            let bundle = language.bundle
            #expect(String(localized: "View", bundle: bundle) == viewMenu)
            #expect(String(localized: "New Tab", bundle: bundle) == title)
            #expect(String(localized: "Tab \(2) · Split \(3)", bundle: bundle) == position)
            #expect(String(localized: "Missing \(42)", bundle: bundle) == "Missing 42")
        }
    }

    @Test func builtInPaletteTranslations() throws {
        let commands = try TemporaryConfig("").commandPaletteEntries.filter(\.isSupported)
        #expect(!commands.isEmpty)
        for language in [InterfaceLanguage.simplifiedChinese, .traditionalChinese] {
            let bundle = language.bundle
            for command in commands {
                let text = command.paletteText(in: bundle)
                if command.title != "Ghostty" {
                    #expect(text.title != command.title)
                }
                if !command.description.isEmpty {
                    #expect(text.description != command.description)
                }
            }
        }
    }

    @Test func commandTranslationsPreserveCustomEntriesAndSearch() throws {
        let config = try TemporaryConfig("command-palette-entry = title:New Tab,description:My command,action:new_tab")
        let commands = config.commandPaletteEntries.filter { $0.title == "New Tab" }
        let builtin = try #require(commands.first { $0.description != "My command" })
        let custom = try #require(commands.first { $0.description == "My command" })
        #expect(builtin.isBuiltin)
        #expect(!custom.isBuiltin)
        let bundle = InterfaceLanguage.simplifiedChinese.bundle
        let text = builtin.paletteText(in: bundle)
        #expect(text.title == "新建标签页")
        #expect(text.description != builtin.description)
        #expect(custom.paletteText(in: bundle).title == "New Tab")
        #expect(custom.paletteText(in: bundle).description == "My command")
        let option = CommandOption(id: .command(action: builtin.action, index: 0), title: text.title, originalTitle: builtin.title) {}
        #expect([option].filteredAndSorted(query: "标签") == [option])
        #expect([option].filteredAndSorted(query: "new tab") == [option])
    }

    @MainActor
    @Test(.enabled("Requires the Ghostty application host") { await NSApp?.delegate is AppDelegate })
    func shortcutsPreserveCustomTitlesAndDescriptionsThatMatchTranslationKeys() throws {
        guard #available(macOS 14.0, *) else { return }
        let config = try TemporaryConfig("command-palette-entry = title:New Tab,description:Copy,action:clear_screen")
        let custom = try #require(config.commandPaletteEntries.first { $0.title == "New Tab" && $0.description == "Copy" })
        let app = try #require(NSApp.delegate as? AppDelegate).ghostty
        let handle = try #require(app.app)
        var surfaceConfig = Ghostty.SurfaceConfiguration()
        surfaceConfig.workingDirectory = "/dev/null" // A placeholder surface starts no child process.
        let surface = Ghostty.SurfaceView(handle, baseConfig: surfaceConfig)
        let display = CommandEntity(custom, for: TerminalEntity(surface)).displayRepresentation
        #expect(String(localized: display.title) == "New Tab")
        #expect(display.subtitle.map { String(localized: $0) } == "Copy")
    }
}
