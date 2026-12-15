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

    public init(results: [SimResult], errors: [String], modelErrors: [String] = [], modelCalls: Int, loadMs: Double,
                runMs: Double, header: [String: String]) {
        total = results.count + errors.count
        passed = results.filter(\.passed).count
        failed = total - passed
        self.errors = errors
        self.modelErrors = modelErrors
        self.modelCalls = modelCalls
        self.loadMs = loadMs
        self.runMs = runMs
        self.header = header
    }
}

public enum SimReport {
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
            var lines = ["| result | id | keys | got | guards |", "|---|---|---|---|---|"]
            for r in results {
                let cell = { (s: String) in s.replacingOccurrences(of: "|", with: "\\|") }
                lines.append("| \(r.passed ? "PASS" : "FAIL") | \(cell(r.id)) | `\(cell(r.keys))` | \(cell(r.commit)) | \(r.guards.joined(separator: ", ")) |")
            }
            lines.append("")
            lines.append(contentsOf: failureBlocks(results))
            lines.append(footer(summary))
            return lines.joined(separator: "\n")
        case .table:
            let width = min(28, results.map(\.id.count).max() ?? 4)
            var lines = summary.header.sorted { $0.key < $1.key }.map { "# \($0.key): \($0.value)" }
            for r in results {
                let id = r.id.padding(toLength: max(width, r.id.count), withPad: " ", startingAt: 0)
                lines.append("\(r.passed ? "PASS" : "FAIL")  \(id)  \(visible(r.keys)) → \(visible(r.commit))")
            }
            lines.append("")
            lines.append(contentsOf: failureBlocks(results))
            lines.append(footer(summary))
            return lines.joined(separator: "\n")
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
    public static func trace(_ r: SimResult, b1: [String]?, b4: [String]?, header: [String: String]) -> String {
        var lines = header.sorted { $0.key < $1.key }.map { "# \($0.key): \($0.value)" }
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
        if !r.failures.isEmpty { lines.append(contentsOf: r.failures.map { "FAIL \($0)" }) }
        return lines.joined(separator: "\n")
    }
}
