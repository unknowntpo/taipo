// Item #186 (Spec 055): drives a real `CompositionSession` with a Key2Text closure, the same way
// `TaipoIMEApp` does (pause → `deepen()` + Beam=4 `insertGenerated`; every key →
// `Key2TextPolicy.finishBeforeCommit` then `handle`). The model is a closure, so tests use a mock
// and only the CLI links CoreML. The 200 ms display deadline is not simulated: the model always answers.
import Foundation
import TaipoCore
import TaipoIME
import TaipoKey2Text

/// Key2Text as the simulator sees it: `(keys, beam) -> ranked texts`. Answers are cached per
/// `(keys, beam)`, so probes and replays do not run the model twice.
public final class SimKey2Text {
    public typealias Convert = (_ keys: String, _ beam: Int) throws -> [String]

    /// Spec 062: `(keys, forcedPrefix, beam)` → the continuations after the prefix, best first.
    public typealias ForcedConvert = (_ keys: String, _ prefix: String, _ beam: Int) throws -> [String]

    private let convert: Convert
    private let forced: ForcedConvert?
    private var cache: [String: [String]] = [:]
    /// Model calls that missed the cache.
    public private(set) var calls = 0
    public private(set) var errors: [String] = []

    public init(_ convert: @escaping Convert, forced: ForcedConvert? = nil) {
        self.convert = convert
        self.forced = forced
    }

    /// Spec 062 SP4: the forced-prefix decode; empty without a forced closure or on error.
    public func runForced(_ keys: String, prefix: String, beam: Int) -> [String] {
        guard let forced else { return [] }
        let key = "F\(beam)\u{1}\(prefix)\u{1}\(keys)"
        if let hit = cache[key] { return hit }
        calls += 1
        let texts: [String]
        do { texts = try forced(keys, prefix, beam) } catch {
            errors.append("\(keys) [\(prefix)]: \(error)")
            texts = []
        }
        cache[key] = texts
        return texts
    }

    /// A fixed table for tests: `answers[keys]` for every beam (Greedy keeps the first entry).
    public convenience init(table answers: [String: [String]]) {
        self.init { keys, beam in Array((answers[keys] ?? []).prefix(max(1, beam))) }
    }

    public func run(_ keys: String, beam: Int) -> [String] {
        let key = "\(beam)\u{1}\(keys)"
        if let hit = cache[key] { return hit }
        calls += 1
        let texts: [String]
        do { texts = try convert(keys, beam) } catch {
            errors.append("\(keys): \(error)")
            texts = []
        }
        cache[key] = texts
        return texts
    }
}

public struct SimConfig: Sendable {
    public var profile: SimProfile = .mac
    public var mode: SimMode = .pause
    /// Nil: the profile's default (mac on, ios off).
    public var learning: Bool?
    /// Beam used on pause (the app asks for 4).
    public var pauseBeam = Int(Key2TextPolicy.pauseMaxCandidates)
    /// Copied into a temporary file before use, so the simulator never writes to it.
    /// Nil: an empty temporary personal dictionary.
    public var userDictionary: URL?
    /// Personal-memory entries written before every case (`--dirty-memory`).
    public var seeds: [SimSeed] = []

    public init() {}
}

public struct SimCandidate: Codable, Equatable, Sendable {
    public var text: String
    public var source: String
}

public struct SimResult: Codable, Sendable {
    public var id: String
    public var keys: String
    public var profile: SimProfile
    public var mode: SimMode
    public var actions: [String]
    /// Everything the case committed, in order.
    public var commit: String
    /// The marked text still composing after the last action; nil when the buffer is empty.
    public var pending: String?
    /// Rule-engine candidates right after typing, before any Key2Text answer.
    public var ruleCandidates: [SimCandidate]
    /// The `↓` list at the probe point.
    public var downCandidates: [SimCandidate]
    /// Segment texts and choices after the first `Tab`; nil when `Tab` passed through.
    public var tabSegments: [String]?
    public var tabCursor: Int?
    public var tabCandidates: [SimCandidate]?
    /// Candidate-shaping guards and model events, in first-fired order.
    public var guards: [String]
    public var key2text: [String]
    public var failures: [String]
    /// `commit` split by send.
    public var commits: [String] = []
    /// `prefix:<n>` actions that locked nothing.
    public var unavailable: [String] = []
    /// Wall-clock milliseconds for the whole case (probe session plus main session); SM13.
    public var elapsedMs: Double? = nil
    public var passed: Bool { failures.isEmpty }
}

