import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
import TaipoKey2Text

// Spec 078: the Swift runner of the iPhone and shared-core golden cases
// (`contracts/composition-golden/ios/cases.json`, schema in docs/specs/078-composition-core-v2/spec.md).
// The Rust runner of CompositionCore v2 (`linux/rust/taipo-core/tests/composition_v2_golden.rs`) reads the same file.
//
// This runner pins what the shipped Swift session does today; it never changes Swift behavior. A case the
// session does not pass must be listed in `ios/pending_divergences.json` with the exact Swift output
// (or `"swift_current": "unreachable"` when the step lives in `iOS/Keyboard/`, which `swift test` cannot build).
// The glue mirrors `TaipoSim.Drive` (iOS profile) and the Mac golden runner: `flush` = the pause,
// every key first runs the commit wait, a lock runs the forced decode right after the tap.

private let iosDir = goldenContractsDir.appendingPathComponent("ios")

struct IOSGoldenMock {
    let base: GoldenMock
    let forced: [String: [String]]

    static func load(_ name: String) throws -> IOSGoldenMock {
        let url = goldenContractsDir.appendingPathComponent("mock/\(name).json")
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        return IOSGoldenMock(base: try GoldenMock.load(name), forced: obj["forced"] as? [String: [String]] ?? [:])
    }

    func forcedAnswer(keys: String, prefix: String) -> [String] { forced["\(prefix)|\(keys)"] ?? [] }
}

enum IOSGoldenError: Error, CustomStringConvertible {
    case bad(String)
    /// `op` names the step or expectation the Swift session cannot run (`flick`, `expect.framed_text`, ...).
    case unreachable(op: String, why: String)
    var description: String {
        switch self {
        case let .bad(s): return s
        case let .unreachable(op, why): return "unreachable \(op): \(why)"
        }
    }
}

/// One canonical text for a JSON-like value (sorted keys), so a recorded failure message is the same on every run.
func iosGoldenCanon(_ v: Any?) -> String {
    guard let v, !(v is NSNull) else { return "null" }
    if let data = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]),
       let text = String(data: data, encoding: .utf8) { return text }
    return "\(v)"
}

private final class IOSFlags { var secure = false }

final class IOSGoldenDriver {
    private(set) var session: CompositionSession
    private(set) var decoder: Decoder
    let mock: IOSGoldenMock
    let isIOS: Bool
    private let learning: Bool
    private(set) var segmentPrefix: Bool
    private let dir: URL
    private let flags = IOSFlags()
    private(set) var commits: [String] = []
    private(set) var lastHandled: Bool?
    /// A decode whose answer the runner holds back (`pause`, a `pick` with `hold`) until `deliver`.
    private enum Held { case forced(SegmentForcedDecodeRequest), plain(String), recompute(InlineRecomputeRequest) }
    private var held: Held?
    /// The observed state saved by `snapshot`, for `same_as`.
    private(set) var snapshots: [String: [String: Any]] = [:]

    init(config: [String: Any], mock: IOSGoldenMock) throws {
        for key in config.keys where !["profile", "segment_prefix", "learning"].contains(key) {
            throw IOSGoldenError.bad("unknown config key \(key)")
        }
        let profile = config["profile"] as? String ?? "ios"
        guard ["ios", "mac"].contains(profile) else { throw IOSGoldenError.bad("unknown profile \(profile)") }
        isIOS = profile == "ios"
        segmentPrefix = config["segment_prefix"] as? Bool ?? false
        learning = config["learning"] as? Bool ?? !isIOS
        self.mock = mock
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-golden-ios-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        decoder = try Decoder(lexicon: mock.base.lexicon, userDictionaryURL: dir.appendingPathComponent("user.json"))
        session = Self.makeSession(decoder: decoder, isIOS: isIOS, learning: learning, flags: flags)
    }

    private static func makeSession(decoder: Decoder, isIOS: Bool, learning: Bool, flags: IOSFlags) -> CompositionSession {
        if isIOS {
            // Mirrors `iOS/Keyboard/KeyboardViewController.swift` (as `TaipoSim.Drive` does for the iOS profile).
            let session = CompositionSession(decoder: decoder, isLearningEnabled: { learning }, punctuationStyle: { .defaults },
                                             wholeSentenceKey2Text: { true }, isSecureInput: { flags.secure }, keepsShownTextWhileEditing: true)
            session.usesConfirmedDraftRail = true
            return session
        }
        return CompositionSession(decoder: decoder, isLearningEnabled: { learning }, punctuationStyle: { .defaults },
                                  wholeSentenceKey2Text: { true }, isSecureInput: { flags.secure },
                                  twoStageEnterReview: { false }, vimEditNavigation: { false },
                                  keepPunctuationInComposition: { true },
                                  preferMacPhysicalKeyboardPriors: { true })
    }

    /// A restart: a new store handle reads the same user.json (Rust `PersonalMemory::reload`). Only between drafts.
    func reload() throws {
        guard !isComposing else { throw IOSGoldenError.bad("reload while composing") }
        decoder = try Decoder(lexicon: mock.base.lexicon, userDictionaryURL: dir.appendingPathComponent("user.json"))
        session = Self.makeSession(decoder: decoder, isIOS: isIOS, learning: learning, flags: flags)
    }

