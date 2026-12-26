// Item #186 (Spec 055): drives a real `CompositionSession` with a Key2Text closure, the same way
// `TaipoIMEApp` does (pause → `deepen()` + Beam=4 `insertGenerated`; every key →
// `Key2TextPolicy.finishBeforeCommit` then `handle`). A quick check while developing, not proof for a merge. The model is a closure, so tests use a mock
// and only the CLI links CoreML. Time and the model's answers follow the scenario (`SimClock`, `model:<ms>`); without
// `wait` or `model` the model answers at once. The iOS side goes through `SimPhone`; read its limits in Spec 055.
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
    /// Beam used on pause. Nil: as shipped, 4 on the Mac and 2 on iOS.
    public var pauseBeam: Int?
    /// `IOSKey2TextSettings.defaultBeamSize`, also the most `IOSKey2TextEngine` allows.
    public static let iosMaxBeam = 2
    /// The beam a pause really uses.
    public func beam(for profile: SimProfile) -> Int {
        let whole = pauseBeam ?? Int(Key2TextPolicy.pauseMaxCandidates)
        return profile == .ios && usesConfirmedDraftRail ? min(max(pauseBeam ?? Self.iosMaxBeam, 1), Self.iosMaxBeam) : whole
    }
    /// The iOS profile only: `CompositionSession.usesConfirmedDraftRail` and what goes with it at Enter
    /// (`Drive.completeTail`), as in the shipped iPhone keyboard. False scores the model: Enter then takes the model's whole
    /// sentence and the beam may be over 2, which the keyboard does not do. Every report says so.
    public var usesConfirmedDraftRail = true
    /// Copied into a temporary file before use, so the simulator never writes to it.
    /// Nil: an empty temporary personal dictionary.
    public var userDictionary: URL?
    /// Personal-memory entries written before every case (`--dirty-memory`).
    public var seeds: [SimSeed] = []
    /// iOS trial 「打標點先不送出」 (Spec 071). Nil: as shipped, which is off.
    public var punctuationStays: Bool?

    public init() {}
}

public struct SimCandidate: Codable, Equatable, Sendable {
    public var text: String
    public var source: String
}

/// Spec 055 Behavior 16: what one field of the host received.
public struct SimFieldResult: Codable, Equatable, Sendable {
    public var name: String
    public var isPassword: Bool
    /// Ordinary text, without the marked text.
    public var text: String
    public var marked: String
    /// Every write in order: `mark …`, `insert …`, `unmark`, `delete`, `cursor …`.
    public var writes: [String]
    /// Those that arrived while it was a password field.
    public var passwordWrites: [String]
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
    /// `prefix:<n>`, `pick:` and `repick:` actions that did nothing.
    public var unavailable: [String] = []
    /// Wall-clock milliseconds for the whole case (probe session plus main session); SM13.
    public var elapsedMs: Double? = nil
    /// iOS only: every field that had the focus, the first one first.
    public var fields: [SimFieldResult]? = nil
    public var passed: Bool { failures.isEmpty }
}

public enum SimError: Error, CustomStringConvertible {
    case seedRejected(SimSeed, String)
    case badAction(String)
    case needsIOS(String)
    case needsMac(String)
    case mixedPicks

