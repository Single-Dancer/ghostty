import Foundation

extension WorkspaceDiffBuilder {
    /// Pick which rows should remain blank on the shorter side of a replacement.
    /// This never affects edit counts or changes the order of either document.
    func aligned(
        _ shorter: ArraySlice<WorkspaceDiffLine>,
        in longer: ArraySlice<WorkspaceDiffLine>
    ) throws -> [WorkspaceDiffLine?] {
        let padding = longer.count - shorter.count
        var result = [WorkspaceDiffLine?](repeating: nil, count: longer.count)
        guard !shorter.isEmpty else { return result }
        // Very large replacements still have a valid positional alignment.
        // Bound similarity work separately from computing the exact edits.
        guard padding > 0, shorter.count * (padding + 1) <= 4_096 else {
            for (index, line) in shorter.enumerated() { result[index] = line }
            return result
        }

        let candidates = longer.map(signature)
        var scores = Array(repeating: 0.0, count: padding + 1)
        var choices: [[Int]] = []
        for (index, line) in shorter.enumerated() {
            try matcher.check()
            let source = signature(line)
            var best = -1.0
            var choice = 0
            var offsets: [Int] = []
            for offset in 0...padding {
                // At most 'offset' blanks can precede the current line, so the
                // best previous alignment must also fit within that offset.
                let score = scores[offset] + similarity(source, candidates[index + offset])
                if score > best {
                    best = score
                    choice = offset
                }
                scores[offset] = best
                offsets.append(choice)
            }
            choices.append(offsets)
        }
        var offset = padding
        for index in choices.indices.reversed() {
            offset = choices[index][offset]
            result[index + offset] = shorter[shorter.startIndex + index]
        }
        return result
    }

    /// Adjacent scalar pairs capture shared identifiers even when a line has
    /// been reindented or wrapped in a new call. Cap the sample per candidate.
    private func signature(_ line: WorkspaceDiffLine) -> Set<UInt64> {
        var pairs: Set<UInt64> = []
        var previous: UInt64 = 0
        for scalar in line.text.unicodeScalars.prefix(256) where !scalar.properties.isWhitespace {
            let current = UInt64(scalar.value)
            pairs.insert(previous << 32 | current)
            previous = current
        }
        return pairs
    }

    private func similarity(_ lhs: Set<UInt64>, _ rhs: Set<UInt64>) -> Double {
        if lhs.isEmpty && rhs.isEmpty { return 1 }
        return 2 * Double(lhs.intersection(rhs).count) / Double(lhs.count + rhs.count)
    }
}
