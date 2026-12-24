import XCTest

/// Spec 062 HX1: what the host field really holds while a part is locked and after the sentence is
/// sent. The keyboard extension types into a real field; nothing here is an in-memory stand-in.
/// Needs the simulator set up by `scripts/ios/drive.sh setup`.
@MainActor
final class SegmentPrefixHostTests: XCTestCase {
    /// 字 is y4; the model shows 次 first, as in the recording.
    private static let keys = "cl3i 5k4ek4zp 2j04g;4y42k7feature"
    private static let shown = "好喔這個分段上次的 feature"
    /// What the rail offers for this sentence: 好喔這, 好喔, 好; after 好喔 is locked: 這個分段, 這個, 這.
    private static let parts = ["好喔", "這個分段"]

    override func setUp() { continueAfterFailure = false }

    /// Types the sentence and waits for the whole sentence and its first prefix word.
    private func draft(_ field: KeyboardDriver.Field) throws -> KeyboardDriver {
        let driver = KeyboardDriver(field: field)
        try driver.open()
        try driver.type(Self.keys)
        let result = try driver.wait(40) { state in
            state.hostText == Self.shown && state.candidates.contains { $0.text == Self.parts[0] }
        }
        XCTAssertTrue(result.met, "no 「\(Self.parts[0])」: \(result.state)")
        // The prefix words are only there with the trial on.
        XCTAssertTrue(result.state.candidates.contains { $0.id.hasPrefix("segmentPrefix-") }, "the trial is off")
        try check(driver, Self.shown, "typed")
        return driver
    }

    /// The article holds exactly `text`, and all of it is still marked. Where the host reports what is marked,
    /// missing data is a failure. `sends`: how often the field was told to finish marked text (UIKit field only).
    private func check(_ driver: KeyboardDriver, _ text: String, _ step: String, marked: String? = nil, sends: Int = 0,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let state = try driver.settled()
        let calls = state.hostCalls.joined(separator: "\n")
        XCTAssertEqual(state.hostText, text, "\(step); calls:\n\(calls)", file: file, line: line)
        if driver.reportsMarkedText {
            XCTAssertEqual(state.hostMarked, marked ?? text, "marked, \(step); calls:\n\(calls)", file: file, line: line)
        }
        if driver.reportsCalls {
            XCTAssertFalse(state.hostCalls.isEmpty, "the field reported no calls, \(step)", file: file, line: line)
            XCTAssertEqual(state.sends, sends, "sends, \(step); calls:\n\(calls)", file: file, line: line)
        }
    }

    /// After `text` was sent: exactly once, the rail is empty, and a new word starts after it. Without
    /// the last two a host that does not report its marked text could hold a draft that was never sent.
    private func checkSent(_ driver: KeyboardDriver, _ text: String, _ step: String,
                           file: StaticString = #filePath, line: UInt = #line) throws {
        // After a changed character the sentence list is empty anyway: the grains and 復原 must be gone too.
        let ended = try driver.wait(10) { $0.candidates.isEmpty && $0.grains.isEmpty && !$0.buttons.contains("draftUndo") }
        XCTAssertTrue(ended.met, "the draft is still there, \(step): \(ended.state)", file: file, line: line)
        try check(driver, text, step, marked: "", sends: 1, file: file, line: line)
        try driver.type("ji3")
        _ = try driver.wait(10) { $0.hostText == text + "我" }
        try check(driver, text + "我", "ji3 \(step)", marked: "我", sends: 1, file: file, line: line)
        try driver.press("delete")
        try driver.press("delete")
        try driver.press("delete")
        _ = try driver.wait(10) { $0.hostText == text }
        try check(driver, text, "ji3 deleted, \(step)", marked: "", sends: 1, file: file, line: line)
    }

    private func lock(_ driver: KeyboardDriver, _ text: String) throws {
        let before = try driver.state().candidates.map(\.text)
        try driver.tapCandidate(text)
        XCTAssertTrue(try driver.wait(10) { !$0.candidates.isEmpty && $0.candidates.map(\.text) != before }.met, "the rail did not change after 「\(text)」")
    }