    public var description: String {
        switch self {
        case let .seedRejected(seed, why): "seed \(seed.keys) → \(seed.text) rejected: \(why)"
        case let .badAction(action): "unknown action \"\(action)\""
        case let .needsIOS(what): "\"\(what)\" needs the ios profile"
        case let .needsMac(what): "\"\(what)\" needs the mac profile: the iPhone keyboard has no such key"
        case .mixedPicks: "pick: with repick: or prefix: in one case: the trial 「分段上字」 is off for pick: and on for the others"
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
                                     "pick:<n>:<text>", "repick:<n>:<text>", "wait:<ms>", "model:<ms>|fail",
                                     "[quiet-]field:<name>", "[quiet-]leave", "[quiet-]secure", "[quiet-]ordinary"]

    /// Runs one case on fresh, isolated sessions: a probe session (`↓` and `Tab` lists) and the main session.
    @MainActor
    public func run(_ c: SimCase) throws -> SimResult {
        let profile = c.profile ?? config.profile
        let mode = c.mode ?? config.mode
        let learning = c.learning ?? config.learning ?? (profile == .mac)
        let seeds = config.seeds + (c.seedLearned ?? [])
        let actions = c.actions ?? (mode == .pause ? ["pause", "enter"] : ["enter"])
        for action in actions {
            guard Self.isKnown(action) else { throw SimError.badAction(action) }
            // The Mac has no locks and no picker, so a green run there would say nothing.
            if profile != .ios, HostAction(action) != nil || action.hasPrefix("prefix:") || Self.pick(action) != nil {
                throw SimError.needsIOS(action)
            }
            if profile == .ios, let key = Self.namedKeys[action], ![.enter, .space, .backspace].contains(key) { throw SimError.needsMac(action) }
        }
        // `prefix:` and `repick:` need the trial 「分段上字」 on, `pick:` needs it off.
        if actions.contains(where: { $0.hasPrefix("pick:") }),
           actions.contains(where: { $0.hasPrefix("repick:") || $0.hasPrefix("prefix:") }) { throw SimError.mixedPicks }
        if profile != .ios {
            if c.expectFields != nil || c.expectWrites != nil || c.expectPasswordWrites != nil { throw SimError.needsIOS("expectFields") }
            if c.punctuationStays != nil { throw SimError.needsIOS("punctuationStays") }
        }
        let model = c.modelAnswers.map { SimKey2Text(table: $0) } ?? self.model
        func drive() throws -> Drive {
            try Drive(runner: self, profile: profile, learning: learning, seeds: seeds, model: model,
                      punctuationStays: c.punctuationStays ?? config.punctuationStays)
        }
        let started = Date()

        // Probe: type, read the rule-engine list, pause (pause mode), read `↓`, press `Tab`.
        let probe = try drive()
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
        let main = try drive()
        defer { main.cleanUp() }
        main.type(c.keys)
        for action in actions { main.perform(action) }
        if PureDigitVerbatimGuard.isProtected(main.lastComposingBuffer) { main.fired("PureDigitVerbatimGuard") }

        var result = SimResult(
            id: c.id, keys: c.keys, profile: profile, mode: mode, actions: actions, commit: main.committed,
            pending: main.session.buffer.isEmpty ? nil : main.session.markedText,
            ruleCandidates: rule, downCandidates: down, tabSegments: tabSegments, tabCursor: tabCursor,
            tabCandidates: tabCandidates, guards: main.finalGuards, key2text: main.events, failures: [],
            commits: main.commits, unavailable: main.unavailable, fields: main.phone?.fields.map(\.result)
        )
        result.failures = Self.check(c, result) + main.untestable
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
        func compare<Value: Equatable>(_ what: String, _ want: [String: Value]?, _ got: (SimFieldResult) -> Value) {
            for (name, value) in (want ?? [:]).sorted(by: { $0.key < $1.key }) {
                // A field that never had the focus is a typo in the scenario.
                guard let field = r.fields?.first(where: { $0.name == name }) else {
                    failures.append("no field \(quote(name))")
                    continue
                }
                if got(field) != value { failures.append("\(what) of field \(quote(name)): expected \(value), got \(got(field))") }
            }
        }
        compare("text", c.expectFields) { $0.text }
        compare("writes", c.expectWrites) { $0.writes }
        compare("password writes", c.expectPasswordWrites) { $0.passwordWrites }
        return failures
    }

    static func quote(_ s: String) -> String { "\"\(s)\"" }

    static func isKnown(_ action: String) -> Bool {
        if action.hasPrefix("type:") { return true }
        if action.hasPrefix("select:") { return Int(action.dropFirst(7)).map { $0 >= 1 } ?? false }
        if action.hasPrefix("prefix:") { return Int(action.dropFirst(7)).map { $0 >= 1 } ?? false }
        if action.hasPrefix("pick:") || action.hasPrefix("repick:") { return pick(action) != nil }
        if action.hasPrefix("wait:") { return milliseconds(action.dropFirst(5)) != nil }
        if action.hasPrefix("model:") { return action == "model:fail" || milliseconds(action.dropFirst(6)) != nil }
        return namedKeys[action] != nil || action == "pause" || HostAction(action) != nil
    }

    static func milliseconds(_ text: Substring) -> Int? { Int(text).flatMap { (0...600_000).contains($0) ? $0 : nil } }

    /// Spec 055 Behavior 15: what the host app does with its fields.
    struct HostAction {
        enum Kind: Equatable { case field(String), secure(Bool) }
        let kind: Kind
        /// False with the prefix `quiet-`: the host does not tell the keyboard.
        let isTold: Bool

        init?(_ action: String) {
            isTold = !action.hasPrefix("quiet-")
            switch isTold ? action[...] : action.dropFirst(6) {
            case "leave": kind = .field(SimPhone.noField)
            case "secure": kind = .secure(true)
            case "ordinary": kind = .secure(false)
            case let other where other.hasPrefix("field:") && other.count > 6: kind = .field(String(other.dropFirst(6)))
            default: return nil
            }
        }
    }

    /// `pick:<n>:<text>`, `repick:<n>:<text>`.
    static func pick(_ action: String) -> (n: Int, text: String, recomputes: Bool)? {
        let parts = action.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, ["pick", "repick"].contains(parts[0]), let n = Int(parts[1]), n >= 1 else { return nil }
        return (n, parts[2], parts[0] == "repick")
    }

    static let namedKeys: [String: Key] = [
        "enter": .enter, "down": .down, "up": .up, "tab": .tab, "shift-tab": .shiftTab, "space": .space,
        "escape": .escape, "esc": .escape, "backspace": .backspace, "left": .left, "right": .right,
        "pagedown": .pageDown, "pageup": .pageUp,
    ]
}

/// One isolated session: its own temporary personal dictionary and `Decoder`.
@MainActor
final class Drive {
    /// Spec 055 SM18: the Mac time limits, in milliseconds (`TaipoIMEApp.schedulePause`, `Key2TextPolicy.commitWaitTimeout`).
    static let macPauseMs = 150, macCommitWaitMs = Int((Key2TextPolicy.commitWaitTimeout * 1000).rounded())