    /// The pause request goes out, but its answer is held back until `deliver` (a late answer).
    func pause() throws {
        _ = session.deepen()
        if let request = session.segmentForcedDecodeRequest, !session.hasGeneratedForCurrentBuffer {
            held = .forced(request)
        } else if !session.hasGeneratedForCurrentBuffer, Key2TextPolicy.shouldConvert(session) {
            held = .plain(session.key2TextInput)
        } else {
            throw IOSGoldenError.bad("pause: no decode to hold")
        }
    }

    /// The held answer arrives now, for the request it was made for (also after `fail`: a late answer).
    func deliver() throws {
        guard let h = held else { throw IOSGoldenError.bad("deliver: nothing held") }
        held = nil
        switch h {
        case let .forced(request):
            let suffixes = Array(mock.forcedAnswer(keys: request.keys, prefix: request.prefix).prefix(2))
            _ = session.insertForcedContinuations(suffixes, for: request)
        case let .plain(keys):
            _ = session.insertGenerated(mock.base.beam[keys] ?? [], ifBuffer: keys)
        case let .recompute(request):
            let rows = Array(mock.forcedAnswer(keys: request.keys, prefix: request.prefix).prefix(2))
            if !rows.isEmpty { _ = session.applyInlineRecompute(rows, for: request) }
        }
    }

    /// `DecodeFailed` for the held request. The session has no failure entry for a pause or a recompute: the keyboard
    /// only forgets the request (`KeyboardViewController.finishInlineRecompute`), so nothing changes here. A forced
    /// decode stops forcing (Spec 062 SP11). The request stays held for a later `deliver`.
    func fail() throws {
        guard let h = held else { throw IOSGoldenError.bad("fail: nothing held") }
        if case let .forced(request) = h, session.segmentForcedDecodeRequest == request { session.stopForcingLockedPrefix() }
    }

    /// The held request as `{purpose, forced_prefix}`.
    var heldRequest: [String: Any]? {
        switch held {
        case nil: return nil
        case let .forced(request)?: return ["purpose": "Pause", "forced_prefix": request.prefix]
        case .plain?: return ["purpose": "Pause", "forced_prefix": NSNull()]
        case let .recompute(request)?: return ["purpose": "Recompute", "forced_prefix": request.prefix]
        }
    }

    /// The session would refuse an answer for the held request now. The Swift session has no `CancelDecode`: a request
    /// that is no longer current is the observable equivalent of a cancelled or failed one.
    var heldIsStale: Bool? {
        switch held {
        case nil: return nil
        case let .forced(request)?: return session.segmentForcedDecodeRequest != request
        case let .plain(keys)?: return session.hasGeneratedForCurrentBuffer || session.key2TextInput != keys
        case let .recompute(request)?: return session.inlineRecomputeRequest != request
        }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }

    private func forcedDecode(beam: Int) {
        guard let request = session.segmentForcedDecodeRequest else { return }
        let suffixes = Array(mock.forcedAnswer(keys: request.keys, prefix: request.prefix).prefix(beam))
        if suffixes.isEmpty { session.stopForcingLockedPrefix() }
        _ = session.insertForcedContinuations(suffixes, for: request)
    }

    func press(_ key: Key) {
        if session.segmentForcedDecodeRequest != nil {
            if key == .enter, !session.hasGeneratedForCurrentBuffer { forcedDecode(beam: 1) }
        } else {
            _ = Key2TextPolicy.finishBeforeCommit(for: key, session: session, cancelPause: {}) { keys, _ in
                let texts = key == .tab ? (self.mock.base.beam[keys] ?? []) : (self.mock.base.sync[keys].map { [$0] } ?? [])
                return .success(Key2TextResult(candidates: texts.map { Key2TextCandidate(text: $0, score: 0) },
                                               helperMs: 0, roundTripMs: 0))
            }
        }
        let response = session.handle(key)
        if let text = response.commit, !text.isEmpty { commits.append(text) }
        lastHandled = response.consumed
    }

    func flush() {
        _ = session.deepen()
        if session.segmentForcedDecodeRequest != nil {
            if !session.hasGeneratedForCurrentBuffer { forcedDecode(beam: 2) }
            if session.segmentForcedDecodeRequest != nil { return }
        }
        guard !session.hasGeneratedForCurrentBuffer, Key2TextPolicy.shouldConvert(session) else { return }
        let keys = session.key2TextInput
        _ = session.insertGenerated(mock.base.beam[keys] ?? [], ifBuffer: keys)
    }

    /// The chips the keyboard shows (Spec 062 TG6: none with the trial off).
    var segmentChips: [SegmentPrefixCandidate] {
        guard segmentPrefix, isIOS else { return [] }
        var seen: Set<String> = []
        return (session.segmentPrefixCandidates() + session.caretSegmentPrefixes(before: nil)).filter { seen.insert($0.text).inserted }
    }

    func lock(_ text: String) throws {
        guard let chip = segmentChips.first(where: { $0.text == text }) else { throw IOSGoldenError.bad("no segment chip \(text): \(segmentChips.map(\.text))") }
        guard session.lockSegment(chip) else { throw IOSGoldenError.bad("lock \(text) refused") }
        forcedDecode(beam: 2)
    }

    func homophone(_ text: String) throws {
        guard segmentPrefix, let chip = session.segmentHomophoneCandidates([text]).first, session.lockSegment(chip) else {
            throw IOSGoldenError.bad("homophone \(text) not available")
        }
        forcedDecode(beam: 2)
    }

