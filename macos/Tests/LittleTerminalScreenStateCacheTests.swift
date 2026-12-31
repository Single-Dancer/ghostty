import Testing
import AppKit
@testable import Ghostty

struct LittleTerminalScreenStateCacheTests {
    private typealias DisplayEntry = LittleTerminalScreenStateCache.DisplayEntry

    private func entry(screenSize: CGSize, scale: CGFloat) -> DisplayEntry {
        DisplayEntry(
            frame: NSRect(x: 0, y: 0, width: screenSize.width, height: 400),
            screenSize: screenSize,
            scale: scale,
            lastSeen: Date(timeIntervalSince1970: 0))
    }

    @Test func validWhenGeometryMatches() {
        let entry = entry(screenSize: .init(width: 1920, height: 1080), scale: 2)
        let screen = MockSizedScreen(frame: .init(x: 0, y: 0, width: 1920, height: 1080), scale: 2)
        #expect(entry.isValid(for: screen))
    }

    /// A frame cached on a smaller display must not be reused when the same display
    /// reconnects at a larger resolution, otherwise the Little Terminal restores at a
    /// partial size instead of filling the screen.
    @Test func invalidWhenScreenGrows() {
        let entry = entry(screenSize: .init(width: 1512, height: 982), scale: 2)
        let screen = MockSizedScreen(frame: .init(x: 0, y: 0, width: 3440, height: 1440), scale: 2)
        #expect(!entry.isValid(for: screen))
    }

    @Test func invalidWhenScreenShrinks() {
        let entry = entry(screenSize: .init(width: 3440, height: 1440), scale: 2)
        let screen = MockSizedScreen(frame: .init(x: 0, y: 0, width: 1512, height: 982), scale: 2)
        #expect(!entry.isValid(for: screen))
    }

    @Test func invalidWhenScaleDiffers() {
        let entry = entry(screenSize: .init(width: 1920, height: 1080), scale: 1)
        let screen = MockSizedScreen(frame: .init(x: 0, y: 0, width: 1920, height: 1080), scale: 2)
        #expect(!entry.isValid(for: screen))
    }
}

/// Mock NSScreen exposing a fixed frame and backing scale factor.
private final class MockSizedScreen: NSScreen {
    private let mockFrame: NSRect
    private let mockScale: CGFloat

    init(frame: NSRect, scale: CGFloat) {
        self.mockFrame = frame
        self.mockScale = scale
        super.init()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var frame: NSRect { mockFrame }
    override var backingScaleFactor: CGFloat { mockScale }
}

struct LittleTerminalSizeTests {
    @Test func automaticSizeFitsLandscapePortraitAndNarrowDisplays() {
        let size = LittleTerminalSize()
        let cases: [(CGSize, CGSize)] = [
            (.init(width: 1440, height: 900), .init(width: 900, height: 675)),
            (.init(width: 3440, height: 1440), .init(width: 1440, height: 1080)),
            (.init(width: 768, height: 1024), .init(width: 576, height: 432)),
            (.init(width: 390, height: 844), .init(width: 320, height: 240)),
            (.init(width: 1512, height: 911), .init(width: 908, height: 681))
        ]
        for (screen, expected) in cases {
            #expect(size.calculate(screenDimensions: screen) == expected)
        }
    }

    @Test func singleDimensionDerivesTheOtherFromTheAspectRatio() {
        let size = LittleTerminalSize(primary: .percentage(50))
        #expect(size.calculate(screenDimensions: .init(width: 1600, height: 900)) == .init(width: 800, height: 600))
        #expect(size.calculate(screenDimensions: .init(width: 900, height: 1200)) == .init(width: 800, height: 600))
    }

    @Test func configuredDimensionsOnlyApplyBeforeTheFirstResize() {
        let size = LittleTerminalSize(primary: .pixels(800), secondary: .pixels(400))
        let screen = CGSize(width: 1600, height: 1000)
        #expect(size.calculate(screenDimensions: screen) == .init(width: 800, height: 400))
        #expect(size.calculate(screenDimensions: screen, remembered: .init(width: 960, height: 720))
                == .init(width: 960, height: 720))
        #expect(size.calculate(screenDimensions: screen, remembered: .init(width: 900, height: 420))
                == .init(width: 560, height: 420))
    }

    @Test func restoredSizeFitsBothTheLastFrameAndTheVisibleScreen() {
        let size = LittleTerminalSize()
        let screen = CGSize(width: 1260, height: 736)
        #expect(size.calculate(screenDimensions: screen, remembered: .init(width: 900, height: 420))
                == .init(width: 560, height: 420))
        #expect(size.calculate(screenDimensions: screen, remembered: .init(width: 1200, height: 900))
                == .init(width: 980, height: 735))
    }
}
