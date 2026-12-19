// Item #186 (Spec 055): `taipo sim | trace | model`. Dispatched from `main.swift` before the legacy
// `explain | query | batch` path, which stays unchanged. These commands never read the user's
// real personal dictionary: they use an empty temporary one unless `--user-dict` names a file,
// and even then they work on a temporary copy.
import Foundation
import TaipoCore
import TaipoIME
import TaipoKey2Text
import TaipoKey2TextCoreML
import TaipoSim

enum TaipoSubcommand {
    static let names: Set<String> = ["sim", "trace", "model"]

    static let usage = """
    usage: taipo model <keys> [--model DIR] [--domain none|mac|ios] [--beam 1..4]
           taipo trace <keys> [--model DIR|--no-model] [--domain none|mac|ios] [--profile mac|ios] [--mode pause|fast-enter]
                       [--beam 1..4] [--learning on|off] [--user-dict PATH] [--dirty-memory JSON] [--seed KEYS=TEXT]... [--actions a,b,c]
           taipo sim <cases.json|cases.tsv> [same options as trace] [--format table|json|md]
    actions: \(SimRunner.actionNames.joined(separator: " "))
    model: --model, else $TAIPO_KEY2TEXT_MODEL, else the folder the installed app would use (user folder, then app bundle).
    """

    struct Options {
        var positional: [String] = []
        var values: [String: String] = [:]
        var seeds: [SimSeed] = []
        var noModel = false
    }

