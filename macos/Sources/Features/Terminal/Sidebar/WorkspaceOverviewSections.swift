import SwiftUI

extension WorkspaceOverview {
    enum Section: CaseIterable {
        case sessions, board, inbox, results, usage, history

        func available(hidden: Bool) -> Bool { !hidden || (self != .results && self != .usage && self != .history) }

        var title: String {
            switch self {
            case .sessions: return localized("Sessions")
            case .board: return localized("Task Board")
            case .inbox: return localized("Notifications")
            case .results: return localized("Task Results")
            case .usage: return localized("Usage")
            case .history: return localized("Task History")
            }
        }
    }
}

struct WorkspaceOverviewSections: View {
    @Binding var section: WorkspaceOverview.Section
    let hidden: Bool
    let unread: Int
    let width: CGFloat

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if width >= 720 {
                picker.pickerStyle(.segmented).fixedSize()
            }
            HStack(spacing: 6) {
                picker.pickerStyle(.menu).frame(maxWidth: 168)
                if unread > 0 {
                    Button { section = .inbox } label: {
                        Label("\(unread)", systemImage: "bell.fill").monospacedDigit()
                    }
                    .buttonStyle(.feedback)
                    .hidden(when: section == .inbox)
                    .accessibilityLabel(localized("Notifications, \(unread) unread"))
                }
            }
        }
    }

    private var picker: some View {
        Picker("All Agents", selection: $section) {
            ForEach(WorkspaceOverview.Section.allCases.filter { $0.available(hidden: hidden) }, id: \.self) { item in
                let count = item == .inbox && unread > 0 ? " (\(unread))" : ""
                Text(verbatim: item.title + count).tag(item)
            }
        }
        .labelsHidden()
    }
}
