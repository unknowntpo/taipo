import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

/// TB19 (Item #179, revised in v0.1.3 by TB23): while the candidate list is open, `-`/`=` and
/// `PageUp`/`PageDown` (Vim `h`/`l`) flip pages and `←`/`→` move to another character with the
/// list kept open; with the list closed `←`/`→` walk segments.
@Suite struct V0p1p2ArrowPagingTests {
    private func makeSession(vim: Bool) throws -> (session: CompositionSession, dir: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-v0p1p2-arrow-\(UUID().uuidString)")
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json"))
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { true },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { true },
            isSecureInput: { false },
            vimEditNavigation: { vim }
        )
        return (session, dir)
    }

    private func typeRaw(_ text: String, into session: CompositionSession) {
        for ch in text {
            _ = ch == " " ? session.handle(.space) : session.handle(.char(ch))
        }
    }

    private static let jo3Beams = ["尾", "唯", "偉", "我"]
    private static let sentenceKeys = "ji3rup wu0 fm4w961o3t au04"
    private static let sentenceBeams = ["我今天去台北吃麵", "我今天去臺北吃麵", "我今天去台北吃面", "我金天去台北吃麵"]
    private static let consumed = Response(consumed: true, commit: nil)

    @Test("TB19: non-Vim jo3 ↓ then = flips to page 2 (煒 visible), - flips back; → keeps the list open on the character")
    func nonVimDownPagingKeys() throws {
        let (s, dir) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("jo3", into: s)
        #expect(s.insertGenerated(Self.jo3Beams, ifBuffer: "jo3"))
        _ = s.handle(.down)
        #expect(s.isSelecting && s.segmentCursor == nil && s.pageStart == 0)
        #expect(!s.visibleCandidates.contains("煒"), "page 1: \(s.visibleCandidates)")
        #expect(s.handle(.equals) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == nil && s.pageStart == CompositionSession.pageSize)
        #expect(s.visibleCandidates.contains("煒"), "page 2: \(s.visibleCandidates)")
        #expect(s.handle(.char("-")) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == nil && s.pageStart == 0)
        // At the first page - clamps and keeps the list open.
        #expect(s.handle(.char("-")) == Self.consumed)
        #expect(s.isSelecting && s.pageStart == 0 && s.buffer == "jo3")
        // TB23: → moves onto the only character and keeps its list open.
        #expect(s.handle(.right) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == 0 && s.buffer == "jo3")
    }

    @Test("TB19: non-Vim jo3 Tab then PageDown flips to page 2, PageUp flips back; ←/→ stay on the only character")
    func nonVimTabPagingKeys() throws {
        let (s, dir) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("jo3", into: s)
        #expect(s.insertGenerated(Self.jo3Beams, ifBuffer: "jo3"))
        _ = s.handle(.tab)
        let seg = try #require(s.segmentCursor)
        #expect(s.isSelecting && s.currentCount > CompositionSession.pageSize)
        #expect(s.handle(.pageDown) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == seg && s.pageStart == CompositionSession.pageSize)
        #expect(s.visibleCandidates.contains("煒"), "page 2: \(s.visibleCandidates)")
        #expect(s.handle(.pageUp) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == seg && s.pageStart == 0)
        #expect(s.handle(.right) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == seg && s.buffer == "jo3")
        #expect(s.handle(.left) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == seg && s.buffer == "jo3")
    }

    @Test("TB19: non-Vim multi segment: ←/→ walk with the list closed, ↓ opens it, =/- page, ←/→ move with it open, Esc closes")
    func nonVimMultiSegmentArrowLayers() throws {
        let (s, dir) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.sentenceKeys, into: s)
        #expect(s.insertGenerated(Self.sentenceBeams, ifBuffer: s.buffer))

        _ = s.handle(.left)
        let last = try #require(s.segmentCursor)
        #expect(!s.isSelecting && s.segmentTexts.count >= 2)
        for _ in 0 ..< s.segmentTexts.count { _ = s.handle(.left) }
        #expect(s.segmentCursor == 0 && !s.isSelecting)

        _ = s.handle(.down)
        #expect(s.isSelecting && s.segmentCursor == 0)
        #expect(s.currentCount > CompositionSession.pageSize)
        let start = s.pageStart
        #expect(s.handle(.equals) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == 0 && s.pageStart == start + CompositionSession.pageSize)
        #expect(s.handle(.char("-")) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == 0 && s.pageStart == start)

        // TB23: with the list open → moves to the next stop and keeps the list open.
        #expect(s.handle(.right) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == 1)
        #expect(s.handle(.left) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == 0)

        _ = s.handle(.escape)
        #expect(!s.isSelecting && s.segmentCursor == 0)
        _ = s.handle(.right)
        #expect(s.segmentCursor == 1 && !s.isSelecting)
        _ = s.handle(.left)
        #expect(s.segmentCursor == 0 && !s.isSelecting)
        #expect(last > 0)
    }

    @Test("TB19: Vim Popup -/= page; Popup ←/→ move to another stop with the list open; Normal ←/→ still walk segments")
    func vimPagingAndArrows() throws {
        let (s, dir) = try makeSession(vim: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("jo3", into: s)
        #expect(s.insertGenerated(Self.jo3Beams, ifBuffer: "jo3"))
        _ = s.handle(.down)
        #expect(s.isSelecting && s.showsCandidateWindow)
        #expect(s.handle(.equals) == Self.consumed)
        #expect(s.pageStart == CompositionSession.pageSize && s.isSelecting && s.showsCandidateWindow)
        #expect(s.handle(.char("-")) == Self.consumed)
        #expect(s.pageStart == 0 && s.isSelecting)

        let (m, mdir) = try makeSession(vim: true)
        defer { try? FileManager.default.removeItem(at: mdir) }
        typeRaw(Self.sentenceKeys, into: m)
        #expect(m.insertGenerated(Self.sentenceBeams, ifBuffer: m.buffer))
        _ = m.handle(.left)
        let last = try #require(m.segmentCursor)
        _ = m.handle(.left)
        #expect(m.segmentCursor == last - 1 && !m.isSelecting && !m.showsCandidateWindow)
        _ = m.handle(.char("j"))
        #expect(m.isSelecting && m.segmentCursor == last - 1)
        let start = m.pageStart
        _ = m.handle(.equals)
        #expect(m.segmentCursor == last - 1 && m.isSelecting)
        _ = m.handle(.char("-"))
        #expect(m.pageStart == start && m.segmentCursor == last - 1 && m.isSelecting)
        // TB23: Popup ←/→ move to another stop (characters) and keep the popup open.
        _ = m.handle(.right)
        let afterRight = try #require(m.segmentCursor)
        #expect(afterRight > last - 1 && m.isSelecting && m.showsCandidateWindow)
        _ = m.handle(.left)
        #expect((m.segmentCursor ?? .max) < afterRight && m.isSelecting && m.showsCandidateWindow)
    }

    @Test("TB19: in-place retype list: ↓ opens it, = pages, retype stays active; → keeps the retyped text and opens the next stop")
    func retypePagingAndArrows() throws {
        let (s, dir) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("5;{Space}ji45/454fm06x4".replacingOccurrences(of: "{Space}", with: " "), into: s)
        #expect(s.insertGenerated(["蟑握政治權利"], ifBuffer: s.buffer))
        _ = s.handle(.left)
        while let c = s.segmentCursor, c > 0 { _ = s.handle(.left) }
        _ = s.handle(.backspace)
        typeRaw("jo3", into: s)
        #expect(s.isRetyping)
        _ = s.handle(.down)
        #expect(s.isSelecting && s.pageStart == 0 && s.currentCount > CompositionSession.pageSize)
        #expect(s.handle(.equals) == Self.consumed)
        #expect(s.isRetyping && s.isSelecting && s.pageStart == CompositionSession.pageSize)
        #expect(s.handle(.char("-")) == Self.consumed)
        #expect(s.isRetyping && s.isSelecting && s.pageStart == 0)
        let shown = s.markedText
        #expect(s.handle(.right) == Self.consumed)
        #expect(!s.isRetyping && s.isSelecting && s.segmentCursor == 1 && s.markedText == shown)
    }

    @Test("TB23: footer hint shows -/= 翻頁 · ←/→ 換字 (non-Vim) and -/= 翻頁 · h/l 換字 (Vim)")
    func footerPageHint() {
        #expect(ReviewSettings.candidatePageHint(vim: false) == "-/= 翻頁 · ←/→ 換字")
        #expect(ReviewSettings.candidatePageHint(vim: true) == "-/= 翻頁 · h/l 換字")
    }
}
