import GhosttyKit
import SwiftUI

/// Keep the split tree mounted when showing or hiding the sidebar. Only the
/// background's owner changes, so resizing the sidebar never moves the image.
struct TerminalWindowBackground: ViewModifier {
    let ghostty: Ghostty.App
    @ObservedObject var sidebar: TerminalSidebarModel

    func body(content: Content) -> some View {
        content.modifier(TerminalWallpaper(
            ghostty: ghostty,
            sidebarVisible: sidebar.isAvailable && sidebar.isPresented,
            glassWidth: sidebar.glassColumnWidth
        ))
    }
}

/// Window-level artwork also works in panels without a sidebar or workspace.
struct TerminalWallpaper: ViewModifier {
    @ObservedObject var ghostty: Ghostty.App
    var sidebarVisible = false
    var glassWidth: CGFloat = 0
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hidesImage = false
    @State private var moonlitSession = MoonlitWindowSession()
    @State private var movie: Ghostty.BackgroundImage?

    func body(content: Content) -> some View {
        let config = ghostty.config
        let image = config.backgroundImage ?? movie
        let mode = backgroundMode(for: image)
        let scale = displayScale
        content
            .environment(\.backgroundImageMode, mode)
            .task(id: ObjectIdentifier(config)) {
                movie = nil
                guard let loaded = await Ghostty.BackgroundImage.loadMovie(config: config),
                      !Task.isCancelled else { return }
                movie = loaded
            }
            // Only propagate a change to the split tree at the cutoff.
            .onGeometryChange(for: Bool.self) { geometry in
                image?.shouldHide(in: geometry.size, displayScale: scale) ?? false
            } action: { hidden in
                hidesImage = hidden
            }
            .background {
                if mode == GHOSTTY_BACKGROUND_IMAGE_WINDOW, let image {
                    wallpaper(image, config: config)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    private func backgroundMode(for background: Ghostty.BackgroundImage?) -> ghostty_background_image_mode_e {
        guard let background else { return GHOSTTY_BACKGROUND_IMAGE_SURFACE }
        if hidesImage { return GHOSTTY_BACKGROUND_IMAGE_HIDDEN }
        if background.movie != nil || background.hasMoonlitWind { return GHOSTTY_BACKGROUND_IMAGE_WINDOW }
        return sidebarVisible ? GHOSTTY_BACKGROUND_IMAGE_WINDOW : GHOSTTY_BACKGROUND_IMAGE_SURFACE
    }

    @ViewBuilder
    private func wallpaper(_ background: Ghostty.BackgroundImage, config: Ghostty.Config) -> some View {
        let scale = displayScale
        let opacity = config.backgroundOpacity
        // Values above 1 can boost the image, but uncovered margins should
        // retain the usual window opacity.
        let layerOpacity = min(1, opacity * max(1, background.opacity))
        let baseAlpha = layerOpacity > opacity ? opacity / layerOpacity : 1
        // OSC 11 can change the focused pane's color. Keep it local to that pane.
        let base = Color(nsColor: NSColor(config.backgroundColor).withAlphaComponent(baseAlpha))
        let image = Image(decorative: background.image, scale: 1)
        if background.hasMoonlitWind || (background.movie != nil && !reduceMotion) {
            GeometryReader { geometry in
                let frame = background.frame(in: geometry.size, displayScale: scale)
                base.padding(.leading, glassWidth)
                image.resizable()
                    .overlay {
                        if background.hasMoonlitWind {
                            // The animated sky begins just above the moon (186 of 992 points).
                            MoonlitWindView(reduceMotion: reduceMotion, session: moonlitSession)
                                .padding(.top, frame.height * (186.0 / 992.0))
                        } else if let asset = background.movie {
                            TerminalBackgroundMovie(asset: asset)
                                .id(ObjectIdentifier(asset))
                        }
                    }
                    .compositingGroup()
                    .opacity(min(1, background.opacity))
                    .frame(width: frame.width, height: frame.height)
                    .position(x: frame.midX, y: frame.midY)
            }
            .clipped()
            .opacity(layerOpacity)
        } else {
            Canvas { context, size in
                let bounds = CGRect(origin: .zero, size: size)
                // Leave the native glass underneath the sidebar visible.
                let terminal = bounds.divided(atDistance: glassWidth, from: .minXEdge).remainder
                context.fill(Path(terminal), with: .color(base))
                let frame = background.frame(in: size, displayScale: scale)
                context.opacity = min(1, background.opacity)
                if background.repeats && background.fit != .stretch {
                    let ratio = frame.width / CGFloat(background.image.width)
                    context.fill(Path(bounds), with: .tiledImage(image, origin: frame.origin, scale: ratio))
                } else {
                    context.draw(image, in: frame)
                }
            }
            .opacity(layerOpacity)
        }
    }
}
