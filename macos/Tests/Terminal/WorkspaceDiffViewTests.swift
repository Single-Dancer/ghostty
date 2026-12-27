import AppKit
import CoreText
import Testing
@testable import Ghostty

struct WorkspaceDiffViewTests {
    private func diff(_ old: String, _ new: String, ignoringWhitespace: Bool = false) throws -> WorkspaceDiff {
        try WorkspaceDiff.make(old: old, new: new, ignoringWhitespace: ignoringWhitespace, granularity: .word)
    }

    @Test func alignedGapsHaveNoLineNumbersAndRibbonsMeetActualContent() throws {
        let content = try diff("begin\nlet total = 5\nend\n", "begin\n// inserted\nlet total = 6\nend\n")
        let layout = WorkspaceDiffLayout(diff: content, split: true)
        #expect(layout.rows.map { $0.line(in: .old)?.number } == [1, nil, 2, 3])
        #expect(layout.rows.map { $0.line(in: .new)?.number } == [1, 2, 3, 4])
        #expect(layout.hunks.first?.old == 2..<3)
        #expect(layout.hunks.first?.new == 1..<3)
    }

    @Test func unifiedReplacementsGroupOldLinesBeforeNewLines() throws {
        let content = try diff("a\nb\nc\nd\n", "a\nx\ny\nz\nd\n")
        let layout = WorkspaceDiffLayout(diff: content, split: false)
        guard case .header(let title) = layout.rows.first?.content else {
            Issue.record("Missing unified header")
            return
        }
        #expect(title == "@@ -1,4 +1,5 @@")
        #expect(layout.rows.compactMap { $0.line(in: .unified)?.text } == ["a", "b", "c", "x", "y", "z", "d"])
        #expect(layout.hunks.first?.start == 2)
        #expect(layout.hunks.first?.old == 2..<4)
        #expect(layout.hunks.first?.new == 4..<7)
    }

    @Test func foldingPreservesSourceIndicesAndNavigationAcrossLayouts() throws {
        let shared = (1...30).map { "context \($0)\n" }.joined()
        let content = try diff("one\n" + shared + "two\n", "first\n" + shared + "second\n")
        for split in [true, false] {
            let collapsed = WorkspaceDiffLayout(diff: content, split: split)
            let fold = try #require(collapsed.fold(containing: 12))
            #expect(fold == 4)
            #expect(collapsed.displayIndex(source: 12, column: .new) == nil)
            let expanded = WorkspaceDiffLayout(diff: content, split: split, expanded: [fold])
            #expect(expanded.fold(containing: 12) == nil)
            let display = try #require(expanded.displayIndex(source: 12, column: .new))
            #expect(expanded.rows[display].line(in: .new)?.text == "context 12")
            #expect(collapsed.hunks.count == 2 && expanded.hunks.count == 2)
            #expect(expanded.hunks[1].start - collapsed.hunks[1].start == 24)
        }
    }

    @Test func searchMatchesLiteralUTF16RangesAndCountsSharedContextOnce() throws {
        let shared = (1...25).map { $0 == 13 ? "🚀 [A][a]\n" : "context \($0)\n" }.joined()
        let content = try diff("old [a]\n" + shared, "new [a]\n" + shared)
        for split in [true, false] {
            let layout = WorkspaceDiffLayout(diff: content, split: split)
            let search = try WorkspaceDiffSearch(query: "[a]", layout: layout)
            #expect(search.count == 4)
            #expect(search.hit(at: 0, in: content)?.column == .old)
            #expect(search.hit(at: 1, in: content)?.column == .new)
            #expect(search.hit(at: 2, in: content)?.source == 13)
            #expect(search.hit(at: 2, in: content)?.range == NSRange(location: 3, length: 3))
            #expect(search.hit(at: 3, in: content)?.range == NSRange(location: 6, length: 3))
            #expect(search.hit(at: 4, in: content) == nil)
        }
    }

