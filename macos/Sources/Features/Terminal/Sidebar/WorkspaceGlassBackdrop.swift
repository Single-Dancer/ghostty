import AppKit

#if compiler(>=6.2)
/// A single pane of native glass extends behind the traffic lights. The terminal and
/// all hit testing stay in their original hosting view above this background.
@available(macOS 27.0, *)
final class WorkspaceGlassBackdrop: NSView {
    private let sidebar = NSGlassEffectView()
    private let sidebarContrast = CALayer()
    private let title = CALayer()
    private let columnRule = CALayer()
    private let titleRule = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        sidebar.style = .regular
        sidebar.cornerRadius = 0
        addSubview(sidebar)
        // Shading beneath the glass leaves white labels washed out on bright desktops.
        sidebarContrast.zPosition = 1
        layer?.addSublayer(sidebarContrast)
        layer?.addSublayer(title)
        layer?.addSublayer(columnRule)
        layer?.addSublayer(titleRule)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        superview?.needsLayout = true
    }

    func update(sidebarWidth: CGFloat, titleHeight: CGFloat, background: NSColor, scale: CGFloat) {
        let pixel = 1 / scale
        let width = max(0, bounds.width - sidebarWidth)
        let top = bounds.maxY - titleHeight
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sidebar.frame = NSRect(x: 0, y: 0, width: sidebarWidth, height: bounds.height)
        sidebarContrast.frame = sidebar.frame
        title.frame = CGRect(x: sidebarWidth, y: top, width: width, height: titleHeight)
        columnRule.frame = CGRect(x: sidebarWidth, y: 0, width: pixel, height: bounds.height)
        titleRule.frame = CGRect(x: sidebarWidth, y: top, width: width, height: pixel)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let shade: NSColor = dark ? .black : .white
            sidebarContrast.backgroundColor = shade.withAlphaComponent(dark ? 0.6 : 0.3).cgColor
            // Native titlebar labels follow the window appearance, which can be
            // configured independently of the terminal background.
            let matchesAppearance = background.isLightColor != dark
            let base = matchesAppearance ? background : NSColor.windowBackgroundColor
            title.backgroundColor = base.withAlphaComponent(max(0.86, background.alphaComponent)).cgColor
            titleRule.backgroundColor = NSColor.separatorColor.cgColor
            columnRule.backgroundColor = NSColor.separatorColor.cgColor
        }
        CATransaction.commit()
    }
}
#endif
