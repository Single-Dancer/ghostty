import AppKit
import CoreText

/// Bound syntax highlighting and search decoration to the viewport, with
/// enough surrounding text for glyphs and tokens that cross its edges.
struct WorkspaceDiffFragment {
    let text: String
    let range: NSRange
    let offset: CGFloat
    let visibleRanges: [NSRange]

    init(_ source: String, visible: Range<CGFloat>, style: WorkspaceDiffStyle) {
        let length = source.utf16.count
        let padding = 32 * style.advance
        let start = max(0, visible.lowerBound - padding)
        let end = visible.upperBound + padding
        var regions: [NSRange]?
        if length <= 128 {
            range = NSRange(location: 0, length: length)
            offset = 0
        } else if length == source.utf8.count,
                  let slice = Self.ascii(source, start: start, end: end, advance: style.advance) {
            (range, offset) = slice
        } else {
            (range, offset, regions) = Self.shaped(source, start: start, end: end, line: style.shaped(source))
        }
        visibleRanges = regions ?? [range]
        text = range.length == length ? source : (source as NSString).substring(with: range)
    }

    /// Only printable ASCII and four-column tab stops have predictable
    /// advances. A tab occupies one UTF-16 unit regardless of its width.
    private static func ascii(
        _ source: String,
        start: CGFloat,
        end: CGFloat,
        advance: CGFloat
    ) -> (NSRange, CGFloat)? {
        let first = Int(start / advance)
        let last = Int(ceil(end / advance))
        var column = 0
        var lower = 0
        var origin = 0
        var index = 0
        for byte in source.utf8 {
            if column >= last { break }
            if byte == 9 {
                let width = WorkspaceDiffStyle.tabColumns
                column += width - column % width
            } else if (32...126).contains(byte) {
                column += 1
            } else {
                return nil
            }
            index += 1
            if column <= first {
                lower = index
                origin = column
            }
        }
        return (NSRange(location: lower, length: index - lower), CGFloat(origin) * advance)
    }

    private static func shaped(
        _ source: String,
        start: CGFloat,
        end: CGFloat,
        line: CTLine
    ) -> (NSRange, CGFloat, [NSRange]?) {
        let runs = CTLineGetGlyphRuns(line) as? [CTRun]
        let lower = CTLineGetStringIndexForPosition(line, CGPoint(x: start, y: 0))
        let upper = CTLineGetStringIndexForPosition(line, CGPoint(x: end, y: 0))
        let string = source as NSString
        let full = NSRange(location: 0, length: string.length)
        guard let runs, lower != kCFNotFound, upper != kCFNotFound else { return (full, 0, nil) }
        if runs.contains(where: { CTRunGetStatus($0).contains(.rightToLeft) }) {
            // A visual interval can cover disjoint source spans. Keep the
            // shaping context, but decorate only glyphs inside the viewport.
            let regions = visibleRuns(in: string, runs: runs, window: start..<end, lower: lower, upper: upper)
            if regions.isEmpty {
                let width = CTLineGetTypographicBounds(line, nil, nil, nil)
                if start >= width { return (NSRange(location: string.length, length: 0), width, nil) }
            }
            // A long LTR suffix after the last RTL run can still be sliced
            // normally, including when the prefix fits inside the viewport.
            let lastRTL = runs.reduce(0) { end, run in
                guard CTRunGetStatus(run).contains(.rightToLeft) else { return end }
                let range = CTRunGetStringRange(run)
                return max(end, range.location + range.length)
            }
            guard regions.count == 1, let slice = regions.first, NSMaxRange(slice) > lastRTL,
                  slice.location == 0 || slice.location > lastRTL else { return (full, 0, regions) }
            let offset = slice.location == 0 ? 0 : CTLineGetOffsetForStringIndex(line, slice.location, nil)
            return (slice, offset, nil)
        }
        guard upper >= lower else { return (full, 0, nil) }
        let slice = NSRange(location: lower, length: upper - lower)
        let range = string.rangeOfComposedCharacterSequences(for: slice)
        return (range, CTLineGetOffsetForStringIndex(line, range.location, nil), nil)
    }

    private static func visibleRuns(
        in text: NSString,
        runs: [CTRun],
        window: Range<CGFloat>,
        lower: Int,
        upper: Int
    ) -> [NSRange] {
        var spans: [NSRange] = []
        for run in runs {
            let bounds = run.diffBounds
            guard bounds.overlaps(window) else { continue }
            let range = CTRunGetStringRange(run)
            let rtl = CTRunGetStatus(run).contains(.rightToLeft)
            var left = rtl ? range.location + range.length : range.location
            var right = rtl ? range.location : range.location + range.length
            let indices = range.location...(range.location + range.length)
            if window.lowerBound > bounds.lowerBound, indices.contains(lower) { left = lower }
            if window.upperBound < bounds.upperBound, indices.contains(upper) { right = upper }
            guard left != right else { continue }
            let visible = NSRange(location: min(left, right), length: abs(left - right))
            spans.append(text.rangeOfComposedCharacterSequences(for: visible))
        }
        var regions: [NSRange] = []
        for span in spans.sorted(by: { $0.location < $1.location }) {
            if let last = regions.last, NSMaxRange(last) >= span.location {
                regions[regions.count - 1] = NSUnionRange(last, span)
            } else {
                regions.append(span)
            }
        }
        return regions
    }

    func local(_ source: NSRange) -> NSRange? {
        let visible = NSIntersectionRange(range, source)
        guard visible.length > 0 else { return nil }
        return NSRange(location: visible.location - range.location, length: visible.length)
    }
}

extension CTRun {
    var diffBounds: Range<CGFloat> {
        guard CTRunGetGlyphCount(self) > 0 else { return 0..<0 }
        var origin = CGPoint.zero
        CTRunGetPositions(self, CFRange(location: 0, length: 1), &origin)
        let width = CTRunGetTypographicBounds(self, CFRange(), nil, nil, nil)
        return origin.x..<(origin.x + max(0, width))
    }
}