    @Test func searchFoldedWhitespaceDifferencesOnTheVisibleSide() throws {
        let shared = String(repeating: "context\n", count: 10)
        let content = try diff("old\n" + shared + "a b\n", "new\n" + shared + "ab\n", ignoringWhitespace: true)
        let split = WorkspaceDiffLayout(diff: content, split: true)
        let search = try WorkspaceDiffSearch(query: "a b", layout: split)
        #expect(search.count == 1)
        #expect(search.hit(at: 0, in: content)?.column == .old)
        let unified = WorkspaceDiffLayout(diff: content, split: false)
        #expect(try WorkspaceDiffSearch(query: "a b", layout: unified).count == 0)
    }

    @Test func splitAndUnifiedSearchPreserveTheSameOccurrenceInDifferentOrders() throws {
        let content = try diff("a one\na two\n", "a first\na second\n")
        let split = try WorkspaceDiffSearch(query: "a", layout: .init(diff: content, split: true))
        let layout = WorkspaceDiffLayout(diff: content, split: false)
        let unified = try WorkspaceDiffSearch(query: "a", layout: layout)
        let hit = try #require(split.hit(at: 1, in: content))
        #expect(hit.column == .new && hit.source == 0)
        #expect(unified.index(of: hit, in: layout) == 2)
        #expect(unified.hit(at: 2, in: content) == hit)
    }

    @Test func denseSearchKeepsIndividualOccurrencesAndRestartsOnAMatchBoundary() throws {
        let suffix = String(repeating: "AaA", count: 2_000)
        let old = "é\t" + suffix
        let new = "e\u{301}\t" + suffix
        let content = try diff(old, new)
        let search = try WorkspaceDiffSearch(query: "aaa", layout: .init(diff: content, split: true))
        #expect(search.count == 4_000)
        for (side, text) in [old, new].enumerated() {
            let start = text.utf16.count - suffix.utf16.count + 1_510 * 3
            let visible = NSRange(location: start + 2, length: 5)
            let hits = search.ranges(in: text, visible: visible)
            #expect(hits == [0, 3, 6].map { NSRange(location: start + $0, length: 3) })
            #expect(search.highlights(in: text, visible: visible) == [NSRange(location: start, length: 9)])
            let middle = try #require(search.hit(at: side * 2_000 + 1_511, in: content))
            #expect(middle.range == NSRange(location: start + 3, length: 3))
        }
    }

    @MainActor
    @Test func longLinesOnlyStyleVisibleCodeAndRetainGlobalOffsets() throws {
        let line = String(repeating: "a", count: 16_384)
        let style = WorkspaceDiffStyle(filename: "file.txt", dark: false, rowCount: 1)
        let start = 10_001 * style.advance
        let fragment = WorkspaceDiffFragment(line, visible: start..<(start + 400), style: style)
        #expect(fragment.text.utf16.count < 150)
        #expect(fragment.offset == CGFloat(fragment.range.location) * style.advance)
        let highlight = NSRange(location: 10_002, length: 8)
        let local = try #require(fragment.local(highlight))
        #expect(local.location + fragment.range.location == highlight.location)
        #expect(fragment.local(NSRange(location: 1, length: 4)) == nil)
        let layout = WorkspaceDiffLayout(diff: try diff("", line), split: false)
        let search = try WorkspaceDiffSearch(query: "aa", layout: layout)
        let matches = search.ranges(in: line, visible: fragment.range)
        #expect(matches.allSatisfy { $0.location.isMultiple(of: 2) })
        #expect(matches.contains(NSRange(location: 10_002, length: 2)))
    }

    @MainActor
    @Test func longFragmentsPreserveUnicodeGraphemeBoundaries() {
        let text = String(repeating: "👩🏽‍💻", count: 100)
        let style = WorkspaceDiffStyle(filename: "file.txt", dark: false, rowCount: 1)
        let fragment = WorkspaceDiffFragment(text, visible: 0..<400, style: style)
        #expect(!fragment.text.contains("�"))
        #expect(text.hasPrefix(fragment.text))
        #expect(fragment.range.length == fragment.text.utf16.count)
    }