    // MARK: HX1: the owner's recording of 1.1 (2)

    private func locksEditsAndSends(_ field: KeyboardDriver.Field) throws {
        let driver = try draft(field)
        for part in Self.parts {
            try lock(driver, part)
            try check(driver, Self.shown, "after the lock of 「\(part)」")
        }
        try driver.tap(id: "expandPicker")
        XCTAssertTrue(try driver.wait(10) { state in state.grains.contains { $0.text == "次" } }.met, "no draft grains")
        try driver.tapGrain("次")
        XCTAssertTrue(try driver.showInGrid("字"), "no 字 in the grid")
        try check(driver, Self.shown, "after ⌄")
        try driver.tapGrid("字")
        let edited = Self.shown.replacingOccurrences(of: "次", with: "字")
        XCTAssertTrue(try driver.wait(10) { $0.hostText == edited }.met, "次 → 字")
        try check(driver, edited, "after 次 → 字")
        try driver.tap(id: "collapsePicker")
        try driver.press("enter")
        try checkSent(driver, edited, "after Enter")
    }

    func testHX1a_textView() throws { try locksEditsAndSends(.textview) }
    func testHX1b_taipoTryBox() throws { try locksEditsAndSends(.taipo) }
    func testHX1c_textField() throws { try locksEditsAndSends(.textfield) }
    func testHX1d_textEditor() throws { try locksEditsAndSends(.texteditor) }

    // MARK: HX3: the next key right after the whole sentence was sent

    private func typesRightAfterEnter(_ field: KeyboardDriver.Field) throws {
        let driver = try draft(field)
        try driver.press("enter")
        try driver.type("ji3")
        _ = try driver.wait(10) { $0.hostText == Self.shown + "我" }
        try check(driver, Self.shown + "我", "ji3 right after Enter", marked: "我", sends: 1)
    }

    func testHX3a_textView() throws { try typesRightAfterEnter(.textview) }
    func testHX3b_taipoTryBox() throws { try typesRightAfterEnter(.taipo) }

    func testSC26LastKeysAndReturnWhileTheHostIsBusy() throws {
        let driver = KeyboardDriver(field: .textview)
        driver.app.launchEnvironment["TAIPO_HOST_BUSY_MARK"] = "1"
        try driver.open()
        try driver.type("ji3cp3")
        let before = try driver.settled()
        try driver.typeAndConfirmWhileHostIsBusy("cl3")
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        let after = try driver.settled()
        let calls = after.hostCalls.joined(separator: "\n")
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.lifetime = .keepAlways
        add(attachment)
        print("[SC26] host[\(after.hostText)] sends=\(after.sends - before.sends)\n\(calls)")
        XCTAssertTrue(calls.contains("busy mark began") && calls.contains("busy mark ended"), calls)
        XCTAssertEqual(after.sends, before.sends + 1, calls)
        XCTAssertEqual(after.hostText, "我很好", calls)
        XCTAssertEqual(after.hostMarked, "", calls)
        XCTAssertLessThan(try XCTUnwrap(driver.blueUnderlineWidth(in: screenshot, state: after)), 12)
    }

    func testSC27CorrectionCanOpenThePrecisePickerAtTheCaret() throws {
        let driver = KeyboardDriver(field: .textview)
        try driver.open()
        try driver.type("e; y94 xj4 g;4")
        let typed = try driver.wait { $0.hostText == "剛在路上" || $0.hostText == "剛在陸上" }
        XCTAssertTrue(typed.met, "\(typed.state)")
        try driver.holdSpacebar(sliding: [-2, 2])
        let held = try driver.state()
        XCTAssertTrue(held.buttons.contains("expandPicker"))
        XCTAssertTrue(held.candidates.contains { $0.text == "上" && $0.id.hasPrefix("correctGrain-") })
        try driver.tap(id: "expandPicker")
        let opened = try driver.wait { $0.buttons.contains("collapsePicker") && $0.grid.contains { $0.text == "尚" } }
        XCTAssertTrue(opened.met, "The grid should offer the last grain's homophones. \(opened.state)")
        try driver.tap(id: "collapsePicker")
        XCTAssertTrue(try driver.state().grid.isEmpty)
        try driver.holdSpacebar()
        try driver.tap(id: "expandPicker")
        try driver.tapGrid("尚")
        let sent = try driver.settled()
        XCTAssertEqual(sent.hostText, String(typed.state.hostText.dropLast()) + "尚")
        XCTAssertNil(sent.hostMarkedRange)
        XCTAssertEqual(sent.sends, typed.state.sends + 1)
    }

