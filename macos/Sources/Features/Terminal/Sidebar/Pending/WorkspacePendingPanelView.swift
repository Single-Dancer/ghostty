import SwiftUI

extension Color {
    // Secondary labels lose contrast when glass also dims an inactive panel.
    static var pendingDetail: Color { .primary.opacity(0.8) }
}

func pendingPanelText(_ key: String.LocalizationValue) -> String {
    String(localized: key, table: "PendingPanel", bundle: InterfaceLanguage.resources)
}

extension WorkspacePendingPanelState {
    static let rowHeight: CGFloat = 63
    static let previewHeight: CGFloat = 188
    static let messageHeight: CGFloat = 44

    var idealHeight: CGFloat {
        let list = rows.isEmpty ? 116 : CGFloat(min(rows.count, 6)) * Self.rowHeight + 8
        let preview = previewID == nil ? 0 : Self.previewHeight
        return 51 + list + 86 + preview + (message == nil ? 0 : Self.messageHeight)
    }
}

struct WorkspacePendingPanelView: View {
    @ObservedObject var panel: WorkspacePendingPanel
    @ObservedObject private var language = InterfaceLanguageStore.shared
    private var state: WorkspacePendingPanelState { panel.state }
    private var center: WorkspacePendingCenter { .shared }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let message = state.message {
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: WorkspacePendingPanelState.messageHeight)
            }
            if state.rows.isEmpty {
                empty
            } else {
                list
            }
            footer
        }
        .buttonStyle(.feedback)
        .lineLimit(1)
    }

    private var header: some View {
        HStack(spacing: 9) {
            if state.showingSnoozed {
                Button(action: panel.toggleSnoozed) {
                    Image(systemName: "chevron.left").frame(width: 20, height: 28)
                }
                .accessibilityLabel(localized("Back"))
            }
            Text(state.showingSnoozed ? pendingPanelText("Snoozed") : localized("Pending"))
                .font(.system(size: 17.5, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if !state.rows.isEmpty {
                Text(verbatim: String(state.rows.count))
                    .font(.system(size: 12.5, weight: .semibold))
                    .padding(.horizontal, 7)
                    .frame(minWidth: 23, minHeight: 19)
                    .background(.primary.opacity(0.12), in: Capsule())
            }
            Spacer(minLength: 0)
            if state.rows.contains(where: \.isPrivate) {
                Image(systemName: "eye.slash")
                    .foregroundStyle(Color.pendingDetail)
                    .accessibilityLabel(pendingPanelText("Terminal output hidden"))
                    .help(pendingPanelText("Terminal output hidden"))
            }
            Button(action: center.showSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(pendingPanelText("Pending Settings"))
            .accessibilityIdentifier("WorkspacePendingSettings")
            .help(pendingPanelText("Pending Settings"))
        }
        .padding(.leading, 21)
        .padding(.trailing, 12)
        .frame(height: 51)
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image(systemName: state.showingSnoozed ? "clock" : "checkmark.circle")
                .foregroundStyle(.mint)
                .font(.system(size: 29))
                .accessibilityHidden(true)
            Text(state.showingSnoozed ? pendingPanelText("No Snoozed Sessions") : pendingPanelText("Nothing Pending"))
                .foregroundStyle(Color.pendingDetail)
                .font(.system(size: 14.5, weight: .medium))
                .accessibilityIdentifier("WorkspacePendingEmpty")
        }
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                TimelineView(.everyMinute) { _ in
                    let state = panel.state
                    // The initial timeline entry is rounded down to the last
                    // wall-clock minute, even if the panel just opened.
                    let now = Date()
                    VStack(spacing: 0) {
                        ForEach(Array(state.rows.enumerated()), id: \.element.id) { index, row in
                            let selected = state.selectedID == row.id
                            WorkspacePendingPanelRow(
                                row: row,
                                now: now,
                                selected: selected,
                                divider: index > 0 && !selected && state.rows[index - 1].id != state.selectedID,
                                preview: selected && state.previewID != nil,
                                output: selected ? state.output : nil,
                                closePreview: panel.togglePreview
                            )
                            .id(row.id)
                        }
                    }
                    .padding(.horizontal, 9)
                }
            }
            .padding(.bottom, 8)
            .onChange(of: state.selectedID) { if let id = $0 { proxy.scrollTo(id) } }
            .onChange(of: state.previewID) { _ in
                if let id = state.selectedID { proxy.scrollTo(id) }
            }
            .onChange(of: state.rows.map(\.id)) { _ in
                if let id = state.selectedID { proxy.scrollTo(id) }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                statistics(icons: true)
                statistics(icons: false)
            }
            .frame(height: 40)
            Divider()
            HStack(spacing: 10) {
                Button(action: center.showOverview) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            Image(systemName: "square.grid.2x2")
                            Text(pendingPanelText("Window Overview"))
                            Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(Color.pendingDetail)
                        }
                        Text(pendingPanelText("Window Overview"))
                        Image(systemName: "square.grid.2x2")
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(height: 32)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(pendingPanelText("Window Overview"))
                .accessibilityIdentifier("WorkspacePendingOverview")
                .help(pendingPanelText("Window Overview"))
                Spacer(minLength: 0)
                if let row = state.selected {
                    if !row.isPrivate {
                        let open = state.previewID != nil
                        let title = open ? pendingPanelText("Hide") : localized("Preview")
                        Button(action: panel.togglePreview) {
                            ZStack {
                                shortcut(pendingPanelText("Space"), localized("Preview")).hidden(when: open)
                                shortcut("esc", pendingPanelText("Hide")).hidden(when: !open)
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel(title)
                        .help(title)
                    }
                    Button { center.visit(row) } label: {
                        shortcut(nil, pendingPanelText("Jump"))
                    }
                    .accessibilityLabel(pendingPanelText("Jump"))
                    .help(pendingPanelText("Jump"))
                }
            }
            .frame(height: 42)
        }
        .padding(.horizontal, 20)
        .frame(height: 86, alignment: .top)
    }

    private func statistics(icons: Bool) -> some View {
        let snapshot = state.snapshot
        return HStack(spacing: 5) {
            count(localized("Running"), snapshot.running, icons ? "circle.dotted" : nil, .cyan)
            Spacer(minLength: 0)
            count(localized("Done"), snapshot.completed, icons ? "checkmark.circle" : nil, .mint)
            Spacer(minLength: 0)
            Button(action: panel.toggleSnoozed) {
                HStack(spacing: 5) {
                    count(pendingPanelText("Snoozed"), snapshot.snoozed.count, icons ? "clock" : nil, Color.pendingDetail)
                    Image(systemName: state.showingSnoozed ? "chevron.left" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.pendingDetail)
                }
                .frame(height: 33)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("WorkspacePendingSnoozed")
            .accessibilityLabel(state.showingSnoozed ? localized("Back") : pendingPanelText("Snoozed"))
            .accessibilityValue(String(snapshot.snoozed.count))
        }
    }

    private func count(_ label: String, _ value: Int, _ icon: String?, _ color: Color) -> some View {
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).foregroundStyle(color) }
            Text(label).foregroundStyle(Color.pendingDetail)
            Text(verbatim: String(value)).fontWeight(.semibold).monospacedDigit().fixedSize()
        }
        .font(.system(size: 12.5, weight: .medium))
        .accessibilityElement(children: .combine)
    }

    private func shortcut(_ key: String?, _ title: String) -> some View {
        HStack(spacing: 5) {
            Group {
                if let key { Text(key) } else { Image(systemName: "return") }
            }
            .font(.system(size: 10.5, weight: .medium))
            .padding(.horizontal, 5)
            .frame(minWidth: 22, minHeight: 18)
            .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
            .fixedSize()
            Text(title).font(.system(size: 11.5)).foregroundStyle(Color.pendingDetail)
        }
        .frame(height: 30)
        .contentShape(Rectangle())
    }
}