    static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        return 2
    }

    static func parse(_ args: [String]) throws -> Options {
        let valued: Set<String> = ["--model", "--domain", "--profile", "--mode", "--beam", "--learning", "--user-dict",
                                   "--dirty-memory", "--format", "--actions", "--compute-units"]
        var o = Options()
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--no-model" { o.noModel = true; i += 1; continue }
            if a == "--seed" {
                guard i + 1 < args.count, let eq = args[i + 1].firstIndex(of: "=") else { throw Message("--seed expects KEYS=TEXT") }
                let pair = args[i + 1]
                o.seeds.append(SimSeed(keys: String(pair[..<eq]), text: String(pair[pair.index(after: eq)...])))
                i += 2
                continue
            }
            if valued.contains(a) {
                guard i + 1 < args.count else { throw Message("\(a) expects a value") }
                o.values[a] = args[i + 1]
                i += 2
                continue
            }
            if a.hasPrefix("--") { throw Message("unknown option \(a)") }
            o.positional.append(a)
            i += 1
        }
        return o
    }

    struct Message: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }

    static func expand(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    /// `--model`, else `$TAIPO_KEY2TEXT_MODEL`, else `Key2TextModelFiles.resolveDirectory` over the
    /// user folder and the installed app bundles (read only). Nil when no complete folder exists.
    static func resolveModel(_ explicit: String?) -> URL? {
        if let explicit { return expand(explicit) }
        if let env = ProcessInfo.processInfo.environment["TAIPO_KEY2TEXT_MODEL"], !env.isEmpty { return expand(env) }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir = Key2TextModelFiles.resolveDirectory(appBundles: [URL(fileURLWithPath: "/Applications/Taipo.app"),
                                                                   home.appendingPathComponent("Applications/Taipo.app")])
        return Key2TextModelFiles.missing(in: dir).isEmpty ? dir : nil
    }

    static func run(_ argv: [String]) -> Int32 {
        guard let command = argv.first else { return fail(usage) }
        do {
            let o = try parse(Array(argv.dropFirst()))
            guard o.positional.count == 1 else { return fail(usage) }
            return try execute(command, o)
        } catch {
            return fail("\(error)\n\(usage)")
        }
    }

    static func execute(_ command: String, _ o: Options) throws -> Int32 {
        guard let domain = Key2TextDomainPrefix(rawValue: o.values["--domain"] ?? "none") else { throw Message("--domain expects none, mac, or ios") }
        guard let units = Key2TextComputeUnits(rawValue: o.values["--compute-units"] ?? Key2TextComputeUnits.default.rawValue) else {
            throw Message("--compute-units expects cpuOnly or cpuAndNeuralEngine")
        }
        let beamText = o.values["--beam"]
        guard let beam = Int(beamText ?? "4"), (1...4).contains(beam) else { throw Message("--beam expects 1...4") }
        var header: [String: String] = [:]

        // Model: loaded once per invocation.
        var converter: Key2TextConverter?
        var loadMs = 0.0
        if !o.noModel {
            guard let dir = resolveModel(o.values["--model"]) else {
                throw Message("no complete Key2Text model folder found; pass --model DIR (or --no-model for the rule engine only)")
            }
            let start = Date()
            do { converter = try Key2TextConverter.load(directory: dir, computeUnits: units, domainPrefix: domain) } catch {
                throw Message("model load failed (\(dir.path)): \(error)")
            }
            loadMs = Date().timeIntervalSince(start) * 1000
            header["model"] = dir.path
            header["domain"] = domain.rawValue + (converter?.domainTokenID.map { " (token \($0))" } ?? "")
            if domain != .none, converter?.domainTokenID == nil {
                FileHandle.standardError.write(Data("warning: this model has no <\(domain.rawValue)> token; --domain is ignored\n".utf8))
                header["domain"] = "\(domain.rawValue) (not in model: ignored)"
            }
        } else {
            header["model"] = "none (rule engine only)"
        }

        if command == "model" {
            guard let converter else { throw Message("taipo model needs a model (drop --no-model)") }
            let keys = o.positional[0]
            let b = Int(beamText ?? "1") ?? 1
            for (rank, candidate) in try converter.convertTopK(keys, beamSize: b).enumerated() {
                print(b == 1 ? candidate.text : "#\(rank + 1)\t\(String(format: "%.4f", candidate.score))\t\(candidate.text)")
            }
            return 0
        }

        var config = SimConfig()
        if let p = o.values["--profile"] {
            guard let v = SimProfile(rawValue: p) else { throw Message("--profile expects mac or ios") }
            config.profile = v
        }
        if let m = o.values["--mode"] {
            guard let v = SimMode(rawValue: m) else { throw Message("--mode expects pause or fast-enter") }
            config.mode = v
        }
        if let l = o.values["--learning"] {
            guard ["on", "off"].contains(l) else { throw Message("--learning expects on or off") }
            config.learning = l == "on"
        }
        config.pauseBeam = beam
        config.userDictionary = o.values["--user-dict"].map(expand)
        if let dirty = o.values["--dirty-memory"] { config.seeds = try SimCaseFile.loadSeeds(expand(dirty)) }
        config.seeds += o.seeds
        header["profile"] = config.profile.rawValue
        header["mode"] = config.mode.rawValue
        header["pause beam"] = String(beam)
        header["personal dictionary"] = (config.userDictionary.map {
            FileManager.default.fileExists(atPath: $0.path) ? "temporary copy of \($0.lastPathComponent)" : "empty (no file at --user-dict)"
        } ?? "empty (isolated)")
            + (config.seeds.isEmpty ? "" : " + \(config.seeds.count) seeded")

        let model = converter.map { c in
            SimKey2Text({ keys, b in try c.convertTopK(keys, beamSize: b).map(\.text) },
                        forced: { keys, prefix, b in
                            try c.decodeWithForcedPrefix(keys: keys, forcedPrefixText: prefix, beamSize: b)?.suffixes ?? []
                        })
        }
        let runner = SimRunner(lexicon: try Lexicon.bundled(), model: model, config: config)

        if command == "trace" {
            let keys = o.positional[0]
            let actions = o.values["--actions"].map { $0.split(separator: ",").map(String.init) }
            let result = try runner.run(SimCase(id: "trace", keys: keys, actions: actions))
            let b1 = model?.run(keys, beam: 1)
            let b4 = model?.run(keys, beam: 4)
            print(SimReport.trace(result, b1: b1, b4: b4, header: header))
            return 0
        }

        // sim
        guard let format = SimFormat(rawValue: o.values["--format"] ?? "table") else { throw Message("--format expects table, json, or md") }
        let cases = try SimCaseFile.load(expand(o.positional[0]))
        let start = Date()
        var results: [SimResult] = []
        var errors: [String] = []
        for c in cases {
            do { results.append(try runner.run(c)) } catch { errors.append("\(c.id): \(error)") }
        }
        let runMs = Date().timeIntervalSince(start) * 1000
        let modelErrors = model?.errors ?? []
        let summary = SimSummary(results: results, errors: errors, modelErrors: modelErrors, modelCalls: model?.calls ?? 0,
                                 loadMs: loadMs, runMs: runMs, header: header)
        print(SimReport.render(results, summary: summary, format: format))
        return summary.failed == 0 && modelErrors.isEmpty ? 0 : 1
    }
}