    /// Picks `text` for grain `at` (1-based) in the character picker; with the trial on, recomputes the right side
    /// (Spec 062 LK7) as `TaipoSim.Drive.pick` does. A refused pick changes nothing (the keyboard shows no picker cell).
    func pick(at: Int, text: String, hold: Bool = false) throws {
        guard let draft = session.inlineDraft(), let target = draft.target(at: at - 1),
              case .applied = session.applyInlineEdit(target, .replace(text), staysWhole: segmentPrefix) else { return }
        guard segmentPrefix, let request = session.inlineRecomputeRequest else {
            if hold { throw IOSGoldenError.bad("pick: no recompute to hold") }
            return
        }
        if hold { return held = .recompute(request) }
        // Every row of the answer (beam 2, Spec 078 DecodeRequest), as the keyboard passes them (Spec 069 SH18).
        let rows = Array(mock.forcedAnswer(keys: request.keys, prefix: request.prefix).prefix(2))
        if !rows.isEmpty { _ = session.applyInlineRecompute(rows, for: request) }
    }

    func choose(_ text: String) throws {
        if isIOS {
            guard let i = session.currentDisplayCandidates.firstIndex(of: text) else { throw IOSGoldenError.bad("no candidate \(text): \(session.currentDisplayCandidates)") }
            if let t = session.select(i), !t.isEmpty { commits.append(t) }
            return
        }
        if !session.showsCandidateWindow { press(.down) }
        guard let i = session.currentDisplayCandidates.firstIndex(of: text) else { throw IOSGoldenError.bad("no candidate \(text): \(session.currentDisplayCandidates)") }
        if let t = session.selectInCandidateWindow(i), !t.isEmpty { commits.append(t) }
    }

    /// Seeds the store directly (not through the session), as the Rust runner calls `PersonalMemory::record` once.
    func seed(keys: String, text: String) throws {
        _ = try decoder.learn(input: keys, chosen: text)
        guard decoder.listPersonalEntries().contains(where: { $0.keys == keys && $0.text == text }) else {
            throw IOSGoldenError.bad("seed: \(keys) → \(text) not stored")
        }
    }

    /// The settings screen deletes one entry by its id and leaves a tombstone (Spec 078 第 6 節). Swift `==` on
    /// String is canonical equivalence, which matches the NFC comparison of the Rust runner.
    func forget(keys: String, text: String) throws {
        let matches = decoder.listPersonalEntries().filter { $0.keys == keys && $0.text == text }
        guard matches.count == 1, let entry = matches.first else {
            throw IOSGoldenError.bad("forget: expected one entry \(keys) → \(text), found \(matches.count)")
        }
        _ = try decoder.forget(entryID: entry.id, addTombstone: true)
    }

    /// Spec 062 TG5: the 「分段上字」 setting changes while composing.
    func setSegmentPrefix(_ on: Bool) {
        segmentPrefix = on
        if !on { session.endSegmentLocks() }
    }

    func run(step: [String: Any]) throws -> [String: Any]? {
        guard step.count == 1, let (op, arg) = step.first else { throw IOSGoldenError.bad("step \(step)") }
        switch op {
        case "type": for ch in arg as! String { press(ch == " " ? .space : Key.typed(String(ch))) }
        case "key": press(try GoldenSwiftDriver.key(arg as! String))
        case "flush": flush()
        case "confirm": press(.enter)
        case "lock": try lock(arg as! String)
        case "homophone":
            if let h = arg as? [String: Any] {
                guard h["end_check"] == nil else { throw IOSGoldenError.unreachable(op: "end_check", why: Self.endCheckWhy) }
                try homophone(h["text"] as! String)
            } else {
                try homophone(arg as! String)
            }
        case "pick":
            let p = arg as! [String: Any]
            guard p["end_check"] == nil else { throw IOSGoldenError.unreachable(op: "end_check", why: Self.endCheckWhy) }
            try pick(at: p["at"] as! Int, text: p["text"] as! String, hold: p["hold"] as? Bool ?? false)
        case "choose": try choose(arg as! String)
        case "secure": flags.secure = arg as! Bool
        case "seed":
            let f = arg as! [String: String]
            try seed(keys: f["keys"]!, text: f["text"]!)
        case "forget":
            let f = arg as! [String: String]
            try forget(keys: f["keys"]!, text: f["text"]!)
        case "segment_prefix": setSegmentPrefix(arg as! Bool)
        case "pause": try pause()
        case "deliver": try deliver()
        case "reload": try reload()
        case "fail": try fail()
        case "snapshot": snapshots[arg as! String] = observe()
        case "confirm_hold": throw IOSGoldenError.unreachable(op: op, why: "the commit wait before Enter lives in iOS/Keyboard KeyboardModel.finishKey2TextBeforeCommitIfNeeded (xcodebuild only)")
        case "field_lost": throw IOSGoldenError.unreachable(op: op, why: "the field check that finds another field lives in iOS/Keyboard KeyboardModel with DraftFocusGate (xcodebuild only)")
        case "flick": throw IOSGoldenError.unreachable(op: op, why: "flick lives in iOS/Keyboard/SpacebarCorrection.swift (xcodebuild only)")
        case "step": throw IOSGoldenError.unreachable(op: op, why: "the one-character step (hold and slide) lives in iOS/Keyboard/SpacebarCorrection.swift (xcodebuild only)")
        case "send_picked": throw IOSGoldenError.unreachable(op: op, why: "the session has no SendReady token; the end-of-draft send lives in iOS/Keyboard KeyboardViewController.sendPickedSentence (xcodebuild only)")
        case "expect": return arg as? [String: Any]
        default: throw IOSGoldenError.bad("unknown step \(op)")
        }
        return nil
    }

