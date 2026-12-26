// Item #186 (Spec 055): the scenario and assertion contract shared by `taipo sim` / `taipo trace`.
// Platform-neutral: no AppKit, no CoreML. The iOS harness can reuse the same case files later.
import Foundation

/// Which shipping client the simulated `CompositionSession` copies.
public enum SimProfile: String, Codable, Sendable, CaseIterable {
    /// `TaipoIMEApp`: whole-sentence Key2Text, punctuation kept in composition, Mac physical-keyboard priors, learning on.
    case mac
    /// iOS keyboard: whole-sentence Key2Text, no Mac priors, learning off (OD6). Goes through `SimPhone`.
    case ios
}

/// How the user reaches `Enter`.
public enum SimMode: String, Codable, Sendable, CaseIterable {
    /// The user paused (150 ms): Beam=4 candidates are inserted, then `Enter` commits.
    case pause
    /// The user pressed `Enter` at once: the 200 ms commit wait runs Greedy (beam 1).
    case fastEnter = "fast-enter"
}

/// One personal-memory entry written before the case runs (a "dirty" returning user).
public struct SimSeed: Codable, Equatable, Sendable {
    public var keys: String
    public var text: String
    public var precedingText: String?
    /// How many same-day picks to record (default 1). A single syllable never activates this way
    /// (`UserDictionary.singleSyllableGlobalMinDays`); use `manual` for those.
    public var count: Int?
    /// True: a manual whitelist entry (always active), instead of auto-learned picks.
    public var manual: Bool?

    public init(keys: String, text: String, precedingText: String? = nil, count: Int? = nil, manual: Bool? = nil) {
        self.keys = keys
        self.text = text
        self.precedingText = precedingText
        self.count = count
        self.manual = manual
    }
}

/// One scenario: type `keys`, run `actions` (default: `pause`+`enter`, or `enter` in fast-enter
/// mode), then check the expectations. Every expectation is optional.
public struct SimCase: Codable, Equatable, Sendable {
    public var id: String
    public var keys: String
    public var actions: [String]?
    public var mode: SimMode?
    public var profile: SimProfile?
    public var learning: Bool?
    public var seedLearned: [SimSeed]?
    /// Exact text the whole case commits (all commits joined, plus passed-through characters).
    public var expectCommit: String?
    /// The same text split by send: one entry per commit. A whole sentence sent in two parts fails.
    public var expectCommits: [String]?
    /// `prefix:<n>` actions that must find nothing to lock, in order. Any other one that locks nothing fails the case.
    public var expectUnavailable: [String]?
    /// `#1` of the `↓` candidate list at the probe point (after typing, and after the pause in pause mode).
    public var expectTop: String?
    public var expectCandidateContains: [String]?
    /// Texts that must be in `↓` #1–#4 (the Item #179 `#4` verbatim fallback contract).
    public var expectTop4Contains: [String]?
    public var expectCandidateNotContains: [String]?
    /// Texts that must not be on the first `↓` page (`CompositionSession.pageSize`, 9 rows).
    public var expectFirstPageNotContains: [String]?
    /// Choices of the segment that the first `Tab` focuses.
    public var expectTabContains: [String]?
    public var note: String?
    /// iOS: the trial 「打標點先不送出」 (Spec 071) is on.
    public var punctuationStays: Bool?
    /// Answers of the model for this case, by keys, best first: the case then needs no model folder.
    public var modelAnswers: [String: [String]]?
    /// iOS, by field name (`main` is the first one): the ordinary text at the end, without the marked text.
    public var expectFields: [String: String]?
    /// iOS: every write the field received, in order.
    public var expectWrites: [String: [String]]?
    /// iOS: the writes the field received while it was a password field.
    public var expectPasswordWrites: [String: [String]]?

    public init(id: String, keys: String, actions: [String]? = nil, mode: SimMode? = nil, profile: SimProfile? = nil,
                learning: Bool? = nil, seedLearned: [SimSeed]? = nil, expectCommit: String? = nil,
                expectCommits: [String]? = nil, expectUnavailable: [String]? = nil,
                expectTop: String? = nil, expectCandidateContains: [String]? = nil, expectTop4Contains: [String]? = nil,
                expectCandidateNotContains: [String]? = nil, expectFirstPageNotContains: [String]? = nil, expectTabContains: [String]? = nil, note: String? = nil,
                punctuationStays: Bool? = nil, modelAnswers: [String: [String]]? = nil, expectFields: [String: String]? = nil,
                expectWrites: [String: [String]]? = nil, expectPasswordWrites: [String: [String]]? = nil) {
        self.id = id
        self.keys = keys
        self.actions = actions
        self.mode = mode
        self.profile = profile
        self.learning = learning
        self.seedLearned = seedLearned
        self.expectCommit = expectCommit
        self.expectCommits = expectCommits
        self.expectUnavailable = expectUnavailable
        self.expectTop = expectTop
        self.expectCandidateContains = expectCandidateContains
        self.expectTop4Contains = expectTop4Contains
        self.expectCandidateNotContains = expectCandidateNotContains
        self.expectFirstPageNotContains = expectFirstPageNotContains
        self.expectTabContains = expectTabContains
        self.note = note
        self.punctuationStays = punctuationStays
        self.modelAnswers = modelAnswers
        self.expectFields = expectFields
        self.expectWrites = expectWrites
        self.expectPasswordWrites = expectPasswordWrites
    }

