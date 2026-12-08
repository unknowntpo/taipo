import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
@testable import TaipoKey2Text

private let spec050RepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private final class RerankBoolBox {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

/// Minimal synthetic lexicon for Spec 050 IME tests (prevents parallel debug CI CPU starvation
/// like commit aaaa4f6).
private let spec050MinimalLexicon: Result<Lexicon, Error> = Result {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-spec050-min-lex-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let zhEntries: [(String, String, Int)] = [
        ("ji3", "我", 800),
        ("u3", "椅", 600), ("u3", "以", 400), ("u3", "已", 300),
        ("ek/ ", "經", 500),
        ("ru4", "記", 600), ("ru4", "祭", 400), ("ru4", "寄", 300),
        ("tj ", "出", 500),
        ("vup4", "信", 300),
        ("ru04", "件", 300),
        ("vup4ru04", "信件", 800),
        ("ekp ", "跟", 500),
        ("x3", "李", 500),
        ("y94", "在", 500), ("y94", "宰", 300), ("y94", "載", 200),
        ("t/6", "成", 500), ("t/6", "城", 400),
        ("su3", "你", 500), ("su3", "泥", 100),
        ("cl3", "好", 500),
        ("su3cl3", "你好", 900),
    ]
    let grouped = Dictionary(grouping: zhEntries, by: \.0)
    let zhLines = grouped.keys.sorted().flatMap { key in
        (grouped[key] ?? []).map { "\($0.0)\t\($0.1)\t\($0.2)" }
    }
    let zhURL = dir.appendingPathComponent("zh.tsv")
    let enURL = dir.appendingPathComponent("en.tsv")
    try Data((zhLines.joined(separator: "\n") + "\n").utf8).write(to: zhURL)
    try Data("hello\t35\ngithub\t35\n".utf8).write(to: enURL)
    return try Lexicon(zhURL: zhURL, enURL: enURL)
}

private func makeSpec050Session(
    wholeSentence: Bool = true,
    learning: Bool = true,
    isSecure: RerankBoolBox = RerankBoolBox(false)
) throws -> (CompositionSession, Decoder, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-spec050-sess-\(UUID().uuidString)")
    let url = dir.appendingPathComponent("user.json")
    let decoder = try Decoder(lexicon: try spec050MinimalLexicon.get(), userDictionaryURL: url)
    let session = CompositionSession(
        decoder: decoder,
        isLearningEnabled: { learning },
        punctuationStyle: { .defaults },
        wholeSentenceKey2Text: { wholeSentence },
        isSecureInput: { isSecure.value },
        twoStageEnterReview: { false }
    )
    return (session, decoder, url)
}

private func typeKeys(_ keys: String, into session: CompositionSession) {
    for ch in keys {
        if ch == " " {
            _ = session.handle(.space)
        } else {
            _ = session.handle(Key.typed(String(ch)))
        }
    }
}

private func swiftFiles(under relativeDir: String) throws -> [(String, String)] {
    let base = spec050RepoRoot.appendingPathComponent(relativeDir)
    let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)
    var out: [(String, String)] = []
    while let url = enumerator?.nextObject() as? URL {
        guard url.pathExtension == "swift" else { continue }
        let rel = url.path.replacingOccurrences(of: spec050RepoRoot.path + "/", with: "")
        out.append((rel, try String(contentsOf: url, encoding: .utf8)))
    }
    return out.sorted { $0.0 < $1.0 }
}

@Suite("Spec 050 IME Session, Settings, Red Line A & Boundaries")
struct Key2TextRerankSessionTests {
    @Test("RR5: two-stage progressive apply updates candidates/markedText and selecting reranked .generated never writes user.json (positive control: rule choice writes)")
    func rr5TwoStageApplyAndKB9NoPersist() throws {
        let (session, _, userURL) = try makeSpec050Session()
        defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }

        let keys = "ji3u3ek/ ru4tj vup4ru04" // 我已經祭出信件 / 我已經寄出信件
        typeKeys(keys, into: session)

        // Stage 1a: Key2Text Beam=4 arrives immediately and updates display.
        let beam4 = [
            Key2TextCandidate(text: "我已經祭出信件", score: -0.32),
            Key2TextCandidate(text: "我已經寄出信件", score: -0.46),
        ]
        #expect(session.insertGenerated(beam4.map(\.text), ifBuffer: keys) == true)
        #expect(session.markedText == "我已經祭出信件")
        let fixedCount = session.activeClauseFixedCount