    private static let endCheckWhy = "the strict field check of an end-of-draft send (Spec 062 CX3) lives in iOS/Keyboard KeyboardViewController.maySendPickedSentence and InlineDraftCoordinator.maySendPick (xcodebuild only)"

    private var isComposing: Bool { !session.buffer.isEmpty || session.isRetyping }

    var lockedText: String {
        guard isComposing, let draft = session.inlineDraft() else { return "" }
        let n = min(session.confirmedDraftPrefixCount, draft.grains.count)
        return draft.grains.prefix(n).map { $0.text + $0.separatorAfter }.joined().trimmingCharacters(in: .whitespaces)
    }

    func observe() -> [String: Any] {
        let composing = isComposing
        return [
            "preedit": composing ? session.markedText : "",
            "committed": commits,
            "candidates": composing ? session.currentDisplayCandidates : [String](),
            "segments": composing ? segmentChips.map(\.text) : [String](),
            "locked_text": lockedText,
            "keys": session.buffer,
            "user_dict_entries": decoder.listPersonalEntries().count,
            "handled": lastHandled.map { $0 as Any } ?? NSNull(),
        ]
    }
}

/// Checks one expectation object against the observed state.
func iosGoldenCheck(_ expect: [String: Any], _ d: IOSGoldenDriver) throws -> [String] {
    try iosGoldenCheck(expect, state: d.observe(), driver: d)
}

/// Checks one expectation object against an observed state. Without a driver only the state fields can be checked;
/// `framed_text` and `caret` are checked only when the state has them (the Swift session never has them), so the
/// negative controls below can feed a synthetic state to a case's real `expect`.
func iosGoldenCheck(_ expect: [String: Any], state st: [String: Any], driver: IOSGoldenDriver?) throws -> [String] {
    func needDriver(_ k: String) throws -> IOSGoldenDriver {
        guard let driver else { throw IOSGoldenError.bad("expect.\(k) needs a driver") }
        return driver
    }
    var fails: [String] = []
    func eq(_ a: Any?, _ b: Any?) -> Bool {
        if a is NSNull || a == nil { return b is NSNull || b == nil }
        return (a as AnyObject).isEqual(b)
    }
    let cands = st["candidates"] as! [String]
    let chips = st["segments"] as! [String]
    for (k, v) in expect {
        switch k {
        case "preedit", "committed", "locked_text", "keys", "user_dict_entries", "handled":
            if !eq(st[k], v) { fails.append("\(k): expected \(iosGoldenCanon(v)), got \(iosGoldenCanon(st[k]))") }
        case "preedit_starts_with":
            // Spec 078 CC3: the undecoded tail may show raw keys or a conversion; the settled prefix may not change.
            let shown = st["preedit"] as? String ?? ""
            if !shown.hasPrefix(v as! String) { fails.append("preedit_starts_with \(iosGoldenCanon(v)), got \(iosGoldenCanon(shown))") }
        case "preedit_not_contain":
            let shown = st["preedit"] as? String ?? ""
            for t in v as! [String] where shown.contains(t) { fails.append("preedit contains \(t): \(iosGoldenCanon(shown))") }
        case "candidates_contain":
            for t in v as! [String] where !cands.contains(t) { fails.append("candidates lack \(t): \(iosGoldenCanon(cands))") }
        case "candidates_not_contain":
            for t in v as! [String] where cands.contains(t) { fails.append("candidates contain \(t): \(iosGoldenCanon(cands))") }
        case "candidates_prefix":
            let want = v as! [String]
            if Array(cands.prefix(want.count)) != want { fails.append("candidates prefix \(iosGoldenCanon(want)), got \(iosGoldenCanon(cands))") }
        case "candidates_first":
            if cands.first != v as? String { fails.append("candidates_first \(iosGoldenCanon(v)), got \(iosGoldenCanon(cands.first))") }
        case "segments_contain":
            let want = v as! [String]
            if want.isEmpty, !chips.isEmpty { fails.append("segments: expected none, got \(iosGoldenCanon(chips))") }
            for t in want where !chips.contains(t) { fails.append("segments lack \(t): \(iosGoldenCanon(chips))") }
        case "entries":
            // The exact store content as (keys, text) pairs, order free: the observable effect of every Learn.
            let want = (v as! [[String]]).map { "\($0[0])→\($0[1])" }.sorted()
            let got = try needDriver(k).decoder.listPersonalEntries().map { "\($0.keys)→\($0.text)" }.sorted()
            if want != got { fails.append("entries: expected \(iosGoldenCanon(want)), got \(iosGoldenCanon(got))") }
        case "learned":
            for (keys, text) in v as! [String: Any] {
                let got = try needDriver(k).decoder.learnedMatch(for: keys)?.text
                if !eq(got.map { $0 as Any } ?? NSNull(), text) { fails.append("learned[\(keys)]: expected \(iosGoldenCanon(text)), got \(iosGoldenCanon(got))") }
            }
        case "held":
            let d = try needDriver(k)
            if !eq(d.heldRequest.map { $0 as Any }, v) { fails.append("held: expected \(iosGoldenCanon(v)), got \(iosGoldenCanon(d.heldRequest))") }
        case "held_stale", "held_cancelled":
            let d = try needDriver(k)
            if d.heldIsStale != v as? Bool { fails.append("\(k): expected \(iosGoldenCanon(v)), got \(d.heldIsStale.map { "\($0)" } ?? "nothing held")") }
        case "same_as":
            guard let saved = try needDriver(k).snapshots[v as! String] else { throw IOSGoldenError.bad("same_as: no snapshot \(v)") }
            for field in ["preedit", "committed", "candidates", "segments", "locked_text", "keys"] where !eq(st[field], saved[field]) {
                fails.append("same_as \(v): \(field) was \(iosGoldenCanon(saved[field])), now \(iosGoldenCanon(st[field]))")
            }
        case "framed_text", "caret":
            if st.keys.contains(k) {
                if !eq(st[k], v) { fails.append("\(k): expected \(iosGoldenCanon(v)), got \(iosGoldenCanon(st[k]))") }
                continue
            }
            throw IOSGoldenError.unreachable(op: "expect.\(k)", why: "the caret lives in iOS/Keyboard (xcodebuild only)")
        default: throw IOSGoldenError.bad("unknown expectation \(k)")
        }
    }
    return fails
}

