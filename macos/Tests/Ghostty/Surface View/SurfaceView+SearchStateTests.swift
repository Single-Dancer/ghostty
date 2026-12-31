import AppKit
import GhosttyKit
import Testing
@testable import Ghostty

@MainActor struct SurfaceView_SearchStateTests {
    typealias SearchState = Ghostty.OSSurfaceView.SearchState
    typealias StartSearch = Ghostty.Action.StartSearch

    /// A unique pasteboard for each test case prevents flakiness.
    let pasteboard = NSPasteboard.withUniqueName()

    init() {
        pasteboard.setString("pb", forType: .string)
    }

    @Test func init_withNilNeedle_readsPasteboardNeedle() {
        let sut = SearchState(
            from: StartSearch(c: .init(needle: nil)),
            pasteboard: pasteboard
        )
        #expect(sut.needle.text == "pb")
    }

    @Test func init_withEmptyNeedle_readsPasteboardNeedle() {
        "".withCString { needle in
            let sut = SearchState(
                from: StartSearch(c: .init(needle: needle)),
                pasteboard: pasteboard
            )
            #expect(sut.needle.text == "pb")
        }
    }

    @Test func init_withNeedle_setsNeedle() {
        "start".withCString { needle in
            let sut = SearchState(
                from: StartSearch(c: .init(needle: needle)),
                pasteboard: pasteboard
            )
            #expect(sut.needle.text == "start")
        }
    }

    @Test func init_withNeedle_writesPasteboard() {
        "start".withCString { needle in
            _ = SearchState(
                from: StartSearch(c: .init(needle: needle)),
                pasteboard: pasteboard
            )
            #expect(pasteboard.string(forType: .string) == "start")
        }
    }

    @Test func activationKeepsSubmittedNeedleUntilFindPasteboardChanges() {
        let sut = SearchState(submittedNeedle: "CAFÉ", pasteboard: pasteboard)
        sut.selected = 0
        sut.readPasteboardNeedle()
        sut.readPasteboardNeedle()
        #expect(sut.initialSearchSubmitted)
        #expect(sut.needle.text == "CAFÉ")
        #expect(sut.needle.selection == nil)
        #expect(sut.selected == 0)
        #expect(pasteboard.string(forType: .string) == "pb")

        pasteboard.clearContents()
        pasteboard.setString("new", forType: .string)
        sut.readPasteboardNeedle()
        #expect(sut.needle.text == "new")
        #expect(sut.needle.selection == sut.needle.text.startIndex..<sut.needle.text.endIndex)
    }

    @Test func importingFindInAnotherWindowDoesNotOverrideSubmittedNeedle() {
        let other = SearchState(submittedNeedle: "other", pasteboard: pasteboard)
        pasteboard.string = "old"
        let submitted = SearchState(submittedNeedle: "new", pasteboard: pasteboard)
        let version = pasteboard.changeCount
        other.readPasteboardNeedle()
        #expect(other.needle.text == "old")
        other.writePasteboardNeedle()
        #expect(pasteboard.changeCount == version)
        submitted.readPasteboardNeedle()
        #expect(submitted.needle.text == "new")

        pasteboard.string = "old"
        submitted.readPasteboardNeedle()
        #expect(submitted.needle.text == "old")
    }

    @Test func writingCanonicalVariantsPreservesExactNeedleBytes() {
        let composed = "CAFÉ"
        let decomposed = "CAFE\u{301}"
        pasteboard.string = composed
        let sut = SearchState(submittedNeedle: decomposed, pasteboard: pasteboard)
        sut.writePasteboardNeedle()
        #expect(pasteboard.string?.utf8.elementsEqual(decomposed.utf8) == true)
    }

    @Test func writePasteboardNeedle_writesPasteboard() {
        let sut = SearchState(
            from: StartSearch(c: .init(needle: nil)),
            pasteboard: pasteboard
        )
        sut.setNeedle("sut")
        sut.writePasteboardNeedle()
        #expect(pasteboard.string(forType: .string) == "sut")
    }

    @Test func setNeedle_clearsNeedleSelection() {
        let sut = SearchState(
            from: StartSearch(c: .init(needle: nil)),
            pasteboard: pasteboard
        )
        sut.needle.selection = sut.needle.text.startIndex..<sut.needle.text.endIndex

        sut.setNeedle("x")

        #expect(sut.needle.text == "x")
        #expect(sut.needle.selection == nil)
    }

    @Test func readPasteboardNeedle_whenPasteboardNeedleIsNil() {
        let sut = SearchState(
            from: StartSearch(c: .init(needle: nil)),
            pasteboard: pasteboard
        )
        pasteboard.clearContents()
        sut.setNeedle("sut")
        sut.readPasteboardNeedle()
        #expect(sut.needle.text == "sut")
    }

    @Test func readPasteboardNeedle_whenPasteboardNeedleIsValid() {
        let sut = SearchState(
            from: StartSearch(c: .init(needle: nil)),
            pasteboard: pasteboard
        )
        sut.setNeedle("sut")
        sut.readPasteboardNeedle()
        #expect(sut.needle.text == "pb")
    }

    @Test func readPasteboardNeedle_setsNeedleSelectionRange() {
        let sut = SearchState(
            from: StartSearch(c: .init(needle: nil)),
            pasteboard: pasteboard
        )
        sut.setNeedle("sut")
        sut.readPasteboardNeedle()

        let expected = "pb".startIndex..<"pb".endIndex
        #expect(sut.needle.selection == expected)
    }
}
