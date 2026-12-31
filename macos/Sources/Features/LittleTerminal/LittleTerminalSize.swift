import GhosttyKit

/// The first dimension in `little-terminal-size` follows the longer display axis.
struct LittleTerminalSize {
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

    func calculate(screenDimensions: CGSize) -> CGSize {
        let landscape = screenDimensions.width >= screenDimensions.height
        let width = landscape ? primary : secondary
        let height = landscape ? secondary : primary
        return CGSize(
            width: width?.toPixels(parentDimension: screenDimensions.width) ?? (landscape ? 800 : 400),
            height: height?.toPixels(parentDimension: screenDimensions.height) ?? (landscape ? 400 : 800)
        )
    }
}
