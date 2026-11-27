import Foundation
import Testing
import TaipoCore
@testable import TaipoIME

/// Records what the keyboard would do to the host app's text field (Spec 009).
final class FakeTarget: TextTarget {
    var text = ""
    var marked = ""
    var log: [String] = []

    func insert(_ string: String) { text += string; log.append("insert \(string)") }
    func setMarked(_ string: String) { marked = string; log.append("mark \(string)") }
    func unmark() { text += marked; marked = ""; log.append("unmark") }
    func deleteBackward() { if !text.isEmpty { text.removeLast() }; log.append("delete") }
    func moveCursor(by offset: Int) { log.append("cursor \(offset)") }
    var visible: String { text + marked }
}

func bridge(_ target: FakeTarget) throws -> KeyboardBridge {
    KeyboardBridge(session: try makeSession(), target: target)
}

@Test("K1: typing shows the first candidate as marked text, Enter commits it")
func bridgeMarksAndCommits() throws {
    let target = FakeTarget()
    let keyboard = try bridge(target)
    for key in parseKeys("ji3") { keyboard.press(key) }
    #expect(target.marked == "我")
    #expect(target.text.isEmpty)
    keyboard.press(.enter)
    #expect(target.text == "我")
    #expect(target.marked.isEmpty)
}

@Test("K2: keys the session does not consume reach the host (space, return, delete on an empty buffer)")
func bridgePassThrough() throws {
    let target = FakeTarget()
    target.text = "ab"
    let keyboard = try bridge(target)
    keyboard.press(.space)
    keyboard.press(.enter)
    keyboard.press(.backspace)
    #expect(target.text == "ab ", "space inserted, return inserted a newline, delete removed it")
    #expect(target.log == ["insert  ", "insert \n", "delete"])
}

@Test("K3: tapping a candidate in the bar commits that candidate")
func bridgeTapCandidate() throws {
    let target = FakeTarget()
    let keyboard = try bridge(target)
    for key in parseKeys("ji3") { keyboard.press(key) }
    keyboard.tapCandidate(1)
    #expect(target.text == "婐")
    #expect(target.marked.isEmpty)
}

@Test("K4: English with a typo commits the fix plus a space; mixed sentence works on iOS too")
func bridgeFuzzyEnglishAndMixed() throws {
    let target = FakeTarget()
    let keyboard = try bridge(target)
    for key in parseKeys("hrllo{Space}5k4ek7cl3vu;4u.32u03tricky{Space}") { keyboard.press(key) }
    #expect(target.text == "hello 這個好像有點 tricky ")
}

@Test("K5: a pause deepens the search and refreshes the marked text")
func bridgePauseDeepens() throws {
    let target = FakeTarget()
    let keyboard = try bridge(target)
    for key in parseKeys("ao6vu;3q2lr3") { keyboard.press(key) }
    #expect(target.marked != "沒想到", "positive control")
    keyboard.pause()
    #expect(target.marked == "沒想到")
}

@Test("K6: every Dachen key on the iOS layout has a Zhuyin label and a key character")
func iosLayoutLabels() {
    let keys = KeyboardLayout.rows.flatMap { $0 }
    #expect(keys.count == 41, "11 + 10 + 10 + 10 layout keys")
    #expect(keys.allSatisfy { Layout.zhuyinSymbol(for: $0) != nil })
    #expect(KeyboardLayout.rows[0].first == "1" && KeyboardLayout.rows[3].last == "/")
}
