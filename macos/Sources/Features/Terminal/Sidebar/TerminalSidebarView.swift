import GhosttyKit
import SwiftUI

struct TerminalSidebarView: View {
    @ObservedObject var model: TerminalSidebarModel

    var body: some View {
        if model.isPresented {
            VStack(spacing: 0) {
                if let previous = model.returnTarget {
                    let inset = model.mode == .workspace ? model.workspaceRowInset : 8
                    Button { model.returnToSession(previous) } label: {
                        WorkspaceRowLabel(glass: model.usesGlass, icon: Image(systemName: "arrow.uturn.backward")) {
                            Text("Return to Previous Session").lineLimit(1)
                        }
                    }
                    .buttonStyle(FeedbackButtonStyle(color: model.foreground))
                    .focusable(false)
                    .padding(.horizontal, inset)
                    .help(previous.title)
                }
                if model.mode == .workspace {
                    TerminalWorkspaceView(model: model)
                        .modifier(TerminalEntrance.sidebar(animated: model.animatesWorkspaceEntrance))
                } else {
                    tabList
                        .modifier(TerminalEntrance.sidebar)
                }
                if !model.tabs.isEmpty {
                    SidebarResourceFooter(model: model, tab: model.current)
                        .frame(minHeight: model.usesGlass ? 52 : 25)
                        .foregroundStyle(model.foreground.opacity(model.usesGlass ? 0.9 : 0.75))
                        .overlay(alignment: .top) {
                            if model.usesGlass {
                                Divider().padding(.horizontal, 15)
                            } else {
                                model.foreground.opacity(0.12).frame(height: 1)
                            }
                        }
                }
            }
            .frame(width: model.contentWidth)
            .modifier(SidebarSurface(model: model))
            .overlay(alignment: .trailing) {
                TerminalSidebarDivider(model: model)
            }
            // The terminal's native view otherwise intercepts clicks on the dividing line.
            .zIndex(1)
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
                            model: model,
                            pending: tab.agents.filter { $0.workspaceAgent?.status.phase.needsResponse == true },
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
                Button("Project Workspace") { model.current.window?.terminalController?.showProjectWorkspace(nil) }
                Button("Hide Sidebar") { model.current.window?.terminalController?.toggleTerminalSidebar(nil) }
            }
        }
    }
}

private struct SidebarSurface: ViewModifier {
    @ObservedObject var model: TerminalSidebarModel
    @Environment(\.backgroundImageMode) private var backgroundImageMode

    func body(content: Content) -> some View {
        if model.usesGlass {
            // The window supplies one continuous material through the titlebar.
            content.padding(.top, 6)
        } else {
            content
                .background(model.foreground.opacity(model.mode == .light ? 0.12 : 0.065))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(TerminalSidebarModel.inset)
                .background(backgroundImageMode == GHOSTTY_BACKGROUND_IMAGE_WINDOW ? Color.clear : model.background)
        }
    }
}

/// Keep text, badges and focus changes instant. A faster exit keeps the pointer
/// from leaving a trail of highlighted rows during a quick sweep.
struct SidebarHighlightMotion: ViewModifier {
    private enum Level { case idle, hover, selected }
    let selected: Bool
    let hovered: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let level: Level = selected ? .selected : hovered ? .hover : .idle
        let duration = level == .idle ? 0.06 : 0.09
        content.animation(reduceMotion ? nil : .easeOut(duration: duration), value: level)
    }
}

struct GlassSidebarSelection: View {
    let selected: Bool
    let hovered: Bool
    @Environment(\.appearsActive) private var active
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let opacity = selected ? (active ? 0.16 : 0.12) : (hovered ? 0.09 : 0)
        shape.fill(Color.primary.opacity(opacity))
            .overlay {
                if selected {
                    shape.strokeBorder(Color.primary.opacity(contrast == .increased ? 0.75 : 0.16))
                }
            }
            .modifier(SidebarHighlightMotion(selected: selected, hovered: hovered))
    }
}