public enum SimError: Error, CustomStringConvertible {
    case seedRejected(SimSeed, String)
    case badAction(String)

    public var description: String {
        switch self {
        case let .seedRejected(seed, why): "seed \(seed.keys) → \(seed.text) rejected: \(why)"
        case let .badAction(action): "unknown action \"\(action)\""
        }
    }
}

public final class SimRunner {
    public let lexicon: Lexicon
    public let model: SimKey2Text?
    public let config: SimConfig

    public init(lexicon: Lexicon, model: SimKey2Text?, config: SimConfig) {
        self.lexicon = lexicon
        self.model = model
        self.config = config
    }

    public static let actionNames = ["pause", "enter", "down", "up", "tab", "shift-tab", "space", "escape",
                                     "backspace", "left", "right", "pagedown", "pageup", "type:<keys>", "select:<n>", "prefix:<n>",
                                     "pick:<n>:<text>", "repick:<n>:<text>"]

    /// Runs one case on fresh, isolated sessions: a probe session (`↓` and `Tab` lists) and the main session.
    public func run(_ c: SimCase) throws -> SimResult {
        let profile = c.profile ?? config.profile
        let mode = c.mode ?? config.mode
        let learning = c.learning ?? config.learning ?? (profile == .mac)
        let seeds = config.seeds + (c.seedLearned ?? [])
        let actions = c.actions ?? (mode == .pause ? ["pause", "enter"] : ["enter"])
        for action in actions where !Self.isKnown(action) { throw SimError.badAction(action) }
        let started = Date()

        // Probe: type, read the rule-engine list, pause (pause mode), read `↓`, press `Tab`.
        let probe = try Drive(runner: self, profile: profile, learning: learning, seeds: seeds)
        defer { probe.cleanUp() }
        probe.type(c.keys)
        let rule = probe.list(probe.session.candidates)
        if mode == .pause { probe.pause() }
        let down = probe.list(probe.session.candidates)
        probe.press(.tab)
        var tabSegments: [String]?
        var tabCursor: Int?
        var tabCandidates: [SimCandidate]?
        if let cursor = probe.session.segmentCursor {
            tabSegments = probe.session.segmentTexts
            tabCursor = cursor
            tabCandidates = probe.session.currentCandidates.map { SimCandidate(text: $0.text, source: $0.source.rawValue) }
        }

        // Main run: type, then the actions.
        let main = try Drive(runner: self, profile: profile, learning: learning, seeds: seeds)
        defer { main.cleanUp() }
        main.type(c.keys)
        for action in actions { main.perform(action) }
        if PureDigitVerbatimGuard.isProtected(main.lastComposingBuffer) { main.fired("PureDigitVerbatimGuard") }

        var result = SimResult(
            id: c.id, keys: c.keys, profile: profile, mode: mode, actions: actions, commit: main.committed,
            pending: main.session.buffer.isEmpty ? nil : main.session.markedText,
            ruleCandidates: rule, downCandidates: down, tabSegments: tabSegments, tabCursor: tabCursor,
            tabCandidates: tabCandidates, guards: main.finalGuards, key2text: main.events, failures: [],
            commits: main.commits, unavailable: main.unavailable
        )
        result.failures = Self.check(c, result)
        result.elapsedMs = Date().timeIntervalSince(started) * 1000
        return result
    }

