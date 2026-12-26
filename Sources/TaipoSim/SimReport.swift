// Item #186 (Spec 055): human and machine output for `taipo sim` / `taipo trace`.
import Foundation

public enum SimFormat: String, Sendable, CaseIterable { case table, json, md }

public struct SimSummary: Codable, Sendable {
    public var total: Int
    public var passed: Int
    public var failed: Int
    /// Cases that could not run (bad action, rejected seed).
    public var errors: [String]
    public var modelErrors: [String]
    public var modelCalls: Int
    public var loadMs: Double
    public var runMs: Double
    public var header: [String: String]
    /// What this run cannot show; in every format.
    public var limits: [String]

    public init(results: [SimResult], errors: [String], modelErrors: [String] = [], modelCalls: Int, loadMs: Double,
                runMs: Double, header: [String: String], limits: [String] = SimReport.limits([.mac, .ios])) {
        total = results.count + errors.count
        passed = results.filter(\.passed).count
        failed = total - passed
        self.errors = errors
        self.modelErrors = modelErrors
        self.modelCalls = modelCalls
        self.loadMs = loadMs
        self.runMs = runMs
        self.header = header
        self.limits = limits
    }
}

public enum SimReport {
    /// Spec 055 "限制": printed with every result, so nobody reads a green run as more than it is.
    public static func limits(_ profiles: Set<SimProfile>, scoresModel: Bool = false) -> [String] {
        var lines = ["taipo sim is a quick check while developing. PASS is no reason to merge: the test suites decide that."]
        if profiles.contains(.mac) {
            lines.append("mac: not tested here: Enter, Tab or a mark while the model still answers an earlier request. Such a case fails.")
        }
        guard profiles.contains(.ios) else { return lines }
        lines.append("ios: KeyboardModel does not run. The order of its calls is copied by hand, so PASS does not replace an iOS test.")
        lines.append("ios: not tested here: a field that changes while Enter waits for the model, inside a write or under a finger, a keyboard that closes and opens again, leaves the screen or loses its link to the app, a field that the app empties, the lock before the character the model is least sure of, near readings and English spelling in the picker. ↓ and Tab lists show the engine, not the iPhone screen.")
        if !scoresModel { lines.append("ios: a pause uses at most Beam \(SimConfig.iosMaxBeam), whatever --beam says.") }
        if scoresModel {
            lines.append("ios: this run scores the model. The keyboard asks for at most Beam \(SimConfig.iosMaxBeam), and at Enter only for the last syllable; with --confirmed-draft-rail off Enter takes the whole sentence.")
        }
        return lines
    }

    static func list(_ items: [SimCandidate], limit: Int = 6) -> String {
        let shown = items.prefix(limit).enumerated().map { "\($0 + 1).\($1.text)[\($1.source)]" }
        return shown.joined(separator: " ") + (items.count > limit ? " …(+\(items.count - limit))" : "")
    }

    static func visible(_ s: String) -> String { s.replacingOccurrences(of: " ", with: "␣") }

    public static func render(_ results: [SimResult], summary: SimSummary, format: SimFormat) -> String {
        switch format {
        case .json:
            struct Out: Encodable { let summary: SimSummary; let results: [SimResult] }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return String(decoding: try! encoder.encode(Out(summary: summary, results: results)), as: UTF8.self)
        case .md:
            var lines = summary.header.sorted { $0.key < $1.key }.map { "- \($0.key): \($0.value)" } + [""]
            lines += summary.limits.map { "> \($0)" } + ["", "| result | id | keys | got | guards |", "|---|---|---|---|---|"]
            for r in results {
                let cell = { (s: String) in s.replacingOccurrences(of: "|", with: "\\|") }
                lines.append("| \(r.passed ? "PASS" : "FAIL") | \(cell(r.id)) | `\(cell(r.keys))` | \(cell(r.commit)) | \(r.guards.joined(separator: ", ")) |")
            }
            lines.append("")
            for r in results where r.passed { lines.append(contentsOf: fieldLines(r, always: false).map { "- \(r.id): \($0)" }) }
            lines.append(contentsOf: failureBlocks(results))
            lines.append(footer(summary))
            return lines.joined(separator: "\n")
        case .table:
            let width = min(28, results.map(\.id.count).max() ?? 4)
            var lines = summary.header.sorted { $0.key < $1.key }.map { "# \($0.key): \($0.value)" }
            lines += summary.limits.map { "# limit: \($0)" }
            for r in results {
                let id = r.id.padding(toLength: max(width, r.id.count), withPad: " ", startingAt: 0)
                lines.append("\(r.passed ? "PASS" : "FAIL")  \(id)  \(visible(r.keys)) → \(visible(r.commit))")
                if r.passed { lines.append(contentsOf: fieldLines(r, always: false).map { "      \($0)" }) }
            }
            lines.append("")
            lines.append(contentsOf: failureBlocks(results))
            lines.append(footer(summary))
            return lines.joined(separator: "\n")
        }
    }

