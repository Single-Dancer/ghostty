import AppKit
import Combine
import os
import SwiftUI

/// The UI language is independent of the locale inherited by terminal programs.
enum InterfaceLanguage: String, CaseIterable {
    case system
    case english = "en"
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"

    private static let preferenceKey = "InterfaceLanguage"

    static func selection(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .system
    }

    func save(to defaults: UserDefaults) {
        if self == .system {
            defaults.removeObject(forKey: Self.preferenceKey)
        } else {
            defaults.set(rawValue, forKey: Self.preferenceKey)
        }
    }

    @MainActor private static var appKitOverride = AppKitLanguageOverride()

    /// AppKit builds its own menu items and panels using the process language.
    /// Keep this override out of persistent Apple preferences and the shell environment.
    @MainActor
    func applyToAppKit(in defaults: UserDefaults) {
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        guard Self.appKitOverride.apply(self, to: &arguments) else { return }
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    func resolved(preferences: [String]) -> Self {
        guard self == .system else { return self }
        let supported = Self.allCases.filter { $0 != .system }.map(\.rawValue)
        let match = Bundle.preferredLocalizations(from: supported, forPreferences: preferences)
        return match.first.flatMap(Self.init(rawValue:)) ?? .english
    }

    static var current: Self { InterfaceLanguageStore.shared.current }
    static var resources: Bundle { InterfaceLanguageStore.shared.resources }

    var bundle: Bundle {
        guard let url = Bundle.main.url(forResource: rawValue, withExtension: "lproj"),
              let bundle = Bundle(url: url) else {
            Ghostty.logger.error("Missing interface localization: \(self.rawValue)")
            return .main
        }
        return bundle
    }

    var locale: Locale { Locale(identifier: rawValue) }

    var titleKey: String {
        switch self {
        case .system: return "Follow System"
        case .english: return "English"
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁體中文"
        }
    }
}

/// The argument domain is shared by the whole process, including named suites.
/// On return to Follow System, restore only the override Ghostty still owns.
struct AppKitLanguageOverride {
    private var installed: (original: Any?, languages: [String])?

    mutating func apply(_ language: InterfaceLanguage, to arguments: inout [String: Any]) -> Bool {
        let key = "AppleLanguages"
        let previous = arguments[key] as? [String]
        if let installed, previous == installed.languages {
            arguments[key] = installed.original
        }
        installed = nil
        if language != .system {
            let languages = [language.rawValue]
            installed = (arguments[key], languages)
            arguments[key] = languages
        }
        return previous != arguments[key] as? [String]
    }
}

/// The UI changes on the main thread. Background work such as Git previews can
/// also look up messages, so publish the language and bundle as one snapshot.
/// Views displaying preformatted strings observe this store directly because
/// SwiftUI only tracks the locale for its own localized keys.
final class InterfaceLanguageStore: ObservableObject {
    static let shared = InterfaceLanguageStore(defaults: .ghostty, appKitDefaults: .standard)
    let objectWillChange = ObservableObjectPublisher()
    let didChange = PassthroughSubject<Void, Never>()

    private let defaults: UserDefaults
    private let appKitDefaults: UserDefaults?
    private let systemLanguages: () -> [String]
    private var languageObservation: AnyCancellable?
    private let active: OSAllocatedUnfairLock<(language: InterfaceLanguage, bundle: Bundle)>

    var selection: InterfaceLanguage { .selection(in: defaults) }
    var current: InterfaceLanguage { active.withLock { $0.language } }
    var resources: Bundle { active.withLock { $0.bundle } }

    convenience init(defaults: UserDefaults, systemLanguages: [String]) {
        self.init(defaults: defaults, systemLanguages: { systemLanguages })
    }

    init(
        defaults: UserDefaults,
        appKitDefaults: UserDefaults? = nil,
        systemLanguages: @escaping () -> [String] = { Locale.preferredLanguages },
        notifications: NotificationCenter = .default
    ) {
        self.defaults = defaults
        self.appKitDefaults = appKitDefaults
        self.systemLanguages = systemLanguages
        let initial = InterfaceLanguage.selection(in: defaults).resolved(preferences: systemLanguages())
        active = OSAllocatedUnfairLock(initialState: (initial, initial.bundle))

        // A change to the preferred languages may leave regional settings intact.
        // Check again when returning from System Settings in that case.
        languageObservation = notifications.publisher(for: NSLocale.currentLocaleDidChangeNotification)
            .merge(with: notifications.publisher(for: NSApplication.didBecomeActiveNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.selection == .system else { return }
                    self.update(.system)
                }
            }
    }

    @MainActor
    func select(_ selection: InterfaceLanguage) {
        selection.save(to: defaults)
        if let appKitDefaults { selection.applyToAppKit(in: appKitDefaults) }
        update(selection)
    }

    @MainActor
    private func update(_ selection: InterfaceLanguage) {
        let language = selection.resolved(preferences: systemLanguages())
        guard language != current else { return }
        let bundle = language.bundle
        objectWillChange.send()
        active.withLock { $0 = (language, bundle) }
        didChange.send()
    }

    /// AppKit properties need an initial value and subsequent updates.
    @MainActor
    func observe(_ update: @escaping () -> Void) -> AnyCancellable {
        update()
        return didChange.sink(receiveValue: update)
    }
}

/// Change the environment in place. Replacing the view identity here would
/// discard active fields, sheets and the AppKit views backing live terminals.
private struct InterfaceLocale: ViewModifier {
    @ObservedObject private var language = InterfaceLanguageStore.shared

    func body(content: Content) -> some View {
        content.environment(\.locale, language.current.locale)
    }
}

extension View {
    func interfaceLanguage() -> some View {
        modifier(InterfaceLocale())
    }
}

func localized(_ key: String.LocalizationValue) -> String {
    String(localized: key, bundle: InterfaceLanguage.resources)
}