    func testSC28SpaceAfterMixedReplacementDoesNotCommitAToneDigit() throws {
        let driver = KeyboardDriver(field: .textview)
        try driver.open()
        try driver.type("taipo u vu84")
        XCTAssertTrue(try driver.wait { $0.hostText == "taipo 一下" }.met)
        try driver.flick(.left)
        try driver.flick(.up)
        let english = try driver.state()
        XCTAssertEqual(english.hostText, "tail 一下")
        try driver.press("space")
        try driver.holdSpacebar()
        try driver.type("m3")
        let retyped = try driver.state()
        XCTAssertEqual(retyped.hostText, "tail 一與")
        try driver.press("space")
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        let afterSpace = try driver.state()
        XCTAssertEqual(afterSpace.hostText.trimmingCharacters(in: .whitespaces), retyped.hostText)
        let prefix = try XCTUnwrap(afterSpace.candidates.first { $0.id.hasPrefix("segmentPrefix-") && $0.text == "tail" })
        try driver.tapCandidate(prefix.id)
        let locked = try driver.state()
        XCTAssertEqual(locked.hostText, afterSpace.hostText)
        XCTAssertNotEqual(locked.candidates.first?.text, afterSpace.candidates.first?.text)
        try driver.press("enter")
        let sent = try driver.settled()
        XCTAssertEqual(sent.hostText.trimmingCharacters(in: .whitespaces), retyped.hostText)
        XCTAssertNil(sent.hostMarkedRange)
        XCTAssertEqual(sent.sends, retyped.sends + 1)
    }

    // MARK: HX4: the underline after Enter

