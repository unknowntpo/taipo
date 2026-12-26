import Foundation
import Testing
import TaipoCore
import TaipoIME
@testable import TaipoSim

@MainActor @Suite struct MacFallbackTailTests {
    @Test("KX53: Mac disabled, failed and timed-out model keep the same lossless preview and commit")
    func kx53Fallback() throws {
        let url = try #require(Bundle.module.url(forResource: "Cases/mac-fallback-tail", withExtension: "json"))
        for scenario in try SimCaseFile.load(url) {
            let result = try runner(nil).run(scenario)
            #expect(result.passed, "\(scenario.id): \(result.failures)")
        }
        let modelRunner = try SimRunner(lexicon: simLexicon.get(), model: SimKey2Text(table: [:]), config: SimConfig())
        let errors: [Key2TextClientError] = [.model(.inferenceFailed), .displayTimeout]
        for error in errors {
            let drive = try Drive(runner: modelRunner, profile: .mac, learning: false, seeds: [])
            defer { drive.cleanUp() }
            drive.type("su3cl3rex")
            let session = drive.session
            #expect(session.markedText == "你好 rex")
            let outcome = Key2TextPolicy.finishBeforeCommit(for: .equals, session: session, cancelPause: {}) { keys, timeout in
                #expect(keys == "su3cl3rex")
                #expect(timeout == 0.2)
                return .failure(error)
            }
            #expect(outcome == .failed(error))
            #expect(session.handle(.equals) == Response(consumed: false, commit: "你好 rex"))

            drive.type("su3cl3rex")
            // Key2Text may reuse a rule candidate that itself contains deletion edits.
            #expect(session.insertGenerated("你好x", ifBuffer: "su3cl3rex"))
            #expect(session.markedText == "你好x")
            #expect(session.handle(.enter).commit == "你好x")

            drive.type("su3cl3rex")
            _ = session.handle(.down)
            let original = try #require(session.displayCandidates.firstIndex(of: "你好x"))
            #expect(session.selectInCandidateWindow(original) == "你好x")
        }
    }

    @Test("KX53: the learned Chinese prefix keeps its reading and both Tab segments are selectable")
    func kx53LearnedPrefix() throws {
        let seeds = [SimSeed(keys: "su3cl3", text: "你好", manual: true)]
        let drive = try Drive(runner: runner(nil), profile: .mac, learning: false, seeds: seeds)
        defer { drive.cleanUp() }
        let session = drive.session
        drive.type("su3cl3")
        #expect(session.markedText == "你好")
        drive.type("rex")
        #expect(session.markedText == "你好 rex")
        #expect(session.segmentTexts == ["你好", "rex"])
        #expect(session.segmentEditSnapshot()?.pieces.map(\.keys) == ["su3cl3", "rex"])
        #expect(session.handle(.enter).commit == "你好 rex")

        drive.type("su3cl3rex")
        #expect(session.handle(.tab).commit == nil)
        #expect(session.segmentCursor == 1)
        let english = try #require(session.visibleCandidates.firstIndex(of: "re"))
        #expect(session.selectInCandidateWindow(english) == nil)
        #expect(session.markedText == "你好 re")
        _ = session.handle(.left)
        _ = session.handle(.down)
        let chinese = try #require(session.visibleCandidates.firstIndex(of: "妳好"))
        #expect(session.selectInCandidateWindow(chinese) == nil)
        #expect(session.segmentTexts == ["妳好", "re"])
        #expect(session.segmentEditSnapshot()?.pieces.map(\.keys) == ["su3cl3", "rex"])
        #expect(session.handle(.enter).commit == "妳好 re")
    }

