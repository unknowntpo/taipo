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
    model: --model, else $TAIPO_KEY2TEXT_MODEL, else the folder the installed app would use (user folder, then app bundle).
    """

    /// The options that take a value: the parser accepts exactly these names, and `taipo sim --help` lists every one,
    /// so an option cannot be added without its help text. `fallback` is what applies when the option is absent.
    struct ValuedOption { let name, value, fallback, help: String }

    static let defaultDomain = Key2TextDomainPrefix.none

    static let valuedOptions: [ValuedOption] = [
        .init(name: "--model", value: "DIR", fallback: "$TAIPO_KEY2TEXT_MODEL, else the installed Taipo's model",
              help: "Key2Text model folder. The installed model is the one in your user folder, else the copy inside Taipo.app.\n"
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
              help: "Beam size used on a pause. The iPhone keyboard never uses more than \(SimConfig.iosMaxBeam), and neither does profile ios."),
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

    static func fail(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        return 2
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
            let o = try parse(Array(argv.dropFirst()), helpFlags: command == "sim" ? ["-h", "--help"] : [])
            if o.help { print(simHelp); return 0 }
            guard o.positional.count == 1 else { return fail(usage) }
            return try execute(command, o)
        } catch {
            return fail("\(error)\n\(usage)")
        }
    }

    static func execute(_ command: String, _ o: Options) throws -> Int32 {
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

        if command == "trace" {
            let keys = o.positional[0]
            let actions = o.values["--actions"].map { $0.split(separator: ",").map(String.init) }
            let result = try runner.run(SimCase(id: "trace", keys: keys, actions: actions))
            let b1 = model?.run(keys, beam: 1)
            let b4 = model?.run(keys, beam: 4)
            print(SimReport.trace(result, b1: b1, b4: b4, header: header,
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
        let modelErrors = model?.errors ?? []
        let summary = SimSummary(results: results, errors: errors, modelErrors: modelErrors, modelCalls: model?.calls ?? 0,
                                 loadMs: loadMs, runMs: runMs, header: header,
                                 limits: SimReport.limits(profiles, scoresModel: profiles.contains(.ios) && !config.usesConfirmedDraftRail))
        print(SimReport.render(results, summary: summary, format: format))
        return summary.failed == 0 && modelErrors.isEmpty ? 0 : 1
    }
}