    /// Prints how long the host still holds marked text after Enter (the recording showed an underline
    /// for about 1.8 s); at the end nothing is marked.
    func testHX4_underlineAfterEnter() throws {
        let driver = try draft(.textview)
        let composing = try driver.state()
        let before = XCUIScreen.main.screenshot()
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(driver.blueUnderlineWidth(in: before, state: composing)), 12)
        try driver.press("enter")
        let start = Date()
        let result = try driver.wait(5) { $0.hostMarked == "" }
        print(String(format: "[HX4] marked text gone by %.2f s (polling included)", Date().timeIntervalSince(start)))
        print("[HX4] calls:\n" + result.state.hostCalls.joined(separator: "\n"))
        XCTAssertTrue(result.met, "still marked: \(result.state.hostMarked ?? "nil")")
        let after = XCUIScreen.main.screenshot()
        XCTAssertLessThan(try XCTUnwrap(driver.blueUnderlineWidth(in: after, state: result.state)), 12)
        try checkSent(driver, Self.shown, "after Enter")
    }

    // MARK: HX5: locks in a row, Backspace, and a candidate

    func testHX5_locksBackspaceAndCandidate() throws {
        let driver = try draft(.textview)
        try lock(driver, Self.parts[0])
        try check(driver, Self.shown, "first lock")
        XCTAssertEqual(try driver.state().candidates.first?.text, String(Self.shown.dropFirst(Self.parts[0].count)))
        try lock(driver, Self.parts[1])
        try check(driver, Self.shown, "second lock")
        XCTAssertEqual(try driver.state().candidates.first?.text, String(Self.shown.dropFirst(Self.parts.joined().count)))
        try driver.press("delete")
        try check(driver, Self.shown, "first Backspace")
        try driver.press("delete")
        try check(driver, Self.shown, "second Backspace")
        XCTAssertEqual(try driver.state().candidates.first?.text, Self.shown, "both locks are gone")
        for part in Self.parts { try lock(driver, part) }
        let rest = try XCTUnwrap(driver.state().candidates.first?.text)
        try driver.tapCandidate(rest)
        try checkSent(driver, Self.parts.joined() + rest, "after the candidate 「\(rest)」")
        XCTAssertEqual(Self.parts.joined() + rest, Self.shown)
        try driver.press("delete")
        try check(driver, String(Self.shown.dropLast()), "after the host deletes the last character", marked: "", sends: 1)
    }

    // MARK: HX6: a long sentence next to prefix words

    /// TG2, TG8: the owner's sentence: the prefix words longest first, the first one on screen without scrolling,
    /// and the shortened sentence sends all of it.
    func testHX6_longSentence() throws {
        let sentence = "今天下班之後可以一起去 bar", words = ["今天下班之後", "今天下班", "今天"]
        let driver = KeyboardDriver(field: .textview)
        try driver.open()
        try driver.type("rup wu0 vu8410 5 c.4dk3u3u fu3fm4bar")
        let result = try driver.wait(40) { $0.candidates.prefix(4).map(\.text) == [sentence] + words }
        XCTAssertTrue(result.met, "\(result.state)")
        let picture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        picture.name = "HX6"
        picture.lifetime = .keepAlways
        add(picture)
        let word = try XCTUnwrap(result.state.candidates.first { $0.text == words[0] })
        XCTAssertTrue(word.visible, "\(word)")
        try driver.tapCandidate(sentence)
        try checkSent(driver, sentence, "after the shortened sentence")
    }

    // MARK: HX7: a pick, and the text to its right decoded again

    /// LK7: 黃 → 皇 also changes 志 to 制 in the field; nothing is sent until Enter; 復原 takes both back.
    func testHX7_pickRecomputesTheRight() throws {
        let driver = KeyboardDriver(field: .textview)
        try driver.open()
        try driver.type("ji3q/6u.3cj;654jo3")
        XCTAssertTrue(try driver.wait(40) { state in state.candidates.contains { $0.text == "我朋友" } }.met)
        try check(driver, "我朋友黃志偉", "typed")
        for undoes in [true, false] {
            try driver.tap(id: "expandPicker")
            XCTAssertTrue(try driver.wait(10) { state in state.grains.contains { $0.text == "黃" } }.met, "no draft grains")
            try driver.tapGrain("黃")
            XCTAssertTrue(try driver.showInGrid("皇"), "no 皇 in the grid")
            try driver.tapGrid("皇")
            let picked = try driver.wait(10) { $0.hostText == "我朋友皇制偉" }
            XCTAssertTrue(picked.met, "\(picked.state)")
            try check(driver, "我朋友皇制偉", "picked")
            try driver.tap(id: undoes ? "draftUndo" : "collapsePicker")
            if undoes {
                _ = try driver.wait(10) { $0.hostText == "我朋友黃志偉" }
                try check(driver, "我朋友黃志偉", "undone")
                if try driver.state().buttons.contains("collapsePicker") { try driver.tap(id: "collapsePicker") }
            }
        }
        try driver.press("enter")
        try checkSent(driver, "我朋友皇制偉", "after Enter")
    }

    // MARK: HX8: another field while composing

    /// Types 我朋友 in A, which stays marked, taps B, types one more key, then Enter. Prints both fields after each
    /// step: B must get only its own key, and A must stay as it was.
    private func goesToAnotherField(_ field: KeyboardDriver.Field) throws {
        let driver = KeyboardDriver(field: field, hasSecond: true)
        try driver.open()
        try driver.type("ji3q/6u.3")
        let typed = try driver.wait(40) { $0.hostText == "我朋友" && $0.hostMarked == "我朋友" }
        XCTAssertTrue(typed.met, "\(typed.state)")
        var seen: [(step: String, a: String, b: String)] = []
        func note(_ step: String) throws {
            let state = try driver.settled()
            seen.append((step, state.hostText, state.secondText))
            print("[HX8] \(Int(ProcessInfo.processInfo.systemUptime * 1000)) \(field.rawValue) \(step): A「\(state.hostText)」 B「\(state.secondText)」 marked \(state.hostMarked ?? "?") rail \(state.candidates.prefix(3).map(\.text))")
        }
        try note("typed in A")
        try driver.tapSecondField()
        try note("B tapped")
        try driver.type("u")
        try note("one key in B")
        try driver.press("enter")
        try note("Enter")
        for now in seen {
            XCTAssertEqual(now.a, "我朋友", "A, \(now.step)")
            XCTAssertFalse(now.b.contains("朋"), "B got the draft of A, \(now.step): \(now.b)")
        }
    }

    func testHX8a_textView() throws { continueAfterFailure = true; try goesToAnotherField(.textview) }
    func testHX8b_uiTextField() throws { continueAfterFailure = true; try goesToAnotherField(.uitextfield) }
    func testHX8c_textEditor() throws { continueAfterFailure = true; try goesToAnotherField(.texteditor) }

    /// The focus goes to B by itself some time after a button, and the key is tapped meanwhile: before, during and
    /// after the move. A tap takes the test about 0.3 s, so ten delays, 40 ms apart, sweep over it. Whenever the key
    /// came, A's draft is never in B, with one exception that the keyboard cannot see (Spec 065, known limits): the
    /// host moved the focus, the keyboard was not told yet, and its write lands in B. The recorder's log of the
    /// keyboard (`TAIPO_DRIVE_KEYBOARD_LOG`, scripts/ios/drive/TextInputLog.m) tells the two apart.
    private func typesDuringTheMove(_ field: KeyboardDriver.Field) throws {
        continueAfterFailure = true
        let path = try XCTUnwrap(ProcessInfo.processInfo.environment["TAIPO_DRIVE_KEYBOARD_LOG"], "needs the recorder's keyboard log")
        /// Lines of the keyboard since `start`: the time, and the call (a write, or what the host told).
        func calls(since start: Double) throws -> [(time: Double, call: String)] {
            try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").compactMap { line in
                guard let space = line.firstIndex(of: " "), let time = Double(line[..<space]), time >= start else { return nil }
                return (time, String(line[space...].prefix { $0 != "|" }))
            }
        }
        var early = 0
        let driver = KeyboardDriver(field: field, hasSecond: true)
        try driver.open()
        for delay in stride(from: 300, through: 660, by: 40) {
            try driver.clear()
            try driver.tapFirstField()
            try driver.type("ji3q/6u.3")
            let typed = try driver.wait(40) { $0.hostText == "我朋友" }
            XCTAssertTrue(typed.met, "\(delay): \(typed.state)")
            let start = ProcessInfo.processInfo.systemUptime * 1000
            print("[HX8d] \(Int(start)) \(field.rawValue) \(delay) move")
            try driver.tap(id: "hostMove\(delay)")
            try driver.type("u")
            let end = try driver.settled()
            print("[HX8d] \(Int(ProcessInfo.processInfo.systemUptime * 1000)) \(field.rawValue) \(delay) A「\(end.hostText)」 B「\(end.secondText)」")
            let calls = try calls(since: start)
            let told = try XCTUnwrap(calls.first { $0.call.contains("keyboard told textDidChange") }, "\(delay): no move in the log").time
            let oldDraft = calls.filter { $0.call.contains("setMarkedText[") && !$0.call.contains("done ") && $0.call.contains("朋") }
            XCTAssertTrue(oldDraft.allSatisfy { $0.time < told }, "\(delay): the draft of A was written after the keyboard was told: \(oldDraft), told \(told)")
            if end.secondText.contains("朋") {
                early += 1
                let last = try XCTUnwrap(oldDraft.last, "\(delay): B has the draft of A, and no write explains it: \(end.secondText)")
                print(String(format: "[HX8d] %@ %d written %.1f ms before the keyboard was told: B「%@」", field.rawValue, delay, told - last.time, end.secondText))
            }
        }
        print("[HX8d] total \(field.rawValue) \(early) of 10 landed in B before the keyboard was told")
    }

    func testHX8d_textViewDuringTheMove() throws { try typesDuringTheMove(.textview) }
    func testHX8e_uiTextFieldDuringTheMove() throws { try typesDuringTheMove(.uitextfield) }
    func testHX8f_textEditorDuringTheMove() throws { try typesDuringTheMove(.texteditor) }

    // MARK: ID1: what the host tells the keyboard about its field

    /// No claim about the keyboard: every step prints its time, to read next to `TaipoKeyboard.log` of
    /// `scripts/ios/drive/TextInputLog.m` (document identifier, text around the caret, change callbacks).
    private func stepsInTwoFields(_ field: KeyboardDriver.Field) throws {
        let driver = KeyboardDriver(field: field, hasSecond: true)
        try driver.open()
        func step(_ name: String, _ act: () throws -> Void) throws {
            print("[ID1] \(Int(ProcessInfo.processInfo.systemUptime * 1000)) \(field.rawValue) \(name)")
            try act()
            let state = try driver.settled()
            print("[ID1]   A「\(state.hostText)」 B「\(state.secondText)」 marked \(state.hostMarked ?? "?")")
        }
        try step("type in empty A") { try driver.type("ji3") }
        try step("send") { try driver.press("enter") }
        try step("type after text in A") { try driver.type("ji3") }
        try step("delete the draft") { for _ in 0 ..< 3 { try driver.press("delete") } }
        try step("delete all of A") { try driver.press("delete") }
        try step("type in A again") { try driver.type("ji3") }
        try step("close the keyboard") { try driver.closeKeyboard() }
        try step("open it in A") {
            try driver.tapFirstField()
            try driver.showTaipo()
        }
        try step("type in A after opening") { try driver.type("ji3") }
        try step("to B, A has a draft") { try driver.tapSecondField() }
        try step("type in B") { try driver.type("u") }
        try step("send in B") { try driver.press("enter") }
        try step("to A, no draft") { try driver.tapFirstField() }
        try step("type in A at the end") { try driver.type("ji3") }
        try step("the host clears both fields") { try driver.clear() }
    }

    func testID1a_textView() throws { try stepsInTwoFields(.textview) }
    func testID1b_uiTextField() throws { try stepsInTwoFields(.uitextfield) }
    func testID1c_textEditor() throws { try stepsInTwoFields(.texteditor) }

    // MARK: RP1: typing on right after a sentence was sent

    /// HX1b once showed 「…feature我我」: the sentence was sent, then `ji3` gave 我 twice. Every round changes a
    /// character and sends the sentence (no prefix word, so older versions do the same), then types `ji3` and sends
    /// it `TAIPO_DRIVE_SHORT` times. The expected article is built here from what was typed, never read back, and it
    /// is compared only once the field is stable, also after every Enter. After a wrong article the round ends and
    /// the next one starts from an empty field. Prints each wrong round and fails at the end.
    private func typesOnAfterSending(_ field: KeyboardDriver.Field) throws {
        let env = ProcessInfo.processInfo.environment
        let rounds = Int(env["TAIPO_DRIVE_ROUNDS"] ?? "") ?? 3, short = Int(env["TAIPO_DRIVE_SHORT"] ?? "") ?? 5
        let driver = KeyboardDriver(field: field)
        try driver.open()
        var compared = 0, wrong = 0, words = 0
        /// Waits for the text, then for the field to stay the same: a second 我 may come late.
        func compare(_ expected: String, _ what: String) throws -> Bool {
            _ = try driver.wait(8) { $0.hostText == expected }
            let state = try driver.settled()
            let ok = state.hostText == expected
            compared += 1
            if !ok { wrong += 1 }
            let now = Int(ProcessInfo.processInfo.systemUptime * 1000)
            print("[RP1] \(now) \(field.rawValue) \(what) \(ok ? "ok" : "WRONG 「\(state.hostText)」 expected 「\(expected)」")")
            return ok
        }
        rounds: for round in 1 ... max(1, rounds) {
            try driver.clear()
            guard try compare("", "round \(round) cleared") else { continue }
            try driver.type(Self.keys)
            _ = try driver.wait(40) { $0.hostText == Self.shown && !$0.candidates.isEmpty }
            guard try compare(Self.shown, "round \(round) typed") else {
                try driver.press("enter")
                continue
            }
            try driver.tap(id: "expandPicker")
            _ = try driver.wait(10) { state in state.grains.contains { $0.text == "次" } }
            try driver.tapGrain("次")
            _ = try driver.showInGrid("字")
            try driver.tapGrid("字")
            var expected = Self.shown.replacingOccurrences(of: "次", with: "字")
            _ = try driver.wait(10) { $0.hostText == expected }
            if try driver.state().buttons.contains("collapsePicker") { try driver.tap(id: "collapsePicker") }
            try driver.press("enter")
            guard try compare(expected, "round \(round) sent") else { continue }
            for word in 1 ... max(1, short) {
                try driver.type("ji3")
                words += 1
                expected += "我"
                guard try compare(expected, "round \(round) word \(word)") else { continue rounds }
                try driver.press("enter")
                guard try compare(expected, "round \(round) word \(word) sent") else { continue rounds }
            }
        }
        print("[RP1] total \(field.rawValue) \(wrong) wrong of \(compared) comparisons, \(words) words")
        XCTAssertEqual(wrong, 0)
    }

    func testRP1a_taipoTryBox() throws { try typesOnAfterSending(.taipo) }
    func testRP1b_textView() throws { try typesOnAfterSending(.textview) }
    func testRP1c_uiTextField() throws { try typesOnAfterSending(.uitextfield) }

    // MARK: TY1: typing only

    /// Types the same keys 10 times without touching the rail. After every round the article is what the
    /// rail shows as sentence #1, once, and nothing was sent on the way. `TAIPO_DRIVE_TRIAL` (on / off) is
    /// what the caller switched the trial to: the rail must agree.
    private func typesOnly(_ field: KeyboardDriver.Field) throws {
        continueAfterFailure = true
        let driver = KeyboardDriver(field: field)
        try driver.open()
        let wanted = ProcessInfo.processInfo.environment["TAIPO_DRIVE_TRIAL"]
        for round in 1 ... 10 {
            try driver.clear()
            let sendsBefore = try driver.settled(5).sends
            try driver.type("cl3i 5k4ek4zp 2j04g;4y42k7")
            let state = try driver.settled(5)
            let shown = state.candidates.first?.text ?? ""
            let locks = state.candidates.contains { $0.id.hasPrefix("segmentPrefix-") }
            var ok = state.hostText == shown && !shown.isEmpty
            if driver.reportsMarkedText, state.hostMarked != shown { ok = false }
            if driver.reportsCalls, state.hostCalls.isEmpty || state.sends != sendsBefore { ok = false }
            if let wanted { XCTAssertEqual(locks ? "on" : "off", wanted, "the trial switch, round \(round)") }
            print("[TY1] \(Int(ProcessInfo.processInfo.systemUptime * 1000)) \(field.rawValue) round \(round) switch \(locks ? "on" : "off") \(ok ? "ok" : "WRONG") 「\(state.hostText)」 rail 「\(shown)」")
            if !ok { print("[TY1] calls:\n" + state.hostCalls.joined(separator: "\n")) }
            XCTAssertTrue(ok, "round \(round): 「\(state.hostText)」, rail 「\(shown)」")
            try driver.press("enter")
        }
    }

    func testTY1a_taipoTryBox() throws { try typesOnly(.taipo) }
    func testTY1b_textEditor() throws { try typesOnly(.texteditor) }
    func testTY1c_textView() throws { try typesOnly(.textview) }
}
