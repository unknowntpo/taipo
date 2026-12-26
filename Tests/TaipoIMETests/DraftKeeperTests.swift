import Foundation
import TaipoKey2Text
import Testing
@testable import TaipoCore
@testable import TaipoIME

/// Spec 065 DF23: the draft of a keyboard that was taken away waits in memory for its own field.
@MainActor
@Suite("Spec 065 DF23: a draft waits for its field")
struct DraftKeeperTests {
    private static let a = UUID(), b = UUID()
    private let start = ContinuousClock.now
    private func place(_ document: UUID? = a, _ before: String? = "前文", _ after: String? = nil, selected: String? = nil,
                       hasText: Bool? = true, clears: String = "0") -> DraftKeeper<String>.Place {
        .init(field: HostFieldSnapshot(document: document, before: before, after: after, selected: selected, hasText: hasText), clears: clears)
    }

    @Test("DF23: the same field gets it once")
    func onlyOnce() {
        let keeper = DraftKeeper<String>()
        keeper.keep("我好", in: place(), at: start)
        #expect(keeper.take(in: place(), at: start + .seconds(119)) == "我好")
        #expect(keeper.take(in: place(), at: start + .seconds(119)) == nil)
        keeper.keep("舊", in: place(), at: start)
        keeper.keep("新", in: place(), at: start)
        #expect(keeper.take(in: place(), at: start) == "新", "the last one only")
        #expect(keeper.take(in: place(), at: start) == nil)
        keeper.keep("我好", in: place(), at: start)
        keeper.forget()
        #expect(keeper.take(in: place(), at: start) == nil)
    }

    @Test("DF23: anything else than the same field: not given, and gone for good")
    func anyDifference() {
        let others: [(String, DraftKeeper<String>.Place, Duration)] = [
            ("another field", place(Self.b), .zero), ("no identifier", place(nil), .zero),
            ("other text before", place(Self.a, "前文我好"), .zero), ("a space more", place(Self.a, "前文 "), .zero),
            ("text before not told", place(Self.a, nil), .zero), ("other text after", place(Self.a, "前文", "後"), .zero),
            ("a selection", place(selected: "文"), .zero), ("too late", place(), .seconds(121)),
            ("records cleared", place(clears: "1"), .zero), ("the clock went back", place(), .seconds(-1)),
        ]
        let reasons: [DraftKeeper<String>.Refusal] = [.otherField, .noIdentifier, .otherText, .otherText, .otherText, .otherText,
                                                      .selection, .tooLate, .cleared, .tooLate]
        #expect(reasons.count == others.count)
        for ((name, other, later), reason) in zip(others, reasons) {
            let keeper = DraftKeeper<String>()
            keeper.keep("我好", in: place(), at: start)
            #expect(keeper.take(in: other, at: start + later) == nil, "\(name)")
            #expect(keeper.lastRefusal == reason, "\(name)")
            #expect(keeper.take(in: place(), at: start) == nil, "\(name): gone")
        }
    }

