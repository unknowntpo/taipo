import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

/// Made-up typing, step by step, for comparing two versions: `TAIPO_EDIT_TRANSCRIPT=<folder>` writes `mac` (and `phone`,
/// `PhoneEditTranscriptTests.swift`). Not checks of their own, so they are off without it. This file also builds on main 42de71e2.
enum EditTranscript {
    static let folder = ProcessInfo.processInfo.environment["TAIPO_EDIT_TRANSCRIPT"].map { URL(fileURLWithPath: $0) }
    static let drafts = 126, steps = 48

    /// `extra`: a step of its own of the platform. Every step writes one line.
    static func write(_ name: String, session make: (Decoder) -> CompositionSession,
                      extra: (CompositionSession, _ answer: String) -> String = { _, _ in "" }) throws {
        let sentences = [("rup wu0 wu0 fu4cp3cl3", "今天天氣很好"), ("su3cl3", "妳好"), ("5k4ek7bug cp3s06vu. ", "這個bug很難修"), ("ru8 linei ", "加LINE喔"),
                         ("184184", "爸爸"), ("sugji w8apnetflix g41j6", "你說他們 netflix 是不"), ("ji3ul42026", "我要2026"),
                         ("su3cl3docker", "你好docker"), ("ck go", "喝go")]
        var seed: UInt64 = 20_261_224, lines: [String] = []
        func random(_ count: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(count))
        }
        for number in 0 ..< drafts {
            let (keys, text) = sentences[number % sentences.count]
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-transcript-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let session = make(try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json")))
            var rest = Array(keys), sent = ""
            func press(_ key: Key) { sent += session.handle(key).commit ?? "" }
            for _ in 0 ..< steps {
                let shown = session.markedText.filter { $0 != " " }
                var step: String
                switch random(24) {
                case 0 ..< 10 where !rest.isEmpty:
                    step = "key \(rest[0])"
                    let key = rest.removeFirst()
                    press(key == " " ? .space : Key.typed(String(key)))
                case 10 ..< 13:
                    step = "backspace"
                    let before = session.buffer
                    press(.backspace)
                    // The deleted key is typed again later.
                    if before.hasPrefix(session.buffer), let last = before.last, session.buffer.count == before.count - 1 { rest.insert(last, at: 0) }
                case 13 ..< 16:
                    // The known sentence, or the shown text without its spaces and with another first character.
                    let other: String = session.buffer == keys ? text : "金" + String(shown.dropFirst())
                    let texts: [String] = [other, shown]
                    step = "answer \(texts) \(shown.isEmpty ? false : session.insertGenerated(texts, ifBuffer: session.key2TextInput))"
                case 16: step = "left"; press(.left)
                case 17: step = "right"; press(.right)
                case 18: step = "tab"; press(.tab)
                case 19: step = "down"; press(.down)
                case 20:
                    let row = random(4)
                    step = "select \(row)"
                    if session.currentCandidates.indices.contains(row) { sent += session.select(row) ?? "" }
                case 21:
                    step = "lock"
                    if let prefix = session.allSegmentPrefixes.first, session.lockSegment(prefix) {
                        step += " \(prefix.text)"
                        let tail = session.candidates.first?.text.filter { $0 != " " } ?? ""
                        if !tail.isEmpty, let request = session.segmentForcedDecodeRequest {
                            step += " \(session.insertForcedContinuations([tail, "金" + String(tail.dropFirst())], for: request))"
                        }
                    }
                case 22: step = "extra " + extra(session, text)
                default:
                    step = "pick"
                    if let draft = session.inlineDraft(), !draft.grains.isEmpty {
                        let index = random(draft.grains.count), old = draft.grains[index].text
                        let new: String = switch old {
                        case "很": "狠"
                        case old.lowercased(): old.uppercased()
                        default: old.lowercased()
                        }
                        if let target = draft.target(at: index), case .applied = session.applyInlineEdit(target, .replace(new), staysWhole: random(2) == 0) {
                            step += " \(old) \(new)"
                        }
                        if let request = session.inlineRecomputeRequest {
                            let right = session.markedText.dropFirst(request.prefix.count).filter { $0 != " " }
                            let texts: [String] = [String(right.dropLast()) + "金", right]
                            if !right.isEmpty { step += " \(session.applyInlineRecompute(texts, for: request))" }
                        }
                    }
                }
                let panel = session.segmentEditSnapshot().map { SegmentCorrectionModel(snapshot: $0, lexicon: nil).originalText } ?? "-"
                let list = session.candidates.map { "\($0.text) \($0.source.rawValue)" }, rows = session.currentCandidates.prefix(8).map(\.text)
                let fields: [String] = ["\(number) \(step)", sent, session.buffer, session.markedText, "\(session.segmentCursor ?? -1)", panel,
                                        list.joined(separator: "·"), rows.joined(separator: "·"), session.segmentTexts.joined(separator: "·")]
                lines.append(fields.joined(separator: " | "))
            }
        }
        let folder = try #require(folder)
        try lines.joined(separator: "\n").appending("\n").write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
}

@Test("KX63: transcript of the Mac session", .enabled(if: EditTranscript.folder != nil))
func transcriptMac() throws {
    try EditTranscript.write("mac", session: { decoder in
        CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults }, wholeSentenceKey2Text: { true },
                           isSecureInput: { false }, keepPunctuationInComposition: { true }, preferMacPhysicalKeyboardPriors: { true },
                           spacesMixedText: true)
    })
}