    let clock = SimClock()
    /// The iOS keyboard and the fields it writes to; nil on the Mac.
    let phone: SimPhone?
    let session: CompositionSession
    let decoder: Decoder
    private let dir: URL
    private let model: SimKey2Text?
    private let pauseBeam: Int
    private let scoresModel: Bool
    private(set) var commits: [String] = []
    var committed: String { commits.joined() }
    private(set) var unavailable: [String] = []
    /// What this scenario asked for and the simulator cannot show: it fails, whatever it expects.
    private(set) var untestable: [String] = []
    /// When the answers come that are on their way, also those that nobody waits for any more.
    private var answersDue: [Int] = []
    private let profile: SimProfile
    /// Every firing, stamped with the buffer it fired for (prefixes such as `re` of `rex` included).
    private(set) var guardLog: [(name: String, buffer: String)] = []
    /// The buffer as of the last key press while composing (what `Enter` acted on).
    private(set) var lastComposingBuffer = ""
    private(set) var events: [String] = []

    private enum Timing { case after(Int), fails }
    /// How the model answers from now on.
    private var timing = Timing.after(0)
    /// Counts the requests: on iOS an answer to an older one is dropped (`IOSKey2TextEngine.isLatest`).
    private var latestRequest = 0
    private var pauseTimer: SimClock.Timer?
    private var pauseMs: Int { phone == nil ? Self.macPauseMs : SimPhone.pauseMs }

    /// Guards that fired for the final buffer only (still composing, or what `Enter` acted on), in first-fired order.
    var finalGuards: [String] {
        let target = session.buffer.isEmpty ? lastComposingBuffer : session.buffer
        var out: [String] = []
        for entry in guardLog where entry.buffer == target && !out.contains(entry.name) { out.append(entry.name) }
        return out
    }