    enum CodingKeys: String, CodingKey {
        case id, keys, actions, mode, profile, learning, seedLearned, expectCommit, expectCommits, expectUnavailable, expectTop
        case expectCandidateContains, expectTop4Contains, expectCandidateNotContains, expectFirstPageNotContains, expectTabContains, note
        case punctuationStays, modelAnswers, expectFields, expectWrites, expectPasswordWrites
    }

    public init(from decoder: any Swift.Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        keys = try c.decode(String.self, forKey: .keys)
        actions = try c.decodeIfPresent([String].self, forKey: .actions)
        mode = try c.decodeIfPresent(SimMode.self, forKey: .mode)
        profile = try c.decodeIfPresent(SimProfile.self, forKey: .profile)
        learning = try c.decodeIfPresent(Bool.self, forKey: .learning)
        seedLearned = try c.decodeIfPresent([SimSeed].self, forKey: .seedLearned)
        expectCommit = try c.decodeIfPresent(String.self, forKey: .expectCommit)
        expectCommits = try Self.stringOrList(c, .expectCommits)
        expectUnavailable = try Self.stringOrList(c, .expectUnavailable)
        expectTop = try c.decodeIfPresent(String.self, forKey: .expectTop)
        expectCandidateContains = try Self.stringOrList(c, .expectCandidateContains)
        expectTop4Contains = try Self.stringOrList(c, .expectTop4Contains)
        expectCandidateNotContains = try Self.stringOrList(c, .expectCandidateNotContains)
        expectFirstPageNotContains = try Self.stringOrList(c, .expectFirstPageNotContains)
        expectTabContains = try Self.stringOrList(c, .expectTabContains)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        punctuationStays = try c.decodeIfPresent(Bool.self, forKey: .punctuationStays)
        modelAnswers = try c.decodeIfPresent([String: [String]].self, forKey: .modelAnswers)
        expectFields = try c.decodeIfPresent([String: String].self, forKey: .expectFields)
        expectWrites = try c.decodeIfPresent([String: [String]].self, forKey: .expectWrites)
        expectPasswordWrites = try c.decodeIfPresent([String: [String]].self, forKey: .expectPasswordWrites)
    }

    /// Accepts `"煒"` as shorthand for `["煒"]`.
    private static func stringOrList(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) throws -> [String]? {
        if let one = try? c.decodeIfPresent(String.self, forKey: key) { return [one] }
        return try c.decodeIfPresent([String].self, forKey: key)
    }
}

public enum SimCaseFileError: Error, CustomStringConvertible {
    case badLine(Int, String)
    case badJSON(String)

    public var description: String {
        switch self {
        case let .badLine(n, why): "line \(n): \(why)"
        case let .badJSON(why): "bad case JSON: \(why)"
        }
    }
}

public enum SimCaseFile {
    /// Parses a `.json` file (an array of cases, or `{"cases": [...]}`) or a TSV file of
    /// `id<TAB>keys<TAB>expected[<TAB>mode]` lines (`#` comments and blank lines skipped).
    public static func load(_ url: URL) throws -> [SimCase] {
        let data = try Data(contentsOf: url)
        if url.pathExtension.lowercased() == "json" { return try parseJSON(data) }
        return try parseTSV(String(decoding: data, as: UTF8.self))
    }

    public static func parseJSON(_ data: Data) throws -> [SimCase] {
        struct Wrapped: Decodable { let cases: [SimCase] }
        do {
            if let list = try? JSONDecoder().decode([SimCase].self, from: data) { return list }
            return try JSONDecoder().decode(Wrapped.self, from: data).cases
        } catch {
            throw SimCaseFileError.badJSON(String(describing: error))
        }
    }

    public static func parseTSV(_ text: String) throws -> [SimCase] {
        var cases: [SimCase] = []
        for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : String(raw)
            if line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix("#") { continue }
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard (3...4).contains(cols.count) else {
                throw SimCaseFileError.badLine(index + 1, "expected id<TAB>keys<TAB>expected[<TAB>mode]")
            }
            var mode: SimMode?
            if cols.count == 4, !cols[3].isEmpty {
                guard let parsed = SimMode(rawValue: cols[3]) else {
                    throw SimCaseFileError.badLine(index + 1, "mode must be pause or fast-enter")
                }
                mode = parsed
            }
            cases.append(SimCase(id: cols[0], keys: cols[1], mode: mode, expectCommit: cols[2]))
        }
        return cases
    }

    /// Parses a dirty-memory file: a JSON array of `{"keys", "text"[, "precedingText"]}`.
    public static func loadSeeds(_ url: URL) throws -> [SimSeed] {
        try JSONDecoder().decode([SimSeed].self, from: Data(contentsOf: url))
    }
}