    @Test("DF23: a field without text around the caret must say itself that it is empty, or that it still shows the draft")
    func emptyField() {
        for told in [false, true, nil] as [Bool?] {
            for stillShown in [false, true] {
                let keeper = DraftKeeper<String>()
                keeper.keep("我好", in: place(Self.a, nil), stillShown: stillShown, at: start)
                #expect((keeper.take(in: place(Self.a, "", hasText: told), at: start) != nil) == (told == stillShown),
                        "has text: \(String(describing: told)), still shown: \(stillShown)")
            }
        }
    }

    @Test("DF23: without an identifier nothing is kept, and the older one goes")
    func noIdentifier() {
        let keeper = DraftKeeper<String>()
        keeper.keep("舊", in: place(), at: start)
        keeper.keep("我好", in: place(nil), at: start)
        #expect(keeper.take(in: place(), at: start) == nil)
    }

    @Test("DF23: the time is up: the draft leaves the memory by itself")
    func timeIsUp() {
        var timers: [@MainActor () -> Void] = []
        let keeper = DraftKeeper<String> { _, act in timers.append(act) }
        keeper.keep("舊", in: place(), at: start)
        keeper.keep("新", in: place(), at: start)
        timers[0]()
        #expect(keeper.holdsDraft, "the timer of an older draft")
        timers[1]()
        #expect(!keeper.holdsDraft)
    }

    // MARK: - What the field looks like without the draft

    private func field(before: String?, counts: Bool) -> HostDraftField {
        var field = HostDraftField(HostFieldSnapshot(document: Self.a, before: before))
        for draft in ["每", "每但", "沒但法"] {
            field.wrote(draft)
            field.observe(HostFieldSnapshot(document: Self.a, before: counts ? (before ?? "") + draft : before, hasText: true))
        }
        return field
    }

    @Test("DF23: the text around the draft, without the draft; nothing when it is not surely the field of the draft")
    func aroundTheDraft() {
        func around(_ f: HostDraftField, _ document: UUID?, _ before: String?, selected: String? = nil) -> HostFieldSnapshot? {
            f.around(HostFieldSnapshot(document: document, before: before, selected: selected, hasText: true), drafts: ["沒但法", ""])
        }
        for before in [nil, "前文", "第一行。\n前文 "] as [String?] {
            for counts in [true, false] {
                let f = field(before: before, counts: counts)
                #expect(around(f, Self.a, before)?.before == before, "the host took the draft away")
                #expect(around(f, Self.a, (before ?? "") + "沒但法")?.before == (before ?? ""), "it counts the draft")
                #expect(around(f, Self.b, before) == nil)
                #expect(around(f, nil, before) == nil)
                #expect(around(f, Self.a, "別的") == nil)
                #expect(around(f, Self.a, (before ?? "") + "每但") == nil, "an older draft: the field may keep it")
                #expect(around(f, Self.a, before, selected: "文") == nil)
            }
        }
    }

    @Test("DF23: the app may have taken the draft out, as after 傳送: there is nothing to keep")
    func theAppTookIt() {
        let drafts = ["沒但法"]
        for counts in [true, false] {
            for said in [false, nil] as [Bool?] {
                var f = field(before: nil, counts: counts)
                let empty = HostFieldSnapshot(document: Self.a, hasText: said)
                #expect(f.around(empty, drafts: drafts) == nil, "the field says that it is empty, or nothing")
                f.reported()
                f.observe(empty)
                #expect(f.around(nil, drafts: drafts) == nil, "the same when the host cannot be asked any more")
            }
            // The app puts back the text from before the draft: only its report tells.
            var f = field(before: "前文", counts: counts)
            let rest = HostFieldSnapshot(document: Self.a, before: "前文", hasText: true)
            #expect(f.around(rest, drafts: drafts) != nil, "no report: iOS took it for another keyboard")
            f.reported()
            #expect(f.around(rest, drafts: drafts) == nil)
            #expect(f.around(nil, drafts: drafts) == nil)
            #expect(f.around(HostFieldSnapshot(document: Self.a, before: "前文沒但法", hasText: true), drafts: drafts) != nil, "the draft is seen there")
            f.wrote("沒但法")
            #expect(f.around(rest, drafts: drafts) == nil, "only the candidates are new: nothing went into the field")
            f.marked()
            #expect(f.around(rest, drafts: drafts) != nil, "written again after the report")
        }
    }

    @Test("DF23: the keyboard lost its host: the last text the host told without the draft counts")
    func theHostIsGone() {
        for before in [nil, "前文"] as [String?] {
            for counts in [true, false] {
                #expect(field(before: before, counts: counts).around(nil, drafts: ["沒但法"])?.before == before)
            }
        }
        #expect(HostDraftField(HostFieldSnapshot(document: nil, before: "前文")).around(nil, drafts: ["沒但法"]) == nil, "no identifier")
    }

    // MARK: - The composition

    private func session(whole: Bool, keepsMarks: Bool = false, secure: @escaping () -> Bool = { false }) throws -> CompositionSession {
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-065-\(UUID().uuidString)/user.json"))
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                         wholeSentenceKey2Text: { whole }, isSecureInput: secure, keepPunctuationInComposition: { keepsMarks })
        session.usesConfirmedDraftRail = true
        return session
    }
    private func type(_ keys: String, _ session: CompositionSession) { for key in keys { _ = session.handle(key == " " ? .space : .char(key)) } }

    private func look(_ s: CompositionSession) -> [String] {
        [s.buffer, s.markedText, s.confirmedDraftText, s.unconfirmedDraftText, "\(s.selectedIndex)", "\(s.hasGeneratedForCurrentBuffer)",
         "\(s.segmentLockCount)", "\(s.segmentForcedDecodeRequest?.keys ?? "-")"] + s.displayCandidates + s.segmentTexts
    }

    @Test("DF23: the composition comes back as it was, and goes on the same way",
          arguments: [("whole", true, "ji3cl3", false), ("whole, a prefix confirmed", true, "ji3cl3", true), ("whole, unfinished", true, "ji3cl", false),
                      ("rule engine", false, "ji3cl3", false), ("English", false, "hello", false)])
    func theSameComposition(_ name: String, _ whole: Bool, _ keys: String, _ locks: Bool) throws {
        for next in [[.backspace], [.char("u")], [.backspace, .backspace, .char("3")], [.enter]] as [[Key]] {
            let old = try session(whole: whole)
            type(keys, old)
            if whole, keys == "ji3cl3" { old.insertGenerated(["我好", "我號"], ifBuffer: keys) }
            if locks { #expect(old.lockSegment(try #require(old.segmentPrefixCandidates().first { $0.text == "我" }))) }
            let kept = try #require(old.keptComposition()), new = try session(whole: whole)
            #expect(new.restore(kept))
            #expect(look(new) == look(old), "\(name)")
            #expect(new.draftRevision > old.draftRevision, "a request of the old keyboard is stale")
            for key in next {
                #expect(new.handle(key) == old.handle(key), "\(name), \(key)")
                #expect(look(new) == look(old), "\(name), \(next)")
            }
        }
    }

    @Test("DF23, ST5: a mark typed before the keyboard was changed and deleted after it brings the candidates back")
    func theMarkIsStillAnUndo() throws {
        let old = try session(whole: true, keepsMarks: true), keys = "ji3cl3"
        type(keys, old)
        old.insertGenerated(["我好", "我號", "我豪"], ifBuffer: keys)
        let before = old.displayCandidates
        try #require(before.count >= 3)
        #expect(old.handle(.punctuation("，")).commit == nil, "positive control: it stays in the draft")
        #expect(old.markedText == "我好，" && old.buffer.count == keys.count + 1, "positive control")
        #expect(old.displayCandidates != before, "positive control: the candidates are not there now")
        let new = try session(whole: true, keepsMarks: true)
        #expect(new.restore(try #require(old.keptComposition())))
        for session in [old, new] {
            _ = session.handle(.backspace)
            #expect(session.markedText == "我好" && session.buffer == keys)
            #expect(session.displayCandidates == before)
            #expect(session.hasGeneratedForCurrentBuffer, "not asked again")
        }
    }

    @Test("DF23: no draft, a password field, or keys of a password field: nothing to keep; nothing goes over another draft")
    func whatIsNotKept() throws {
        var secure = false
        let session = try session(whole: true) { secure }
        #expect(session.keptComposition() == nil)
        type("ji3", session)
        let kept = try #require(session.keptComposition())
        secure = true
        #expect(session.keptComposition() == nil)
        let inPassword = try self.session(whole: true) { true }
        #expect(!inPassword.restore(kept) && inPassword.buffer.isEmpty)
        let busy = try self.session(whole: true)
        type("cl3", busy)
        #expect(!busy.restore(kept) && busy.buffer == "cl3")
    }
}