private let iosCaseKeys: Set<String> = ["id", "group", "description", "force", "control", "source", "config", "mock_model", "steps", "expect"]

/// The outcome of one case on the Swift session.
enum IOSGoldenOutcome: Equatable {
    case pass
    case fail
    /// The first step the session cannot run (0-based; the case's own `expect` is the index after its last step).
    case unreachable(step: Int, op: String, why: String)
}

/// One run: the outcome, the observed state at the end, and every failure message by 0-based step. An unreachable run
/// keeps the failures of the steps before it, so CC20 can refuse them instead of losing them.
struct IOSGoldenRunResult {
    var outcome: IOSGoldenOutcome
    var state: [String: Any]
    var stepFailures: [Int: [String]]
    var failingSteps: [Int] { stepFailures.keys.sorted() }
}

func iosGoldenRun(_ c: [String: Any], mocks: inout [String: IOSGoldenMock]) throws -> IOSGoldenRunResult {
    let id = c["id"] as! String
    for k in c.keys where !iosCaseKeys.contains(k) { throw IOSGoldenError.bad("\(id): unknown case key \(k)") }
    let name = c["mock_model"] as? String ?? "ios"
    if mocks[name] == nil { mocks[name] = try IOSGoldenMock.load(name) }
    let d = try IOSGoldenDriver(config: c["config"] as? [String: Any] ?? [:], mock: mocks[name]!)
    defer { d.cleanUp() }
    var failures: [Int: [String]] = [:]
    let steps = (c["steps"] as! [[String: Any]]) + [["expect": c["expect"] as? [String: Any] ?? [:]]]
    var at = 0
    do {
        for (i, step) in steps.enumerated() {
            at = i
            if let exp = try d.run(step: step) {
                let found = try iosGoldenCheck(exp, d)
                if !found.isEmpty { failures[i, default: []] += found }
            }
        }
    } catch let IOSGoldenError.unreachable(op, why) {
        return IOSGoldenRunResult(outcome: .unreachable(step: at, op: op, why: why), state: d.observe(), stepFailures: failures)
    } catch let IOSGoldenError.bad(why) {
        // A refused tap (no such chip or candidate) is a failure of this case, not of the run.
        failures[at, default: []].append(why)
    }
    return IOSGoldenRunResult(outcome: failures.isEmpty ? .pass : .fail, state: d.observe(), stepFailures: failures)
}