    init(runner: SimRunner, profile: SimProfile, learning: Bool, seeds: [SimSeed], model: SimKey2Text? = nil,
         punctuationStays: Bool? = nil) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-sim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let userURL = dir.appendingPathComponent("user.json")
        // A missing file is an empty dictionary: the decoder only ever sees the temporary copy.
        if let source = runner.config.userDictionary, FileManager.default.fileExists(atPath: source.path) {
            try FileManager.default.copyItem(at: source, to: userURL)
        }
        decoder = try Decoder(lexicon: runner.lexicon, userDictionaryURL: userURL)
        let model = model ?? runner.model
        self.model = model
        scoresModel = profile == .ios && !runner.config.usesConfirmedDraftRail
        pauseBeam = runner.config.beam(for: profile)
        self.profile = profile
        let hasModel = model != nil
        switch profile {
        case .mac:
            phone = nil
            session = .macOS(decoder: decoder, settings: { nil }, isLearningEnabled: { learning },
                             wholeSentenceKey2Text: { hasModel }, isSecureInput: { false })
        case .ios:
            let stays = punctuationStays ?? Self.punctuationStaysByDefault
            let phone = SimPhone(clock: clock, decoder: decoder, sendsMarks: !stays)
            self.phone = phone
            // Mirrors `iOS/Keyboard/KeyboardViewController.swift`.
            // SM18 compares this call with the one there. `punctuationStyle` is extra: the iOS keyboard reads the user's
            // settings there, and the simulator reads none.
            session = CompositionSession(
                decoder: decoder,
                isLearningEnabled: { learning },
                punctuationStyle: { .defaults },
                wholeSentenceKey2Text: { [unowned phone] in
                    MainActor.assumeIsolated {
                        !phone.isSecure && (hasModel || (stays && phone.bridge?.session.isWholeSentenceDraft == true))
                    }
                },
                isSecureInput: { [unowned phone] in MainActor.assumeIsolated { phone.isSecure } },
                keepPunctuationInComposition: { stays },
                spacesMixedText: true,
                keepsShownTextWhileEditing: true
            )
            session.usesConfirmedDraftRail = runner.config.usesConfirmedDraftRail
            session.maySend = { [unowned phone] in MainActor.assumeIsolated { phone.gate.knowsField } }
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
        guard let phone else { return }
        phone.onSend = { [unowned self] text in
            // Return and Tab without a draft are the host's own keys, as on the Mac; the field still lists them.
            if !text.isEmpty, text != "\n", text != "\t" { commits.append(text) }
        }
        phone.log = { [unowned self] in events.append($0) }
        phone.refused = { [unowned self] action in
            events.append("\(action) not available")
            unavailable.append(action)
        }
        phone.schedulePause = { [unowned self] in schedulePause() }
        phone.cancelWork = { [unowned self] in
            pauseTimer?.cancel()
            latestRequest += 1
        }
        phone.commitWait = { [unowned self, unowned phone] key in
            if !scoresModel { return completeTail(key, phone) }
            commitWait(key)
            return true
        }
        phone.start(session)
    }