        // Stage 1b: Qwen log P arrives in background and promotes #2 -> #0.
        let (applied, logLine) = Key2TextRerankGate.finishAndApply(
            session: session,
            originalCandidates: beam4,
            expectedBuffer: keys,
            expectedFixedCount: fixedCount,
            isVoiceIdle: true,
            isSecureInputNow: false,
            outcome: .scores([-79.667, -62.661], helperMs: 88.2, roundTripMs: 90.1)
        )
        #expect(applied == true)
        #expect(logLine.contains("outcome=applied"))
        #expect(session.markedText == "我已經寄出信件")
        #expect(session.candidates.first?.text == "我已經寄出信件")
        #expect(session.candidates.first?.source == .generated)

        // Selecting/committing a reranked `.generated` candidate must NEVER write to user.json (Spec 046 KB9).
        let commit1 = session.handle(.enter).commit
        #expect(commit1 == "我已經寄出信件")
        #expect(!FileManager.default.fileExists(atPath: userURL.path))

        // Positive control: selecting a non-top rule-engine candidate DOES persist to user.json.
        typeKeys("su3", into: session)
        let altIdx = try #require(session.candidates.firstIndex { $0.text == "泥" })
        _ = session.select(altIdx)
        #expect(FileManager.default.fileExists(atPath: userURL.path))

        // Static check: TaipoIMEApp/main.swift applies Beam=4 immediately before dispatching rerank.
        let appMain = try String(contentsOf: spec050RepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        let applyPos = try #require(appMain.range(of: "self.apply(Response(consumed: true, commit: nil), client: client)\n\n                                    // Spec 050"))
        let scorePos = try #require(appMain.range(of: "VoiceState.recognizer.scoreCandidatesIfWarm("))
        #expect(applyPos.lowerBound < scorePos.lowerBound)
    }

