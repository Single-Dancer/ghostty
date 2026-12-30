import SwiftUI

struct WorkspacePendingPanelRow: View {
    let row: WorkspacePendingRow
    let now: Date
    let selected: Bool
    let divider: Bool
    let preview: Bool
    let output: String?
    let closePreview: () -> Void

    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var appearance
    private var center: WorkspacePendingCenter { .shared }

    var body: some View {
        VStack(spacing: 0) {
            Button { center.visit(row) } label: {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 33, height: 33)
                        .background(accent.opacity(0.13), in: Circle())
                        .accessibilityHidden(true)
                    labels
                }
                .padding(.leading, 11)
                .padding(.trailing, 13)
                .frame(height: WorkspacePendingPanelState.rowHeight - 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(FeedbackButtonStyle(cornerRadius: 14, showsHover: false))
            .accessibilityLabel(row.accessibilityLabel(at: now))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("WorkspacePendingSession")
            .overlay(alignment: .bottomTrailing) { actions }
            if preview && !row.isPrivate { terminal }
        }
        .background {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            let tint = selected ? Color.accentColor : Color.primary
            shape.fill(tint.opacity(selected ? 0.18 : hovered ? 0.06 : 0))
                .overlay(shape.strokeBorder(tint.opacity(selected ? (contrast == .increased ? 1 : 0.2) : 0), lineWidth: 1))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
        }
        .onHover { hovered = $0 }
        .padding(.vertical, 1)
        .overlay(alignment: .top) {
            if divider { Divider().padding(.leading, 50).padding(.trailing, 12) }
        }
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(verbatim: row.title).font(.system(size: 14, weight: .semibold)).truncationMode(.middle)
                Spacer(minLength: 0)
                Text(verbatim: row.timeLabel(at: now))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(Color.pendingDetail)
                    .fixedSize()
            }
            HStack(spacing: 5) {
                if !row.isPrivate {
                    ViewThatFits(in: .horizontal) {
                        if let project = row.project, !project.isEmpty {
                            HStack(spacing: 5) {
                                Text(verbatim: project)
                                    .truncationMode(.middle)
                                    .frame(idealWidth: 24, alignment: .leading)
                                Text(verbatim: "·")
                                Text(verbatim: row.tool).fixedSize()
                            }
                        }
                        Text(verbatim: row.tool)
                    }
                    Text(verbatim: "·")
                }
                Text(verbatim: row.statusLabel)
                    .foregroundStyle(contrast == .increased || appearance == .light ? Color.primary : accent)
                    .fontWeight(.medium)
                    .layoutPriority(2)
            }
            .font(.system(size: 12))
            .foregroundStyle(Color.pendingDetail)
            .padding(.trailing, 26)
        }
    }

    private var actions: some View {
        Menu {
            if row.isSnoozed {
                Button { center.resume(row) } label: {
                    Label(pendingPanelText("Resume Reminders"), systemImage: "bell")
                }
            } else {
                Section(pendingPanelText("Snooze Reminders")) {
                    ForEach(WorkspacePendingSnooze.allCases, id: \.self) { duration in
                        Button { center.snooze(row, for: duration) } label: {
                            Label(duration.label, systemImage: duration == .tomorrow ? "sunrise" : "clock")
                        }
                    }
                }
            }
            if row.kind == .failure {
                Divider()
                Button { center.ignoreFailure(row) } label: {
                    Label(pendingPanelText("Ignore This Failure"), systemImage: "xmark.circle")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(selected ? .primary : Color.pendingDetail)
                .frame(width: 26, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(pendingPanelText("More Actions"))
        .help(pendingPanelText("More Actions"))
        .opacity(selected || hovered ? 1 : 0.7)
        .padding(.bottom, 13)
        .padding(.trailing, 11)
    }

    private var terminal: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Label(pendingPanelText("Terminal Preview"), systemImage: "terminal")
                    .font(.system(size: 11.5, weight: .medium))
                Spacer()
                Button(action: closePreview) {
                    Image(systemName: "xmark").font(.caption2).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .accessibilityLabel(localized("Hide Preview"))
            }
            .foregroundStyle(Color.pendingDetail)
            .frame(height: 32)
            Divider()
            if let output, !output.isEmpty {
                ScrollView(.horizontal) {
                    Text(verbatim: output)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(8)
                        .truncationMode(.head)
                        .fixedSize()
                        .padding(.top, 7)
                        .accessibilityIdentifier("WorkspacePendingOutput")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                Text(pendingPanelText("Preview unavailable"))
                    .foregroundStyle(Color.pendingDetail)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 12)
        .background(.background.opacity(0.72), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 8)
        .padding(.bottom, 10)
        .frame(height: WorkspacePendingPanelState.previewHeight)
    }

    private var symbol: String {
        switch row.kind {
        case .approval: return "checkmark.shield"
        case .reply: return "ellipsis.bubble"
        case .failure: return "exclamationmark.triangle"
        }
    }

    private var accent: Color {
        switch row.kind {
        case .approval: return .orange
        case .reply: return .cyan
        case .failure: return .red
        }
    }
}

private extension WorkspacePendingSnooze {
    var label: String {
        switch self {
        case .fiveMinutes: return pendingPanelText("5 Minutes")
        case .fifteenMinutes: return pendingPanelText("15 Minutes")
        case .oneHour: return pendingPanelText("1 Hour")
        case .tomorrow: return pendingPanelText("Until Tomorrow")
        }
    }
}

extension WorkspacePendingRow {
    func accessibilityLabel(at now: Date) -> String {
        let metadata = isPrivate ? [title] : [title, project, tool].compactMap { $0 }
        return (metadata + [statusLabel, timeLabel(at: now)]).joined(separator: ", ")
    }

    var statusLabel: String {
        let status: String
        switch kind {
        case .approval: status = pendingPanelText("Awaiting Approval")
        case .reply: status = pendingPanelText("Awaiting Reply")
        case .failure: status = pendingPanelText("Failed")
        }
        guard let count = requestCount, count > 1 else { return status }
        return pendingPanelText("\(status) · \(count)")
    }

    func timeLabel(at now: Date) -> String {
        let locale = InterfaceLanguage.current.locale
        if let until {
            return until.formatted(.dateTime.month(.defaultDigits).day().hour().minute().locale(locale))
        }
        let minutes = Int(now.timeIntervalSince(since) / 60)
        guard minutes > 0 else { return pendingPanelText("Just now") }
        let duration = Duration.seconds(minutes * 60)
        return duration.formatted(.units(
            allowed: [.days, .hours, .minutes], width: .abbreviated,
            maximumUnitCount: 1, fractionalPart: .hide(rounded: .towardZero)
        ).locale(locale))
    }
}
