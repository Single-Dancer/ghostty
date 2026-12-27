import AppKit
import CoreText

/// Keep syntax work local to visible lines. File extensions disambiguate
/// comment delimiters without treating plain text as source code.
struct WorkspaceDiffStyle {
    static let tabColumns = 4
    let dark: Bool
    let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    let numberFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    let lineHeight: CGFloat = 21
    let inset: CGFloat = 8
    let advance: CGFloat
    let numberWidth: CGFloat
    let background: NSColor
    let text: NSColor
    let secondary: NSColor
    let added: NSColor
    let removed: NSColor
    let modified: NSColor

    private let syntax: NSRegularExpression?
    private let tokens: [NSColor]
    private let paragraph: NSParagraphStyle
    private let shapedLines = NSCache<NSString, CTLine>()

    init(filename: String, dark: Bool, rowCount: Int) {
        self.dark = dark
        advance = (" " as NSString).size(withAttributes: [.font: font]).width
        numberWidth = CGFloat(max(3, String(rowCount).count)) * 8 + 12
        background = dark ? NSColor(srgbRed: 0.118, green: 0.118, blue: 0.18, alpha: 1) : .white
        text = dark ? .init(white: 0.95, alpha: 1) : .init(white: 0.1, alpha: 1)
        secondary = dark ? .init(white: 0.76, alpha: 1) : .init(white: 0.31, alpha: 1)
        added = dark ? .init(srgbRed: 0.54, green: 0.94, blue: 0.59, alpha: 1) : .init(srgbRed: 0, green: 0.38, blue: 0.15, alpha: 1)
        removed = dark ? .init(srgbRed: 1, green: 0.65, blue: 0.69, alpha: 1) : .init(srgbRed: 0.66, green: 0.08, blue: 0.13, alpha: 1)
        modified = dark ? .init(srgbRed: 0.62, green: 0.8, blue: 1, alpha: 1) : .init(srgbRed: 0.07, green: 0.27, blue: 0.61, alpha: 1)
        tokens = dark ? [
            secondary,
            .init(srgbRed: 1, green: 0.76, blue: 0.6, alpha: 1),
            .init(srgbRed: 1, green: 0.72, blue: 0.92, alpha: 1),
            .init(srgbRed: 0.58, green: 0.93, blue: 0.88, alpha: 1),
            .init(srgbRed: 0.89, green: 0.82, blue: 1, alpha: 1),
        ] : [
            secondary,
            .init(srgbRed: 0.58, green: 0.18, blue: 0.06, alpha: 1),
            .init(srgbRed: 0.55, green: 0, blue: 0.39, alpha: 1),
            .init(srgbRed: 0.02, green: 0.31, blue: 0.35, alpha: 1),
            .init(srgbRed: 0.35, green: 0.13, blue: 0.56, alpha: 1),
        ]
        let style = NSMutableParagraphStyle()
        style.tabStops = []
        style.defaultTabInterval = CGFloat(Self.tabColumns) * advance
        style.baseWritingDirection = .leftToRight
        paragraph = style
        shapedLines.countLimit = 128
        syntax = Self.syntax(for: filename)
    }

    private static func syntax(for filename: String) -> NSRegularExpression? {
        let comments: String
        switch (filename as NSString).pathExtension.lowercased() {
        case "swift", "zig", "c", "h", "m", "mm", "cpp", "hpp", "cs", "java", "kt", "kts",
             "js", "jsx", "ts", "tsx", "go", "rs", "php", "dart", "scala", "css", "scss", "vue":
            comments = #"//.*|/\*.*?\*/"#
        case "py", "rb", "sh", "bash", "zsh", "fish", "toml", "yaml", "yml", "pl", "r":
            comments = "#.*"
        case "sql", "lua":
            comments = "--.*"
        case "json", "jsonl":
            comments = "(?!)"
        default:
            return nil
        }
        let strings = #""(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|`[^`]*`"#
        let keywords = #"\b(?:as|async|await|break|case|catch|class|const|continue|defer|def|default|do|else|enum|export|extends|false|final|fn|for|from|func|function|guard|if|import|in|init|interface|internal|is|let|mut|new|nil|null|override|private|protected|protocol|pub|public|return|self|static|struct|super|switch|throw|throws|true|try|type|var|void|while)\b"#
        let names = #"\b[A-Z]\w*\b|\b[a-z_]\w*(?=\()"#
        let numbers = #"\b\d+(?:\.\d+)?\b"#
        let pattern = [comments, strings, keywords, names, numbers].map { "(\($0))" }.joined(separator: "|")
        do {
            return try NSRegularExpression(pattern: pattern)
        } catch {
            assertionFailure("Invalid syntax pattern: \(error)")
            return nil
        }
    }

