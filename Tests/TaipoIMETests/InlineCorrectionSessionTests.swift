import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 056 Behavior 6–9: in-place single-segment replacement, 1-step undo, no tail regeneration.

private func realDecoder() throws -> Decoder {
    try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-056i-\(UUID().uuidString)/user.json"))
}

/// Key2Text gave 立顯語音 for toneless `xuvu0mup`; the session splits it into four characters.
private func ownerSnapshot(_ text: String = "立顯語音") -> SegmentEditSnapshot {
    SegmentEditSnapshot(text: text, pieces: [SegmentEditPiece(text: text, keys: "xuvu0mup", language: .zh)],
                        sentenceAlternatives: [text])
}

private func ownerSession(_ decoder: Decoder) throws -> InlineCorrectionSession {
    let session = try #require(InlineCorrectionSession(snapshot: ownerSnapshot(), isSecureInput: false, lexicon: decoder))
    #expect(session.segments.map(\.text) == ["立", "顯", "語", "音"])
    return session
}

@Suite struct InlineCorrectionSessionTests {
    @Test("CC5: apply replaces only the target segment; the tail stays untouched and no regeneration is requested")
    func applyOnlyTarget() throws {
        let session = try ownerSession(try realDecoder())
        let target = try #require(session.openPicker(at: 0))
        let all = session.candidates(for: target)
        #expect(all.contains { $0.text == "離" })
        #expect(all.count > SegmentCorrectionModel.maxReplacements, "the picker sees the full list")
        #expect(session.apply("離", to: target) == .applied(text: "離顯語音", range: 0..<1))
        #expect(session.segments.map(\.text) == ["離", "顯", "語", "音"], "顯語音 not regenerated")
        #expect(session.model.forcedPrefixForRegeneration(afterEditing: 0) != nil,
                "the old Behavior 12 path would regenerate here; the inline path does not")
        #expect(session.openTarget == nil, "the picker auto-collapses after a pick")
        #expect(session.model.editedIndices == [0])
    }

    @Test("CC5: the applied range is in characters of the spaced text (我要 meeting)")
    func appliedRangeWithSpaces() throws {
        let snapshot = SegmentEditSnapshot(text: "我要 meeting", pieces: [
            SegmentEditPiece(text: "我要", keys: "ji3ul4", language: .zh),
            SegmentEditPiece(text: "meeting", keys: "meeting", language: .en),
        ], sentenceAlternatives: ["我要 meeting"])
        let session = try #require(InlineCorrectionSession(snapshot: snapshot, isSecureInput: false, lexicon: try realDecoder()))
        let index = try #require(session.segments.firstIndex { $0.text == "meeting" })
        let target = try #require(session.openPicker(at: index))
        guard case let .applied(text, range) = session.apply("Meeting", to: target) else { Issue.record("not applied"); return }
        let chars = Array(text)
        #expect(String(chars[range]) == "Meeting")
        #expect(text.hasPrefix("我要 "))
    }

    @Test("CC6: undo reverts exactly one apply; a second undo returns false")
    func undoOneStep() throws {
        let session = try ownerSession(try realDecoder())
        #expect(!session.canUndo)
        #expect(session.apply("離", to: try #require(session.openPicker(at: 0))) != .stale)
        #expect(session.apply("線", to: try #require(session.openPicker(at: 1))) != .stale)
        #expect(session.text == "離線語音")
        #expect(session.undoLastInlineCorrection())
        #expect(session.text == "離顯語音", "only the last pick is reverted")
        #expect(!session.undoLastInlineCorrection(), "one step only")
        #expect(session.text == "離顯語音")
    }

    @Test("CC6: undo makes an open target stale")
    func undoInvalidatesTarget() throws {
        let session = try ownerSession(try realDecoder())
        _ = session.apply("離", to: try #require(session.openPicker(at: 0)))
        let target = try #require(session.openPicker(at: 0))
        #expect(session.undoLastInlineCorrection())
        #expect(session.apply("力", to: target) == .stale)
        #expect(session.text == "立顯語音")
    }

    @Test("CC7: closing the picker keeps every applied replacement")
    func closeKeepsEdit() throws {
        let session = try ownerSession(try realDecoder())
        _ = session.apply("離", to: try #require(session.openPicker(at: 0)))
        _ = session.openPicker(at: 1)
        session.closePicker()
        #expect(session.openTarget == nil)
        #expect(session.text == "離顯語音")
        #expect(session.isEdited)
        #expect(session.canUndo, "closing the picker does not drop the undo record")
    }

    @Test("CC8: a stale model refresh arriving mid-tap is rejected and the target does not shift")
    func staleRefreshRejected() throws {
        let session = try ownerSession(try realDecoder())
        let requestedAt = session.revision
        _ = session.apply("離", to: try #require(session.openPicker(at: 0)))
        let target = try #require(session.openPicker(at: 1))
        // The late result was requested before the apply: rejected, edit kept.
        #expect(!session.refresh(with: ownerSnapshot("立現語音"), requestedAt: requestedAt))
        #expect(session.apply("線", to: target) == .applied(text: "離線語音", range: 1..<2))
    }

    @Test("CC8: a refresh is refused while the picker is open, so the grid never changes under the finger")
    func refreshRefusedWhilePickerOpen() throws {
        let session = try ownerSession(try realDecoder())
        let target = try #require(session.openPicker(at: 1))
        let before = session.candidates(for: target)
        #expect(!session.refresh(with: ownerSnapshot("立現語音"), requestedAt: session.revision))
        #expect(session.candidates(for: target) == before)
        #expect(session.apply("線", to: target) == .applied(text: "立線語音", range: 1..<2))
    }

    @Test("CC8: a fresh refresh with the picker closed is adopted and makes an earlier target stale")
    func freshRefreshInvalidatesTarget() throws {
        let session = try ownerSession(try realDecoder())
        let target = try #require(session.openPicker(at: 1))
        session.closePicker()
        #expect(session.refresh(with: ownerSnapshot("立現語音"), requestedAt: session.revision))
        #expect(session.text == "立現語音")
        #expect(session.apply("線", to: target) == .stale, "the tap meant the old 顯")
        #expect(session.text == "立現語音")
        #expect(session.candidates(for: target).isEmpty)
    }

    @Test("CC8: a refresh is refused once the user has applied a replacement, even at the current revision")
    func refreshRefusedAfterEdit() throws {
        let session = try ownerSession(try realDecoder())
        _ = session.apply("離", to: try #require(session.openPicker(at: 0)))
        #expect(!session.refresh(with: ownerSnapshot("立現語音"), requestedAt: session.revision))
        #expect(session.text == "離顯語音")
    }

    @Test("CC8: invalid targets and inputs change nothing")
    func invalidInputs() throws {
        let decoder = try realDecoder()
        #expect(InlineCorrectionSession(snapshot: ownerSnapshot(), isSecureInput: true, lexicon: decoder) == nil)
        #expect(InlineCorrectionSession(snapshot: nil, isSecureInput: false, lexicon: decoder) == nil)
        let session = try ownerSession(decoder)
        #expect(session.openPicker(at: 9) == nil)
        let target = try #require(session.openPicker(at: 0))
        #expect(session.apply("", to: target) == .invalid)
        #expect(session.text == "立顯語音")
        #expect(!session.isEdited)
    }
}
