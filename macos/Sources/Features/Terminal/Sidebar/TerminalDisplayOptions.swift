import SwiftUI

extension TerminalWindow {
    func installDisplayOptions(_ model: TerminalSidebarModel, store: TerminalThemeStore) {
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        accessory.view = NonDraggableHostingView(rootView: TerminalDisplayOptions(model: model, store: store))
        addTitlebarAccessoryViewController(accessory)
        accessory.view.translatesAutoresizingMaskIntoConstraints = false
        displayOptionsView = accessory.view
    }
}

struct TerminalDisplayOptions: View {
    static let accessoryWidth: CGFloat = 40
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject var store: TerminalThemeStore

    var body: some View {
        Button { model.showsDisplayOptions.toggle() } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 14, weight: .medium))
                .frame(width: 30, height: 25)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .modifier(TerminalPanelGlass(enabled: store.selection == .liquidGlass, cornerRadius: 9))
        .help("显示选项（\(currentOptions)）")
        .accessibilityLabel("显示选项")
        .accessibilityValue(currentOptions)
        .popover(isPresented: isPresented, arrowEdge: .top) {
            VStack(spacing: 12) {
                option("模式", selection: sidebarMode) {
                    Text("轻量模式").tag(TerminalSidebarMode.light)
                    Text("正常模式").tag(TerminalSidebarMode.workspace)
                }
                .help("轻量模式按标签页显示，正常模式按项目组织会话")
                if model.mode == .light {
                    option("标签位置", selection: tabPosition) {
                        Text("左侧列表").tag(TerminalTabPosition.left)
                        Text("顶部标签").tag(TerminalTabPosition.top)
                    }
                    .help("在左侧显示标签列表，或使用顶部原生标签栏")
                }
                if store.supportsLiquidGlass {
                    option("主题", selection: theme) {
                        ForEach(TerminalInterfaceTheme.allCases, id: \.self) { theme in
                            Text(verbatim: theme.title).tag(theme)
                        }
                    }
                }
            }
            .pickerStyle(.segmented)
            .padding(16)
            .onExitCommand { isPresented.wrappedValue = false }
        }
        .frame(width: Self.accessoryWidth, height: titleHeight, alignment: .leading)
    }

    // Reserve the same label column as the popover adds or removes the position row.
    private func option<Value: Hashable, Content: View>(
        _ title: LocalizedStringKey,
        selection: Binding<Value>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 54, alignment: .trailing).accessibilityHidden(true)
            Picker(title, selection: selection, content: content).labelsHidden().frame(width: 156)
        }
    }

    private var titleHeight: CGFloat {
        if #available(macOS 26.0, *) { return 32 }
        return 28
    }

    private var currentOptions: String {
        let mode = model.mode == .light ? "轻量模式，标签位于\(model.lightTabPosition.title)" : "正常模式"
        return store.supportsLiquidGlass ? "\(mode)，\(store.selection.title)" : mode
    }

    private var isPresented: Binding<Bool> {
        deferredBinding(get: { model.showsDisplayOptions }, set: { presented in
            if model.showsDisplayOptions != presented { model.showsDisplayOptions = presented }
        })
    }

    // Use the same commands as the View menu to update the whole tab group.
    var sidebarMode: Binding<TerminalSidebarMode> {
        deferredBinding(get: { model.mode }, set: { mode in
            let controller = model.current.window?.terminalController
            switch mode {
            case .light: controller?.showLightSidebar(nil)
            case .workspace: controller?.showProjectWorkspace(nil)
            }
        })
    }

    var tabPosition: Binding<TerminalTabPosition> {
        deferredBinding(get: { model.lightTabPosition }, set: { position in
            model.current.window?.terminalController?.setLightTabPosition(position)
        })
    }

    var theme: Binding<TerminalInterfaceTheme> {
        deferredBinding(get: { store.selection }, set: { store.select($0) })
    }

    private func deferredBinding<Value>(
        get: @escaping () -> Value,
        set: @escaping (Value) -> Void
    ) -> Binding<Value> {
        // Native pickers and popovers can write during SwiftUI's update pass.
        // Finish that pass before changing the titlebar and the other tabs.
        Binding(get: get, set: { value in
            DispatchQueue.main.async { set(value) }
        })
    }
}
