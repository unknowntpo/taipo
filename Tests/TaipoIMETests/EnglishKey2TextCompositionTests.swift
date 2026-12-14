import Foundation
import Testing
@testable import TaipoIME
import TaipoKey2Text

// Spec 054: EN 26-key Key2Text soft-key composition (pure logic; the keyboard wires it to IOSKey2TextEngine).

private let width = 402.0

private func enKeys() -> [KeyGeometry] { GboardEnglishGeometry.makeKeys(keyboardWidth: width) }

private func center(_ ch: Character) -> (x: Double, y: Double) {
    let frame = enKeys().first { $0.char == ch }!.frame
    return (frame.midX, frame.midY)
}

private func softKey(_ ch: Character) -> Key2TextSoftKey {
    let c = center(ch)
    return SpatialTouchNormalizer.computeTopKSoftKeys(
        x: c.x, y: c.y, keys: enKeys(),
        unitKeyWidth: GboardEnglishGeometry.unitKeyWidth(forKeyboardWidth: width),
        keyHeight: GboardEnglishGeometry.keyHeight
    )!
}

@Test("AB1: 26-key EN Top-3 soft keys sum to 1, descend, lead with the nearest key; a 0.58 slip toward a neighbor keeps both in Top-3")
func ab1EnglishSoftKeys() throws {
    let keys = enKeys()
    #expect(keys.count == 26)
    for key in keys {
        let sk = softKey(key.char)
        #expect(sk.candidates.count == 3)
        #expect(sk.primaryKey == key.char)
        #expect(abs(sk.probabilities.reduce(0, +) - 1.0) < 1e-4)
        #expect(zip(sk.probabilities, sk.probabilities.dropFirst()).allSatisfy { $0 >= $1 })
    }
    // Intended `i`, finger lands 58% of the way to `o` (Stage 2B eval slip model).
    let i = center("i"), o = center("o")
    let x = i.x + 0.58 * (o.x - i.x), y = i.y + 0.58 * (o.y - i.y)
    let resolved = try #require(SpatialTouchNormalizer.resolveEnglishTouch(
        x: x, y: y, keys: keys, keyboardWidth: width, rawBuffer: "practo",
        calibrator: TouchOffsetCalibrator(), gripCalibrationEnabled: false, resolver: nil,
        invisibleTouchEnabled: true, supportsSoftKeyMix: true, isSecureInput: false))
    let sk = try #require(resolved.softKey)
    #expect(resolved.key == "o")
    #expect(sk.keys.contains("i") && sk.keys.contains("o"))
    #expect(abs(sk.probabilities.reduce(0, +) - 1.0) < 1e-4)
    // Secure Input never produces soft keys.
    let secure = try #require(SpatialTouchNormalizer.resolveEnglishTouch(
        x: x, y: y, keys: keys, keyboardWidth: width, rawBuffer: "",
        calibrator: TouchOffsetCalibrator(), gripCalibrationEnabled: false, resolver: nil,
        invisibleTouchEnabled: false, supportsSoftKeyMix: true, isSecureInput: true))
    #expect(secure.softKey == nil)
}

@Test("AB2: composition keeps typed text as marked text and soft keys 1:1; uppercase letters get uppercase soft keys")
func ab2CompositionBuffer() throws {
    var c = EnglishKey2TextComposition()
    #expect(c.isEmpty)
    let ok1 = c.append("H", softKey: softKey("h")); #expect(ok1)
    let ok2 = c.append("i", softKey: softKey("i")); #expect(ok2)
    c.appendSpace()
    let ok3 = c.append("y", softKey: nil); #expect(ok3)
    #expect(c.markedText == "Hi y")
    #expect(c.keys == "Hi y")
    #expect(c.softKeys.count == 4)
    #expect(c.softKeys[0].keys.allSatisfy { $0.isUppercase })
    #expect(c.softKeys[0].primaryKey == "H")
    #expect(c.softKeys[1].primaryKey == "i")
    #expect(c.softKeys[2] == .oneHot(" "))
    #expect(c.softKeys[3] == .oneHot("y"))
    c.deleteBackward()
    #expect(c.keys == "Hi ")
    #expect(c.softKeys.count == 3)
    c.deleteBackward(); c.deleteBackward(); c.deleteBackward()
    #expect(c.isEmpty)
    c.deleteBackward()
    #expect(c.isEmpty)
}

@Test("AB3: model output applies only to the keys it was computed for; Chinese, newline, and empty output are rejected")
func ab3ConversionValidity() {
    var c = EnglishKey2TextComposition()
    for ch in "pleaze" { _ = c.append(ch, softKey: nil) }
    #expect(c.applyConversion("please", forKeys: "pleaz") == false)
    #expect(c.converted == nil)
    let ok4 = c.applyConversion("please", forKeys: "pleaze"); #expect(ok4)
    #expect(c.converted == "please")
    _ = c.append("x", softKey: nil)
    #expect(c.converted == nil)
    #expect(c.applyConversion("pleaze與", forKeys: "pleazex") == false)
    #expect(c.applyConversion("plea\nze", forKeys: "pleazex") == false)
    #expect(c.applyConversion("", forKeys: "pleazex") == false)
    #expect(c.converted == nil)
    #expect(c.commitText == "pleazex")
}

@Test("AB4: Shift/CapsLock letters survive a lowercase model output")
func ab4TypedCase() {
    #expect(EnglishKey2TextComposition.applyTypedCase("this is a good day", typed: "This is a Good dsy") == "This is a Good day")
    #expect(EnglishKey2TextComposition.applyTypedCase("nasa rocks", typed: "NASA rocjs") == "NASA rocks")
    #expect(EnglishKey2TextComposition.applyTypedCase("good morning all", typed: "Goodmorning all") == "Good morning all")
    #expect(EnglishKey2TextComposition.applyTypedCase("GitHub is up", typed: "github is up") == "GitHub is up")
    #expect(EnglishKey2TextComposition.applyTypedCase("", typed: "A") == "")
}

@Test("AB5: commit text and candidate order: [model, typed], trailing space restored, no duplicate")
func ab5CommitAndCandidates() {
    var c = EnglishKey2TextComposition()
    for ch in "practoce " { if ch == " " { c.appendSpace() } else { _ = c.append(ch, softKey: nil) } }
    #expect(c.candidates == ["practoce "])
    let ok5 = c.applyConversion("practice", forKeys: "practoce "); #expect(ok5)
    #expect(c.commitText == "practice ")
    #expect(c.candidates == ["practice ", "practoce "])
    var same = EnglishKey2TextComposition()
    for ch in "hello" { _ = same.append(ch, softKey: nil) }
    let ok6 = same.applyConversion("hello", forKeys: "hello"); #expect(ok6)
    #expect(same.candidates == ["hello"])
    #expect(same.commitText == "hello")
}

@Test("AB6: composition is full at 120 keys and rejects non-ASCII characters")
func ab6LimitsAndASCII() {
    var c = EnglishKey2TextComposition()
    #expect(c.append("注", softKey: nil) == false)
    #expect(c.isEmpty)
    for _ in 0 ..< EnglishKey2TextComposition.maxKeys - 1 { _ = c.append("a", softKey: nil) }
    #expect(!c.isFull)
    _ = c.append("a", softKey: nil)
    #expect(c.isFull)
    #expect(EnglishKey2TextComposition.maxKeys == 120)
}