    func color(for kind: WorkspaceDiffRow.Kind) -> NSColor {
        switch kind {
        case .added: added
        case .deleted: removed
        case .modified: modified
        case .context: secondary
        }
    }

    func fill(for kind: WorkspaceDiffRow.Kind, split: Bool = false) -> NSColor {
        switch kind {
        case .added: .systemGreen
        case .deleted: split ? secondary : .systemRed
        case .modified: .systemBlue
        case .context: secondary
        }
    }

    func plain(_ text: String) -> NSMutableAttributedString {
        NSMutableAttributedString(string: displayText(text), attributes: [
            .font: font, .foregroundColor: self.text, .paragraphStyle: paragraph, .ligature: 0,
        ])
    }

    /// AppKit otherwise starts another line inside a single Git source row.
    /// One UTF-16 unit per marker keeps search and selection offsets intact.
    private func displayText(_ text: String) -> String {
        guard text.rangeOfCharacter(from: .newlines) != nil else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\r": result.append("␍")
            case "\u{2029}": result.append("¶")
            default: result.append(CharacterSet.newlines.contains(scalar) ? "↵" : scalar)
            }
        }
        return String(result)
    }

    // Cache geometry, never colors or selection state. NSString keys compare
    // exact UTF-16 code units, including decomposed accents and invisible text.
    func shaped(_ text: String) -> CTLine {
        let key = text as NSString
        if let line = shapedLines.object(forKey: key) { return line }
        let line = CTLineCreateWithAttributedString(plain(text))
        shapedLines.setObject(line, forKey: key)
        return line
    }

    func code(_ fragment: WorkspaceDiffFragment, line: WorkspaceDiffLine, kind: WorkspaceDiffRow.Kind) -> NSMutableAttributedString {
        let result = plain(fragment.text)
        if fragment.offset > 0, let tab = fragment.text.utf16.firstIndex(of: 9) {
            // Tabs in a substring still align to stops in the full line.
            let interval = paragraph.defaultTabInterval
            let first: CGFloat
            if line.text.utf8.count == line.text.utf16.count {
                first = interval - fragment.offset.truncatingRemainder(dividingBy: interval)
            } else {
                // CoreText can skip a stop very close to a wide glyph.
                // Reuse the actual first advance before resuming the grid.
                let index = fragment.range.location + tab.utf16Offset(in: fragment.text) + 1
                first = CTLineGetOffsetForStringIndex(shaped(line.text), index, nil) - fragment.offset
            }
            let adjusted = NSMutableParagraphStyle()
            adjusted.setParagraphStyle(paragraph)
            adjusted.tabStops = [NSTextTab(textAlignment: .left, location: first)]
            result.addAttribute(.paragraphStyle, value: adjusted, range: NSRange(location: 0, length: result.length))
        }
        for visible in fragment.visibleRanges {
            guard let local = fragment.local(visible) else { continue }
            syntax?.enumerateMatches(in: fragment.text, range: local) { token, _, _ in
                guard let token else { return }
                for group in 1..<token.numberOfRanges where token.range(at: group).location != NSNotFound {
                    result.addAttribute(.foregroundColor, value: tokens[group - 1], range: token.range)
                }
            }
            for highlight in line.highlights {
                guard let range = fragment.local(NSIntersectionRange(highlight, visible)) else { continue }
                let tint = fill(for: kind).withAlphaComponent(dark ? 0.42 : 0.24)
                result.addAttributes([.backgroundColor: tint, .foregroundColor: text], range: range)
            }
        }
        return result
    }
}
