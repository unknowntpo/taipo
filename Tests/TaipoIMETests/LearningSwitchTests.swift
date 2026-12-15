import Foundation
import Testing
import TaipoCore
@testable import TaipoIME

@Test("P1: the learning switch defaults to on and round-trips through a preferences domain")
func learningSwitchRoundTrip() throws {
    let (defaults, suite) = try TestDefaults.make()
    defer { TestDefaults.remove(suite) }
    #expect(LearningSettings.isEnabled(in: defaults), "default keeps today's behaviour")
    LearningSettings.setEnabled(false, in: defaults)
    #expect(!LearningSettings.isEnabled(in: defaults))
}

@Test("P2: with learning off, choosing a non-first candidate is neither remembered nor written")
func learningOffWritesNothing() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-learning-\(UUID().uuidString)")
    let url = dir.appendingPathComponent("user.json")
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url)
    let session = CompositionSession(decoder: decoder, isLearningEnabled: { false })
    var committed = ""
    for key in parseKeys("g4cl3{Down}{Down}{Enter}g4cl3") { committed += session.handle(key).commit ?? "" }
    #expect(committed == "示好")
    #expect(session.markedText == "是好", "the earlier choice was not learned")
    #expect(!FileManager.default.fileExists(atPath: url.path), "nothing written to disk")
}

@Test("P3: with learning on (positive control), the same choice is remembered and saved")
func learningOnRemembers() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-learning-\(UUID().uuidString)")
    let url = dir.appendingPathComponent("user.json")
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url)
    let session = CompositionSession(decoder: decoder, isLearningEnabled: { true })
    for key in parseKeys("g4cl3{Down}{Down}{Enter}g4cl3") { _ = session.handle(key) }
    #expect(session.markedText == "示好")
    #expect(FileManager.default.fileExists(atPath: url.path))
}
