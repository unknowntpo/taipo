import Foundation
import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 051 on iOS: the segment-tap correction panel's model, lifecycle, and tap guard, run
/// against the bundled lexicon inside the iOS test host.
final class IOSSegmentEditTests: XCTestCase {
    private final class RecordingTarget: TextTarget {
        var text = ""
        var marked = ""
        var log: [String] = []
        func insert(_ string: String) { text += string; log.append("insert \(string)") }
        func setMarked(_ string: String) { marked = string; log.append("mark \(string)") }
        func unmark() { text += marked; marked = ""; log.append("unmark") }
        func deleteBackward() { if !text.isEmpty { text.removeLast() }; log.append("delete") }
        func moveCursor(by offset: Int) { log.append("cursor \(offset)") }
    }

    private static let lexicon = Result { try Lexicon.bundled() }
    /// 我以經祭出信件 / 我已經寄出信件 in Dachen keys.
    private static let keys: [Key] = "ji3u3ru/ ru4tj vup4ru04".map { $0 == " " ? .space : .char($0) }

    private func makeDecoder() throws -> Decoder {
        try Decoder(lexicon: Self.lexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-051-ios-\(UUID().uuidString)/user.json"))
    }

    private func makeBridge(secure: Bool = false) throws -> (KeyboardBridge, RecordingTarget, Decoder) {
        let decoder = try makeDecoder()
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false },
                                         wholeSentenceKey2Text: { true }, isSecureInput: { secure })
        let target = RecordingTarget()
        let bridge = KeyboardBridge(session: session, target: target)
        for key in Self.keys { bridge.press(key) }
        _ = bridge.insertGenerated(["我以經祭出信件", "我已經寄出信件"], ifBuffer: session.key2TextInput)
        return (bridge, target, decoder)
    }

    func testEditOneSegmentThenCommitInsertsCorrectedSentence() throws {
        let (bridge, target, decoder) = try makeBridge()
        XCTAssertEqual(target.marked, "我以經祭出信件")
        let edit = SegmentEditController()
        XCTAssertTrue(edit.begin(snapshot: bridge.session.segmentEditSnapshot(), isSecureInput: false, lexicon: decoder))
        XCTAssertEqual(edit.text, "我以經祭出信件")
        XCTAssertGreaterThan(edit.segments.count, 1)

        let wrong = try XCTUnwrap(edit.segments.firstIndex { $0.text.contains("祭") })
        edit.select(wrong)
        let fixed = edit.segments[wrong].text.replacingOccurrences(of: "祭", with: "寄")
        let index = try XCTUnwrap(edit.replacements.firstIndex { $0.text == fixed })
        XCTAssertTrue(edit.applyReplacement(index))
        XCTAssertEqual(edit.text, "我以經寄出信件", "only the tapped segment changed")
        bridge.previewMarked(edit.text)
        XCTAssertEqual(target.marked, "我以經寄出信件")

        let text = try XCTUnwrap(edit.commit())
        target.log.removeAll()
        bridge.commitEdited(text)
        XCTAssertEqual(target.text, "我以經寄出信件")
        XCTAssertTrue(target.marked.isEmpty)
        XCTAssertEqual(target.log, ["mark ", "unmark", "insert 我以經寄出信件"])
        XCTAssertTrue(bridge.session.buffer.isEmpty)
        XCTAssertFalse(edit.isActive)
    }

    /// Spec 051 SE20/SE23: Owner TestFlight report — 離線語音 typed toneless, Key2Text gave 立現語音,
    /// and every character showed 沒有其他候選. Toneless, spec-literal, and empty keys all get homophones.
    func testOwnerReproTonelessKeysOfferCrossToneHomophones() throws {
        let decoder = try makeDecoder()
        for keys in ["xuvu0mup", "xuv0mup", ""] {
            let edit = SegmentEditController()
            let snapshot = SegmentEditSnapshot(text: "立現語音", pieces: [SegmentEditPiece(text: "立現語音", keys: keys, language: .zh)],
                                               sentenceAlternatives: ["立現語音"])
            XCTAssertTrue(edit.begin(snapshot: snapshot, isSecureInput: false, lexicon: decoder))
            XCTAssertEqual(edit.segments.map(\.text), ["立", "現", "語", "音"], "keys '\(keys)'")
            let wanted: [[String]] = [["離", "力", "利", "理"], ["線", "先", "顯"], ["雨", "與"], ["因", "陰", "銀"]]
            for (index, words) in wanted.enumerated() {
                edit.select(index)
                let texts = edit.replacements.map(\.text)
                XCTAssertFalse(texts.isEmpty, "segment \(index) keys '\(keys)': 沒有其他候選")
                XCTAssertLessThanOrEqual(texts.count, SegmentCorrectionModel.maxReplacements)
                for word in words { XCTAssertTrue(texts.contains(word), "segment \(index) keys '\(keys)' missing \(word): \(texts)") }
            }
        }
    }

    /// Spec 051 SE23: the real session path — toneless keys, Key2Text output, panel, fix two characters.
    func testOwnerReproEndToEndFixesToTheIntendedSentence() throws {
        let decoder = try makeDecoder()
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false },
                                         wholeSentenceKey2Text: { true }, isSecureInput: { false })
        let target = RecordingTarget()
        let bridge = KeyboardBridge(session: session, target: target)
        for ch in "xuvu0mup" { bridge.press(.char(ch)) }
        XCTAssertTrue(bridge.insertGenerated(["立現語音"], ifBuffer: session.key2TextInput))
        XCTAssertEqual(target.marked, "立現語音")
        let edit = SegmentEditController()
        XCTAssertTrue(edit.begin(snapshot: session.segmentEditSnapshot(), isSecureInput: false, lexicon: decoder))
        XCTAssertEqual(edit.segments.map(\.text), ["立", "現", "語", "音"])
        for index in edit.segments.indices {
            edit.select(index)
            XCTAssertFalse(edit.replacements.isEmpty, "segment \(index): 沒有其他候選")
        }
        edit.select(0)
        XCTAssertTrue(edit.applyReplacement(try XCTUnwrap(edit.replacements.firstIndex { $0.text == "離" })))
        edit.select(1)
        XCTAssertTrue(edit.applyReplacement(try XCTUnwrap(edit.replacements.firstIndex { $0.text == "線" })))
        XCTAssertEqual(edit.commit(), "離線語音")
    }

    func testCancelRestoresTheComposition() throws {
        let (bridge, target, decoder) = try makeBridge()
        let edit = SegmentEditController()
        XCTAssertTrue(edit.begin(snapshot: bridge.session.segmentEditSnapshot(), isSecureInput: false, lexicon: decoder))
        XCTAssertTrue(edit.deleteSelected())
        bridge.previewMarked(edit.text)
        XCTAssertNotEqual(target.marked, "我以經祭出信件")
        edit.cancel()
        bridge.syncMarkedText()
        XCTAssertEqual(target.marked, "我以經祭出信件")
        XCTAssertTrue(target.text.isEmpty)
    }

    func testRawKeysFallbackTurnsASegmentIntoEnglish() throws {
        let (bridge, _, decoder) = try makeBridge()
        let edit = SegmentEditController()
        XCTAssertTrue(edit.begin(snapshot: bridge.session.segmentEditSnapshot(), isSecureInput: false, lexicon: decoder))
        edit.select(0)
        let raw = try XCTUnwrap(edit.replacements.firstIndex { $0.source == .rawKeys })
        XCTAssertEqual(edit.replacements[raw].text, "ji3")
        XCTAssertTrue(edit.applyReplacement(raw))
        XCTAssertTrue(edit.text.hasPrefix("ji3 "), edit.text)
    }

    func testSecureInputNeverEntersEditMode() throws {
        let (bridge, _, decoder) = try makeBridge(secure: true)
        XCTAssertNil(bridge.session.segmentEditSnapshot())
        let edit = SegmentEditController()
        XCTAssertFalse(edit.begin(snapshot: bridge.session.segmentEditSnapshot(), isSecureInput: true, lexicon: decoder))
        XCTAssertFalse(edit.isActive)
    }

    func testCandidateTapSurvivesAnAsyncListUpdate() {
        var gate = CandidateListFreezeGate<String>()
        gate.beginTouch()
        XCTAssertNil(gate.offer(["究", "舊", "就"]))
        XCTAssertEqual(gate.endTouch(), ["究", "舊", "就"])
        XCTAssertEqual(CandidateTapResolver.resolve(tappedText: "就", snapshotIndex: 0, current: ["究", "舊", "就"]), .index(2))
        XCTAssertEqual(CandidateTapResolver.resolve(tappedText: "就能", snapshotIndex: 0, current: ["究"]), .literal("就能"))
        XCTAssertTrue(ChipTapTolerance.isTap(travel: 4))
        XCTAssertFalse(ChipTapTolerance.isTap(travel: 30))
    }

    func testSnapshotAndReplacementsAreFast() throws {
        let (bridge, _, decoder) = try makeBridge()
        let edit = SegmentEditController()
        let start = Date()
        XCTAssertTrue(edit.begin(snapshot: bridge.session.segmentEditSnapshot(), isSecureInput: false, lexicon: decoder))
        _ = edit.replacements
        let ms = Date().timeIntervalSince(start) * 1000
        print("Spec 051 SE14 panel open: \(String(format: "%.2f", ms)) ms")
        XCTAssertLessThan(ms, 250, "generous CI bound; the spec records the measured value")
    }

    /// Spec 051 SE5: the panel opens on the most recently typed segment.
    func testBeginSelectsTheLastSegment() throws {
        let (bridge, _, decoder) = try makeBridge()
        let edit = SegmentEditController()
        XCTAssertTrue(edit.begin(snapshot: bridge.session.segmentEditSnapshot(), isSecureInput: false, lexicon: decoder))
        XCTAssertEqual(edit.selectedIndex, edit.segments.count - 1)
        XCTAssertFalse(edit.replacements.isEmpty, "the last word has replacements to offer")
        XCTAssertFalse(edit.begin(snapshot: nil, isSecureInput: false, lexicon: decoder))
        XCTAssertEqual(edit.selectedIndex, 0, "inactive and empty stays safe")
    }

    /// Spec 051 SE16: opening the panel puts the composition back after the host dropped it.
    func testReassertMarkedRestoresADroppedComposition() throws {
        let (bridge, target, _) = try makeBridge()
        target.marked = ""
        bridge.syncMarkedText()
        XCTAssertEqual(target.marked, "", "the dedupe skips the write")
        bridge.reassertMarked()
        XCTAssertEqual(target.marked, "我以經祭出信件")
        XCTAssertTrue(target.text.isEmpty)
    }

    /// Spec 051 SE17: scrubbing across the real segment chips moves the selection one segment at a time.
    func testScrubAcrossSegmentsSelectsEachInTurn() throws {
        let (bridge, _, decoder) = try makeBridge()
        let edit = SegmentEditController()
        XCTAssertTrue(edit.begin(snapshot: bridge.session.segmentEditSnapshot(), isSecureInput: false, lexicon: decoder))
        let count = edit.segments.count
        XCTAssertGreaterThan(count, 2)
        let spans = (0..<count).map { Double($0) * 50 ... Double($0) * 50 + 44 }
        var tracker = SegmentScrubTracker(current: edit.selectedIndex)
        var visited: [Int] = []
        for x in stride(from: Double(count) * 50, through: 0, by: -5) {
            if let index = tracker.move(toX: x, spans: spans) {
                edit.select(index)
                visited.append(index)
            }
        }
        XCTAssertEqual(visited, Array((0..<(count - 1)).reversed()), "one transition per segment, no repeats")
        XCTAssertEqual(edit.selectedIndex, 0)
        XCTAssertFalse(edit.replacements.isEmpty)
    }

    /// Spec 051 SE18: SwiftUI lays out all three action buttons at a comfortable width.
    @MainActor
    func testActionBarButtonsStayWideAt375And420() throws {
        for width: CGFloat in [375, 420] {
            var measured: [String: CGFloat] = [:]
            let bar = SegmentEditActionBar(
                colors: .init(normalBackground: .gray, normalForeground: .primary,
                              prominentBackground: .blue, prominentForeground: .white),
                canDelete: true, onCancel: {}, onDelete: {}, onCommit: {},
                onButtonWidths: { measured = $0 }
            )
            let host = UIHostingController(rootView: bar.frame(width: width))
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 100))
            window.rootViewController = host
            window.isHidden = false
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()
            let deadline = Date().addingTimeInterval(2)
            while measured.count < 3, Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                host.view.layoutIfNeeded()
            }
            window.isHidden = true
            XCTAssertEqual(Set(measured.keys), [SegmentEditActionBar.cancelID, SegmentEditActionBar.deleteID,
                                                SegmentEditActionBar.commitID], "@\(width)")
            for (id, w) in measured {
                XCTAssertGreaterThanOrEqual(w, 70, "\(id) @\(width)")
            }
            XCTAssertLessThanOrEqual(measured.values.reduce(0, +) + 16, width, "@\(width)")
        }
    }
}
