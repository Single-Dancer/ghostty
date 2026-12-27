import SwiftUI

/// Titles and ranks can change while Return is still bound to the palette.
/// Resolve the action from the current rows, never from its previous index.
struct CommandPaletteSelection {
    private(set) var id: CommandOption.ID?

    func option(in matches: [CommandOption]) -> CommandOption? {
        guard let id else { return nil }
        return matches.first { $0.id == id }
    }

    mutating func queryChanged(_ query: String, matches: [CommandOption]) {
        id = query.isEmpty ? nil : matches.first?.id
    }

    mutating func reconcile(with matches: [CommandOption]) {
        if option(in: matches) == nil { id = nil }
    }

    mutating func move(_ direction: MoveCommandDirection, in matches: [CommandOption]) {
        guard !matches.isEmpty else { return }
        let index = matches.firstIndex { $0.id == id }
        switch direction {
        case .up:
            let previous = (index ?? 0) - 1
            id = previous < 0 ? matches.last?.id : matches[previous].id
        case .down:
            let next = (index ?? -1) + 1
            id = next == matches.count ? matches.first?.id : matches[next].id
        default:
            break
        }
    }
}