/// CC20 on the pending list and the runs (by case id). Pure, so the unit tests below can feed it counterexamples.
func iosPendingProblems(caseIDs: [String], pending: [[String: Any]], results: [String: IOSGoldenRunResult]) -> [String] {
    var problems: [String] = []
    var recorded: [String: [String: Any]] = [:]
    // Every entry says why Swift differs; none exempts CompositionCore v2 (Spec 078 CC20).
    let kinds: Set<String> = ["test-scope", "swift-defect", "new-behavior", "dependent-gap"]
    let entryIDs = pending.compactMap { $0["id"] as? String }
    var ids: Set<String> = []
    for p in pending {
        let id = p["id"] as? String ?? "?"
        // One entry per case and per id: a second entry would hide which record the runner checks.
        if !ids.insert(id).inserted { problems.append("\(id): duplicate entry id") }
        let caseID = p["case"] as? String ?? ""
        if recorded[caseID] != nil { problems.append("\(id): case \(caseID) is recorded twice") }
        if !kinds.contains(p["kind"] as? String ?? "") { problems.append("\(id): kind must be one of \(kinds.sorted())") }
        if p["rust_v2"] as? String != "must-pass" { problems.append("\(id): rust_v2 must be \"must-pass\"") }
        // depends_on, when present, is a non-empty string naming another entry (JSON null or a number is refused).
        if let raw = p["depends_on"] {
            if let dep = raw as? String, !dep.isEmpty, dep != id, entryIDs.contains(dep) {} else {
                problems.append("\(id): depends_on \(iosGoldenCanon(raw)) is not the id of another entry")
            }
        } else if p["kind"] as? String == "dependent-gap" {
            problems.append("\(id): a dependent-gap names depends_on")
        }
        recorded[caseID] = p
    }
    for id in caseIDs {
        guard let run = results[id] else { problems.append("\(id): no run"); continue }
        let rec = recorded[id]
        switch run.outcome {
        case .pass:
            if rec != nil { problems.append("\(id) passes on Swift but is still recorded as a divergence") }
        case let .unreachable(step, op, why):
            // A failure before the first step Swift cannot run is a real failure: it is never dropped.
            for (i, found) in run.stepFailures.sorted(by: { $0.key < $1.key }) {
                problems.append("\(id) fails at step \(i) before the unreachable step \(step): \(found)")
            }
            guard rec?["swift_current"] as? String == "unreachable" else {
                problems.append("\(id) unreachable at step \(step) (\(op): \(why)), not recorded as unreachable"); continue
            }
            let pin = rec?["unreachable_at"] as? [String: Any]
            if pin?["step"] as? Int != step || pin?["op"] as? String != op {
                problems.append("\(id) recorded unreachable_at \(iosGoldenCanon(pin)), Swift first cannot run step \(step) (\(op))")
            }
        case .fail:
            guard let current = rec?["swift_current"] as? [String: Any] else {
                problems.append("\(id) fails on Swift and is not recorded: \(run.stepFailures)"); continue
            }
            // An empty record checks nothing; every failing step must be named, so a failure in an earlier step
            // cannot hide behind fields that only the end shows.
            if current.isEmpty { problems.append("\(id) recorded swift_current is empty") }
            let named = (rec?["failing_steps"] as? [Int]) ?? []
            if named != run.failingSteps { problems.append("\(id) recorded failing_steps \(named), Swift fails at steps \(run.failingSteps)") }
            // Every failure message of every step, with the failing field and the observed value: a new failure in a
            // step that already failed (one more learned entry, an assertion that passed before) is caught.
            // Keys are compared as the decimal strings of the real steps (`String(step)`), so an alias such as "04"
            // or an extra step with an empty list `[]` is refused, not read as step 4 or as "no failure".
            let want = (rec?["step_failures"] as? [String: [String]]) ?? [:]
            let got = Dictionary(uniqueKeysWithValues: run.stepFailures.map { (String($0.key), $0.value.sorted()) })
            if Set(want.keys) != Set(got.keys) {
                problems.append("\(id) recorded step_failures keys \(want.keys.sorted()), Swift fails at steps \(got.keys.sorted())")
            }
            for k in Set(want.keys).union(got.keys).sorted() {
                let w = (want[k] ?? []).sorted(), g = got[k] ?? []
                if w != g { problems.append("\(id) step \(k): recorded failures \(iosGoldenCanon(w)), Swift fails with \(iosGoldenCanon(g))") }
            }
            // The record stays true: every recorded field equals what the session shows now.
            for (k, v) in current where !((run.state[k] as AnyObject?)?.isEqual(v) ?? (v is NSNull)) {
                problems.append("\(id) recorded swift_current.\(k) = \(v), session shows \(run.state[k] ?? "nil")")
            }
        }
    }
    for id in recorded.keys where !caseIDs.contains(id) { problems.append("\(id) is recorded but is not a case") }
    return problems
}

private func loadJSON(_ url: URL) throws -> [String: Any] {
    try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
}

@Suite("Spec 078 iPhone golden cases (Swift runner)", .serialized)
struct GoldenIOSCompositionContractTests {
    @Test("CC20: every iPhone golden case passes on the Swift session or is recorded in ios/pending_divergences.json with its exact Swift output")
    func casesPassOrAreRecorded() throws {
        let cases = try loadJSON(iosDir.appendingPathComponent("cases.json"))["cases"] as! [[String: Any]]
        let caseIDs = cases.map { $0["id"] as! String }
        #expect(Set(caseIDs).count == cases.count, "duplicate case id")
        let pending = try loadJSON(iosDir.appendingPathComponent("pending_divergences.json"))["divergences"] as! [[String: Any]]
        var mocks: [String: IOSGoldenMock] = [:]
        var results: [String: IOSGoldenRunResult] = [:]
        let report = ProcessInfo.processInfo.environment["TAIPO_GOLDEN_IOS_REPORT"] != nil
        for c in cases {
            let id = c["id"] as! String
            let run = try iosGoldenRun(c, mocks: &mocks)
            results[id] = run
            if report {
                let failures = Dictionary(uniqueKeysWithValues: run.stepFailures.map { (String($0.key), $0.value.sorted()) })
                var line: [String: Any] = ["id": id, "outcome": "\(run.outcome)", "failing_steps": run.failingSteps, "step_failures": failures]
                if case let .unreachable(step, op, _) = run.outcome { line["unreachable_at"] = ["step": step, "op": op] }
                print("[IOS_GOLDEN] \(id) \(run.outcome) failing_steps=\(run.failingSteps) state=\(run.state)")
                print("[IOS_GOLDEN_JSON] \(iosGoldenCanon(line))")
            }
        }
        let problems = iosPendingProblems(caseIDs: caseIDs, pending: pending, results: results)
        #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
    }