    static func check(_ c: SimCase, _ r: SimResult) -> [String] {
        var failures: [String] = []
        let down = r.downCandidates.map(\.text)
        if let want = c.expectCommit, want != r.commit {
            failures.append("commit: expected \(quote(want)), got \(quote(r.commit))"
                + (r.pending.map { " (still composing \(quote($0)))" } ?? ""))
        }
        if let want = c.expectCommits, want != r.commits {
            failures.append("sends: expected \(want), got \(r.commits)")
        }
        if r.unavailable != c.expectUnavailable ?? [] {
            failures.append("nothing to lock: expected \(c.expectUnavailable ?? []), got \(r.unavailable)")
        }
        if let want = c.expectTop, down.first != want {
            failures.append("↓ #1: expected \(quote(want)), got \(quote(down.first ?? "∅"))")
        }
        for want in c.expectCandidateContains ?? [] where !down.contains(want) {
            failures.append("↓ list lacks \(quote(want))")
        }
        for want in c.expectTop4Contains ?? [] where !down.prefix(4).contains(want) {
            failures.append("↓ #1–#4 lack \(quote(want))" + (down.firstIndex(of: want).map { " (at #\($0 + 1))" } ?? " (absent)"))
        }
        for unwanted in c.expectCandidateNotContains ?? [] where down.contains(unwanted) {
            failures.append("↓ list contains \(quote(unwanted)) at #\(down.firstIndex(of: unwanted)! + 1)")
        }
        for unwanted in c.expectFirstPageNotContains ?? [] {
            if let index = down.prefix(CompositionSession.pageSize).firstIndex(of: unwanted) {
                failures.append("↓ page 1 contains \(quote(unwanted)) at #\(index + 1)")
            }
        }
        let tab = r.tabCandidates?.map(\.text) ?? []
        for want in c.expectTabContains ?? [] where !tab.contains(want) {
            failures.append(r.tabCandidates == nil ? "Tab passed through; expected choice \(quote(want))"
                                                   : "Tab choices lack \(quote(want))")
        }
        return failures
    }

    static func quote(_ s: String) -> String { "\"\(s)\"" }

    static func isKnown(_ action: String) -> Bool {
        if action.hasPrefix("type:") { return true }
        if action.hasPrefix("select:") { return Int(action.dropFirst(7)).map { $0 >= 1 } ?? false }
        if action.hasPrefix("prefix:") { return Int(action.dropFirst(7)).map { $0 >= 1 } ?? false }
        if action.hasPrefix("pick:") || action.hasPrefix("repick:") { return pick(action) != nil }
        return namedKeys[action] != nil || action == "pause"
    }

    /// `pick:<n>:<text>`, `repick:<n>:<text>`.
    static func pick(_ action: String) -> (n: Int, text: String, recomputes: Bool)? {
        let parts = action.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, let n = Int(parts[1]), n >= 1 else { return nil }
        return (n, parts[2], parts[0] == "repick")
    }

    static let namedKeys: [String: Key] = [
        "enter": .enter, "down": .down, "up": .up, "tab": .tab, "shift-tab": .shiftTab, "space": .space,
        "escape": .escape, "esc": .escape, "backspace": .backspace, "left": .left, "right": .right,
        "pagedown": .pageDown, "pageup": .pageUp,
    ]
}

/// One isolated session: its own temporary personal dictionary and `Decoder`.
final class Drive {
    let session: CompositionSession
    let decoder: Decoder
    private let dir: URL
    private let model: SimKey2Text?
    private let pauseBeam: Int
    private(set) var commits: [String] = []
    var committed: String { commits.joined() }
    private(set) var unavailable: [String] = []
    private let profile: SimProfile
    /// Every firing, stamped with the buffer it fired for (prefixes such as `re` of `rex` included).
    private(set) var guardLog: [(name: String, buffer: String)] = []
    /// The buffer as of the last key press while composing (what `Enter` acted on).
    private(set) var lastComposingBuffer = ""
    private(set) var events: [String] = []

    /// Guards that fired for the final buffer only (still composing, or what `Enter` acted on), in first-fired order.
    var finalGuards: [String] {
        let target = session.buffer.isEmpty ? lastComposingBuffer : session.buffer
        var out: [String] = []
        for entry in guardLog where entry.buffer == target && !out.contains(entry.name) { out.append(entry.name) }
        return out
    }