    @Test("RR5: TaipoIMEApp schedulePause enforces preflight skip guard, live secure-input and voice-idle checks, and generation match (with mutant positive controls)")
    func rr5SchedulePauseWiringContract() throws {
        func stripLineComments(_ source: String) -> String {
            source.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
        }

        func validateSchedulePauseRerankWiring(_ body: String) -> [String] {
            var violations: [String] = []
            guard let preflightRange = body.range(of: "Key2TextRerankGate.preflight("),
                  let taskRange = body.range(of: "self.rerankTask = Task", range: preflightRange.upperBound ..< body.endIndex),
                  let scoreRange = body.range(of: "VoiceState.recognizer.scoreCandidatesIfWarm(", range: taskRange.upperBound ..< body.endIndex),
                  let finishRange = body.range(of: "Key2TextRerankGate.finishAndApply(", range: scoreRange.upperBound ..< body.endIndex) else {
                return ["missing_rerank_pipeline"]
            }

            let preflightSection = String(body[preflightRange.lowerBound ..< taskRange.lowerBound])
            let completionGuardSection = String(body[scoreRange.upperBound ..< finishRange.lowerBound])
            let finishSection = String(body[finishRange.lowerBound ..< body.endIndex])

            // M30: preflight skip must bail out before spawning the async rerank Task.
            if !preflightSection.contains("guard skip == nil else { return }") {
                violations.append("M30_missing_skip_guard")
            }
            // M31: both preflight and finishAndApply must read live IsSecureEventInputEnabled().
            if !preflightSection.contains("isSecureInputNow: IsSecureEventInputEnabled()")
                || !finishSection.contains("isSecureInputNow: IsSecureEventInputEnabled()")
                || body.contains("isSecureInputNow: false") {
                violations.append("M31_missing_live_secure_input")
            }
            // M32: both preflight and finishAndApply must read live voiceSession idle state.
            let liveVoiceIdle = "isVoiceIdle: (self.voiceSession?.state ?? .idle) == .idle"
            if !preflightSection.contains(liveVoiceIdle)
                || !finishSection.contains(liveVoiceIdle)
                || body.contains("isVoiceIdle: true") {
                violations.append("M32_missing_live_voice_idle")
            }
            // M33: completion handler must verify rerankGeneration == generation before finishAndApply.
            if !preflightSection.contains("let generation = self.rerankGeneration")
                || !completionGuardSection.contains("self.rerankGeneration == generation") {
                violations.append("M33_missing_generation_check")
            }
            return violations
        }

        let appMain = try String(contentsOf: spec050RepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        let fnStart = try #require(appMain.range(of: "private func schedulePause("))
        let fnEnd = try #require(appMain.range(of: "static func inspect(", range: fnStart.upperBound ..< appMain.endIndex))
        let schedulePauseCode = stripLineComments(String(appMain[fnStart.lowerBound ..< fnEnd.lowerBound]))

        #expect(validateSchedulePauseRerankWiring(schedulePauseCode).isEmpty)

        // Positive controls: prove the validator catches M30, M31, M32, and M33 mutations.
        let m30 = schedulePauseCode.replacingOccurrences(of: "guard skip == nil else { return }", with: "")
        #expect(validateSchedulePauseRerankWiring(m30).contains("M30_missing_skip_guard"))

        let m31 = schedulePauseCode.replacingOccurrences(of: "isSecureInputNow: IsSecureEventInputEnabled()", with: "isSecureInputNow: false")
        #expect(validateSchedulePauseRerankWiring(m31).contains("M31_missing_live_secure_input"))

        let m32 = schedulePauseCode.replacingOccurrences(
            of: "isVoiceIdle: (self.voiceSession?.state ?? .idle) == .idle",
            with: "isVoiceIdle: true"
        )
        #expect(validateSchedulePauseRerankWiring(m32).contains("M32_missing_live_voice_idle"))

        let m33 = schedulePauseCode.replacingOccurrences(of: "self.rerankGeneration == generation,", with: "")
        #expect(validateSchedulePauseRerankWiring(m33).contains("M33_missing_generation_check"))
    }

    @Test("RR7: Key2TextRerankGate preflight skips .voiceBusy and finishAndApply leaves candidates unmodified when isVoiceIdle is false (positive control: isVoiceIdle == true applies)")
    func rr7GateVoiceIdleGuards() throws {
        let (session, _, userURL) = try makeSpec050Session()
        defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }

        let keys = "ji3u3ek/ ru4tj vup4ru04"
        typeKeys(keys, into: session)
        let beam = [
            Key2TextCandidate(text: "我已經祭出信件", score: -0.32),
            Key2TextCandidate(text: "我已經寄出信件", score: -0.46),
        ]
        #expect(session.insertGenerated(beam.map(\.text), ifBuffer: keys) == true)
        let fixedCount = session.activeClauseFixedCount
        let beforeCandidates = session.candidates.map(\.text)

        // M26: preflight must return `.voiceBusy` when VoiceSession.state != .idle.
        #expect(Key2TextRerankGate.preflight(
            session: session,
            candidates: beam,
            isRerankEnabled: true,
            isVoiceAvailable: true,
            selectedEngine: .qwen3ASR1p7B,
            isQwenWarm: true,
            isQwenStarting: false,
            isVoiceIdle: false,
            isSecureInputNow: false
        ) == .voiceBusy)

        // Positive control for M26: when voice is idle, preflight passes (`nil`).
        #expect(Key2TextRerankGate.preflight(
            session: session,
            candidates: beam,
            isRerankEnabled: true,
            isVoiceAvailable: true,
            selectedEngine: .qwen3ASR1p7B,
            isQwenWarm: true,
            isQwenStarting: false,
            isVoiceIdle: true,
            isSecureInputNow: false
        ) == nil)

        // M28: finishAndApply must NOT modify candidates when VoiceSession.state != .idle.
        let (appliedBusy, busyLog) = Key2TextRerankGate.finishAndApply(
            session: session,
            originalCandidates: beam,
            expectedBuffer: keys,
            expectedFixedCount: fixedCount,
            isVoiceIdle: false,
            isSecureInputNow: false,
            outcome: .scores([-79.667, -62.661], helperMs: 85.0, roundTripMs: 87.0)
        )
        #expect(appliedBusy == false)
        #expect(busyLog.contains("outcome=stale"))
        #expect(busyLog.contains("reason=voice_busy"))
        #expect(session.candidates.map(\.text) == beforeCandidates)
        #expect(session.markedText == "我已經祭出信件")

        // Positive control for M28: when voice is idle, finishAndApply promotes #2 -> #0.
        let (appliedIdle, idleLog) = Key2TextRerankGate.finishAndApply(
            session: session,
            originalCandidates: beam,
            expectedBuffer: keys,
            expectedFixedCount: fixedCount,
            isVoiceIdle: true,
            isSecureInputNow: false,
            outcome: .scores([-79.667, -62.661], helperMs: 85.0, roundTripMs: 87.0)
        )
        #expect(appliedIdle == true)
        #expect(idleLog.contains("outcome=applied"))
        #expect(session.candidates.first?.text == "我已經寄出信件")
        #expect(session.markedText == "我已經寄出信件")

        // Additional preflight & finishAndApply branch coverage (engineInactive, starting, notWarm, notEligible, skipped, failed, unchanged).
        #expect(Key2TextRerankGate.preflight(
            session: session, candidates: beam, isRerankEnabled: true, isVoiceAvailable: false,
            selectedEngine: .qwen3ASR1p7B, isQwenWarm: true, isQwenStarting: false, isVoiceIdle: true, isSecureInputNow: false
        ) == .engineInactive)
        #expect(Key2TextRerankGate.preflight(
            session: session, candidates: beam, isRerankEnabled: true, isVoiceAvailable: true,
            selectedEngine: .qwen3ASR, isQwenWarm: true, isQwenStarting: false, isVoiceIdle: true, isSecureInputNow: false
        ) == .engineInactive)
        #expect(Key2TextRerankGate.preflight(
            session: session, candidates: beam, isRerankEnabled: true, isVoiceAvailable: true,
            selectedEngine: .qwen3ASR1p7B, isQwenWarm: true, isQwenStarting: true, isVoiceIdle: true, isSecureInputNow: false
        ) == .starting)
        #expect(Key2TextRerankGate.preflight(
            session: session, candidates: beam, isRerankEnabled: true, isVoiceAvailable: true,
            selectedEngine: .qwen3ASR1p7B, isQwenWarm: false, isQwenStarting: false, isVoiceIdle: true, isSecureInputNow: false
        ) == .notWarm)
        #expect(Key2TextRerankGate.preflight(
            session: session, candidates: [beam[0]], isRerankEnabled: true, isVoiceAvailable: true,
            selectedEngine: .qwen3ASR1p7B, isQwenWarm: true, isQwenStarting: false, isVoiceIdle: true, isSecureInputNow: false
        ) == .notEligible)

        let (appliedSkip, skipLog) = Key2TextRerankGate.finishAndApply(
            session: session, originalCandidates: beam, expectedBuffer: keys, expectedFixedCount: fixedCount,
            isVoiceIdle: true, isSecureInputNow: false, outcome: .skipped(.notWarm)
        )
        #expect(appliedSkip == false && skipLog.contains("outcome=skipped") && skipLog.contains("reason=not_warm"))

        let (appliedFail, failLog) = Key2TextRerankGate.finishAndApply(
            session: session, originalCandidates: beam, expectedBuffer: keys, expectedFixedCount: fixedCount,
            isVoiceIdle: true, isSecureInputNow: false, outcome: .failed("timeout")
        )
        #expect(appliedFail == false && failLog.contains("outcome=failed") && failLog.contains("reason=timeout"))

        let (appliedUnchanged, unchangedLog) = Key2TextRerankGate.finishAndApply(
            session: session, originalCandidates: beam, expectedBuffer: keys, expectedFixedCount: fixedCount,
            isVoiceIdle: true, isSecureInputNow: false, outcome: .scores([-50.0, -80.0], helperMs: 40, roundTripMs: 42)
        )
        #expect(appliedUnchanged == false && unchangedLog.contains("outcome=unchanged"))
    }

    @Test("RR6: Spec 047 .learned #0 skips rerank at 0 ms, and Spec 049 M1-3 personal memory sub-phrase patching survives rerank promotion")
    func rr6PersonalMemoryPriority() throws {
        // Part A: Spec 047 whole-clause .learned entry at #0 blocks rerank at preflight AND applyRerankedGenerated.
        do {
            let (session, decoder, userURL) = try makeSpec050Session()
            defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }
            let keys = "x3y94t/6" // 李載成
            try decoder.addManualEntry(keys: keys, text: "李載成", language: .zh)
            typeKeys(keys, into: session)
            #expect(session.candidates.first?.source == .learned)
            #expect(session.candidates.first?.text == "李載成")

            let beam = [
                Key2TextCandidate(text: "李宰城我", score: -0.3),
                Key2TextCandidate(text: "李在城我", score: -0.4),
            ]
            let skip = Key2TextRerankGate.preflight(
                session: session,
                candidates: beam,
                isRerankEnabled: true,
                isVoiceAvailable: true,
                selectedEngine: .qwen3ASR1p7B,
                isQwenWarm: true,
                isQwenStarting: false,
                isVoiceIdle: true,
                isSecureInputNow: false
            )
            #expect(skip == .learnedTop)
            #expect(session.applyRerankedGenerated(["李在城我", "李宰城我"], ifBuffer: keys, fixedCount: 0) == false)
            #expect(session.candidates.first?.text == "李載成")
        }

        // Part B: Spec 049 M1-3 sub-phrase patching — personal name `李載成` AND homophone fix `祭出 -> 寄出` both win at #0!
        do {
            let (session, decoder, userURL) = try makeSpec050Session()
            defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }
            try decoder.addManualEntry(keys: "x3y94t/6", text: "李載成", language: .zh)

            let keys = "ji3ekp x3y94t/6ru4tj vup4ru04" // 我跟李宰城祭出信件 / 我跟李宰城寄出信件
            typeKeys(keys, into: session)

            let beam = [
                Key2TextCandidate(text: "我跟李宰城祭出信件", score: -0.30),
                Key2TextCandidate(text: "我跟李宰城寄出信件", score: -0.45),
            ]
            #expect(session.insertGenerated(beam.map(\.text), ifBuffer: keys) == true)
            // After Stage 1a: M1-3 already patched 李載成 onto #0, while homophone is still 祭出.
            #expect(session.candidates.first?.text == "我跟李載成祭出信件")

            // Preflight passes because patched #0 is `.generated`, not whole-clause `.learned`.
            let skip = Key2TextRerankGate.preflight(
                session: session,
                candidates: beam,
                isRerankEnabled: true,
                isVoiceAvailable: true,
                selectedEngine: .qwen3ASR1p7B,
                isQwenWarm: true,
                isQwenStarting: false,
                isVoiceIdle: true,
                isSecureInputNow: false
            )
            #expect(skip == nil)

            // Stage 1b: Qwen log P promotes `我跟李宰城寄出信件`; M1-3 re-patches `李載成` onto it!
            let (applied, _) = Key2TextRerankGate.finishAndApply(
                session: session,
                originalCandidates: beam,
                expectedBuffer: keys,
                expectedFixedCount: session.activeClauseFixedCount,
                isVoiceIdle: true,
                isSecureInputNow: false,
                outcome: .scores([-80.0, -60.0], helperMs: 85.0, roundTripMs: 87.0)
            )
            #expect(applied == true)
            #expect(session.candidates.first?.text == "我跟李載成寄出信件")
            #expect(session.markedText == "我跟李載成寄出信件")
        }
    }

    @Test("RR8: Key2TextRerankSettings defaults ON (OD-2=A), persists toggle, disables dispatch cleanly, and is wired in SettingsApp")
    func rr8SettingsToggle() throws {
        let suite = "com.unknowntpo.taipo.test.rr8.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // OD-2=A default is true.
        #expect(Key2TextRerankSettings.isEnabled(in: defaults) == true)
        Key2TextRerankSettings.setEnabled(false, in: defaults)
        #expect(Key2TextRerankSettings.isEnabled(in: defaults) == false)

        let (session, _, userURL) = try makeSpec050Session()
        defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }
        let keys = "ji3u3ek/ ru4tj vup4ru04"
        typeKeys(keys, into: session)
        let beam = [
            Key2TextCandidate(text: "我已經祭出信件", score: -0.32),
            Key2TextCandidate(text: "我已經寄出信件", score: -0.46),
        ]
        #expect(session.insertGenerated(beam.map(\.text), ifBuffer: keys) == true)

        // Toggle OFF -> preflight skips with `.disabled`.
        #expect(Key2TextRerankGate.preflight(
            session: session,
            candidates: beam,
            isRerankEnabled: Key2TextRerankSettings.isEnabled(in: defaults),
            isVoiceAvailable: true,
            selectedEngine: .qwen3ASR1p7B,
            isQwenWarm: true,
            isQwenStarting: false,
            isVoiceIdle: true,
            isSecureInputNow: false
        ) == .disabled)

        // Positive control: toggle ON -> preflight passes.
        Key2TextRerankSettings.setEnabled(true, in: defaults)
        #expect(Key2TextRerankSettings.isEnabled(in: defaults) == true)
        #expect(Key2TextRerankGate.preflight(
            session: session,
            candidates: beam,
            isRerankEnabled: Key2TextRerankSettings.isEnabled(in: defaults),
            isVoiceAvailable: true,
            selectedEngine: .qwen3ASR1p7B,
            isQwenWarm: true,
            isQwenStarting: false,
            isVoiceIdle: true,
            isSecureInputNow: false
        ) == nil)

        // Settings UI exposes the toggle.
        let settingsApp = try String(contentsOf: spec050RepoRoot.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"), encoding: .utf8)
        #expect(settingsApp.contains("Key2TextRerankSettings.isEnabled()"))
        #expect(settingsApp.contains("Key2TextRerankSettings.setEnabled("))
    }

    @Test("RR9: pure-Swift boundaries hold for TaipoCore/TaipoIME/TaipoKey2Text/TaipoVoice and TaipoIMEApp links no MLX or CoreML")
    func rr9PureSwiftAndBinaryBoundaries() throws {
        let forbiddenPure = ["import Carbon", "import AppKit", "import InputMethodKit", "import CoreML", "import MLX"]
        for target in ["Sources/TaipoCore", "Sources/TaipoIME", "Sources/TaipoKey2Text"] {
            let files = try swiftFiles(under: target)
            #expect(!files.isEmpty)
            for (path, text) in files {
                for bad in forbiddenPure {
                    #expect(!text.contains(bad), "\(path) must not contain \(bad)")
                }
            }
        }
        // Positive control: TaipoIMEApp DOES import AppKit, Carbon, InputMethodKit.
        let appMain = try String(contentsOf: spec050RepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        #expect(appMain.contains("import AppKit") && appMain.contains("import Carbon") && appMain.contains("import InputMethodKit"))

        // TaipoVoice must not import MLX (positive control: TaipoQwenHelper does).
        let voiceFiles = try swiftFiles(under: "Sources/TaipoVoice")
        #expect(!voiceFiles.isEmpty)
        for (path, text) in voiceFiles {
            #expect(!text.contains("import MLX"), "\(path) must not import MLX")
        }
        let qwenHelperFiles = try swiftFiles(under: "Packages/TaipoQwenHelper/Sources/TaipoQwenHelper")
        #expect(qwenHelperFiles.contains { $0.1.contains("import MLX") })

        // Package.swift: TaipoIMEApp must not depend on MLX or CoreML.
        let manifest = try String(contentsOf: spec050RepoRoot.appendingPathComponent("Package.swift"), encoding: .utf8)
        let appStart = try #require(manifest.range(of: #"name: "TaipoIMEApp""#))
        let appEnd = try #require(manifest.range(of: "),", range: appStart.upperBound ..< manifest.endIndex))
        let appBlock = String(manifest[appStart.lowerBound ..< appEnd.upperBound])
        #expect(!appBlock.contains("MLX"))
        #expect(!appBlock.contains("CoreML"))
        // Positive control: taipo-key2text-helper DOES depend on TaipoKey2TextCoreML.
        #expect(manifest.contains(#""TaipoKey2TextCoreML""#))
    }

    @Test("RR11: Red Line A secure input blocks rerank if active at first key, mid-buffer, or pause (positive control: clean next buffer passes)")
    func rr11RedLineASecureInput() throws {
        let secure = RerankBoolBox(false)
        let (session, _, userURL) = try makeSpec050Session(isSecure: secure)
        defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }

        let keys = "ji3u3ek/ ru4tj vup4ru04"
        let beam = [
            Key2TextCandidate(text: "我已經祭出信件", score: -0.32),
            Key2TextCandidate(text: "我已經寄出信件", score: -0.46),
        ]

        // 1. Secure input active mid-composition, then turned OFF before pause -> buffer remains tainted!
        typeKeys("ji3u3", into: session)
        secure.value = true
        typeKeys("ek/ ", into: session)
        secure.value = false
        typeKeys("ru4tj vup4ru04", into: session)
        #expect(session.isSecureInputTainted == true)
        #expect(session.insertGenerated(beam.map(\.text), ifBuffer: keys) == true)

        #expect(Key2TextRerankGate.preflight(
            session: session,
            candidates: beam,
            isRerankEnabled: true,
            isVoiceAvailable: true,
            selectedEngine: .qwen3ASR1p7B,
            isQwenWarm: true,
            isQwenStarting: false,
            isVoiceIdle: true,
            isSecureInputNow: false
        ) == .secureInput)

        // Even if an outcome arrived late, finishAndApply refuses tainted buffers.
        let (appliedTainted, _) = Key2TextRerankGate.finishAndApply(
            session: session,
            originalCandidates: beam,
            expectedBuffer: keys,
            expectedFixedCount: session.activeClauseFixedCount,
            isVoiceIdle: true,
            isSecureInputNow: false,
            outcome: .scores([-80.0, -60.0], helperMs: 50, roundTripMs: 52)
        )
        #expect(appliedTainted == false)
        _ = session.handle(.enter)

        // 2. Secure input active at pause moment only -> blocked in both preflight AND finishAndApply.
        typeKeys(keys, into: session)
        #expect(session.isSecureInputTainted == false)
        #expect(session.insertGenerated(beam.map(\.text), ifBuffer: keys) == true)
        #expect(Key2TextRerankGate.preflight(
            session: session,
            candidates: beam,
            isRerankEnabled: true,
            isVoiceAvailable: true,
            selectedEngine: .qwen3ASR1p7B,
            isQwenWarm: true,
            isQwenStarting: false,
            isVoiceIdle: true,
            isSecureInputNow: true
        ) == .secureInput)
        let (appliedSecureNow, secureNowLog) = Key2TextRerankGate.finishAndApply(
            session: session,
            originalCandidates: beam,
            expectedBuffer: keys,
            expectedFixedCount: session.activeClauseFixedCount,
            isVoiceIdle: true,
            isSecureInputNow: true,
            outcome: .scores([-80.0, -60.0], helperMs: 50, roundTripMs: 52)
        )
        #expect(appliedSecureNow == false)
        #expect(secureNowLog.contains("reason=secure_input"))
        #expect(session.markedText == "我已經祭出信件")

        // 3. Positive control: clean buffer with secure input OFF passes preflight and applies rerank.
        #expect(Key2TextRerankGate.preflight(
            session: session,
            candidates: beam,
            isRerankEnabled: true,
            isVoiceAvailable: true,
            selectedEngine: .qwen3ASR1p7B,
            isQwenWarm: true,
            isQwenStarting: false,
            isVoiceIdle: true,
            isSecureInputNow: false
        ) == nil)
        let (appliedClean, _) = Key2TextRerankGate.finishAndApply(
            session: session,
            originalCandidates: beam,
            expectedBuffer: keys,
            expectedFixedCount: session.activeClauseFixedCount,
            isVoiceIdle: true,
            isSecureInputNow: false,
            outcome: .scores([-80.0, -60.0], helperMs: 50, roundTripMs: 52)
        )
        #expect(appliedClean == true)
        #expect(session.markedText == "我已經寄出信件")
    }

    @Test("RR12: Stage 2 selecting, segment editing, in-place retype, stale buffer, and cross-clause fixedCount mismatch all reject rerank with zero mutation")
    func rr12Stage2AndStaleGuards() throws {
        let keys = "ji3u3ek/ ru4tj vup4ru04"
        let initialTexts = ["我已經祭出信件", "我已經寄出信件"]
        let rerankedTexts = ["我已經寄出信件", "我已經祭出信件"]

        // 1. Stage 2 selecting (`down` opens candidate list) -> rejected.
        do {
            let (session, _, userURL) = try makeSpec050Session()
            defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }
            typeKeys(keys, into: session)
            #expect(session.insertGenerated(initialTexts, ifBuffer: keys) == true)
            _ = session.handle(.down)
            #expect(session.isSelecting == true)
            let before = session.candidates.map(\.text)
            #expect(session.applyRerankedGenerated(rerankedTexts, ifBuffer: keys, fixedCount: 0) == false)
            #expect(session.candidates.map(\.text) == before)
        }

        // 2. Segment cursor active (`left` enters segment edit) -> rejected, cursor untouched.
        do {
            let (session, _, userURL) = try makeSpec050Session()
            defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }
            typeKeys(keys, into: session)
            #expect(session.insertGenerated(initialTexts, ifBuffer: keys) == true)
            _ = session.handle(.left)
            let cursorBefore = session.segmentCursor
            #expect(cursorBefore != nil)
            let before = session.candidates.map(\.text)
            #expect(session.applyRerankedGenerated(rerankedTexts, ifBuffer: keys, fixedCount: 0) == false)
            #expect(session.segmentCursor == cursorBefore)
            #expect(session.candidates.map(\.text) == before)
        }

        // 3. In-place retype (`left` then `backspace`) -> rejected.
        do {
            let (session, _, userURL) = try makeSpec050Session()
            defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }
            typeKeys(keys, into: session)
            #expect(session.insertGenerated(initialTexts, ifBuffer: keys) == true)
            _ = session.handle(.left)
            _ = session.handle(.backspace)
            #expect(session.isRetyping == true)
            let before = session.markedText
            #expect(session.applyRerankedGenerated(rerankedTexts, ifBuffer: keys, fixedCount: 0) == false)
            #expect(session.markedText == before)
        }

        // 4. Stale buffer (`tailKeys != expected`) and cross-clause (`fixed.count != fixedCount`) -> rejected.
        do {
            let (session, _, userURL) = try makeSpec050Session()
            defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }
            typeKeys(keys, into: session)
            #expect(session.insertGenerated(initialTexts, ifBuffer: keys) == true)
            // Wrong fixedCount rejected.
            #expect(session.applyRerankedGenerated(rerankedTexts, ifBuffer: keys, fixedCount: 1) == false)
            // Positive control: exact (tailKeys, fixedCount) succeeds!
            #expect(session.applyRerankedGenerated(rerankedTexts, ifBuffer: keys, fixedCount: 0) == true)
            #expect(session.markedText == "我已經寄出信件")
            // After typing another key, old `keys` is stale and rejected.
            typeKeys("su3", into: session)
            #expect(session.applyRerankedGenerated(initialTexts, ifBuffer: keys, fixedCount: 0) == false)
        }
    }

    @Test("RR13: synchronous Enter/Tab/punctuation finishBeforeCommit path never invokes rerank and cancels pending rerank")
    func rr13SyncCommitPathZeroRerank() throws {
        let (session, _, userURL) = try makeSpec050Session()
        defer { try? FileManager.default.removeItem(at: userURL.deletingLastPathComponent()) }

        let keys = "ji3u3ek/ ru4tj vup4ru04"
        typeKeys(keys, into: session)

        var cancelCalled = 0
        var syncCalls = 0
        let outcome = Key2TextPolicy.finishBeforeCommit(
            for: .enter,
            session: session,
            cancelPause: { cancelCalled += 1 },
            convertSync: { buf, _ in
                syncCalls += 1
                #expect(buf == keys)
                return .success(Key2TextResult(
                    candidates: [Key2TextCandidate(text: "我已經祭出信件", score: -0.3)],
                    helperMs: 25,
                    roundTripMs: 27
                ))
            }
        )
        #expect(cancelCalled == 1)
        #expect(syncCalls == 1)
        if case .inserted = outcome {
            #expect(session.markedText == "我已經祭出信件")
        } else {
            Issue.record("expected .inserted, got \(outcome)")
        }

        // Static check: finishKey2TextBeforeCommitIfNeeded cancels pending rerank and never invokes scoreCandidatesIfWarm.
        let appMain = try String(contentsOf: spec050RepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        let fnStart = try #require(appMain.range(of: "private func finishKey2TextBeforeCommitIfNeeded("))
        let fnEnd = try #require(appMain.range(of: "private func handleShift(", range: fnStart.upperBound ..< appMain.endIndex))
        let fnBody = String(appMain[fnStart.lowerBound ..< fnEnd.lowerBound])
        #expect(fnBody.contains("cancelPendingRerank()"))
        #expect(!fnBody.contains("scoreCandidatesIfWarm"))
        #expect(!fnBody.contains("Key2TextRerankGate"))
    }

    @Test("RR19: Spec 050 and qwen-rerank-cases.json pass public/private isolation (zero home paths or private corpora, with planted-hit positive controls)")
    func rr19PublicPrivateIsolation() throws {
        let homePrefix = ["", "Users", ""].joined(separator: "/")

        func scanIsolationViolations(_ content: String) -> [String] {
            var hits: [String] = []
            if content.contains(homePrefix) { hits.append("home_path") }
            if content.contains("user.json\":") { hits.append("user_json") }
            if content.contains("cc-by-sa") { hits.append("cc_by_sa") }
            return hits
        }

        let filesToCheck = [
            "docs/specs/050-qwen-beam4-logp-rerank/spec.md",
            "Tests/TaipoKey2TextTests/Cases/qwen-rerank-cases.json",
        ]
        for rel in filesToCheck {
            let content = try String(contentsOf: spec050RepoRoot.appendingPathComponent(rel), encoding: .utf8)
            let hits = scanIsolationViolations(content)
            #expect(hits.isEmpty, "\(rel) leaked forbidden isolation markers: \(hits)")
        }

        // Positive controls: the exact same scanner must catch planted leaks for every forbidden marker.
        #expect(scanIsolationViolations("leaked path: \(homePrefix)alice/models/qwen") == ["home_path"])
        #expect(scanIsolationViolations(#"embedded {"user.json": {"entry": "secret"}}"#) == ["user_json"])
        #expect(scanIsolationViolations("corpus license: cc-by-sa-4.0") == ["cc_by_sa"])
    }

    @Test("RR23: typing rerank structured log never leaks candidate text, keys, personal entries, or home paths, and TaipoQwenHelper stays zero-logging")
    func rr23ZeroContentStructuredLogging() throws {
        let secretCandidate = "我跟李載成寄出機密信件"
        let secretKeys = "ji3ekp x3y94t/6"
        let homePrefix = ["", "Users", ""].joined(separator: "/")
        let secretPath = homePrefix + "alice/secret/model"

        let lines = [
            VoicePrivacyLog.typingRerankEvent(
                backend: .qwen3ASR1p7B,
                candidates: 4,
                swapped: true,
                delta: 1.56,
                helperMs: 89.4,
                roundTripMs: 91.2,
                outcome: .applied
            ),
            VoicePrivacyLog.typingRerankEvent(
                backend: .qwen3ASR1p7B,
                candidates: 4,
                swapped: false,
                delta: -0.25,
                helperMs: 88.0,
                roundTripMs: 90.0,
                outcome: .unchanged
            ),
            VoicePrivacyLog.typingRerankEvent(
                backend: .qwen3ASR1p7B,
                candidates: 4,
                swapped: false,
                delta: 0,
                helperMs: 0,
                roundTripMs: 0,
                outcome: .failed,
                reason: secretPath
            ),
        ]

        #expect(lines[0] == "typing rerank backend=qwen3-asr-1.7b-mlx4 candidates=4 swapped=true delta=1.56 helper_ms=89.4 rt_ms=91.2 outcome=applied")
        for line in lines {
            #expect(!line.contains(secretCandidate))
            #expect(!line.contains(secretKeys))
            #expect(!line.contains("李載成"))
            #expect(!line.contains(homePrefix))
            #expect(!line.contains("/"))
        }

        // Static check: TaipoQwenHelper sources call no Logger, print(, NSLog, os_log, or FileHandle.standardError.
        let forbidden = ["Logger", "print(", "NSLog", "FileHandle.standardError", "os_log"]
        let qwenHelperSources = try swiftFiles(under: "Packages/TaipoQwenHelper/Sources/TaipoQwenHelper")
        #expect(qwenHelperSources.count >= 3)
        for (path, text) in qwenHelperSources {
            let code = text.split(separator: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: "\n")
            for word in forbidden {
                #expect(!code.contains(word), "\(path) must not contain \(word)")
            }
        }
        // Positive control: TaipoIMEApp/main.swift DOES use Logger.
        let appMain = try String(contentsOf: spec050RepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        #expect(appMain.contains("Logger("))
    }
}
