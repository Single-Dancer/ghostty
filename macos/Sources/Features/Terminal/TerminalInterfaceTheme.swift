import AppKit
import Combine

/// Window chrome only. The terminal's color scheme is owned by the Ghostty configuration.
enum TerminalInterfaceTheme: String, CaseIterable {
    case classic
    case liquidGlass

    var title: String {
        InterfaceLanguage.resources.localizedString(forKey: titleKey, value: nil, table: nil)
    }

    var titleKey: String {
        switch self {
        case .classic: return "Classic"
        case .liquidGlass: return "Liquid Glass"
        }
    }

    static var supportsLiquidGlass: Bool {
#if compiler(>=6.2)
        if #available(macOS 27.0, *) { return true }
#endif
        return false
    }
}

/// One preference for all windows, including those opened after a theme change.
@MainActor
final class TerminalThemeStore: NSObject, ObservableObject, NSMenuItemValidation {
    static let shared = TerminalThemeStore(defaults: .ghostty)
    private static let key = "TerminalInterfaceTheme"
    private let defaults: UserDefaults
    let supportsLiquidGlass: Bool
    @Published private(set) var selection: TerminalInterfaceTheme

    init(defaults: UserDefaults, supportsLiquidGlass: Bool = TerminalInterfaceTheme.supportsLiquidGlass) {
        self.defaults = defaults
        self.supportsLiquidGlass = supportsLiquidGlass
        // Preserve the saved preference when running on an older system or app version.
        let saved = defaults.string(forKey: Self.key).flatMap(TerminalInterfaceTheme.init(rawValue:))
        selection = supportsLiquidGlass ? saved ?? .liquidGlass : .classic
    }

    func select(_ theme: TerminalInterfaceTheme) {
        guard theme != selection, theme == .classic || supportsLiquidGlass else { return }
        defaults.set(theme.rawValue, forKey: Self.key)
        selection = theme
    }

    func installMenu(after anchor: NSMenuItem?) {
        guard let anchor, let menu = anchor.menu else { return }
        let themes = NSMenu(title: "Interface Theme")
        for theme in TerminalInterfaceTheme.allCases {
            let item = themes.addItem(withTitle: theme.titleKey, action: #selector(chooseTheme(_:)), keyEquivalent: "")
            item.representedObject = theme
            item.target = self
        }
        let index = menu.index(of: anchor) + 1
        let parent = menu.insertItem(withTitle: themes.title, action: nil, keyEquivalent: "", at: index)
        parent.submenu = themes
        InterfaceLanguageMenu.shared.register(parent)
    }

    @objc private func chooseTheme(_ item: NSMenuItem) {
        guard let theme = item.representedObject as? TerminalInterfaceTheme else { return }
        select(theme)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let theme = item.representedObject as? TerminalInterfaceTheme else { return false }
        item.state = selection == theme ? .on : .off
        return theme == .classic || supportsLiquidGlass
    }
}
