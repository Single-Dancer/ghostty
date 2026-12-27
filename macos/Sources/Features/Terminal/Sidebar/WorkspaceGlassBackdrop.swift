import AppKit

#if compiler(>=6.2)
/// A single pane of native glass extends behind the traffic lights. The terminal and
/// all hit testing stay in their original hosting view above this background.
@available(macOS 27.0, *)
final class WorkspaceGlassBackdrop: NSView {
    private let sidebar = NSGlassEffectView()
    private let tint = CALayer()
    private let title = CALayer()
    private let columnRule = CALayer()
    private let titleRule = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        sidebar.style = .regular
        sidebar.cornerRadius = 0
        addSubview(sidebar)
        layer?.addSublayer(tint)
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
        tint.frame = sidebar.frame
        title.frame = CGRect(x: sidebarWidth, y: top, width: width, height: titleHeight)
        columnRule.frame = CGRect(x: sidebarWidth, y: 0, width: pixel, height: bounds.height)
        titleRule.frame = CGRect(x: sidebarWidth, y: top, width: width, height: pixel)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // Glass loses its accent in inactive windows. Keep the labels readable
            // even against very light desktops without replacing the material.
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            tint.backgroundColor = dark
                ? NSColor(srgbRed: 0.065, green: 0.135, blue: 0.405, alpha: 0.64).cgColor
                : NSColor(srgbRed: 0.78, green: 0.85, blue: 1, alpha: 0.48).cgColor
            // Native titlebar labels follow the window appearance, which can be
            // configured independently of the terminal background.
            let matchesAppearance = background.isLightColor != dark
            let base = matchesAppearance ? background : NSColor.windowBackgroundColor
            let header = base.withAlphaComponent(max(0.86, background.alphaComponent))
            title.backgroundColor = header.blended(withFraction: 0.12, of: .systemIndigo)?.cgColor
            titleRule.backgroundColor = NSColor.separatorColor.cgColor
            columnRule.backgroundColor = NSColor.separatorColor.cgColor
        }
        CATransaction.commit()
    }
}
#endif