    @MainActor
    @Test func fragmentShowsSearchHitAtItsShapedPosition() throws {
        let style = WorkspaceDiffStyle(filename: "file.swift", dark: false, rowCount: 1)
        for unit in ["👩🏽‍💻", "e\u{301}", "👨‍👩‍👧‍👦", "\u{200B}", "中\t", "中a\tb", "ab\tcd"] {
            let prefix = String(repeating: unit, count: 100)
            let text = prefix + "FINDME" + prefix
            let content = try diff("", text)
            let search = try WorkspaceDiffSearch(query: "FINDME", layout: .init(diff: content, split: false))
            let hit = try #require(search.hit(at: 0, in: content))
            let original = CTLineCreateWithAttributedString(style.plain(text))
            let location = CTLineGetOffsetForStringIndex(original, hit.range.location, nil)
            let start = max(0, location - (unit == "中a\tb" ? 46 : 100))
            let fragment = WorkspaceDiffFragment(text, visible: start..<(start + 400), style: style)
            let local = try #require(fragment.local(hit.range), "Missing hit after \(unit)")
            let line = try #require(content.rows.first?.new)
            let shaped = CTLineCreateWithAttributedString(style.code(fragment, line: line, kind: .added))
            let rendered = fragment.offset + CTLineGetOffsetForStringIndex(shaped, local.location, nil)
            #expect(abs(rendered - location) < 0.01)
            #expect((fragment.text as NSString).substring(with: local) == "FINDME")
            #expect(!fragment.text.contains("�"))
        }
    }