    /// Spec 055 Behavior 16. In a list only when the scenario did something with the fields.
    static func fieldLines(_ r: SimResult, always: Bool) -> [String] {
        guard let fields = r.fields, always || fields.count > 1 || fields.contains(where: { $0.isPassword || !$0.passwordWrites.isEmpty })
        else { return [] }
        return fields.map { f in
            "field \(f.name)\(f.isPassword ? " (password)" : ""): text \(SimRunner.quote(f.text)) marked \(SimRunner.quote(f.marked)) writes \(f.writes)"
                + (f.passwordWrites.isEmpty ? "" : " while a password field \(f.passwordWrites)")
        }
    }

    static func failureBlocks(_ results: [SimResult]) -> [String] {
        var lines: [String] = []
        for r in results where !r.passed {
            lines.append("✗ \(r.id)  keys \(visible(r.keys))  [\(r.profile.rawValue), \(r.mode.rawValue), actions \(r.actions.joined(separator: ","))]")
            for f in r.failures { lines.append("    \(f)") }
            lines.append("    guards: \(r.guards.isEmpty ? "none" : r.guards.joined(separator: ", "))")
            lines.append("    ↓: \(list(r.downCandidates))")
            if let tab = r.tabCandidates { lines.append("    Tab: \(list(tab))") }
            lines.append(contentsOf: fieldLines(r, always: false).map { "    \($0)" })
            for event in r.key2text { lines.append("    event: \(event)") }
            lines.append("")
        }
        return lines
    }

    static func footer(_ s: SimSummary) -> String {
        var line = "\(s.failed == 0 ? "PASS" : "FAIL"): \(s.passed)/\(s.total) passed, \(s.failed) failed"
            + " — run \(String(format: "%.0f", s.runMs)) ms, model load \(String(format: "%.0f", s.loadMs)) ms, model calls \(s.modelCalls)"
        for e in s.errors { line += "\nERROR \(e)" }
        for e in s.modelErrors { line += "\nMODEL ERROR \(e)" }
        return line
    }

    /// `taipo trace`: one case, every stage.
    public static func trace(_ r: SimResult, b1: [String]?, b4: [String]?, header: [String: String], limits: [String]) -> String {
        var lines = header.sorted { $0.key < $1.key }.map { "# \($0.key): \($0.value)" }
        lines += limits.map { "# limit: \($0)" }
        lines.append("keys: \(visible(r.keys))  profile: \(r.profile.rawValue)  mode: \(r.mode.rawValue)  actions: \(r.actions.joined(separator: ","))")
        lines.append("1. rule engine: \(list(r.ruleCandidates, limit: 9))")
        if let b1 { lines.append("2. Key2Text B1: \(b1.isEmpty ? "∅" : b1.joined(separator: " | "))") }
        if let b4 { lines.append("   Key2Text B4: \(b4.isEmpty ? "∅" : b4.enumerated().map { "\($0 + 1).\($1)" }.joined(separator: " "))") }
        if b1 == nil && b4 == nil { lines.append("2. Key2Text: off (no model)") }
        lines.append("3. ↓ candidates: \(list(r.downCandidates, limit: 12))")
        if let tab = r.tabCandidates, let segments = r.tabSegments, let cursor = r.tabCursor {
            lines.append("   Tab: segments \(segments.map(visible)) cursor \(cursor) → \(list(tab, limit: 12))")
        } else {
            lines.append("   Tab: passes through (commits)")
        }
        for event in r.key2text { lines.append("   event: \(event)") }
        lines.append("4. guards: \(r.guards.isEmpty ? "none" : r.guards.joined(separator: ", "))")
        lines.append("5. commit: \(visible(r.commit))" + (r.pending.map { "  (still composing \(visible($0)))" } ?? ""))
        lines.append(contentsOf: fieldLines(r, always: true).map { "   \($0)" })
        if !r.failures.isEmpty { lines.append(contentsOf: r.failures.map { "FAIL \($0)" }) }
        return lines.joined(separator: "\n")
    }
}