@Suite("Spec 053 MF21: what Developer Mode writes about a kept draft")
struct DraftRecordSourceTests {
    private func function(_ name: String, _ path: String) throws -> String {
        let found = try #require(SourceFunction.all(in: KeyboardSource.read(path)).first { $0.name == name }, "\(name)")
        return KeyboardSource.code(found.body).joined(separator: "\n")
    }

    @Test("MF21: a row is written only after the field was asked again, and `restoreCalled` only after every check passed and the proxy was called")
    func theOrder() throws {
        let path = "iOS/Keyboard/KeyboardViewController.swift"
        let closed = try function("disappeared", path)
        let write = try #require(closed.range(of: "target.only(into:")), row = try #require(closed.range(of: "recordDraft(.draftClosed"))
        // Asked in a statement of its own: with Developer Mode on the host is not asked more often than with it off.
        let asked = try #require(closed.range(of: "\n        let isOrdinary = enter(.closing)\n"))
        let told = try #require(closed.range(of: "if mayRecord, isOrdinary, controller == nil ? mayRecordAfterHost : canTraceInput {"))
        #expect(write.upperBound < asked.lowerBound && asked.upperBound < told.lowerBound && told.upperBound < row.lowerBound)
        let back = try function("restoreKeptDraft", path)
        let refused = try #require(back.range(of: "guard isBack, isDraftOpen else {")), restored = try #require(back.range(of: "note(.restoreCalled)"))
        #expect(refused.upperBound < restored.lowerBound)
        #expect(back.components(separatedBy: "note(.restoreCalled)").count == 2, "nowhere else")
        #expect(try function("recordDraft", path).contains("guard !isSecureInput else { return }"))
    }

    @Test("MF21: the row has codes and whole seconds only, and every reader knows its length")
    func onlyNumbers() throws {
        let source = KeyboardSource.code(try KeyboardSource.read("iOS/Shared/IOSMemoryFlightRecorder.swift")).joined(separator: "\n")
        let start = try #require(source.range(of: "public struct IOSDraftRecord")), end = try #require(source.range(of: "public init(", range: start.upperBound ..< source.endIndex))
        let fields = source[start.upperBound ..< end.lowerBound].matches(of: #/public var (\w+: [\w?]+)/#).map { String($0.1) }
        #expect(fields == ["hasDraft: Bool", "outcome: IOSDraftOutcome", "secondsSinceInput: Int?", "secondsSinceClose: Int?"])
        #expect(source.components(separatedBy: "rowLengths.contains(").count == 3, "the reader of the file and the one of a row")
    }

    @Test("MF21: the iPhone tests that close the keyboard and read the rows are there")
    func theTestsAreThere() throws {
        // They need UIKit and run on the simulator only. Here they cannot be lost without notice.
        for (path, names) in [
            "iOS/UnitTests/IOSKeyboardKeptDraftTests.swift": [
                "testMF21ClosingAndComingBackAreRecorded", "testMF21NothingAboutPasswordAndUnknownFields",
                "testMF21RestoreCalledDoesNotSayThatTheTextIsThere",
                "testMF21TheRowIsWrittenWhenTheControllerIsGone",
            ],
            "iOS/UnitTests/IOSMemoryFlightRecorderTests.swift": ["testMF21DraftRowsHoldCodesAndWholeSecondsOnly"],
        ] {
            let source = try KeyboardSource.read(path)
            #expect(source.matches(of: #/func (testMF21\w*)\(\)/#).map { String($0.1) }.sorted() == names, "\(path)")
        }
    }
}