    init(runner: SimRunner, profile: SimProfile, learning: Bool, seeds: [SimSeed]) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-sim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let userURL = dir.appendingPathComponent("user.json")
        // A missing file is an empty dictionary: the decoder only ever sees the temporary copy.
        if let source = runner.config.userDictionary, FileManager.default.fileExists(atPath: source.path) {
            try FileManager.default.copyItem(at: source, to: userURL)
        }
        decoder = try Decoder(lexicon: runner.lexicon, userDictionaryURL: userURL)
        model = runner.model
        pauseBeam = runner.config.pauseBeam
        self.profile = profile
        let wholeSentence = runner.model != nil
        switch profile {
        case .mac:
            // Mirrors `TaipoIMEApp/main.swift` (`TaipoInputController.router`) with default settings.
            session = CompositionSession(decoder: decoder, isLearningEnabled: { learning }, punctuationStyle: { .defaults },
                                         wholeSentenceKey2Text: { wholeSentence }, isSecureInput: { false },
                                         twoStageEnterReview: { false }, vimEditNavigation: { false },
                                         keepPunctuationInComposition: { true },
                                         preferMacPhysicalKeyboardPriors: { true },
                                         spacesMixedText: true)
        case .ios:
            // Mirrors `iOS/Keyboard/KeyboardViewController.swift`.
            session = CompositionSession(decoder: decoder, isLearningEnabled: { learning }, punctuationStyle: { .defaults },
                                         wholeSentenceKey2Text: { wholeSentence }, isSecureInput: { false },
                                         spacesMixedText: true, keepsShownTextWhileEditing: true)
        }
        for seed in seeds {
            let context = seed.precedingText ?? ""
            if seed.manual == true {
                let language: Language = seed.text.unicodeScalars.allSatisfy(\.isASCII) ? .en : .zh
                _ = try decoder.addManualEntry(keys: seed.keys, contextPrefix: context, text: seed.text, language: language)
            }
            for _ in 0..<(seed.manual == true ? 0 : max(1, seed.count ?? 1)) {
                let outcome = try decoder.learn(input: seed.keys, chosen: seed.text, precedingText: context)
                if outcome == .blockedByTombstone { throw SimError.seedRejected(seed, "tombstone") }
            }
            guard decoder.learnedMatch(for: seed.keys, precedingText: context)?.text == seed.text else {
                throw SimError.seedRejected(seed, "not active after \(max(1, seed.count ?? 1)) pick(s); raise \"count\" or check red lines")
            }
        }
        session.onGuardFired = { [unowned self] in self.fired($0) }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }

    func fired(_ name: String) {
        let buffer = session.buffer.isEmpty ? lastComposingBuffer : session.buffer
        guardLog.append((name, buffer))
    }

    func list(_ candidates: [Candidate]) -> [SimCandidate] {
        zip(candidates, session.displayCandidates).map { SimCandidate(text: $1, source: $0.source.rawValue) }
    }

    func type(_ keys: String) {
        for ch in keys {
            switch ch {
            case " ": press(.space)
            case "=" where profile == .mac: press(.equals)
            default: press(Key.typed(String(ch)))
            }
        }
    }

    func perform(_ action: String) {
        if action == "pause" { return pause() }
        if action.hasPrefix("type:") { return type(String(action.dropFirst(5))) }
        if action.hasPrefix("select:"), let n = Int(action.dropFirst(7)) {
            // The macOS window ignores clicks while hidden (Item #232 PD-06); the iOS bar is always shown.
            let text = profile == .mac ? session.selectInCandidateWindow(n - 1) : session.select(n - 1)
            if let text { commits.append(text) }
            return
        }
        if action.hasPrefix("prefix:"), let n = Int(action.dropFirst(7)) {
            return lockPrefix(n)
        }
        if action.hasPrefix("pick:") || action.hasPrefix("repick:"), let pick = SimRunner.pick(action) {
            return self.pick(pick.n, pick.text, recomputes: pick.recomputes, action: action)
        }
        if let key = SimRunner.namedKeys[action] { press(key) }
    }

    /// Spec 062 LK1: taps prefix word `n` (1-based, in rail order), then runs the forced decode the iOS
    /// keyboard runs right after the tap.
    func lockPrefix(_ n: Int) {
        let list = session.segmentPrefixCandidates()
        events.append("prefix words \(list.map(\.text))")
        guard list.indices.contains(n - 1), session.lockSegment(list[n - 1]) else {
            events.append("prefix:\(n) not available")
            unavailable.append("prefix:\(n)")
            return
        }
        events.append("prefix lock \(SimRunner.quote(list[n - 1].text)), shown \(SimRunner.quote(session.markedText))")
        forcedDecode(label: "after prefix", beam: forcedPauseBeam)
    }

    /// Picks `text` for character `n` (1-based) of the draft rail. `recomputes` (Spec 062 LK7, the trial on):
    /// then decodes the text to its right again, as the iOS keyboard does.
    func pick(_ n: Int, _ text: String, recomputes: Bool, action: String) {
        guard let draft = session.inlineDraft(), let target = draft.target(at: n - 1),
              case .applied = session.applyInlineEdit(target, .replace(text), staysWhole: recomputes) else {
            events.append("\(action) not available")
            unavailable.append(action)
            return
        }
        events.append("picked \(SimRunner.quote(text)), shown \(SimRunner.quote(session.markedText))")
        guard recomputes, let model, let request = session.inlineRecomputeRequest else { return }
        let texts = model.runForced(request.keys, prefix: request.prefix, beam: forcedPauseBeam)
        let changed = texts.first.map { session.applyInlineRecompute($0, for: request) } ?? false
        events.append("Key2Text forced B\(forcedPauseBeam) after pick [\(request.prefix)] \(request.keys) → \(texts.prefix(1))\(changed ? "" : " (no change)"), shown \(SimRunner.quote(session.markedText))")
    }

    /// iOS `KeyboardModel.runForcedDecode`: the pause beam setting, at most 2.
    private var forcedPauseBeam: Int { min(max(pauseBeam, 1), 2) }

    /// Spec 062 SP4: the forced decode with the locked text.
    private func forcedDecode(label: String, beam: Int) {
        guard let model, let request = session.segmentForcedDecodeRequest else { return }
        let suffixes = model.runForced(request.keys, prefix: request.prefix, beam: beam)
        // SP11: after a failed forced decode the ordinary decode follows at the pause.
        if suffixes.isEmpty { session.stopForcingLockedPrefix() }
        let changed = session.insertForcedContinuations(suffixes, for: request)
        events.append("Key2Text forced B\(beam) \(label) [\(request.prefix)] \(request.keys) → \(suffixes)\(changed ? "" : " (no change)")")
        if changed { fired("Key2Text") }
    }

    /// 150 ms pause in `TaipoIMEApp.schedulePause`: `deepen()`, then Beam=4 for the active clause.
    func pause() {
        _ = session.deepen()
        if session.segmentForcedDecodeRequest != nil {
            if !session.hasGeneratedForCurrentBuffer { forcedDecode(label: "pause", beam: forcedPauseBeam) }
            if session.segmentForcedDecodeRequest != nil { return }
        }
        guard let model, !session.hasGeneratedForCurrentBuffer, Key2TextPolicy.shouldConvert(session) else { return }
        lastComposingBuffer = session.buffer
        let keys = session.key2TextInput
        let texts = model.run(keys, beam: pauseBeam)
        let inserted = session.insertGenerated(texts, ifBuffer: keys)
        events.append("Key2Text B\(pauseBeam) pause \(keys) → \(texts)\(inserted ? "" : " (not inserted)")")
        if inserted { fired("Key2Text") }
    }

    /// Every key: the app's commit wait (`finishKey2TextBeforeCommitIfNeeded`), then `handle`.
    func press(_ key: Key) {
        if !session.buffer.isEmpty { lastComposingBuffer = session.buffer }
        if session.segmentForcedDecodeRequest != nil {
            // Spec 062 SP4: with a lock the commit wait is the forced decode, never the tail alone.
            if key == .enter || { if case .punctuation = key { return true } else { return false } }(),
               !session.hasGeneratedForCurrentBuffer {
                forcedDecode(label: "commit-wait", beam: 1)  // iOS `decodeWithForcedPrefixSync`
            }
        } else if let model {
            let before = session.candidates.map { "\($0.source.rawValue)\u{1}\($0.text)" }
            var beam = 1
            let outcome = Key2TextPolicy.finishBeforeCommit(for: key, session: session, cancelPause: {}) { keys, _ in
                beam = (key == .tab || (key == .enter && self.session.willEnterReviewOnEnter))
                    ? Int(Key2TextPolicy.pauseMaxCandidates) : Int(Key2TextPolicy.commitWaitMaxCandidates)
                let texts = model.run(keys, beam: beam)
                return .success(Key2TextResult(candidates: texts.map { Key2TextCandidate(text: $0, score: 0) },
                                               helperMs: 0, roundTripMs: 0))
            }
            if case let .inserted(answer) = outcome {
                // Same notion as the pause path (`insertGenerated` returned true): the list changed.
                let changed = session.candidates.map { "\($0.source.rawValue)\u{1}\($0.text)" } != before
                events.append("Key2Text B\(beam) commit-wait \(key) → \(answer.candidateTexts)\(changed ? "" : " (no change)")")
                if changed { fired("Key2Text") }
            }
        }
        let response = session.handle(key)
        if let text = response.commit { commits.append(text) }
        if !response.consumed {
            switch key {
            case let .char(c): commits.append(String(c))
            case .space: commits.append(" ")
            default: break
            }
        }
    }
}