    /// `GboardTrialFeature.punctuationStays.defaultEnabled`.
    static let punctuationStaysByDefault = false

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
        if action.hasPrefix("wait:"), let ms = SimRunner.milliseconds(action.dropFirst(5)) { return clock.advance(ms) }
        if action == "model:fail" { timing = .fails; return }
        if action.hasPrefix("model:"), let ms = SimRunner.milliseconds(action.dropFirst(6)) { timing = .after(ms); return }
        if let host = SimRunner.HostAction(action) {
            events.append("\(clock.now) ms: \(action)")
            switch host.kind {
            case let .field(name): phone?.go(to: name, told: host.isTold)
            case let .secure(isSecure): phone?.setSecure(isSecure, told: host.isTold)
            }
            return
        }
        if action.hasPrefix("type:") { return type(String(action.dropFirst(5))) }
        if action.hasPrefix("select:"), let n = Int(action.dropFirst(7)) {
            // The macOS window ignores clicks while hidden (Item #232 PD-06); the iOS bar is always shown.
            if let phone {
                if phone.tapCandidate(n - 1) == .refused {
                    events.append("\(action) not available")
                    unavailable.append(action)
                }
            } else if let text = session.selectInCandidateWindow(n - 1) {
                commits.append(text)
            }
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

    /// Spec 062 LK1: taps lockable text `n` (1-based) of `SimPhone.segmentPrefixes`, then runs the forced decode the iOS
    /// keyboard runs right after the tap.
    private func lockPrefix(_ n: Int) {
        guard let phone else { return }
        let list = phone.segmentPrefixes
        events.append("prefix words \(list.map(\.text))")
        switch phone.tapPrefix(n - 1) {
        case .refused:
            events.append("prefix:\(n) not available")
            unavailable.append("prefix:\(n)")
        case .sent:
            events.append("prefix \(SimRunner.quote(list[n - 1].text)) was the last part: the draft is sent")
        case .written:
            events.append("prefix lock \(SimRunner.quote(list[n - 1].text)), shown \(SimRunner.quote(session.markedText))")
            forcedDecode(label: "after prefix")
        }
    }

    /// Picks `text` for character `n` (1-based) of the draft rail. `recomputes` (Spec 062 LK7, the trial on): through the
    /// picker of the trial, which decodes the text to the right again and sends the sentence after its last character.
    private func pick(_ n: Int, _ text: String, recomputes: Bool, action: String) {
        guard let phone else { return }
        switch recomputes ? phone.pickCell(text, at: n - 1) : phone.pick(text, at: n - 1) {
        case .refused:
            events.append("\(action) not available")
            unavailable.append(action)
            return
        case .sent:
            events.append("picked \(SimRunner.quote(text)), the last one: the draft is sent")
            return
        case .written:
            events.append("picked \(SimRunner.quote(text)), shown \(SimRunner.quote(session.markedText))")
        }
        guard recomputes, let model, let request = phone.startRecompute()?.request else { return }
        let beam = forcedPauseBeam
        ask({ model.runForced(request.keys, prefix: request.prefix, beam: beam) }) { [unowned self, unowned phone] texts in
            guard let changed = phone.finishRecompute(texts, for: request) else {
                return events.append("\(clock.now) ms: the decode after the pick is dropped")
            }
            events.append("Key2Text forced B\(beam) after pick [\(request.prefix)] \(request.keys) → \((texts ?? []).prefix(1))\(changed ? "" : " (no change)"), shown \(SimRunner.quote(session.markedText))")
        }
    }

    /// iOS `KeyboardModel.runForcedDecode`: the pause beam setting, at most 2.
    private var forcedPauseBeam: Int { min(max(pauseBeam, 1), SimConfig.iosMaxBeam) }

    /// Asks the model; `reply` runs at once by default, or when the scenario's clock says so. Nil: it failed.
    private func ask(_ run: @escaping () -> [String], reply: @escaping @MainActor ([String]?) -> Void) {
        latestRequest += 1
        let request = latestRequest
        switch timing {
        case .fails:
            events.append("\(clock.now) ms: the model fails")
            reply(nil)
        case .after(0):
            reply(run())
        case let .after(ms):
            answersDue.append(clock.now + ms)
            events.append("\(clock.now) ms: the model is asked, the answer comes at \(clock.now + ms) ms")
            clock.after(ms) { [unowned self] in
                // The Mac helper may answer a request that was replaced; the session must refuse it.
                guard phone == nil || request == latestRequest else {
                    events.append("\(clock.now) ms: an answer to an older request is dropped")
                    return
                }
                events.append("\(clock.now) ms: the answer arrives")
                reply(run())
            }
        }
    }

    /// The wait for the model at a commit. Nil: it failed or took longer than `limit`.
    private func askNow(limit: Int, _ run: () -> [String]) -> [String]? {
        latestRequest += 1
        switch timing {
        case .fails: return nil
        case .after(0): return run()
        case let .after(ms):
            // Nobody waits any longer after `limit`, but the model still works on this request.
            if ms > limit { answersDue.append(clock.now + ms) }
            clock.block(min(ms, limit))
            if ms <= limit { return run() }
            events.append("\(clock.now) ms: no answer within \(limit) ms, the shown text counts")
            return nil
        }
    }

    /// `KeyboardModel.runForcedDecode`, iOS only: after Backspace (Spec 043 KX56) the deleted syllable, else the text after a lock.
    private func forcedDecode(label: String) {
        guard let phone, let model, !phone.isSecure,
              let request = session.backspaceForcedDecodeRequest ?? session.segmentForcedDecodeRequest else { return }
        let beam = forcedPauseBeam, origin = phone.draftOrigin
        ask({ model.runForced(request.keys, prefix: request.prefix, beam: beam) }) { [unowned self] suffixes in
            guard isStillAsked(origin), mayWriteLate() else { return }
            // Without an answer the closure gives an empty list.
            applyForced(suffixes?.isEmpty == false ? suffixes : nil, for: request, label: label, beam: beam)
        }
    }

    /// `KeyboardModel.applyForcedDecode`.
    private func applyForced(_ suffixes: [String]?, for request: SegmentForcedDecodeRequest, label: String, beam: Int) {
        guard let phone, !phone.isPicking else { return }
        let before = session.markedText
        var changed = false
        if session.backspaceForcedDecodeRequest == request {
            changed = phone.bridge.applyBackspaceForcedDecode(suffixes, for: request)
            if session.markedText != before { phone.railEpoch += 1 }
            phone.update(railTyping: false)
        } else if let suffixes {
            let current = session.segmentForcedDecodeRequest == request
            changed = phone.bridge.insertForcedContinuations(suffixes, for: request)
            if session.markedText != before { phone.railEpoch += 1 }
            if current || changed { phone.update(railTyping: false) }
        } else if session.segmentForcedDecodeRequest == request {
            // SP11: after a failed forced decode the ordinary decode follows at the pause.
            session.stopForcingLockedPrefix()
            schedulePause()
        }
        events.append("Key2Text forced B\(beam) \(label) [\(request.prefix)] \(request.keys) → \(suffixes ?? [])\(changed ? "" : " (no change)")")
        if changed { fired("Key2Text") }
    }

    /// `KeyboardModel.reply` and the comparison of `DraftOrigin`, in that order: an answer for another field or draft is
    /// dropped before the gate is asked anything that can drop the draft.
    private func isStillAsked(_ origin: SimPhone.DraftOrigin?) -> Bool {
        guard let phone else { return true }
        guard phone.gate.enter() else {
            events.append("\(clock.now) ms: the answer is dropped, this is a password field")
            return false
        }
        guard phone.draftOrigin == origin else {
            events.append("\(clock.now) ms: the answer is dropped, it is for another field or draft")
            return false
        }
        return true
    }

    /// Nobody waits for this with a finger: the field must still be the one of the draft.
    private func mayWriteLate() -> Bool {
        guard let phone, !phone.gate.mayWriteLate() else { return true }
        events.append("\(clock.now) ms: nothing is written, this is not the field of the draft")
        return false
    }

    /// Every key starts the pause again.
    private func schedulePause() {
        pauseTimer?.cancel()
        pauseTimer = session.buffer.isEmpty ? nil : clock.after(pauseMs) { [unowned self] in pauseIsUp() }
    }

    /// `pause`: time goes on to the end of the pause that is running, and not further. Without one nothing happens.
    func pause() {
        guard let timer = pauseTimer, timer.isPending else { return events.append("\(clock.now) ms: pause: no pause is running") }
        clock.advance(max(0, timer.due - clock.now))
    }

    /// The pause of the app: `deepen()`, then the model for the active clause.
    private func pauseIsUp() {
        guard let phone else {
            guard !session.buffer.isEmpty else { return }
            _ = session.deepen()
            guard let model, !session.hasGeneratedForCurrentBuffer, Key2TextPolicy.shouldConvert(session) else { return }
            return askForSentence(model)
        }
        // `KeyboardModel.schedulePauseConversion`.
        guard phone.gate.enter(), !session.buffer.isEmpty else { return }
        guard mayWriteLate() else { return phone.update(railTyping: false) }
        if !session.hasGeneratedForCurrentBuffer {
            let before = session.markedText
            phone.bridge.pause()
            if session.markedText != before {
                phone.railEpoch += 1
                phone.update(railTyping: true)
            }
        }
        guard let model, !phone.isSecure, !session.hasGeneratedForCurrentBuffer, Key2TextPolicy.shouldConvert(session) else {
            return phone.update(railTyping: false)
        }
        if session.backspaceForcedDecodeRequest != nil { return forcedDecode(label: "after backspace") }
        if session.suppressesUnconstrainedPauseDecode { return phone.update(railTyping: false) }
        if session.segmentForcedDecodeRequest != nil { return forcedDecode(label: "pause") }
        askForSentence(model)
    }

    private func askForSentence(_ model: SimKey2Text) {
        lastComposingBuffer = session.buffer
        let keys = session.key2TextInput, revision = session.draftRevision, beam = pauseBeam, origin = phone?.draftOrigin
        ask({ model.run(keys, beam: beam) }) { [unowned self] texts in
            var inserted = false
            if let phone {
                // `KeyboardModel.applyPauseConversion`.
                guard isStillAsked(origin), !phone.isPicking, mayWriteLate(), isStillAsked(origin) else { return }
                if let texts, !texts.isEmpty {
                    let before = session.markedText
                    inserted = phone.bridge.insertGenerated(texts, ifBuffer: keys, ifRevision: revision)
                    if session.markedText != before { phone.railEpoch += 1 }
                }
                phone.update(railTyping: false)
            } else if let texts {
                inserted = session.insertGenerated(texts, ifBuffer: keys)
            }
            guard let texts else { return }
            events.append("Key2Text B\(beam) pause \(keys) → \(texts)\(inserted ? "" : " (not inserted)")")
            if inserted { fired("Key2Text") }
        }
    }

    /// Every key. The iPhone goes its own way (`SimPhone.press`); on the Mac the commit wait, then `handle`.
    func press(_ key: Key) {
        if !session.buffer.isEmpty { lastComposingBuffer = session.buffer }
        if let phone { return phone.tapKey(key) }
        switch key {
        case .enter, .punctuation, .tab, .shiftTab, .equals, .pageUp, .pageDown:
            // The keys of `Key2TextPolicy.finishBeforeCommit`. `Key2TextClient.convert` shares or cancels the request that is
            // running; that is not copied here.
            if answersDue.contains(where: { $0 > clock.now }) {
                untestable.append("cannot be tested here: \(key) on the Mac while the model still answers an earlier request")
            }
        default: break
        }
        commitWait(key)
        let response = session.handle(key)
        if let text = response.commit { commits.append(text) }
        if !response.consumed {
            switch key {
            case let .char(c): commits.append(String(c))
            case .space: commits.append(" ")
            default: break
            }
        }
        schedulePause()
    }

    /// `KeyboardModel.finishKey2TextBeforeCommitIfNeeded`: the iPhone asks only for the last syllable that is still
    /// Zhuyin. Text that is Chinese already is sent as it is shown. False: the draft or its field is another one after the
    /// wait. A scenario cannot change the field during the wait.
    private func completeTail(_ key: Key, _ phone: SimPhone) -> Bool {
        guard let model, !phone.isSecure else { return true }
        switch key {
        case .enter, .punctuation: break
        default: return true
        }
        guard !session.isEnglishMode, let request = session.draftCompletionRequest else { return true }
        pauseTimer?.cancel()
        let origin = phone.draftOrigin
        let answers = askNow(limit: SimPhone.commitWaitMs) {
            request.prefix.isEmpty ? model.run(request.keys, beam: 1) : model.runForced(request.keys, prefix: request.prefix, beam: 1)
        }
        guard phone.gate.mayWriteNow(), phone.draftOrigin == origin else { return false }
        let changed = answers?.first.map { session.completeDraftTail($0, for: request) } ?? false
        events.append("Key2Text B1 last syllable [\(request.prefix)] \(request.keys) → \(answers ?? [])\(changed ? "" : " (no change)")")
        if changed { fired("Key2Text") }
        return true
    }

    /// The bounded wait for the model before a key that ends the sentence.
    private func commitWait(_ key: Key) {
        guard let model else { return }
        let limit = phone == nil ? Self.macCommitWaitMs : SimPhone.commitWaitMs
        if let request = session.segmentForcedDecodeRequest {
            // Spec 062 SP4: with a lock the commit wait is the forced decode, never the tail alone.
            let isMark = if case .punctuation = key { true } else { false }
            guard key == .enter || isMark, !session.hasGeneratedForCurrentBuffer else { return }
            let suffixes = askNow(limit: limit) { model.runForced(request.keys, prefix: request.prefix, beam: 1) } ?? []
            if suffixes.isEmpty { session.stopForcingLockedPrefix() }
            // Not through the bridge: the key sends the text, so the host sees no preview of it.
            let changed = session.insertForcedContinuations(suffixes, for: request)
            events.append("Key2Text forced B1 commit-wait [\(request.prefix)] \(request.keys) → \(suffixes)\(changed ? "" : " (no change)")")
            if changed { fired("Key2Text") }
            return
        }
        let before = session.candidates.map { "\($0.source.rawValue)\u{1}\($0.text)" }
        var beam = 1
        let outcome = Key2TextPolicy.finishBeforeCommit(for: key, session: session, cancelPause: { pauseTimer?.cancel() }) { keys, _ in
            beam = (key == .tab || (key == .enter && session.willEnterReviewOnEnter))
                ? Int(Key2TextPolicy.pauseMaxCandidates) : Int(Key2TextPolicy.commitWaitMaxCandidates)
            guard let texts = askNow(limit: limit, { model.run(keys, beam: beam) }) else { return .failure(.displayTimeout) }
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
}
