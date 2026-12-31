import SwiftUI

extension TerminalWindow {
    func installDisplayOptions(_ model: TerminalSidebarModel, store: TerminalThemeStore) {
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        let controls = TitlebarButtonsHostingView(rootView: TerminalDisplayOptions(model: model, store: store))
        controls.buttonCount = 2
        accessory.view = controls
        addTitlebarAccessoryViewController(accessory)
        accessory.view.translatesAutoresizingMaskIntoConstraints = false
        displayOptionsView = accessory.view
    }
}

/// Let AppKit drag the window through the padding of a leading-aligned accessory.
final class TitlebarButtonsHostingView<Content: View>: NonDraggableHostingView<Content> {
    var buttonCount = 1

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let size = TerminalDisplayOptions.buttonSize
        let stride = size.width + TerminalDisplayOptions.buttonSpacing
        for index in 0..<buttonCount {
            let offset = CGFloat(index) * stride
            let x = userInterfaceLayoutDirection == .rightToLeft ? bounds.maxX - offset - size.width : bounds.minX + offset
            let origin = NSPoint(x: x, y: bounds.midY - size.height / 2)
            if NSRect(origin: origin, size: size).contains(local) { return super.hitTest(point) }
        }
        return nil
    }
}

struct TerminalDisplayOptions: View {
    @ObservedObject private var language = InterfaceLanguageStore.shared
    static let buttonSize = CGSize(width: WorkspaceMetrics.buttonSide, height: WorkspaceMetrics.buttonSide)
    static let buttonSpacing: CGFloat = 6
    static let buttonRadius: CGFloat = 9
    private static let buttonsWidth = 2 * buttonSize.width + buttonSpacing
    static let accessoryWidth: CGFloat = {
        if #available(macOS 26.0, *) { return buttonsWidth + 19 }
        return buttonsWidth + 10
    }()
    @ObservedObject var model: TerminalSidebarModel
    @ObservedObject var store: TerminalThemeStore

    var body: some View {
        HStack(spacing: Self.buttonSpacing) {
            let action = model.isVisible ? localized("Hide Sidebar") : localized("Show Sidebar")
            Button { model.current.window?.terminalController?.toggleTerminalSidebar(nil) } label: {
                Image(systemName: "sidebar.left")
                    .workspaceIconFrame()
            }
            .terminalToolbarControl(glass: store.selection == .liquidGlass)
            .help(action)
            .accessibilityLabel(action)
            .disabled(model.gitPreview != nil)

            displayOptionsButton
        }
        .font(.system(size: 14, weight: .medium))
        .focusable(false)
        .interfaceLanguage()
        .frame(width: Self.accessoryWidth, height: Self.titleHeight(for: store.selection), alignment: .leading)
    }

    private var displayOptionsButton: some View {
        Button { model.showsDisplayOptions.toggle() } label: {
            Image(systemName: "slider.horizontal.3")
                .workspaceIconFrame()
        }
        .terminalToolbarControl(glass: store.selection == .liquidGlass)
        .help(localized("Display Options (\(currentOptions))"))
        .accessibilityLabel("Display Options")
        .accessibilityValue(currentOptions)
        .popover(isPresented: isPresented, attachmentAnchor: popoverAnchor, arrowEdge: .top) {
            optionRows
                .onExitCommand { isPresented.wrappedValue = false }
                .interfaceLanguage()
        }
    }

    private var popoverAnchor: PopoverAttachmentAnchor {
        guard #available(macOS 26.0, *),
              let controls = model.current.window?.displayOptionsView,
              let window = controls.window, let screen = window.screen else {
            return .rect(.bounds)
        }
        // Other accessories, such as Reset Split Zoom, can move the buttons inward.
        let trailing = controls.convert(NSPoint(x: Self.buttonsWidth, y: controls.bounds.midY), to: nil)
        let clearance = screen.visibleFrame.maxX - window.convertPoint(toScreen: trailing).x
        guard clearance < 32 else { return .rect(.bounds) }

        // The leading half keeps the arrow clear of the pinned popover's corner.
        // Retain both vertical edges so AppKit can flip above the entire button.
        return .rect(.rect(CGRect(x: 0, y: 0, width: Self.buttonSize.width / 2, height: Self.buttonSize.height)))
    }

    var optionRows: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 0) {
            option("Mode", selection: sidebarMode) {
                Text("Compact").tag(TerminalSidebarMode.light)
                Text("Standard").tag(TerminalSidebarMode.workspace)
            }
            .help("Compact mode shows tabs. Standard mode groups sessions by project.")

            let tabs = option("Tabs", selection: tabPosition) {
                Text("Left Sidebar").tag(TerminalTabPosition.left)
                Text("Top Bar").tag(TerminalTabPosition.top)
            }
            if model.mode == .light {
                tabs
                    .padding(.top, 12)
                    .help("Show a list of tabs on the left or use the native tab bar at the top.")
            } else {
                // Keep both columns at their localized widths so the popover doesn't recenter.
                tabs.hidden().frame(height: 0)
            }

            if store.supportsLiquidGlass {
                option("Theme", selection: theme) {
                    ForEach(TerminalInterfaceTheme.allCases, id: \.self) { theme in
                        Text(LocalizedStringKey(theme.titleKey)).tag(theme)
                    }
                }
                .padding(.top, 12)
            }
        }
        .pickerStyle(.segmented)
        .fixedSize()
        .padding(16)
    }

    private func option<Value: Hashable, Content: View>(
        _ title: LocalizedStringKey,
        selection: Binding<Value>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        GridRow {
            Text(title)
                .fixedSize()
                .frame(minWidth: 54, alignment: .trailing)
                .gridColumnAlignment(.trailing)
                .accessibilityHidden(true)

            Picker(title, selection: selection, content: content)
                .labelsHidden()
                .frame(minWidth: 156, alignment: .leading)
                .fixedSize()
        }
    }

    static let glassTitleHeight: CGFloat = 40

    static func titleHeight(for theme: TerminalInterfaceTheme) -> CGFloat {
        if theme == .liquidGlass { return glassTitleHeight }
        if #available(macOS 26.0, *) { return 32 }
        return 28
    }

    private var currentOptions: String {
        let mode = model.mode == .light ? localized("Compact mode, tabs at the \(model.lightTabPosition.title)") : localized("Standard")
        return store.supportsLiquidGlass ? localized("\(mode), \(store.selection.title)") : mode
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
