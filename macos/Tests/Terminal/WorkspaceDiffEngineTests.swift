import Foundation
import Testing
@testable import Ghostty

struct WorkspaceDiffEngineTests {
    @Test func emptyDocumentsAndOneSidedChanges() throws {
        let empty = try make("", "")
        #expect(empty == WorkspaceDiff(rows: [], additions: 0, deletions: 0, hunkCount: 0))

        let content = "first\n\nlast\n"
        let added = try make("", content)
        #expect(added.rows.map(\.kind) == [.added, .added, .added])
        #expect(added.rows.allSatisfy { $0.old == nil && $0.hunk == 0 })
        #expect(added.rows.compactMap(\.new?.number) == [1, 2, 3])
        #expect(added.additions == 3 && added.deletions == 0 && added.hunkCount == 1)

        let deleted = try make(content, "")
        #expect(deleted.rows.map(\.kind) == [.deleted, .deleted, .deleted])
        #expect(deleted.rows.allSatisfy { $0.new == nil && $0.hunk == 0 })
        #expect(deleted.rows.compactMap(\.old?.number) == [1, 2, 3])
        #expect(deleted.additions == 0 && deleted.deletions == 3 && deleted.hunkCount == 1)
    }

    @Test func replacementPairsSimilarLinesAndKeepsIndependentNumbering() throws {
        let before = "begin\nlet total = 5\nnext\nremove\nend\n"
        let after = "begin\n// inserted\nlet total = 6\nnext\nend\n"
        let diff = try make(before, after)
        #expect(diff.rows.map(\.kind) == [.context, .added, .modified, .context, .deleted, .context])
        #expect(diff.rows.map(\.hunk) == [nil, 0, 0, nil, 1, nil])
        #expect(diff.rows.map(\.old?.number) == [1, nil, 2, 3, 4, 5])
        #expect(diff.rows.map(\.new?.number) == [1, 2, 3, 4, nil, 5])
        #expect(diff.additions == 2 && diff.deletions == 2 && diff.hunkCount == 2)

        let reversed = try make(after, before)
        #expect(reversed.rows.map(\.kind) == [.context, .deleted, .modified, .context, .added, .context])
        #expect(reversed.rows.map(\.old) == diff.rows.map(\.new))
        #expect(reversed.rows.map(\.new) == diff.rows.map(\.old))
    }

    @Test func lineWordAndCharacterGranularity() throws {
        let before = "let localValue = 1"
        let after = "let localValues = 2"
        let line = try make(before, after, .line)
        #expect(line.rows.first?.old?.highlights == [])
        #expect(line.rows.first?.new?.highlights == [])
        let words = try make(before, after, .word)
        #expect(highlighted(words.rows.first?.old) == ["localValue", "1"])
        #expect(highlighted(words.rows.first?.new) == ["localValues", "2"])
        let characters = try make(before, after, .character)
        #expect(highlighted(characters.rows.first?.old) == ["1"])
        #expect(highlighted(characters.rows.first?.new) == ["s", "2"])
    }

    @Test func excessiveInlineEditsKeepTheCompleteLineDiff() throws {
        let before = String(repeating: "a", count: 1_600)
        let after = String(repeating: "b", count: 1_600)
        let old = "first\n\(before) \(before)\ncontext\nlast\n"
        let new = "other\n\(after) \(after)\ncontext\nend\n"
        let lines = try make(old, new, .line)
        let words = try make(old, new, .word)
        let characters = try make(old, new, .character)
        #expect(characters.usedLineFallback)
        #expect(!lines.usedLineFallback && !words.usedLineFallback)
        #expect(characters.rows == lines.rows)
        #expect(characters.additions == 3 && characters.deletions == 3 && characters.hunkCount == 2)
        #expect(words.rows[1].old?.highlights.count == 2)
    }

    @Test func utf16RangesRespectGraphemeClustersAndExactEncoding() throws {
        let diff = try make("🚀 旧 👩🏽‍💻 e\u{301}", "🚀 新 👨‍👩‍👧 é", .character)
        #expect(highlighted(diff.rows.first?.old) == ["旧", "👩🏽‍💻", "e\u{301}"])
        #expect(highlighted(diff.rows.first?.new) == ["新", "👨‍👩‍👧", "é"])
        let normalization = try make("é", "e\u{301}", .character)
        #expect(normalization.rows.first?.kind == .modified)
        #expect(normalization.rows.first?.new?.highlights == [NSRange(location: 0, length: 2)])
    }

    @Test func whitespaceModePreservesOriginalTextAndExcludesIgnoredSpans() throws {
        let before = "\tlet value = 1  \r\n  a b\t c \n"
        let after = "let value=1\n  x y\t c \n"
        let exact = try make(before, after)
        #expect(exact.additions == 2 && exact.deletions == 2)
        let ignored = try make(before, after, .character, ignoringWhitespace: true)
        #expect(ignored.rows.map(\.kind) == [.context, .modified])
        #expect(ignored.additions == 1 && ignored.deletions == 1)
        #expect(ignored.rows.first?.old?.text == "\tlet value = 1  ")
        #expect(highlighted(ignored.rows.last?.old) == ["a", "b"])
        #expect(highlighted(ignored.rows.last?.new) == ["x", "y"])
    }