    @Test("KX53: a 41-key clause preserves the last chunk with and without an earlier model reply")
    func kx53LongClause() throws {
        let modelRunner = try SimRunner(lexicon: simLexicon.get(), model: SimKey2Text(table: [:]), config: SimConfig())
        let prefixKeys = String(repeating: "vu,4vu,4", count: 4)
        let suffixKeys = "su3cl3rex"
        let rulePrefix = "謝謝謝謝謝謝謝謝"
        let modelPrefix = "謝謝，真的非常感謝"
        for anchor in [nil, modelPrefix] as [String?] {
            let drive = try Drive(runner: modelRunner, profile: .mac, learning: false, seeds: [])
            defer { drive.cleanUp() }
            let session = drive.session
            let prefix = anchor ?? rulePrefix
            for pickOriginal in [false, true] {
                drive.type(prefixKeys)
                if let anchor { #expect(session.insertGenerated(anchor, ifBuffer: prefixKeys)) }
                drive.type(suffixKeys)
                #expect(session.key2TextInput == prefixKeys + suffixKeys)
                #expect(session.key2TextInput.utf8.count == 41)
                #expect(session.markedText == prefix + "你好 rex")
                #expect(session.displayCandidates == [prefix + "你好 rex", prefix + "你好x"])
                #expect(session.segmentTexts == [prefix + "你好", "rex"])
                let reviewKeys = anchor == nil
                    ? Array(repeating: "vu,4vu,4", count: 4) + ["su3", "cl3", "rex"]
                    : [prefixKeys, "su3", "cl3", "rex"]
                #expect(session.segmentEditSnapshot()?.pieces.map(\.keys) == reviewKeys)

                let outcome = Key2TextPolicy.finishBeforeCommit(for: .enter, session: session, cancelPause: {}) { keys, _ in
                    #expect(keys == prefixKeys + suffixKeys)
                    return .failure(.displayTimeout)
                }
                #expect(outcome == .failed(.displayTimeout))
                if pickOriginal {
                    _ = session.handle(.down)
                    let original = try #require(session.visibleCandidates.firstIndex(of: prefix + "你好x"))
                    #expect(session.selectInCandidateWindow(original) == prefix + "你好x")
                } else {
                    #expect(session.handle(.enter).commit == prefix + "你好 rex")
                }
            }
        }
    }

    @Test("KX53: Tab keeps the known word and key boundaries before a protected long-clause suffix")
    func kx53LongClauseReview() throws {
        let r = try SimRunner(lexicon: simLexicon.get(), model: SimKey2Text(table: [:]), config: SimConfig())
        let wordKeys = "vu,4vu,4"
        let prefixKeys = String(repeating: wordKeys, count: 4)
        let cases: [(fixedKeys: String, fixedText: String, anchor: String?)] = [
            ("", "", nil), ("", "", "非常感謝大家"), ("su3cl3:", "你好：", nil),
        ]
        for (fixedKeys, fixedText, anchor) in cases {
            let drive = try Drive(runner: r, profile: .mac, learning: false, seeds: [])
            defer { drive.cleanUp() }
            let session = drive.session
            drive.type(fixedKeys + prefixKeys)
            if let anchor { #expect(session.insertGenerated(anchor, ifBuffer: prefixKeys)) }
            drive.type(prefixKeys + "su3cl3rex")
            let expected = fixedText + (anchor ?? "謝謝謝謝謝謝謝謝") + "謝謝謝謝謝謝謝謝你好 rex"
            #expect(session.handle(.tab).commit == nil)
            #expect(session.markedText == expected)
            let snapshot = try #require(session.segmentEditSnapshot())
            let fixedTexts = fixedText.isEmpty ? [] : ["你好", "："]
            let fixedSpans = fixedKeys.isEmpty ? [] : ["su3cl3", ":"]
            let earlierTexts = fixedTexts + (anchor.map { [$0] } ?? Array(repeating: "謝謝", count: 4))
            let earlierKeys = fixedSpans + (anchor == nil ? Array(repeating: wordKeys, count: 4) : [prefixKeys])
            #expect(snapshot.pieces.map(\.text) == earlierTexts + Array(repeating: "謝謝", count: 4) + ["你", "好", "rex"])
            #expect(snapshot.pieces.map(\.keys) == earlierKeys + Array(repeating: wordKeys, count: 4) + ["su3", "cl3", "rex"])
            #expect(session.handle(.enter).commit == expected)
        }
    }

    @Test("KX53: simulator cases at a whole-sentence chunk boundary")
    func kx53CrossChunkSimulator() throws {
        let path = try #require(Bundle.module.url(forResource: "Cases/mac-fallback-tail-chunked", withExtension: "json"))
        let r = try SimRunner(lexicon: simLexicon.get(), model: SimKey2Text(table: [:]), config: SimConfig())
        for scenario in try SimCaseFile.load(path) {
            let result = try r.run(scenario)
            #expect(result.passed, "\(scenario.id): \(result.failures)")
        }
    }

    @Test("KX53: a completed Chinese chunk protects English that starts in the next chunk")
    func kx53CrossChunkTail() throws {
        let r = try SimRunner(lexicon: simLexicon.get(), model: SimKey2Text(table: [:]), config: SimConfig())
        let cases = [
            (String(repeating: "su3cl3", count: 5), "你好你好你好你好你好", "oauth", "oath"),
            (String(repeating: "vu,4vu,4", count: 4), "謝謝謝謝謝謝謝謝", "oauth", "oath"),
            (String(repeating: "vu,4vu,4", count: 4), "謝謝謝謝謝謝謝謝", "sqlite", "elite"),
        ]
        for (prefixKeys, rulePrefix, suffix, edited) in cases {
            for anchor in [nil, "非常感謝大家", "非常感謝大家。"] as [String?] {
                let drive = try Drive(runner: r, profile: .mac, learning: false, seeds: [])
                defer { drive.cleanUp() }
                let session = drive.session
                let fullKeys = prefixKeys + suffix
                let expected = (anchor ?? rulePrefix) + " " + suffix
                let original = anchor.map { $0 + edited } ?? (rulePrefix + " " + edited)
                for selectOriginal in [false, true] {
                    drive.type(prefixKeys)
                    if let anchor { #expect(session.insertGenerated(anchor, ifBuffer: prefixKeys)) }
                    drive.type(suffix)
                    #expect(session.key2TextInput == fullKeys)
                    #expect(session.markedText == expected)
                    #expect(session.displayCandidates == [expected, original])
                    #expect(session.segmentTexts == [anchor ?? rulePrefix, suffix])
                    #expect(session.segmentEditSnapshot()?.pieces.last?.keys == suffix)

                    drive.type("8")
                    drive.press(.backspace)
                    #expect(session.key2TextInput == fullKeys)
                    #expect(session.markedText == expected)
                    drive.press(.backspace)
                    drive.type(String(suffix.suffix(1)))
                    #expect(session.markedText == expected)

                    let outcome = Key2TextPolicy.finishBeforeCommit(for: .enter, session: session, cancelPause: {}) { keys, _ in
                        #expect(keys == fullKeys)
                        return .failure(.displayTimeout)
                    }
                    #expect(outcome == .failed(.displayTimeout))
                    #expect(session.markedText == expected)
                    if selectOriginal {
                        _ = session.handle(.down)
                        let index = try #require(session.visibleCandidates.firstIndex(of: original))
                        #expect(session.selectInCandidateWindow(index) == original)
                    } else {
                        #expect(session.handle(.enter).commit == expected)
                    }
                }
            }
        }
    }

    @Test("KX53: an exact mixed prefix ending in toned Chinese protects the English suffix")
    func kx53MixedPrefix() throws {
        let r = try SimRunner(lexicon: simLexicon.get(), model: SimKey2Text(table: [:]), config: SimConfig())
        let repeated = String(repeating: "vu,4vu,4", count: 3)
        let cases = [
            ("docker rup wu0 ji3ap7x96hk4g4", "docker 今天我們來測試", 29, "oauth", "oath"),
            ("docker rup wu0 ji3ap7x96hk4g4", "docker 今天我們來測試", 29, "sqlite", "elite"),
            ("hello rup wu0 ji3ap7x96hk4g4", "hello 今天我們來測試", 28, "oauth", "oath"),
            ("hello " + repeated, "hello 謝謝謝謝謝謝", 30, "sqlite", "elite"),
            (repeated + "hellosu3", "謝謝謝謝謝謝 hello 你", 32, "oauth", "oath"),
            ("hello su3cl3", "hello 你好", 12, "oauth", "oath"),
        ]
        for (prefix, text, keyCount, suffix, edited) in cases {
            #expect(prefix.utf8.count == keyCount)
            let drive = try Drive(runner: r, profile: .mac, learning: false, seeds: [])
            defer { drive.cleanUp() }
            let session = drive.session
            let keys = prefix + suffix
            let expected = text + " " + suffix
            let original = text + " " + edited
            for selectOriginal in [false, true] {
                drive.type(keys)
                #expect(session.markedText == expected)
                #expect(session.displayCandidates.first == expected)
                // Short clauses can show the literal Zhuyin row before the original reading.
                let originalIndex = keys.utf8.count <= 32 ? 2 : 1
                #expect(session.displayCandidates.dropFirst(originalIndex).first == original)
                let pieces = try #require(session.segmentEditSnapshot()?.pieces)
                #expect(pieces.map(\.keys).joined() == keys)
                #expect(pieces.last?.keys == suffix)

                drive.type("8")
                drive.press(.backspace)
                #expect(session.key2TextInput == keys)
                #expect(session.markedText == expected)
                drive.press(.backspace)
                drive.type(String(suffix.suffix(1)))
                #expect(session.markedText == expected)

                let outcome = Key2TextPolicy.finishBeforeCommit(for: .enter, session: session, cancelPause: {}) { activeKeys, timeout in
                    #expect(activeKeys == keys)
                    #expect(timeout == 0.2)
                    return .failure(.displayTimeout)
                }
                #expect(outcome == .failed(.displayTimeout))
                #expect(session.markedText == expected)
                if selectOriginal {
                    _ = session.handle(.down)
                    let index = try #require(session.visibleCandidates.firstIndex(of: original))
                    #expect(session.selectInCandidateWindow(index) == original)
                } else {
                    #expect(session.handle(.enter).commit == expected)
                }
            }
        }
    }

    @Test("KX54: English-ending and edited prefixes retain the original rule reading")
    func kx54CrossChunkControls() throws {
        let r = try SimRunner(lexicon: simLexicon.get(), model: SimKey2Text(table: [:]), config: SimConfig())
        let prefixKeys = String(repeating: "vu,4vu,4", count: 4)
        let repeated = String(repeating: "vu,4vu,4", count: 3)
        let cases = [
            ("oauth", "oath"),
            (prefixKeys + "hrllo", "謝謝謝謝謝謝謝謝 hello"),
            (prefixKeys + "su3cl3", "謝謝謝謝謝謝謝謝你好"),
            ("the browser likes the web today oauth", "the browser likes the web today oath"),
            ("hello v" + repeated + "oauth", "hello 謝謝謝謝謝謝 oath"),
            (repeated + "docker oauth", "謝謝謝謝謝謝 dockeroath"),
        ]
        for (keys, expected) in cases {
            let drive = try Drive(runner: r, profile: .mac, learning: false, seeds: [])
            defer { drive.cleanUp() }
            drive.type(keys)
            #expect(drive.session.markedText == expected)
            #expect(!drive.finalGuards.contains("withMacFallbackTail"))
            #expect(drive.session.handle(.enter).commit == expected)
        }
        let ios = try Drive(runner: r, profile: .ios, learning: false, seeds: [])
        defer { ios.cleanUp() }
        ios.type(prefixKeys + "sqlite")
        #expect(ios.session.markedText == "謝謝謝謝謝謝謝謝 elite")
        #expect(!ios.finalGuards.contains("withMacFallbackTail"))
    }

    @Test("KX54: scope, one-tone space, and alternate Mac commit keys")
    func kx54Scope() throws {
        let r = try runner(nil)
        let cases: [(String, String, [String])] = [
            ("wu0 rex", "天 rex", ["enter"]),
            ("su3cl3rex", "你好 rex", ["pagedown"]),
            ("su3cl3rex", "你好 rex:", ["type::", "enter"]),
            ("xu3ge", "理事", ["enter"]),
            ("su3cl3odcker", "你好 docker", ["enter"]),
            ("su3cl3io", "你好 io", ["enter"]),
            ("su3cl3zsh", "你好 zsh", ["enter"]),
            ("su3cl3tls", "你好 tls", ["enter"]),
            ("su3ccl3rex", "你好 re", ["enter"]),
            ("su3cl3reX", "你好 re", ["enter"]),
            ("su3cl3rex8", "你好x8", ["enter"]),
            ("su3cl3rex-", "你好 re 而", ["enter"]),
        ]
        for (keys, text, actions) in cases {
            let result = try r.run(SimCase(id: keys, keys: keys, actions: actions, expectCommit: text))
            #expect(result.passed, "\(keys): \(result.failures)")
        }
        let dictionary = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-tests-\(UUID().uuidString)/user.json")
        let decoder = try TaipoCore.Decoder(lexicon: simLexicon.get(), userDictionaryURL: dictionary)
        let immediate = CompositionSession(decoder: decoder, isLearningEnabled: { false },
                                           punctuationStyle: { .defaults }, preferMacPhysicalKeyboardPriors: { true })
        for key in "su3cl3rex" { _ = immediate.handle(.char(key)) }
        #expect(immediate.handle(.punctuation(":")).commit == "你好 rex:")

        let ios = try r.run(SimCase(id: "iPhone", keys: "su3cl3rex", profile: .ios, expectCommit: "你好x"))
        #expect(ios.passed, "\(ios.failures)")

        let drive = try Drive(runner: r, profile: .mac, learning: false, seeds: [])
        defer { drive.cleanUp() }
        drive.type("su3cl3rex")
        #expect(drive.session.handle(.tab).commit == nil)
        #expect(drive.session.segmentTexts == ["你好", "rex"])
        #expect(drive.session.segmentEditSnapshot()?.pieces.map(\.keys) == ["su3cl3", "rex"])
        #expect(drive.session.handle(.enter).commit == "你好 rex")

        let modelRunner = try SimRunner(lexicon: simLexicon.get(), model: SimKey2Text(table: [:]), config: SimConfig())
        let whole = try Drive(runner: modelRunner, profile: .mac, learning: false, seeds: [])
        defer { whole.cleanUp() }
        whole.type(String(repeating: "vu,4vu,4:", count: 4) + "su3cl3")
        let prefix = whole.session.markedText
        whole.type("rex")
        #expect(whole.session.buffer.utf8.count > 32)
        #expect(whole.session.key2TextInput == "su3cl3rex")
        #expect(prefix == "謝謝：謝謝：謝謝：謝謝：你好")
        #expect(whole.session.markedText == "謝謝：謝謝：謝謝：謝謝：你好 rex")
        #expect(whole.session.segmentTexts == ["謝謝", "：", "謝謝", "：", "謝謝", "：", "謝謝", "：", "你好", "rex"])
        #expect(whole.session.segmentEditSnapshot()?.pieces.map(\.keys) ==
                ["vu,4vu,4", ":", "vu,4vu,4", ":", "vu,4vu,4", ":", "vu,4vu,4", ":", "su3cl3", "rex"])
        #expect(whole.session.handle(.enter).commit == "謝謝：謝謝：謝謝：謝謝：你好 rex")

        let pinned = try Drive(runner: r, profile: .mac, learning: false, seeds: [])
        defer { pinned.cleanUp() }
        pinned.type("su3cl3")
        let first = try #require(pinned.session.segmentHomophoneCandidates(["妳"]).first)
        #expect(pinned.session.lockSegment(first))
        pinned.type("rex")
        #expect(pinned.session.markedText == "妳好 rex")
        #expect(pinned.session.segmentTexts == ["妳", "好", "rex"])
        #expect(pinned.session.segmentEditSnapshot()?.pieces.map(\.keys) == ["su3", "cl3", "rex"])
        #expect(pinned.session.handle(.enter).commit == "妳好 rex")

        let memory = try r.run(SimCase(id: "learned", keys: "su3cl3rex",
                                      seedLearned: [SimSeed(keys: "su3cl3rex", text: "學習候選", manual: true)],
                                      expectCommit: "學習候選", expectTop: "學習候選"))
        #expect(memory.passed, "\(memory.failures)")
    }

    @Test("KX54: the Mac guard restores the protected preview after Backspace and skips already correct readings")
    func kx54GuardBoundaries() throws {
        let r = try runner(nil)
        let cases = [
            ("g. 2l4nginx", "收到 nginx", true),
            ("wu0 rex", "天 rex", true),
            ("2k7rex", "的 rex", true),
            ("mp3player", "允 player", false),
            ("http2server", "http2server", false),
            ("su3cl3odcker", "你好 docker", false),
            ("xu3ge", "理事", false),
        ]
        for (keys, text, protects) in cases {
            let drive = try Drive(runner: r, profile: .mac, learning: true, seeds: [])
            defer { drive.cleanUp() }
            drive.type(keys)
            #expect(drive.session.markedText == text, "\(keys)")
            #expect(drive.finalGuards.contains("withMacFallbackTail") == protects, "\(keys)")
            #expect(drive.session.handle(.enter).commit == text)
            #expect(drive.decoder.listPersonalEntries().isEmpty)
        }

        let drive = try Drive(runner: r, profile: .mac, learning: true, seeds: [])
        defer { drive.cleanUp() }
        drive.type("su3cl3rex8")
        let session = drive.session
        #expect(session.markedText == "你好x8")
        _ = session.handle(.backspace)
        #expect(session.markedText == "你好 rex")
        #expect(session.segmentTexts == ["你好", "rex"])
        #expect(session.segmentEditSnapshot()?.pieces.map(\.keys) == ["su3cl3", "rex"])
        #expect(session.handle(.enter).commit == "你好 rex")
        #expect(drive.decoder.listPersonalEntries().isEmpty)
    }

    @Test("KX54: Vim confirms the separate suffix and stale model responses leave the current draft intact")
    func kx54VimAndLateModel() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("user.json")
        let decoder = try TaipoCore.Decoder(lexicon: simLexicon.get(), userDictionaryURL: url)
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { true },
                                         wholeSentenceKey2Text: { true }, vimEditNavigation: { true },
                                         preferMacPhysicalKeyboardPriors: { true })
        let keys = "su3cl3rex"
        func typeDraft() {
            for key in keys { _ = session.handle(.char(key)) }
        }
        typeDraft()
        let revision = session.draftRevision
        #expect(session.handle(.tab).commit == nil)
        #expect(session.segmentCursor == 1)
        #expect(session.segmentTexts == ["你好", "rex"])
        #expect(session.segmentEditSnapshot()?.pieces.map(\.keys) == ["su3cl3", "rex"])
        #expect(session.handle(.enter).commit == nil)
        #expect(session.handle(.enter).commit == "你好 rex")
        #expect(!session.insertGenerated(["你好x"], ifBuffer: keys, ifRevision: revision))

        typeDraft()
        #expect(!session.insertGenerated(["你好x"], ifBuffer: keys, ifRevision: revision))
        #expect(session.markedText == "你好 rex")
        #expect(session.handle(.enter).commit == "你好 rex")
        #expect(decoder.listPersonalEntries().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

}
