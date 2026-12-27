import Foundation
import GhosttyKit

extension Ghostty {
    /// `ghostty_command_s`
    struct Command: Sendable, Hashable {
        /// The title of the command.
        let title: String

        /// Human-friendly description of what this command will do.
        let description: String

        /// The full action that must be performed to invoke this command.
        let action: String

        /// Only the key portion of the action so you can compare action types, e.g. `goto_split`
        /// instead of `goto_split:left`.
        let actionKey: String

        // Compare the full entry. A custom command can reuse a built-in title or action.
        private static let builtins = Set(Config(config: ghostty_config_new()).commandPaletteEntries)
        var isBuiltin: Bool { Self.builtins.contains(self) }

        func paletteText(in bundle: Bundle) -> (title: String, description: String) {
            guard isBuiltin else { return (title, description) }
            return (
                bundle.localizedString(forKey: title, value: nil, table: nil),
                bundle.localizedString(forKey: description, value: nil, table: nil)
            )
        }

        /// True if this can be performed on this target.
        var isSupported: Bool {
            !Self.unsupportedActionKeys.contains(actionKey)
        }

        /// Unsupported action keys, because they either don't make sense in the context of our
        /// target platform or they just aren't implemented yet.
        static let unsupportedActionKeys: [String] = [
            "toggle_tab_overview",
            "toggle_window_decorations",
            "prompt_window_title",
            "show_gtk_inspector",
        ]

        init(cValue: ghostty_command_s) {
            self.title = String(cString: cValue.title)
            self.description = String(cString: cValue.description)
            self.action = String(cString: cValue.action)
            self.actionKey = String(cString: cValue.action_key)
        }
    }
}