    @MainActor
    @Test func searchUsesTheLeadingEdgeOfTheMatchedDirectionalRun() async throws {
        _ = NSApplication.shared
        for unit in ["שלום", "مرحبا"] {
            let rtl = String(repeating: unit, count: 100)
            for (text, query) in [(rtl + "FINDME", "FINDME"), ("x" + rtl, unit)] {
                let content = try diff("", text)
                let document = WorkspaceDiffDocument(diff: content, split: false, filename: "test.txt", dark: false)
                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 502, height: 120))
                scroll.documentView = document
                document.resize(to: scroll.contentSize)
                document.find(query, direction: 0)
                try await waitForSearch(in: document)
                let hit = try #require(document.hit)
                let line = try #require(content.rows.first?.new)
                let offset = document.offset(in: line, index: hit.range.location)
                let end = CTLineGetTypographicBounds(document.style.shaped(text), nil, nil, nil)
                let expected = query == unit ? end : end - 6 * document.style.advance
                #expect(abs(offset - expected) < 0.01)
                #expect(expected > document.visibleRect.minX && expected < document.visibleRect.maxX - document.gutter)
            }
        }
    }

    @MainActor
    @Test func inlineBreaksAreVisibleAndDoNotSplitTheRenderedLineOrChangeCopy() throws {
        let style = WorkspaceDiffStyle(filename: "test.txt", dark: false, rowCount: 1)
        let original = "abc\rabc\u{2028}abc\u{2029}abc\u{85}abc\u{C}FINDME"
        let displayed = style.plain(original)
        #expect(displayed.length == original.utf16.count)
        #expect(displayed.string.rangeOfCharacter(from: .newlines) == nil)
        #expect(displayed.size().height <= style.lineHeight)
        let layout = WorkspaceDiffLayout(diff: try diff("", original), split: true)
        let selection = WorkspaceDiffSelection(column: .new, anchor: .init(row: 0, offset: 0),
                                               cursor: .init(row: layout.rows.count, offset: 0))
        #expect(selection.text(in: layout) == original)
    }

    @MainActor
    @Test func bidirectionalLinesDecorateOnlyVisibleSearchMatches() throws {
        let style = WorkspaceDiffStyle(filename: "test.txt", dark: false, rowCount: 1)
        let text = "שלום\t" + String(repeating: "a ", count: 4_000)
        let search = try WorkspaceDiffSearch(query: "a", layout: .init(diff: try diff("", text), split: false))
        for start: CGFloat in [0, 32_000, 63_500] {
            let fragment = WorkspaceDiffFragment(text, visible: start..<(start + 800), style: style)
            let highlights = fragment.visibleRanges.flatMap { search.highlights(in: text, visible: $0) }
            #expect(!highlights.isEmpty && highlights.count < 100)
        }

        // Across a directional boundary the visible Hebrew characters are
        // at the logical start, while the Latin word is at the logical end.
        let prefix = String(repeating: "שלום", count: 1_000)
        let mixed = prefix + "FINDME"
        let end = CTLineGetTypographicBounds(style.shaped(mixed), nil, nil, nil)
        let fragment = WorkspaceDiffFragment(mixed, visible: (end - 400)..<end, style: style)
        #expect(fragment.visibleRanges.contains { NSLocationInRange(0, $0) })
        #expect(fragment.visibleRanges.contains { NSLocationInRange(prefix.utf16.count, $0) })
        #expect(!fragment.visibleRanges.contains { NSLocationInRange(prefix.utf16.count / 2, $0) })
    }

    @MainActor
    @Test func tabbedLinesStyleOnlyVisibleMatchesAtTheFarEdge() throws {
        let text = "\t" + String(repeating: "a", count: 16_383)
        let layout = WorkspaceDiffLayout(diff: try diff("", text), split: false)
        let search = try WorkspaceDiffSearch(query: "a", layout: layout)
        let style = WorkspaceDiffStyle(filename: "file.txt", dark: false, rowCount: 1)
        let line = CTLineCreateWithAttributedString(style.plain(text))
        for start: CGFloat in [0, 65_000, 129_000] {
            let fragment = WorkspaceDiffFragment(text, visible: start..<(start + 800), style: style)
            let matches = search.ranges(in: text, visible: fragment.range)
            #expect(fragment.range.length < 180)
            #expect(matches.count < 180 && !matches.isEmpty)
            #expect(abs(fragment.offset - CTLineGetOffsetForStringIndex(line, fragment.range.location, nil)) < 0.01)
        }
    }

    @Test func selectAllAndPartialCopyIncludeFoldedSourceLines() throws {
        let shared = (1...35).map { "row \($0)\r\n" }
        let old = shared.joined()
        let new = old.replacingOccurrences(of: "row 18", with: "changed")
        let content = try diff(old, new)
        for split in [true, false] {
            let layout = WorkspaceDiffLayout(diff: content, split: split)
            let columns: [WorkspaceDiffColumn] = split ? [.old, .new] : [.unified]
            for column in columns {
                let all = WorkspaceDiffSelection(column: column, anchor: .init(row: 0, offset: 0),
                                                 cursor: .init(row: layout.rows.count, offset: 0))
                let unified = old.replacingOccurrences(of: "row 18", with: "row 18\r\nchanged")
                #expect(all.text(in: layout) == (split ? (column == .old ? old : new) : unified))
            }
        }
        let contents = try diff("old\n" + old + "last", "new\n" + old + "end")
        for expanded: Set<Int> in [[], [4]] {
            let layout = WorkspaceDiffLayout(diff: contents, split: true, expanded: expanded)
            let reversed = WorkspaceDiffSelection(column: .new, anchor: .init(row: layout.rows.count - 1, offset: 1),
                                                 cursor: .init(row: 0, offset: 1))
            #expect(reversed.text(in: layout) == "ew\n" + old + "e")
        }
    }

    @Test func unifiedCopySeparatesTwoRowsWithoutFinalNewlines() throws {
        let layout = WorkspaceDiffLayout(diff: try diff("old", "new"), split: false)
        var selection = WorkspaceDiffSelection(column: .unified, anchor: .init(row: 0, offset: 0),
                                               cursor: .init(row: layout.rows.count, offset: 0))
        #expect(selection.text(in: layout) == "old\nnew")
        selection.cursor = .init(row: 2, offset: 0)
        #expect(selection.text(in: layout) == "old")
    }

    @MainActor
    private func installReplacement(in scroll: NSScrollView) throws -> WorkspaceDiffDocument {
        _ = NSApplication.shared
        let old = (0..<100).map { "old\($0)\n" }.joined()
        let new = (0..<100).map { "new\($0)\n" }.joined()
        let document = WorkspaceDiffDocument(diff: try diff(old, new), split: true, filename: "test.txt", dark: false)
        scroll.documentView = document
        document.resize(to: scroll.contentSize)
        return document
    }

    @MainActor
    private func waitForSearch(in document: WorkspaceDiffDocument) async throws {
        for _ in 0..<200 {
            if document.search != nil { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(document.search != nil)
    }

    @MainActor
    @Test func switchingLayoutsKeepsTheVisibleSearchHitOnItsSide() async throws {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 960, height: 250))
        let document = try installReplacement(in: scroll)
        for column in [WorkspaceDiffColumn.new, .old] {
            document.find(column == .new ? "new50" : "old50", direction: 0)
            for split in [true, false, true] {
                document.update(split: split, dark: false)
                document.resize(to: scroll.contentSize)
                try await waitForSearch(in: document)
                let hit = try #require(document.hit)
                #expect(hit.column == column && hit.source == 50)
                let row = try #require(document.plan.displayIndex(source: hit.source, column: hit.column))
                let top = document.top(of: row)
                #expect(top >= document.visibleRect.minY && top + document.style.lineHeight <= document.visibleRect.maxY)
            }
        }
    }

    @MainActor
    @Test func unifiedSearchRemapsIgnoredWhitespaceByOccurrence() async throws {
        _ = NSApplication.shared
        for indent in [2, 240] {
            var old = (0..<100).map { "old\($0)\n" }
            var new = (0..<100).map { "new\($0)\n" }
            old[0] = "first TESTME\n"
            old[50] = String(repeating: " ", count: indent) + "TESTME TESTME\n"
            new[50] = "TESTME TESTME\n"
            let content = try diff(old.joined(), new.joined(), ignoringWhitespace: true)
            let document = WorkspaceDiffDocument(diff: content, split: true, filename: "test.txt", dark: false)
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 960, height: 250))
            scroll.documentView = document
            document.resize(to: scroll.contentSize)
            document.find("TESTME", direction: 0)
            try await waitForSearch(in: document)
            document.find("TESTME", direction: 1)
            document.find("TESTME", direction: 1)
            #expect(document.hit?.column == .old && document.hit?.source == 50)
            #expect(document.hit?.range.location == indent + 7)
            for split in [false, true] {
                document.update(split: split, dark: false)
                try await waitForSearch(in: document)
                let hit = try #require(document.hit)
                #expect(hit.column == (split ? .new : .unified))
                #expect(hit.source == 50 && hit.range.location == 7)
                let row = try #require(document.plan.displayIndex(source: hit.source, column: hit.column))
                let line = try #require(document.plan.rows[row].line(in: hit.column))
                let x = document.offset(in: line, index: hit.range.location)
                #expect(document.visibleRect.minX <= x && x < document.visibleRect.maxX)
                #expect(document.visibleRect.minY <= document.top(of: row) && document.top(of: row) < document.visibleRect.maxY)
            }
        }
    }

    @MainActor
    @Test func unifiedSearchChoosesNearbyMatchWhenOnlyOldContextMatches() async throws {
        _ = NSApplication.shared
        var old = (0..<100).map { "old\($0)\n" }
        var new = (0..<100).map { "new\($0)\n" }
        old[0] = "first TESTME\n"
        new[48] = "nearby TESTME\n"
        old[50] = "TESTME\n"
        new[50] = "TEST ME\n"
        let content = try diff(old.joined(), new.joined(), ignoringWhitespace: true)
        let document = WorkspaceDiffDocument(diff: content, split: true, filename: "test.txt", dark: false)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 960, height: 250))
        scroll.documentView = document
        document.resize(to: scroll.contentSize)
        document.find("TESTME", direction: 0)
        try await waitForSearch(in: document)
        document.find("TESTME", direction: -1)
        #expect(document.hit?.column == .old && document.hit?.source == 50)
        document.update(split: false, dark: false)
        try await waitForSearch(in: document)
        #expect(document.hit?.column == .new && document.hit?.source == 48)
        let row = try #require(document.plan.displayIndex(source: 48, column: .new))
        #expect(document.visibleRect.minY <= document.top(of: row) && document.top(of: row) < document.visibleRect.maxY)
    }

    @MainActor
    @Test func switchingLayoutsRespectsScrollingAwayFromTheSearchHit() async throws {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 960, height: 250))
        let document = try installReplacement(in: scroll)
        document.update(split: false, dark: false)
        #expect(document.visibleRect.minY == 0)
        document.update(split: true, dark: false)
        document.find("new50", direction: 0)
        try await waitForSearch(in: document)
        #expect(document.hit?.source == 50)
        document.scroll(to: 10, offset: 0)
        document.update(split: false, dark: false)
        try await waitForSearch(in: document)
        let top = document.row(at: document.visibleRect.minY)
        #expect(document.plan.rows[top].line(in: .new)?.text == "new10")
        #expect(document.hit?.source == 50)
    }

    @Test func copyingSkipsPaddingAndPreservesBlankLinesAndTerminators() throws {
        let old = "old\r\n\r\n🚀 example"
        let new = "new\r\n\r\nextra\n🚀 example"
        let layout = WorkspaceDiffLayout(diff: try diff(old, new), split: true)
        let whole = WorkspaceDiffSelection(column: .old, anchor: .init(row: 0, offset: 0),
                                           cursor: .init(row: layout.rows.count, offset: 0))
        #expect(whole.text(in: layout) == old)
        let reversed = WorkspaceDiffSelection(column: .new, anchor: .init(row: layout.rows.count - 1, offset: 2),
                                              cursor: .init(row: 1, offset: 0))
        #expect(reversed.text(in: layout) == "\r\nextra\n🚀")
    }

    @MainActor
    @Test func replacementDocumentRestoresOnlyRequestedKeyboardFocus() async throws {
        let content = try diff("old", "new")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NSScrollView(frame: window.contentLayoutRect)
        window.contentView = scroll
        func install(focused: Bool) async -> WorkspaceDiffDocument {
            let document = WorkspaceDiffDocument(diff: content, split: false, filename: "test.swift", dark: false)
            document.wantsFocus = { focused }
            scroll.documentView = document
            await withCheckedContinuation { ready in
                DispatchQueue.main.async { ready.resume() }
            }
            return document
        }
        let first = await install(focused: true)
        #expect(window.firstResponder === first)
        let replacement = await install(focused: true)
        #expect(window.firstResponder === replacement)
        let background = await install(focused: false)
        #expect(window.firstResponder !== background)
    }

    @MainActor
    @Test func hunkSelectionFollowsChangedRowsAndStaysWithTheDocument() throws {
        let content = try diff("a\nb\nc\n", "A\nb\nC\n")
        let document = WorkspaceDiffDocument(diff: content, split: true, filename: "file", dark: false)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        scroll.documentView = document
        document.resize(to: scroll.contentSize)
        let navigation = WorkspaceDiffNavigation()
        navigation.attach(document)
        #expect(navigation.selectedHunk == nil)

        document.selectHunk(at: 1)
        #expect(navigation.selectedHunk == nil)
        document.selectHunk(at: 2)
        #expect(navigation.selectedHunk == 1)
        navigation.jump(1)
        #expect(navigation.selectedHunk == 0)
        document.update(split: false, dark: true)
        #expect(navigation.selectedHunk == 0)
        document.selectHunk(at: 0) // Unified header.
        #expect(navigation.selectedHunk == nil)
        navigation.jump(-1)
        #expect(navigation.selectedHunk == 1)

        let next = WorkspaceDiffDocument(diff: content, split: true, filename: "other", dark: false)
        scroll.documentView = next
        next.resize(to: scroll.contentSize)
        navigation.attach(next)
        navigation.detach(document)
        #expect(navigation.selectedHunk == nil)
        navigation.jump(1)
        document.selectHunk(at: 1)
        #expect(navigation.selectedHunk == 0)
        navigation.detach(next)
        #expect(navigation.selectedHunk == nil)
    }

    @MainActor
    @Test func keyboardScrollingStaysWithinTheDocument() throws {
        _ = NSApplication.shared
        let content = try diff("", String(repeating: "new line\n", count: 100))
        let document = WorkspaceDiffDocument(diff: content, split: false, filename: "file.swift", dark: false)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 200))
        scroll.documentView = document
        document.resize(to: scroll.contentSize)

        func press(_ key: NSEvent.SpecialKey) throws {
            let characters = String(try #require(Unicode.Scalar(key.rawValue)))
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: 0
            ))
            document.keyDown(with: event)
        }
        try press(.pageDown)
        #expect(document.visibleRect.minY > 0)
        try press(.end)
        #expect(document.visibleRect.maxY == document.bounds.maxY)
        try press(.pageUp)
        #expect(document.visibleRect.maxY < document.bounds.maxY)
        try press(.home)
        #expect(document.visibleRect.minY == 0)
    }
}
