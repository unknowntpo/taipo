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

@MainActor
enum TaipoSubcommand {
    static let names: Set<String> = ["sim", "trace", "model"]

    static let usage = """
    usage: taipo model <keys> [--model DIR] [--domain none|mac|ios] [--beam 1..4]
           taipo trace <keys> [--model DIR|--no-model] [--domain none|mac|ios] [--profile mac|ios] [--mode pause|fast-enter]
                       [--beam 1..4] [--learning on|off] [--user-dict PATH] [--dirty-memory JSON] [--seed KEYS=TEXT]... [--actions a,b,c]
                       [--confirmed-draft-rail on|off] [--punctuation-stays on|off]   (iOS profile only)
           taipo sim <cases.json|cases.tsv> [same options as trace] [--format table|json|md]   (taipo sim --help explains each)
    actions: \(SimRunner.actionNames.joined(separator: " "))
    time and model: nothing moves by itself. wait:<ms> lets time pass; after model:<ms> or model:fail the answers come late or fail.
    fields (ios): the first one is "main"; quiet- means the host does not tell the keyboard.
    pause: goes on to the end of the pause that is running. ios: prefix: and repick: act as with 「分段上字」 on.
    \(SimReport.limits([.ios]).map { "limit: \($0)" }.joined(separator: "\n    "))
    --confirmed-draft-rail off (ios) scores the model, which is not what the keyboard does.
    model: --model, else $TAIPO_KEY2TEXT_MODEL, else the user folder, else the copy inside Taipo.app.
           The report names the source, the folder and its SHA-256; taipo model prints them to stderr.
    """

    /// The options that take a value: the parser accepts exactly these names, and `taipo sim --help` lists every one,
    /// so an option cannot be added without its help text. `fallback` is what applies when the option is absent.
    struct ValuedOption { let name, value, fallback, help: String }

    static let defaultDomain = Key2TextDomainPrefix.none

    static let valuedOptions: [ValuedOption] = [
        .init(name: "--model", value: "DIR", fallback: "$TAIPO_KEY2TEXT_MODEL, else the installed Taipo's model",
              help: "Key2Text model folder. The installed model is the one in your user folder, else the copy inside Taipo.app.\n"
                  + "The report names the one used: modelSource (\(ModelSource.allCases.map(\.rawValue).joined(separator: ", "))),\n"
                  + "modelName and modelSha256 (every file in the folder). A notice on stderr says when the user folder is used by default.\n"
                  + "Exits with 2 when no complete folder is found."),
        .init(name: "--domain", value: "none|mac|ios", fallback: defaultDomain.rawValue,
              help: "Platform the model is told it types on. To test the Mac version, pass --domain mac.\n"
                  + "--profile does not set this. Ignored with a warning when the model has no such token."),
        .init(name: "--profile", value: "mac|ios", fallback: SimConfig().profile.rawValue,
              help: "App whose composition settings are simulated. A case's \"profile\" wins."),
        .init(name: "--mode", value: "pause|fast-enter", fallback: SimConfig().mode.rawValue,
              help: "pause: stop typing, get the pause candidates, then Enter. fast-enter: press Enter at once\n"
                  + "(beam 1). A case's \"mode\" wins."),
        .init(name: "--beam", value: "1..4", fallback: "\(Key2TextPolicy.pauseMaxCandidates) for profile mac, \(SimConfig.iosMaxBeam) for ios",
              help: "Beam size used on a pause. With --confirmed-draft-rail on (the default), profile ios never uses more than \(SimConfig.iosMaxBeam),\n"
                  + "like the iPhone keyboard. With it off, profile ios uses the size given here, or \(Key2TextPolicy.pauseMaxCandidates) when none is given."),
        .init(name: "--learning", value: "on|off", fallback: "on for profile mac, off for ios",
              help: "Learn from picks within a case. Never saved. A case's \"learning\" wins."),
        .init(name: "--user-dict", value: "PATH", fallback: "an empty temporary dictionary",
              help: "Personal dictionary to start from. Only a temporary copy is used; the file is never changed."),
        .init(name: "--dirty-memory", value: "JSON", fallback: "none",
              help: "File of learned words to add before every case: [{\"keys\": \"su3cl3\", \"text\": \"你好\"}]"),
        .init(name: "--format", value: "table|json|md", fallback: SimFormat.table.rawValue, help: "Report format."),
        .init(name: "--actions", value: "a,b,c", fallback: "none",
              help: "Used by taipo trace only; taipo sim ignores it. Set \"actions\" in the case instead."),
        .init(name: "--confirmed-draft-rail", value: "on|off", fallback: SimConfig().usesConfirmedDraftRail ? "on" : "off",
              help: "Used with --profile ios only. The shipped iPhone keyboard has it on. off scores the model: Enter then takes\n"
                  + "the model's whole sentence and --beam may be over \(SimConfig.iosMaxBeam), which the keyboard does not do."),
        .init(name: "--punctuation-stays", value: "on|off", fallback: "off",
              help: "Used with --profile ios only: the trial 「打標點先不送出」. A case's \"punctuationStays\" wins."),
        .init(name: "--compute-units", value: Key2TextComputeUnits.allCases.map(\.rawValue).joined(separator: "|"),
              fallback: Key2TextComputeUnits.default.rawValue, help: "Hardware that runs the model."),
    ]

