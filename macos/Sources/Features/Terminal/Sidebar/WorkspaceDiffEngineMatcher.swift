import Foundation

enum WorkspaceDiffError: LocalizedError, Equatable {
    case tooLarge, tooManyLines, lineTooLong, tooComplex

    var errorDescription: String? {
        switch self {
        case .tooLarge: return localized("Cannot preview differences in files larger than 8 MiB.")
        case .tooManyLines: return localized("Cannot preview differences in files with more than 50,000 lines.")
        case .lineTooLong: return localized("Cannot preview differences when a line exceeds 16 KiB.")
        case .tooComplex: return localized("Comparison stopped because the differences are too complex.")
        }
    }
}

/// Contiguous edits between two matching regions. Either range can be empty.
struct WorkspaceDiffChange {
    let old: Range<Int>
    let new: Range<Int>
}

/// Lines and inline tokens share the same shortest-edit search. Keep a single
/// deadline for the entire file, including alignment and all inline searches.
struct WorkspaceDiffMatcher {
    private let deadline = ContinuousClock.now + .seconds(3)

    func check() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw WorkspaceDiffError.tooComplex }
    }

    func changes(old: [Data], new: [Data]) throws -> [WorkspaceDiffChange] {
        try check()
        var start = 0
        var oldEnd = old.count
        var newEnd = new.count
        while start < min(oldEnd, newEnd), old[start] == new[start] {
            start += 1
        }
        while start < min(oldEnd, newEnd), old[oldEnd - 1] == new[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }

        guard oldEnd > start || newEnd > start else { return [] }
        let limit = 2_048
        let editBound = oldEnd + newEnd - 2 * start
        // Pure insertions, deletions and complete rewrites have no possible
        // internal matches. Handle them in linear time even above the cap.
        if oldEnd == start || newEnd == start ||
            (editBound > limit && Set(old[start..<oldEnd]).isDisjoint(with: new[start..<newEnd])) {
            return [WorkspaceDiffChange(old: start..<oldEnd, new: start..<newEnd)]
        }

        // Myers' frontier stores only reachable diagonals. At distance d,
        // slot i is diagonal 2*i-d. A cap of 2,048 keeps the trace under
        // 17 MiB even for pathological replacements with few matching lines.
        guard abs(oldEnd - newEnd) <= limit else { throw WorkspaceDiffError.tooComplex }
        var trace = [[start]]
        for distance in 1...min(limit, editBound) {
            try check()
            let previous = trace[distance - 1]
            var frontier: [Int] = []
            frontier.reserveCapacity(distance + 1)
            for slot in 0...distance {
                let insert = isInsertion(slot: slot, previous: previous)
                var oldIndex = insert ? previous[slot] : previous[slot - 1] + 1
                var newIndex = oldIndex - (2 * slot - distance)
                while oldIndex < oldEnd, newIndex < newEnd, old[oldIndex] == new[newIndex] {
                    oldIndex += 1
                    newIndex += 1
                }
                if oldIndex == oldEnd, newIndex == newEnd {
                    return backtrack(trace, oldEnd: oldEnd, newEnd: newEnd)
                }
                frontier.append(oldIndex)
            }
            trace.append(frontier)
        }
        throw WorkspaceDiffError.tooComplex
    }

    private func isInsertion(slot: Int, previous: [Int]) -> Bool {
        slot == 0 || (slot < previous.count && previous[slot - 1] < previous[slot])
    }

    private func backtrack(_ trace: [[Int]], oldEnd: Int, newEnd: Int) -> [WorkspaceDiffChange] {
        var oldIndex = oldEnd
        var newIndex = newEnd
        var changes: [WorkspaceDiffChange] = []
        for distance in stride(from: trace.count, through: 1, by: -1) {
            let previous = trace[distance - 1]
            let diagonal = oldIndex - newIndex
            let slot = (diagonal + distance) / 2
            let insert = isInsertion(slot: slot, previous: previous)
            oldIndex = previous[insert ? slot : slot - 1]
            newIndex = oldIndex - diagonal + (insert ? -1 : 1)
            var endOld = oldIndex + (insert ? 0 : 1)
            var endNew = newIndex + (insert ? 1 : 0)
            if let next = changes.last, next.old.lowerBound == endOld, next.new.lowerBound == endNew {
                // No unchanged element between these edits, hence one hunk.
                endOld = next.old.upperBound
                endNew = next.new.upperBound
                changes.removeLast()
            }
            changes.append(WorkspaceDiffChange(old: oldIndex..<endOld, new: newIndex..<endNew))
        }
        return changes.reversed()
    }
}
