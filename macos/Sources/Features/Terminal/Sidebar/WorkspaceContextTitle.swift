import SwiftUI

extension TerminalWindow {
    func installWorkspaceContext(_ model: TerminalSidebarModel) {
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        let title = WorkspaceContextTitle(model: model, tab: model.current)
        accessory.view = NSHostingView(rootView: title)
        addTitlebarAccessoryViewController(accessory)
        accessory.view.translatesAutoresizingMaskIntoConstraints = false
        workspaceContextView = accessory.view
        syncWindowTitleAppearance()
    }
}

private struct WorkspaceContextTitle: View {
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject var tab: TerminalSidebarTab
    @State private var width: CGFloat?

    var body: some View {
        // Only the selected tab has a populated sidebar. Remove the observer
        // and all path text when entering the privacy-sensitive overview.
        if model.isVisible, !model.usesGlass, model.mode == .workspace, !model.tabs.isEmpty,
           !model.showsAgentOverview, let location = tab.location {
            WorkspaceContextFields(location: location, tab: tab, width: availableWidth)
                .id(location)
                .padding(.trailing, 12)
                .frame(maxWidth: availableWidth, alignment: .trailing)
                .frame(height: titleHeight)
                .onAppear { width = tab.window?.frame.width }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
                    guard let window = note.object as? NSWindow, window === tab.window else { return }
                    width = window.frame.width
                }
        }
    }

    private var availableWidth: CGFloat {
        let reserved = model.isAvailable ? TerminalDisplayOptions.accessoryWidth : 0
        let windowWidth = max(0, (width ?? tab.window?.frame.width ?? 0) - reserved)
        // Keep room for the window controls, proxy icon and a short task title.
        return min(680, max(0, windowWidth - 164), windowWidth * 0.65)
    }

    private var titleHeight: CGFloat {
        if #available(macOS 26.0, *) { return 32 }
        return 28
    }
}

struct WorkspaceContextFields: View {
    let location: WorkspaceSessionLocation
    let tab: TerminalSidebarTab
    let width: CGFloat
    var compactPath = false
    @State private var git: WorkspaceGitContext.State = .plain
    @State private var refresh = 0

    var body: some View {
        HStack(spacing: width < 320 ? 9 : compactPath ? 26 : 14) {
            if let directory = location.directory {
                if case .repository(let context) = git {
                    if width >= 180 {
                        let path = pathLabel(directory)
                        field("folder", text: path).truncationMode(.head)
                    }
                    field("arrow.triangle.branch", text: context.head.label)
                        .foregroundStyle(.primary)
                    if width >= 245 {
                        field("square.stack.3d.up", text: treeLabel(context))
                    }
                } else {
                    field("folder", text: compactPath ? pathLabel(directory) : WorkspaceSessionLocation.shortPath(directory))
                        .truncationMode(.head)
                    if git == .unavailable { Text("Git 信息不可用") }
                }
            } else {
                Text(location.pending ? "等待启动" : "未上报目录")
            }
        }
        .font(.system(size: compactPath ? 13 : 12))
        .foregroundStyle(compactPath ? .primary : .secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .help(details)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: details))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard let window = note.object as? NSWindow, window === tab.window else { return }
            refresh += 1
        }
        .task(id: refresh) {
            guard let path = location.directory else { return }
            // Don't start Git processes for tabs merely passed through with the keyboard.
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch { return }
            await WorkspaceGitContext.observe(at: path) { value in
                guard !Task.isCancelled else { return }
                git = value
            }
        }
    }

    private func pathLabel(_ directory: String) -> String {
        if compactPath || width < 320 { return (directory as NSString).lastPathComponent }
        return WorkspaceSessionLocation.shortPath(directory)
    }

    private func treeLabel(_ context: WorkspaceGitContext) -> String {
        guard context.linked else { return "主工作树" }
        let name = context.root.lastPathComponent
        return width < 320 ? name : "工作树 · \(name)"
    }

    private func field(_ symbol: String, text: String) -> some View {
        HStack(spacing: compactPath && width >= 320 ? 9 : 5) {
            Image(systemName: symbol)
            Text(verbatim: text)
        }
    }

    private var details: String {
        guard let directory = location.directory else {
            return location.pending ? "会话等待启动" : "当前终端未上报工作目录"
        }
        var lines = ["当前目录  \(directory)"]
        if case .repository(let context) = git {
            let label = context.linked ? "独立工作树" : "主工作树"
            lines += ["本机 Git  \(context.head.label)", "\(label)  \(context.root.path)"]
        } else if git == .unavailable {
            lines.append("无法读取当前目录的 Git 信息")
        }
        return lines.joined(separator: "\n")
    }
}