    static let simExample = "Tests/TaipoSimTests/Cases/taiwan-daily-life.json"

    static var simHelp: String {
        func entry(_ head: String, _ fallback: String, _ help: String) -> String {
            "  \(head)  (default: \(fallback))\n      " + help.replacingOccurrences(of: "\n", with: "\n      ")
        }
        return """
        usage: taipo sim <cases.json|cases.tsv> [options]

        Types each case's keys into a simulated Taipo, presses Enter, and compares the text sent with the expected text.
        Your real personal dictionary is not read unless you name it with --user-dict.

        options:
        \(valuedOptions.map { entry("\($0.name) \($0.value)", $0.fallback, $0.help) }.joined(separator: "\n"))
        \(entry("--seed KEYS=TEXT", "none", "Add one learned word before every case. Repeatable."))
        \(entry("--no-model", "off", "Rule engine only; loads no model."))
          -h, --help
              Print this help.

        case file:
          JSON: [{"id": "hi", "keys": "su3cl3", "expectCommit": "你好"}] or {"cases": [...]}
          TSV:  id<TAB>keys<TAB>expected[<TAB>mode]; blank lines and lines starting with # are skipped
          keys are the keys pressed on the standard Zhuyin layout (大千), with a space for the first tone.

        limits:
        \(SimReport.limits([.ios]).map { "  \($0)" }.joined(separator: "\n"))

        exit status: 0 all cases passed, 1 a case failed or could not run, 2 wrong usage or no model

        example (from the repository root):
          swift build -c release --product taipo
          dict="$(mktemp)" && echo '{}' > "$dict"
          .build/release/taipo sim \(simExample) --domain mac --user-dict "$dict"
        No model? Add --no-model; the example file passes that way too.
        """
    }

    struct Options {
        var positional: [String] = []
        var values: [String: String] = [:]
        var seeds: [SimSeed] = []
        var noModel = false
        var help = false
    }

