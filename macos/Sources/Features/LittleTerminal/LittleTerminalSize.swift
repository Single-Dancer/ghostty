import GhosttyKit

/// The first dimension in `little-terminal-size` follows the longer display axis.
struct LittleTerminalSize {
    static let minimumSize = CGSize(width: 320, height: 180)

    let primary: Size?
    let secondary: Size?

    init(primary: Size? = nil, secondary: Size? = nil) {
        self.primary = primary
        self.secondary = secondary
    }

    init(from cStruct: ghostty_config_little_terminal_size_s) {
        self.primary = Size(from: cStruct.primary)
        self.secondary = Size(from: cStruct.secondary)
    }

    enum Size {
        case percentage(Float)
        case pixels(UInt32)

        init?(from cStruct: ghostty_little_terminal_size_s) {
            switch cStruct.tag {
            case GHOSTTY_LITTLE_TERMINAL_SIZE_NONE:
                return nil
            case GHOSTTY_LITTLE_TERMINAL_SIZE_PERCENTAGE:
                self = .percentage(cStruct.value.percentage)
            case GHOSTTY_LITTLE_TERMINAL_SIZE_PIXELS:
                self = .pixels(cStruct.value.pixels)
            default:
                assertionFailure()
                return nil
            }
        }

        func toPixels(parentDimension: CGFloat) -> CGFloat {
            switch self {
            case .percentage(let value):
                return parentDimension * CGFloat(value) / 100.0
            case .pixels(let value):
                return CGFloat(value)
            }
        }
    }

    func calculate(screenDimensions screen: CGSize, remembered: CGSize? = nil) -> CGSize {
        let landscape = screen.width >= screen.height
        let width = (landscape ? primary : secondary)?.toPixels(parentDimension: screen.width)
        let height = (landscape ? secondary : primary)?.toPixels(parentDimension: screen.height)

        // Round a single unit so the entire window stays exactly 4:3 in points.
        let capacity = min(screen.width / 4, screen.height / 3)
        let preferred: CGFloat
        if let remembered {
            preferred = min(remembered.width / 4, remembered.height / 3)
        } else if let width, let height {
            return CGSize(width: min(width, screen.width), height: min(height, screen.height))
        } else if let width {
            preferred = width / 4
        } else if let height {
            preferred = height / 3
        } else {
            preferred = capacity * 0.75
        }
        let minimum = max(Self.minimumSize.width / 4, Self.minimumSize.height / 3)
        let unit = min(capacity, max(minimum, preferred)).rounded(.down)
        return CGSize(width: unit * 4, height: unit * 3)
    }
}
