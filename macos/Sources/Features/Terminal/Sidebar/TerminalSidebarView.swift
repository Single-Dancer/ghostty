import SwiftUI

struct TerminalSidebarView: View {
    @ObservedObject var model: TerminalSidebarModel

    var body: some View {
        if model.isVisible {
            VStack(spacing: 0) {
                if model.mode == .workspace {
                    TerminalWorkspaceView(model: model)
                } else {
                    tabList
                }
                if !model.tabs.isEmpty {
                    SidebarResourceBar()
                        .foregroundStyle(model.foreground.opacity(0.75))
                        .overlay(alignment: .top) {
                            model.foreground.opacity(0.12).frame(height: 1)
                        }
                }
            }
            .frame(width: model.contentWidth)
            .background(model.foreground.opacity(model.mode == .light ? 0.12 : 0.065))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(TerminalSidebarModel.inset)
            .background(model.background)
            .foregroundStyle(model.foreground)
        }
    }

    private var tabList: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                // Only the selected window has rows. Lay them out together so
                // the last tab has a real frame when AppKit switches windows.
                VStack(spacing: 4) {
                    ForEach(model.tabs) { tab in
                        SidebarTabRow(
                            tab: tab,
                            selected: tab === model.current,
                            foreground: model.foreground
                        )
                    }
                }
                .padding(.horizontal, 8)
            }
            .padding(.vertical, 8)
            .onAppear { proxy.scrollTo(model.current.id) }
            .onChange(of: model.tabs.map(\.id)) { ids in
                guard ids.contains(model.current.id) else { return }
                DispatchQueue.main.async { proxy.scrollTo(model.current.id) }
            }
            .contentShape(Rectangle())
            .contextMenu {
                Button("New Tab") { model.current.window?.terminalController?.newTab(nil) }
                Divider()
                Button("项目工作区") { model.current.window?.terminalController?.showProjectWorkspace(nil) }
                Button("Hide Sidebar") { model.current.window?.terminalController?.toggleTerminalSidebar(nil) }
            }
        }
    }
}

private struct SidebarTabRow: View {
    @ObservedObject var tab: TerminalSidebarTab
    let selected: Bool
    let foreground: Color
    @State private var hovered = false

    private var title: String {
        tab.title.isEmpty ? tab.directory ?? "Terminal" : tab.title
    }

    var body: some View {
        Button(action: tab.select) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .truncationMode(.middle)
                if let directory = tab.directory {
                    HStack(spacing: 5) {
                        Image(systemName: "folder")
                            .font(.system(size: 10))
                            .accessibilityHidden(true)
                        Text(verbatim: directory)
                            .font(.system(size: 11))
                    }
                    .foregroundStyle(foreground.opacity(0.7))
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 13)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                foreground.opacity(selected ? 0.13 : hovered ? 0.06 : 0),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
        .contextMenu {
            Button("Change Tab Title…", action: tab.rename)
            Divider()
            Button("Close Tab", action: tab.close)
        }
    }
}

struct SidebarResourceBar: View {
    @StateObject private var monitor = TerminalResourceMonitor.shared()

    var body: some View {
        let sample = monitor.sample
        Self.readings(cpu: sample.cpu, memory: sample.memory, disk: sample.disk)
    }

    static func readings(cpu: Int?, memory: UInt64?, disk: UInt64?) -> some View {
        HStack(spacing: 0) {
            reading("cpu", value: cpu.map { "\($0)%" } ?? "—", label: "CPU usage")
                .layoutPriority(1)
            Spacer(minLength: 3)
            reading("memorychip", value: TerminalResources.capacity(memory), label: "Memory used")
            Spacer(minLength: 3)
            reading("internaldrive", value: TerminalResources.capacity(disk), label: "Disk available")
        }
        .font(.system(size: 11, weight: .medium))
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, 7)
        .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
    }

    private static func reading(_ icon: String, value: String, label: String) -> some View {
        HStack(spacing: 2) {
            Image(systemName: icon).font(.system(size: 10))
            Text(verbatim: value)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .help("\(label): \(value)")
    }
}