    // Spec 078 CC3 (Astra Gate 1 round 7, P2): the real final expect of IOS-40 and IOS-41 must refuse a draft that shows
    // the old 辦 again while keys, locks, candidates, frame and commits are all right.
    @Test("CC3: the final expect of IOS-40 and IOS-41 refuses a synthetic state whose preedit brings back 辦 (我沒辦法)",
          arguments: [("IOS-40", "ji3ao6z8"), ("IOS-41", "ji3ao6z83cl3")])
    func cc3FinalExpectRefusesRevivedBan(id: String, keys: String) throws {
        let cases = try loadJSON(iosDir.appendingPathComponent("cases.json"))["cases"] as! [[String: Any]]
        let expect = try #require(cases.first { $0["id"] as? String == id }?["expect"] as? [String: Any])
        func state(_ preedit: String) -> [String: Any] {
            ["preedit": preedit, "committed": [String](), "candidates": [String](), "segments": [String](),
             "locked_text": "我沒", "keys": keys, "framed_text": NSNull()]
        }
        let wrong = try iosGoldenCheck(expect, state: state("我沒辦法"), driver: nil)
        #expect(!wrong.isEmpty, "\(id) accepts preedit 我沒辦法")
        #expect(wrong.contains { $0.contains("preedit contains 辦") }, "\(wrong)")
        // Control: the same state with the edited tail (raw keys or 法) passes, so only the preedit makes it fail.
        let tail = String(keys.dropFirst("ji3ao6".count))
        #expect(try iosGoldenCheck(expect, state: state("我沒" + tail), driver: nil).isEmpty)
    }

    // Spec 078 CC3/CC13 (Astra Gate 1 round 9, P1): the two Backspaces of IOS-45 that change nothing must also be
    // consumed. A core that keeps the draft but passes Backspace to the host (handled: false) must fail both expects.
    @Test("CC13: IOS-45 refuses a Backspace that keeps the draft but passes through (edge step 75 and the final expect)",
          arguments: ["edge", "end"])
    func cc13IOS45RefusesAPassedThroughBackspace(at place: String) throws {
        let cases = try loadJSON(iosDir.appendingPathComponent("cases.json"))["cases"] as! [[String: Any]]
        let c = try #require(cases.first { $0["id"] as? String == "IOS-45" })
        let expect: [String: Any]
        var st: [String: Any] = ["committed": [String](), "candidates": [String](), "segments": [String](),
                                 "locked_text": "我沒", "caret": 2, "framed_text": NSNull()]
        if place == "edge" {
            let steps = c["steps"] as! [[String: Any]]
            #expect(steps[74]["key"] as? String == "Backspace")
            expect = try #require(steps[75]["expect"] as? [String: Any])
            st["preedit"] = "我沒法"
            st["keys"] = "ji3ao6z83"
        } else {
            expect = try #require(c["expect"] as? [String: Any])
            st["preedit"] = "我沒"
            st["keys"] = "ji3ao6"
        }
        // same_as needs the driver's snapshot; the synthetic state stands in for it, so it is checked apart.
        let fields = expect.filter { $0.key != "same_as" }
        st["handled"] = false
        let wrong = try iosGoldenCheck(fields, state: st, driver: nil)
        #expect(wrong == ["handled: expected true, got false"], "\(wrong)")
        st["handled"] = true
        #expect(try iosGoldenCheck(fields, state: st, driver: nil).isEmpty)
    }

    // CC20 must refuse each counterexample of Astra round 4 (Item 340): these feed iosPendingProblems directly.

    private static var ok: [String: Any] { ["id": "IPD-A", "case": "C-1", "kind": "test-scope", "rust_v2": "must-pass"] }

    @Test("CC20 (a): a failure before the first unreachable step is refused, and the unreachable step and op are pinned")
    func cc20RefusesAFailureBeforeAnUnreachableStep() {
        var rec = Self.ok
        rec["swift_current"] = "unreachable"
        rec["unreachable_at"] = ["step": 5, "op": "flick"]
        let clean = IOSGoldenRunResult(outcome: .unreachable(step: 5, op: "flick", why: "w"), state: [:], stepFailures: [:])
        #expect(iosPendingProblems(caseIDs: ["C-1"], pending: [rec], results: ["C-1": clean]).isEmpty)

        var early = clean
        early.stepFailures = [2: ["committed: expected [], got [\"x\"]"]]
        let p1 = iosPendingProblems(caseIDs: ["C-1"], pending: [rec], results: ["C-1": early])
        #expect(p1.contains { $0.contains("fails at step 2 before the unreachable step 5") }, "\(p1)")

        let moved = IOSGoldenRunResult(outcome: .unreachable(step: 3, op: "step", why: "w"), state: [:], stepFailures: [:])
        let p2 = iosPendingProblems(caseIDs: ["C-1"], pending: [rec], results: ["C-1": moved])
        #expect(p2.contains { $0.contains("first cannot run step 3 (step)") }, "\(p2)")
    }