private struct SidebarTabRow: View {
    @Environment(\.workspaceMetrics) private var metrics
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @ObservedObject var tab: TerminalSidebarTab
    let model: TerminalSidebarModel
    let pending: [Ghostty.SurfaceView]
    let selected: Bool
    let foreground: Color
    @State private var hovered = false

    private var title: String {
        tab.title.isEmpty ? tab.directory ?? localized("Terminal") : tab.title
    }

    var body: some View {
        Button(action: tab.select) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .font(.system(size: metrics.labelSize - 1, weight: .medium))
                    .truncationMode(.middle)
                if let directory = tab.directory {
                    HStack(spacing: 5) {
                        Image(systemName: "folder")
                            .font(.system(size: metrics.labelSize - 4))
                            .accessibilityHidden(true)
                        Text(verbatim: directory)
                            .font(.system(size: metrics.labelSize - 3))
                    }
                    .foregroundStyle(foreground.opacity(0.7))
                }
            }
            .lineLimit(1)
            .padding(.leading, 13)
            .padding(.trailing, pending.isEmpty ? 13 : WorkspaceMetrics.buttonSide + 6)
            .frame(maxWidth: .infinity, minHeight: metrics.sessionHeight, alignment: .leading)
            .contentShape(Rectangle())
            .background {
                if model.usesGlass {
                    GlassSidebarSelection(selected: selected, hovered: hovered)
                } else {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(foreground.opacity(selected ? 0.13 : hovered ? 0.06 : 0))
                        .modifier(SidebarHighlightMotion(selected: selected, hovered: hovered))
                }
            }
        }
        .buttonStyle(FeedbackButtonStyle(cornerRadius: 9, showsHover: false, color: foreground))
        .focusable(false)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
        .overlay(alignment: .trailing) {
            if !pending.isEmpty {
                WorkspaceAgentLink(model: model, sessions: pending, compact: true)
                    .padding(.trailing, 4)
            }
        }
        .contextMenu {
            Button("Change Tab Title…", action: tab.rename)
            Divider()
            Button("Close Tab", action: tab.close)
        }
    }
}

/// A cached list keeps its geometry, but only the selected tab needs live samples.
private struct SidebarResourceFooter: View {
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject var tab: TerminalSidebarTab

    var body: some View {
        if !model.tabs.isEmpty {
            SidebarResourceBar(expanded: model.usesGlass && model.contentWidth >= 220)
        }
    }
}

struct SidebarResourceBar: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    @StateObject private var monitor = TerminalResourceMonitor.shared()
    var expanded = false

    var body: some View {
        let sample = monitor.sample
        Self.readings(cpu: sample.cpu, memory: sample.memory, disk: sample.disk, expanded: expanded)
    }

    static func readings(cpu: Int?, memory: UInt64?, disk: UInt64?, expanded: Bool = false) -> some View {
        HStack(spacing: 0) {
            reading("cpu", value: cpu.map { "\($0)%" } ?? "—", label: localized("CPU usage"), expanded: expanded)
                .layoutPriority(1)
            Spacer(minLength: 3)
            reading("memorychip", value: capacity(memory, expanded: expanded), label: localized("Memory used"), expanded: expanded)
            Spacer(minLength: 3)
            reading("internaldrive", value: capacity(disk, expanded: expanded), label: localized("Disk available"), expanded: expanded)
        }
        .font(.system(size: 11, weight: .medium))
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .padding(.horizontal, expanded ? 16 : 7)
        .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
    }

    private static func capacity(_ bytes: UInt64?, expanded: Bool) -> String {
        guard expanded, let bytes else { return TerminalResources.capacity(bytes) }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .memory)
    }

    private static func reading(_ icon: String, value: String, label: String, expanded: Bool) -> some View {
        HStack(spacing: expanded ? 5 : 2) {
            Image(systemName: icon).font(.system(size: expanded ? 12 : 10))
            Text(verbatim: value)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .help("\(label): \(value)")
    }
}