    @Test func ignoredWordBoundariesDoNotObscureRealEdits() throws {
        let diff = try make("local Value = 1", "localValue = 2", .word, ignoringWhitespace: true)
        #expect(highlighted(diff.rows.first?.old) == ["1"])
        #expect(highlighted(diff.rows.first?.new) == ["2"])
    }

    @Test func missingFinalNewlineIsAChangeWithoutAPhantomRow() throws {
        let diff = try make("one\r\ntwo\r\n", "one\r\ntwo", ignoringWhitespace: true)
        #expect(diff.rows.map(\.kind) == [.context, .modified])
        #expect(diff.rows.last?.old?.terminator == "\r\n")
        #expect(diff.rows.last?.new?.terminator == "")
        #expect(diff.additions == 1 && diff.deletions == 1)
        let blank = try make("\n", "")
        #expect(blank.rows.map(\.kind) == [.deleted])
        #expect(blank.rows.first?.old?.text == "")
    }

    @Test func reconstructsMixedTerminatorsAndUnicodeByteForByte() throws {
        let before = "👩‍🔧\nabc\r\n\r\n\u{301}x\né"
        let after = "👨‍🔧\r\nabc\n\n\u{301}xy\ne\u{301}"
        for mode in WorkspaceDiffGranularity.allCases {
            let diff = try make(before, after, mode)
            let old = diff.rows.compactMap(\.old).map { $0.text + $0.terminator }.joined()
            let new = diff.rows.compactMap(\.new).map { $0.text + $0.terminator }.joined()
            #expect(old.utf8.elementsEqual(before.utf8))
            #expect(new.utf8.elementsEqual(after.utf8))
        }
    }

    @Test func preservesBothSidesAndProducesShortestEditsWithDuplicateLines() throws {
        // Every pair of these binary sequences has an inexpensive, independent
        // longest-common-subsequence oracle, including ambiguous alignments.
        let inputs = (1..<32).map { bits in
            String(bits, radix: 2).dropFirst().map { "\($0)\n" }
        }
        for old in inputs {
            for new in inputs {
                let diff = try make(old.joined(), new.joined(), .line)
                let common = commonLineCount(old, new)
                #expect(diff.additions == new.count - common)
                #expect(diff.deletions == old.count - common)
                #expect(diff.rows.compactMap(\.old?.number) == Array(1..<(old.count + 1)))
                #expect(diff.rows.compactMap(\.new?.number) == Array(1..<(new.count + 1)))
                #expect(diff.rows.compactMap(\.old).map { $0.text + $0.terminator } == old)
                #expect(diff.rows.compactMap(\.new).map { $0.text + $0.terminator } == new)
            }
        }
    }

    @Test func largeSparseEditsKeepContext() throws {
        let middle = String(repeating: "unchanged\n", count: 10_000)
        let diff = try make("old\n" + middle + "end\n", "new\n" + middle + "tail\n")
        #expect(diff.rows.count == 10_002 && diff.hunkCount == 2)
        #expect(diff.additions == 2 && diff.deletions == 2)
    }

    @Test func completeRewriteDoesNotNeedAQuadraticSearch() throws {
        let old = String(repeating: "old\n", count: 5_000)
        let new = String(repeating: "new\n", count: 5_000)
        let diff = try make(old, new)
        #expect(diff.rows.count == 5_000 && diff.hunkCount == 1)
        #expect(diff.additions == 5_000 && diff.deletions == 5_000)
    }

    @Test func excessiveInputAndComplexityThrowBeforeUnboundedAllocation() {
        #expect(throws: WorkspaceDiffError.tooLarge) {
            try make("", String(repeating: "a", count: 8 * 1_024 * 1_024 + 1))
        }
        #expect(throws: WorkspaceDiffError.tooManyLines) {
            try make("", String(repeating: "\n", count: 50_001))
        }
        #expect(throws: WorkspaceDiffError.lineTooLong) {
            try make("", String(repeating: "a", count: 16_385))
        }
        #expect(throws: WorkspaceDiffError.tooComplex) {
            let old = String(repeating: "one\n", count: 2_000) + "common\nold\n"
            let new = String(repeating: "two\n", count: 2_000) + "common\nnew\n"
            return try make(old, new)
        }
    }

    @Test func cooperatesWithTaskCancellation() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try make("before", "after")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    private func make(
        _ old: String,
        _ new: String,
        _ granularity: WorkspaceDiffGranularity = .word,
        ignoringWhitespace: Bool = false
    ) throws -> WorkspaceDiff {
        try WorkspaceDiff.make(old: old, new: new, ignoringWhitespace: ignoringWhitespace, granularity: granularity)
    }

    private func highlighted(_ line: WorkspaceDiffLine?) -> [String] {
        guard let line else { return [] }
        return line.highlights.map { (line.text as NSString).substring(with: $0) }
    }

    private func commonLineCount(_ old: [String], _ new: [String]) -> Int {
        var lengths = Array(repeating: 0, count: new.count + 1)
        for line in old {
            let previous = lengths
            for (index, other) in new.enumerated() {
                lengths[index + 1] = line == other ? previous[index] + 1 : max(previous[index + 1], lengths[index])
            }
        }
        return lengths.last ?? 0
    }
}
