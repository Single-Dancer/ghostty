import Foundation
import GhosttyKit
import SwiftUI

extension Ghostty {
    struct ChildExitedMessage {
        enum Level {
            case success, error
        }
        private let abnormalRuntime: Double?
        let level: Level

        init(_ message: ghostty_surface_message_childexited_s, threshold abnormalCommandExitRuntime: Duration) {
            // See: Surface.zig/childExited
            // If our runtime was below some threshold then we assume that this
            // was an abnormal exit and we show an error message.
            if abnormalCommandExitRuntime >= .milliseconds(message.timetime_ms) {
                level = .error
                abnormalRuntime = Double(message.timetime_ms)
            } else {
                level = Int(message.exit_code) == Int(EXIT_SUCCESS) ? .success : .error
                abnormalRuntime = nil
            }
        }

        var text: String {
            guard let abnormalRuntime else {
                return localized("Process exited. Press any key to close the terminal.")
            }
            let measure = Measurement(value: abnormalRuntime, unit: UnitDuration.milliseconds)
            let formatter = MeasurementFormatter()
            formatter.unitOptions = abnormalRuntime > 1000 ? .naturalScale : .providedUnit
            formatter.locale = InterfaceLanguage.current.locale
            return localized("Process exited after **`\(formatter.string(from: measure))`**. Press any key to close the terminal.")
        }
    }
}
