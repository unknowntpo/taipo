import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

/// Item #179 (macOS v0.1.2) TB19: `←`/`→` flip pages while the candidate list is open
/// (`isSelecting`), in both non-Vim and Vim modes; with the list closed they walk segments.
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

    @Test("TB19: non-Vim jo3 ↓ then → flips to page 2 (煒 visible), ← flips back, list stays open")
    func nonVimDownArrowPaging() throws {
        let (s, dir) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("jo3", into: s)
        #expect(s.insertGenerated(Self.jo3Beams, ifBuffer: "jo3"))
        _ = s.handle(.down)
        #expect(s.isSelecting && s.segmentCursor == nil && s.pageStart == 0)
        #expect(!s.visibleCandidates.contains("煒"), "page 1: \(s.visibleCandidates)")
        #expect(s.handle(.right) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == nil && s.pageStart == CompositionSession.pageSize)
        #expect(s.visibleCandidates.contains("煒"), "page 2: \(s.visibleCandidates)")
        #expect(s.handle(.left) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == nil && s.pageStart == 0)
        // At the first page ← clamps and keeps the list open.
        #expect(s.handle(.left) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == nil && s.pageStart == 0 && s.buffer == "jo3")
    }

    @Test("TB19: non-Vim jo3 Tab then → flips to page 2, ← flips back, segment stays")
    func nonVimTabArrowPaging() throws {
        let (s, dir) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("jo3", into: s)
        #expect(s.insertGenerated(Self.jo3Beams, ifBuffer: "jo3"))
        _ = s.handle(.tab)
        let seg = try #require(s.segmentCursor)
        #expect(s.isSelecting && s.currentCount > CompositionSession.pageSize)
        #expect(s.handle(.right) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == seg && s.pageStart == CompositionSession.pageSize)
        #expect(s.visibleCandidates.contains("煒"), "page 2: \(s.visibleCandidates)")
        #expect(s.handle(.left) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == seg && s.pageStart == 0)
    }

    @Test("TB19: non-Vim multi segment: ←/→ walk with the list closed, ↓ opens it, ←/→ page, Esc closes, ←/→ walk again")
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
        #expect(s.handle(.right) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == 0 && s.pageStart == start + CompositionSession.pageSize)
        #expect(s.handle(.left) == Self.consumed)
        #expect(s.isSelecting && s.segmentCursor == 0 && s.pageStart == start)

        _ = s.handle(.escape)
        #expect(!s.isSelecting && s.segmentCursor == 0)
        _ = s.handle(.right)
        #expect(s.segmentCursor == 1 && !s.isSelecting)
        _ = s.handle(.left)
        #expect(s.segmentCursor == 0 && !s.isSelecting)
        #expect(last > 0)
    }

    @Test("TB19: Vim Popup ←/→ page exactly like h/l; Normal ←/→ still walk segments")
    func vimArrowPagingMatchesHL() throws {
        let (s, dir) = try makeSession(vim: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("jo3", into: s)
        #expect(s.insertGenerated(Self.jo3Beams, ifBuffer: "jo3"))
        _ = s.handle(.down)
        #expect(s.isSelecting && s.showsCandidateWindow)
        #expect(s.handle(.right) == Self.consumed)
        #expect(s.pageStart == CompositionSession.pageSize && s.isSelecting && s.showsCandidateWindow)
        #expect(s.handle(.left) == Self.consumed)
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
        _ = m.handle(.right)
        let afterRight = m.pageStart
        _ = m.handle(.char("h"))
        #expect(m.pageStart == start && m.segmentCursor == last - 1 && m.isSelecting)
        _ = m.handle(.char("l"))
        #expect(m.pageStart == afterRight && m.segmentCursor == last - 1 && m.isSelecting)
    }

    @Test("TB19: in-place retype list: ↓ opens it, → pages, retype stays active")
    func retypeArrowPaging() throws {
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
        #expect(s.handle(.right) == Self.consumed)
        #expect(s.isRetyping && s.isSelecting && s.pageStart == CompositionSession.pageSize)
        #expect(s.handle(.left) == Self.consumed)
        #expect(s.isRetyping && s.isSelecting && s.pageStart == 0)
    }

    @Test("TB19: footer paging hint shows ← / → 翻頁 (non-Vim) and h / l 翻頁 (Vim)")
    func footerPageHint() {
        #expect(ReviewSettings.candidatePageHint(vim: false) == "← / → 翻頁")
        #expect(ReviewSettings.candidatePageHint(vim: true) == "h / l 翻頁")
    }
}
