import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 056 Behavior 10 (UI/UX 設計師 P0 #1): raw Dachen key strings mixing letters with punctuation or
// digits (`b0c.jrm,2`) never show as a verbatim candidate while composing Chinese.

private func session(wholeSentence: Bool) throws -> CompositionSession {
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-056g-\(UUID().uuidString)/user.json"))
    return CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                              wholeSentenceKey2Text: { wholeSentence }, isSecureInput: { false })
}

private func type(_ keys: String, _ s: CompositionSession) {
    for ch in keys { _ = s.handle(ch == " " ? .space : .char(ch)) }
}

@Suite struct GibberishVerbatimTests {
    @Test("CC9: the rule decoder never lists raw keys next to other candidates", arguments: ["b0c.jrm,2", "b0c.jrm", "ru,4a;"])
    func ruleDecoder(keys: String) throws {
        let s = try session(wholeSentence: false)
        type(keys, s)
        let list = s.candidates.map { "\($0.text):\($0.source)" }
        #expect(!s.candidates.isEmpty)
        if s.candidates.count == 1 {
            // Nothing decodes (toneless `b0c.jrm,2`): the lone literal stays so Enter still commits something.
            #expect(s.candidates[0].source == .literal, "\(list)")
        } else {
            #expect(!s.displayCandidates.contains(keys), "\(keys): \(list)")
        }
    }

    @Test("CC9: b0c.jrm,2 is not offered verbatim after a Key2Text result")
    func generated() throws {
        let s = try session(wholeSentence: true)
        type("b0c.jrm,2", s)
        #expect(s.insertGenerated(["然後"], ifBuffer: s.buffer))
        let list = s.candidates.map { "\($0.text):\($0.source)" }
        #expect(s.displayCandidates.first == "然後")
        #expect(!s.displayCandidates.contains("b0c.jrm,2"), "\(list)")
        let snapshot = try #require(s.segmentEditSnapshot())
        #expect(!snapshot.sentenceAlternatives.contains("b0c.jrm,2"))
    }

    @Test("CC9: toneless xuvu0mup after a Key2Text result shows no raw keys at #2")
    func tonelessGenerated() throws {
        let s = try session(wholeSentence: true)
        type("xuvu0mup", s)
        #expect(s.insertGenerated(["立現語音"], ifBuffer: s.buffer))
        #expect(s.displayCandidates.first == "立現語音")
        #expect(!s.displayCandidates.contains("xuvu0mup"), "\(s.displayCandidates.prefix(6))")
    }

    @Test("CC9: a text Key2Text itself produced is kept even when it looks like raw keys, and #1 is never dropped")
    func modelChosenKept() throws {
        let s = try session(wholeSentence: true)
        type("hello,", s)
        #expect(s.insertGenerated(["哈囉，", "hello,"], ifBuffer: s.buffer) || s.displayCandidates.contains("hello,"))
        #expect(s.displayCandidates.contains("hello,"), "\(s.displayCandidates.prefix(6))")
        let lone = try session(wholeSentence: false)
        type("b0c.jrm,2", lone)
        #expect(lone.candidates.first?.source == .literal, "the only candidate stays: \(lone.displayCandidates)")
    }

    @Test("CC9: short ASCII words and CLI tokens keep their verbatim candidate",
          arguments: ["rex", "env", "npm", "zsh", "./foo", "--flag", "-v", "../"])
    func validTokensUnaffected(token: String) throws {
        for whole in [false, true] {
            let s = try session(wholeSentence: whole)
            type(token, s)
            if whole { _ = s.insertGenerated(["趕快來", "出來", "回來", "起來"], ifBuffer: token) }
            #expect(s.displayCandidates.contains(token), "\(token) whole=\(whole): \(s.displayCandidates)")
        }
    }

    @Test("CC9: the gibberish rule needs positive Dachen evidence: it flags raw keys (b0c.jrm,2, xuvu0mup) but not words, mixed alphanumeric tokens, paths, URLs, versions, or protected digits")
    func classifier() throws {
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-056g-\(UUID().uuidString)/user.json"))
        for keys in ["b0c.jrm,2", "b0c.jrm", "xuvu0mup", "su3cl3", "ru,4a;"] {
            #expect(CompositionSession.isGibberishVerbatimKeys(keys, lexicon: decoder), "\(keys)")
        }
        for keys in ["rex", "npm", "mp3", "x86", "h264", "./foo", "--flag", "-v", "/usr/bin", "https://a.b",
                     "www.foo", "v4.2", "node.js", "0912345678", "a@b.c", "Hello,", "x", "", "hello,",
                     "log4j", "k8s", "3d", "h2o", "v5", "gpt4", "i18n", "py3", "utf8", "md5",
                     "vue.js", "x.com", "t.co", "e.g.", "i.e.", "u.s.", "a/b", "y/n", "m3u8", "ie9", "ios9",
                     "c99", "c89", "s25", "a18"] {
            #expect(!CompositionSession.isGibberishVerbatimKeys(keys, lexicon: decoder), "\(keys)")
        }
    }

    @Test("CC9: mixed alphanumeric English tokens keep their verbatim candidate when the model returns Chinese",
          arguments: ["log4j", "k8s", "3d", "h2o", "v5", "gpt4", "mp3", "npm", "c99", "c89"])
    func mixedTokensKeptAfterChineseModelOutput(token: String) throws {
        let s = try session(wholeSentence: true)
        type(token, s)
        let before = s.displayCandidates.contains(token)
        #expect(s.insertGenerated(["然後"], ifBuffer: token))
        #expect(s.displayCandidates.first == "然後")
        #expect(before, "\(token) is a candidate before the model result: \(s.displayCandidates)")
        #expect(s.displayCandidates.contains(token), "\(token): \(s.displayCandidates)")
    }
}
