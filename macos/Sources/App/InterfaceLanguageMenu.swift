import AppKit
import Combine

/// Keep the original keys for the app's own menu items. Rebuilding the menus
/// would lose shortcut bindings, validation targets and AppKit's window list.
@MainActor
final class InterfaceLanguageMenu: NSObject {
    static let shared = InterfaceLanguageMenu(store: .shared)

    private let store: InterfaceLanguageStore
    private let titles = NSMapTable<NSMenuItem, NSString>.weakToStrongObjects()
    private var observation: AnyCancellable?
    private weak var mainMenu: NSMenu?
    private var menuObservers = Set<AnyCancellable>()

    init(store: InterfaceLanguageStore) {
        self.store = store
        super.init()
        observation = store.didChange.sink { [weak self] in self?.refresh() }
    }

    func install(mainMenu: NSMenu) {
        self.mainMenu = mainMenu
        menuObservers.removeAll()
        mainMenu.items.forEach(register)

        // AppKit inserts and validates its own commands lazily, even after a
        // menu starts tracking. Observe only the top-level application menus.
        let center = NotificationCenter.default
        for menu in mainMenu.items.compactMap(\.submenu) {
            center.publisher(for: NSMenu.didAddItemNotification, object: menu)
                .merge(with: center.publisher(for: NSMenu.didChangeItemNotification, object: menu))
                .sink { [weak self, weak menu] note in
                    guard let menu, let index = note.userInfo?["NSMenuItemIndex"] as? Int,
                          index >= 0, index < menu.numberOfItems, let item = menu.item(at: index) else { return }
                    self?.translateSystemItem(item)
                }
                .store(in: &menuObservers)
        }
    }

    func register(_ item: NSMenuItem) {
        guard !item.title.isEmpty, titles.object(forKey: item) == nil,
              item.action != #selector(NSWindow.makeKeyAndOrderFront(_:)) else { return }
        let key = item.title
        titles.setObject(key as NSString, forKey: item)
        translate(item, key: key)
        if let submenu = item.submenu, submenu !== NSApp.servicesMenu {
            submenu.items.forEach(register)
        }
    }

    private func translate(_ item: NSMenuItem, key: String) {
        let title = store.resources.localizedString(forKey: key, value: nil, table: nil)
        item.title = title
        item.submenu?.title = title
    }

    private func refresh() {
        for case let item as NSMenuItem in titles.keyEnumerator() {
            guard let key = titles.object(forKey: item) else { continue }
            translate(item, key: key as String)
        }
        for menu in mainMenu?.items.compactMap(\.submenu) ?? [] {
            menu.items.forEach(translateSystemItem)
        }
    }

    private func translateSystemItem(_ item: NSMenuItem) {
        guard !item.isSeparatorItem, titles.object(forKey: item) == nil,
              item.action != #selector(NSWindow.makeKeyAndOrderFront(_:)),
              let key = Self.systemKeys[item.title] else { return }
        setSystemTitle(item, key: key)
        item.submenu?.items.forEach(translateSystemItem)
    }

    private func setSystemTitle(_ item: NSMenuItem, key: String) {
        let title = store.resources.localizedString(forKey: key, value: key, table: "SystemMenu")
        if item.title != title { item.title = title }
    }

    func updateTabToggle(_ item: NSMenuItem, for window: NSWindow) {
        switch item.action {
        case #selector(NSWindow.toggleTabBar(_:)):
            setSystemTitle(item, key: window.tabGroup?.isTabBarVisible == true ? "Hide Tab Bar" : "Show Tab Bar")
        case #selector(NSWindow.toggleTabOverview(_:)):
            setSystemTitle(item, key: window.tabGroup?.isOverviewVisible == true ? "Exit Tab Overview" : "Show All Tabs")
        default:
            break
        }
    }

    func localizeTabContextMenu(_ menu: NSMenu, for window: NSWindow) {
        for item in menu.items {
            switch item.action {
            case #selector(NSWindow.performClose(_:)):
                translate(item, key: "Close Tab")
            case NSSelectorFromString("performCloseOtherTabs:"):
                translate(item, key: "Close Other Tabs")
            case #selector(NSWindow.moveTabToNewWindow(_:)):
                setSystemTitle(item, key: "Move Tab to New Window")
            default:
                updateTabToggle(item, for: item.target as? NSWindow ?? window)
            }
        }
    }

    // Match only known system labels, never user-provided titles or the Services menu.
    private static let systemKeys: [String: String] = {
        var keys: [String: String] = [:]
        for language in InterfaceLanguage.allCases where language != .system && language != .english {
            guard let url = language.bundle.url(forResource: "SystemMenu", withExtension: "strings") else {
                Ghostty.logger.error("Missing system menu labels for \(language.rawValue)")
                continue
            }
            do {
                let titles = try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: url))
                for (key, title) in titles {
                    keys[key] = key
                    keys[title] = key
                }
            } catch {
                Ghostty.logger.error("Cannot read system menu labels: \(error.localizedDescription)")
            }
        }
        return keys
    }()

    func install(after anchor: NSMenuItem?) {
        guard let anchor, let menu = anchor.menu else { return }
        let languages = NSMenu(title: "Interface Language")
        languages.autoenablesItems = false
        let selected = store.selection
        for language in InterfaceLanguage.allCases {
            let item = languages.addItem(withTitle: language.titleKey, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.state = language == selected ? .on : .off
            item.representedObject = language
        }
        let index = menu.index(of: anchor) + 1
        let parent = menu.insertItem(withTitle: languages.title, action: nil, keyEquivalent: "", at: index)
        parent.submenu = languages
        register(parent)
    }

    @objc private func selectLanguage(_ sender: NSMenuItem) {
        guard let language = sender.representedObject as? InterfaceLanguage else { return }
        for item in sender.menu?.items ?? [] where item.representedObject is InterfaceLanguage {
            item.state = item === sender ? .on : .off
        }
        store.select(language)
    }
}
