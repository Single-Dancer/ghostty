import AppKit
import Combine

/// Keep the same sheet and field editor while another window changes the language.
@MainActor
struct LocalizedAlert {
    let alert: NSAlert
    private let observation: AnyCancellable

    init(
        message: @autoclosure @escaping () -> String,
        detail: @autoclosure @escaping () -> String = "",
        buttons: [String.LocalizationValue] = ["OK"],
        style: NSAlert.Style = .warning,
        language: InterfaceLanguageStore = .shared
    ) {
        let alert = NSAlert()
        self.alert = alert
        alert.alertStyle = style
        alert.messageText = message()
        alert.informativeText = detail()
        for key in buttons {
            alert.addButton(withTitle: String(localized: key, bundle: language.resources))
        }
        observation = language.didChange.sink {
            alert.messageText = message()
            alert.informativeText = detail()
            for (button, key) in zip(alert.buttons, buttons) {
                button.title = String(localized: key, bundle: language.resources)
            }
            alert.layout()
        }
    }

    func beginSheetModal(
        for window: NSWindow,
        completionHandler: ((NSApplication.ModalResponse) -> Void)? = nil
    ) {
        alert.beginSheetModal(for: window) { [observation] response in
            observation.cancel()
            completionHandler?(response)
        }
    }

    func beginSheetModal(for window: NSWindow) async -> NSApplication.ModalResponse {
        defer { observation.cancel() }
        return await alert.beginSheetModal(for: window)
    }

    func runModal() -> NSApplication.ModalResponse {
        defer { observation.cancel() }
        return alert.runModal()
    }
}

extension NSAlert {
    static func reviewWindowsAlert(
        messageText: String.LocalizationValue,
        informativeText: String.LocalizationValue = "If you don't review your windows, any running processes will be terminated",
        terminateNowButtonTitle: String.LocalizationValue = "Terminate Processes"
    ) -> LocalizedAlert {
        LocalizedAlert(
            message: localized(messageText),
            detail: localized(informativeText),
            buttons: ["Review Windows...", terminateNowButtonTitle, "Cancel"]
        )
    }
}