    @Test("CC20 (b): a new failure in a step that already failed is refused (SHELL-07 step 4 with one more learned entry)")
    func cc20RefusesANewFailureInTheSameStep() {
        var rec = Self.ok
        rec["swift_current"] = ["keys": "k"]
        rec["failing_steps"] = [4]
        rec["step_failures"] = ["4": ["keys: expected \"\", got \"k\""]]
        let same = IOSGoldenRunResult(outcome: .fail, state: ["keys": "k"], stepFailures: [4: ["keys: expected \"\", got \"k\""]])
        #expect(iosPendingProblems(caseIDs: ["C-1"], pending: [rec], results: ["C-1": same]).isEmpty)

        var more = same
        more.stepFailures[4]!.append("entries: expected [], got [\"cl3→樂\"]")
        let p1 = iosPendingProblems(caseIDs: ["C-1"], pending: [rec], results: ["C-1": more])
        #expect(p1.contains { $0.contains("C-1 step 4: recorded failures") }, "\(p1)")

        var otherValue = same
        otherValue.stepFailures[4] = ["keys: expected \"\", got \"kk\""]
        let p2 = iosPendingProblems(caseIDs: ["C-1"], pending: [rec], results: ["C-1": otherValue])
        #expect(p2.contains { $0.contains("C-1 step 4: recorded failures") }, "\(p2)")
    }

    @Test("CC20 (d): step_failures keys are the decimal step numbers: a zero-padded alias \"04\" or an extra step with [] is refused")
    func cc20RefusesAStepAliasOrAnExtraEmptyStep() {
        var rec = Self.ok
        rec["swift_current"] = ["keys": "k"]
        rec["failing_steps"] = [4]
        rec["step_failures"] = ["4": ["keys: expected \"\", got \"k\""]]
        let run = IOSGoldenRunResult(outcome: .fail, state: ["keys": "k"], stepFailures: [4: ["keys: expected \"\", got \"k\""]])
        #expect(iosPendingProblems(caseIDs: ["C-1"], pending: [rec], results: ["C-1": run]).isEmpty)

        var alias = rec
        alias["step_failures"] = ["4": ["keys: expected \"\", got \"k\""], "04": ["unobserved failure"]]
        let p1 = iosPendingProblems(caseIDs: ["C-1"], pending: [alias], results: ["C-1": run])
        #expect(p1.contains { $0.contains("recorded step_failures keys") }, "\(p1)")

        var extra = rec
        extra["step_failures"] = ["4": ["keys: expected \"\", got \"k\""], "9": [String]()]
        let p2 = iosPendingProblems(caseIDs: ["C-1"], pending: [extra], results: ["C-1": run])
        #expect(p2.contains { $0.contains("recorded step_failures keys") }, "\(p2)")
    }

    @Test("CC20 (e): iosGoldenRun keeps a failure before the first unreachable step, and CC20 refuses it")
    func cc20RefusesAnEarlyFailureFromARealRun() throws {
        let c: [String: Any] = [
            "id": "C-1", "config": ["profile": "ios", "segment_prefix": true], "mock_model": "ios",
            "steps": [["type": "ji3ao6204z83"], ["flush": true], ["expect": ["committed": ["x"]]], ["flick": "left"]],
            "expect": [String: Any](),
        ]
        var mocks: [String: IOSGoldenMock] = [:]
        let run = try iosGoldenRun(c, mocks: &mocks)
        guard case let .unreachable(step, op, _) = run.outcome else { Issue.record("expected unreachable, got \(run.outcome)"); return }
        #expect(step == 3 && op == "flick")
        #expect(run.failingSteps == [2], "\(run.stepFailures)")
        var rec = Self.ok
        rec["swift_current"] = "unreachable"
        rec["unreachable_at"] = ["step": 3, "op": "flick"]
        let p = iosPendingProblems(caseIDs: ["C-1"], pending: [rec], results: ["C-1": run])
        #expect(p.contains { $0.contains("C-1 fails at step 2 before the unreachable step 3") }, "\(p)")
    }

    @Test("CC20 (c): depends_on must be a non-empty string naming another entry; JSON null, a number, empty, itself or an unknown id are refused",
          arguments: ["null", "number", "empty", "itself", "unknown"])
    func cc20RefusesABadDependsOn(form: String) {
        let dep: Any = ["null": NSNull(), "number": NSNumber(value: 5), "empty": "", "itself": "IPD-B", "unknown": "IPD-X"][form]!
        var base = Self.ok
        base["swift_current"] = "unreachable"
        base["unreachable_at"] = ["step": 0, "op": "flick"]
        var gap = base
        gap["id"] = "IPD-B"
        gap["case"] = "C-2"
        gap["kind"] = "dependent-gap"
        let run = IOSGoldenRunResult(outcome: .unreachable(step: 0, op: "flick", why: "w"), state: [:], stepFailures: [:])
        let results = ["C-1": run, "C-2": run]
        gap["depends_on"] = "IPD-A"
        #expect(iosPendingProblems(caseIDs: ["C-1", "C-2"], pending: [base, gap], results: results).isEmpty)

        gap["depends_on"] = dep
        let p = iosPendingProblems(caseIDs: ["C-1", "C-2"], pending: [base, gap], results: results)
        #expect(p.contains { $0.contains("IPD-B: depends_on") }, "\(p)")

        // Also on an entry of another kind, and a dependent-gap without it.
        var other = base
        other["depends_on"] = NSNull()
        #expect(iosPendingProblems(caseIDs: ["C-1"], pending: [other], results: results).contains { $0.contains("IPD-A: depends_on null") })
        gap.removeValue(forKey: "depends_on")
        #expect(iosPendingProblems(caseIDs: ["C-1", "C-2"], pending: [base, gap], results: results).contains { $0.contains("a dependent-gap names depends_on") })
    }
}