    /// `helpFlags`: only `sim` has any. For `trace` and `model`, `-h` stays a valid key sequence.
    static func parse(_ args: [String], helpFlags: Set<String> = []) throws -> Options {
        let valued = Set(valuedOptions.map(\.name))
        var o = Options()
        var i = 0
        while i < args.count {
            let a = args[i]
            if helpFlags.contains(a) { o.help = true; return o }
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

    /// What a run takes from the outside. A test replaces the places to look in, the loader and both outputs.
    struct Runtime {
        var search = ModelSearch.live
        var load: (URL, Key2TextComputeUnits, Key2TextDomainPrefix) throws -> Key2TextConverter = {
            try Key2TextConverter.load(directory: $0, computeUnits: $1, domainPrefix: $2)
        }
        var out: (String) -> Void = { print($0) }
        var err: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    }

    static func run(_ argv: [String], runtime: Runtime = Runtime()) -> Int32 {
        func fail(_ message: String) -> Int32 { runtime.err(message); return 2 }
        guard let command = argv.first else { return fail(usage) }
        do {
            let o = try parse(Array(argv.dropFirst()), helpFlags: command == "sim" ? ["-h", "--help"] : [])
            if o.help { runtime.out(simHelp); return 0 }
            guard o.positional.count == 1 else { return fail(usage) }
            return try execute(command, o, runtime)
        } catch {
            return fail("\(error)\n\(usage)")
        }
    }

    static func execute(_ command: String, _ o: Options, _ runtime: Runtime) throws -> Int32 {
        guard let domain = Key2TextDomainPrefix(rawValue: o.values["--domain"] ?? defaultDomain.rawValue) else { throw Message("--domain expects none, mac, or ios") }
        guard let units = Key2TextComputeUnits(rawValue: o.values["--compute-units"] ?? Key2TextComputeUnits.default.rawValue) else {
            throw Message("--compute-units expects cpuOnly or cpuAndNeuralEngine")
        }
        let beamText = o.values["--beam"]
        guard let beam = Int(beamText ?? "4"), (1...4).contains(beam) else { throw Message("--beam expects 1...4") }
        var header: [String: String] = [:]

        // Model: loaded once per invocation.
        var converter: Key2TextConverter?
        var loadMs = 0.0
        // Every text about the model goes through this. The one exception is `model` in the JSON report.
        var hide: (String) -> String = { $0 }
        if !o.noModel {
            guard let resolved = runtime.search.resolve(explicit: o.values["--model"]) else {
                throw Message("no complete Key2Text model folder found; pass --model DIR (or --no-model for the rule engine only)")
            }
            let dir = resolved.directory
            hide = { runtime.search.hidingAccount($0, of: dir) }
            let start = Date()
            do { converter = try runtime.load(dir, units, domain) } catch {
                throw Message("model load failed (\(resolved.source.rawValue) \(hide(dir.path))): \(hide("\(error)"))")
            }
            loadMs = Date().timeIntervalSince(start) * 1000
            // After the load: reading every file first would make `loadMs` look like a warm start.
            let report: ModelReport
            do {
                report = ModelReport(model: resolved, name: runtime.search.name(of: resolved), sha256: try ModelDigest.sha256(of: dir))
            } catch {
                throw Message(hide("\(error)"))
            }
            if let notice = report.notice { runtime.err(notice) }
            if command == "model" { runtime.err(report.line) }
            header.merge(report.header) { $1 }
            header["model"] = dir.path
            header["domain"] = domain.rawValue + (converter?.domainTokenID.map { " (token \($0))" } ?? "")
            if domain != .none, converter?.domainTokenID == nil {
                runtime.err("warning: this model has no <\(domain.rawValue)> token; --domain is ignored")
                header["domain"] = "\(domain.rawValue) (not in model: ignored)"
            }
        } else {
            header["model"] = "none (rule engine only)"
        }

        if command == "model" {
            guard let converter else { throw Message("taipo model needs a model (drop --no-model)") }
            let keys = o.positional[0]
            let b = Int(beamText ?? "1") ?? 1
            let candidates: [Key2TextCandidate]
            do { candidates = try converter.convertTopK(keys, beamSize: b) } catch { throw Message(hide("\(error)")) }
            for (rank, candidate) in candidates.enumerated() {
                runtime.out(b == 1 ? candidate.text : "#\(rank + 1)\t\(String(format: "%.4f", candidate.score))\t\(candidate.text)")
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
        if let rail = o.values["--confirmed-draft-rail"] {
            guard ["on", "off"].contains(rail) else { throw Message("--confirmed-draft-rail expects on or off") }
            config.usesConfirmedDraftRail = rail == "on"
            header["confirmed draft rail"] = rail
        }
        if let p = o.values["--punctuation-stays"] {
            guard ["on", "off"].contains(p) else { throw Message("--punctuation-stays expects on or off") }
            config.punctuationStays = p == "on"
        }
        config.pauseBeam = beamText == nil ? nil : beam
        config.userDictionary = o.values["--user-dict"].map(expand)
        if let dirty = o.values["--dirty-memory"] { config.seeds = try SimCaseFile.loadSeeds(expand(dirty)) }
        config.seeds += o.seeds
        header["profile"] = config.profile.rawValue
        header["mode"] = config.mode.rawValue
        header["pause beam"] = String(config.beam(for: config.profile))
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

        // Only the JSON report keeps the full path: scripts/k2t_snapshot_bench.py compares it with the folder it asked for.
        var shownHeader = header
        shownHeader["model"] = header["model"].map(hide)

        if command == "trace" {
            let keys = o.positional[0]
            let actions = o.values["--actions"].map { $0.split(separator: ",").map(String.init) }
            let result = try runner.run(SimCase(id: "trace", keys: keys, actions: actions))
            let b1 = model?.run(keys, beam: 1)
            let b4 = model?.run(keys, beam: 4)
            runtime.out(SimReport.trace(result, b1: b1, b4: b4, header: shownHeader,
                                        limits: SimReport.limits([result.profile], scoresModel: result.profile == .ios && !config.usesConfirmedDraftRail)))
            return 0
        }

        // sim
        guard let format = SimFormat(rawValue: o.values["--format"] ?? "table") else { throw Message("--format expects table, json, or md") }
        let cases = try SimCaseFile.load(expand(o.positional[0]))
        // The cases decide, not the options: a case may name its profile and bring its own answers.
        let profiles = Set(cases.map { $0.profile ?? config.profile }), scripted = cases.filter { $0.modelAnswers != nil }.count
        if profiles != [config.profile] {
            header["profile of the cases"] = profiles.map { p in "\(p.rawValue) \(cases.filter { ($0.profile ?? config.profile) == p }.count)" }.sorted().joined(separator: ", ")
            header["pause beam of the cases"] = profiles.map { "\($0.rawValue) \(config.beam(for: $0))" }.sorted().joined(separator: ", ")
        }
        if scripted > 0 {
            header["model of the cases"] = "\(scripted) of \(cases.count) use answers written in the file (no locked or picked text can be decoded with them); model calls counts the others"
        }
        let start = Date()
        var results: [SimResult] = []
        var errors: [String] = []
        for c in cases {
            do { results.append(try runner.run(c)) } catch { errors.append("\(c.id): \(error)") }
        }
        let runMs = Date().timeIntervalSince(start) * 1000
        let modelErrors = (model?.errors ?? []).map(hide)
        var summary = SimSummary(results: results, errors: errors, modelErrors: modelErrors, modelCalls: model?.calls ?? 0,
                                 loadMs: loadMs, runMs: runMs, header: header,
                                 limits: SimReport.limits(profiles, scoresModel: profiles.contains(.ios) && !config.usesConfirmedDraftRail))
        if format != .json { summary.header["model"] = shownHeader["model"] }
        runtime.out(SimReport.render(results, summary: summary, format: format))
        return summary.failed == 0 && modelErrors.isEmpty ? 0 : 1
    }
}
