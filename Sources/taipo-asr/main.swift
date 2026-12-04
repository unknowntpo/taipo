// taipo-asr: speech engine evaluation (Spec 011 + Spec 029).
//   taipo-asr synth                     say -v Meijia every sentence into <set>/<id>.wav
//   taipo-asr record [--redo id]        record each sentence: Enter to start, Enter to stop
//   taipo-asr manifest                  freeze/verify sha256 manifest for a corpus
//   taipo-asr transcribe --engine ...   apple | taipo-asr | zipformer-int8-greedy | zipformer-int8-beam | zipformer-int8-beam-hotwords
//                                       | qwen3-asr-0.6b-mlx4 | qwen3-asr-0.6b-mlx4-hotwords | qwen3-asr-0.6b-mlx4-nogate
//                                       | qwen3-asr-1.7b-mlx4 | qwen3-asr-1.7b-mlx4-hotwords (--helper PATH --model-dir DIR [--hotwords PATH])
//   taipo-asr score                     MER, s2twp+filler MER, latency, RTF, bootstrap CI & public summary JSON
import Foundation
import TaipoSpeech

struct Options {
    var command = ""
    var audioSet = "real"
    var dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Taipo/asr-eval")
    var sentencesPath: URL?
    var engine: String?
    var redo: Set<String> = []
    var rule2Seconds: Double = 0.6
    var hotwordsPath: URL?
    var hotwordsScore: Float = 1.5
    var bpeVocabPath: URL?
    var modelDir: URL?
    var runtimeDir: URL?
    /// Spec 034 QW19, QW25: the TaipoQwenHelper executable for the Qwen engines.
    var helperPath: URL?
    var tier: EvalTier = .privateHoldoutTier2
    var comparePair: (champion: String, candidate: String)?
    var summaryOut: URL?
    var manifestOut: URL?
    var verifyManifest: URL?
    var limitCount: Int?
    var showWorst = false
    var quiet = false

    var sentences: URL { sentencesPath ?? dir.appendingPathComponent("sentences.tsv") }
    var setDir: URL { audioSet == "synth" ? dir.appendingPathComponent("synth") : dir }
    var resultsDir: URL { setDir.appendingPathComponent("results") }
    func wav(_ id: String) -> URL { setDir.appendingPathComponent("\(id).wav") }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func parse(_ args: [String]) throws -> Options {
    var options = Options()
    var rest = args[...]
    guard let command = rest.popFirst() else {
        throw Failure("usage: taipo-asr synth|record|manifest|transcribe|score [options]")
    }
    options.command = command
    while let flag = rest.popFirst() {
        switch flag {
        case "--show-worst":
            options.showWorst = true
            continue
        case "--quiet":
            options.quiet = true
            continue
        default:
            break
        }
        guard let value = rest.popFirst() else { throw Failure("missing value for \(flag)") }
        switch flag {
        case "--set":
            guard ["real", "synth"].contains(value) else { throw Failure("--set must be real or synth") }
            options.audioSet = value
        case "--dir": options.dir = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--sentences": options.sentencesPath = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--engine": options.engine = value
        case "--redo": options.redo.insert(value)
        case "--rule2-s":
            guard let v = Double(value), v > 0 else { throw Failure("--rule2-s must be positive float") }
            options.rule2Seconds = v
        case "--hotwords": options.hotwordsPath = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--hotwords-score":
            guard let v = Float(value) else { throw Failure("--hotwords-score must be float") }
            options.hotwordsScore = v
        case "--bpe-vocab": options.bpeVocabPath = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--model-dir": options.modelDir = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--runtime-dir": options.runtimeDir = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--helper": options.helperPath = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--tier":
            guard let t = EvalTier(rawValue: value) else {
                throw Failure("--tier must be public_tier1 or private_holdout_tier2")
            }
            options.tier = t
        case "--compare":
            let parts = value.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw Failure("--compare must be <champion>:<candidate>") }
            options.comparePair = (parts[0], parts[1])
        case "--summary-out": options.summaryOut = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--manifest-out": options.manifestOut = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--verify-manifest": options.verifyManifest = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        case "--limit":
            guard let n = Int(value), n > 0 else { throw Failure("--limit must be positive integer") }
            options.limitCount = n
        default: throw Failure("unknown option \(flag)")
        }
    }
    return options
}

func loadSentences(_ options: Options) throws -> [Sentence] {
    guard FileManager.default.fileExists(atPath: options.sentences.path) else {
        throw Failure("""
            no sentence list at \(PrivacyScanner.redactHomePath(options.sentences.path))
            Create it (one "id<TAB>reference text" per line; see Data/asr-eval/sentences.example.tsv) or pass --sentences PATH.
            """)
    }
    var sentences = Corpus.sentences(tsv: try String(contentsOf: options.sentences, encoding: .utf8))
    if sentences.isEmpty { throw Failure("no sentences in \(PrivacyScanner.redactHomePath(options.sentences.path))") }
    if let limit = options.limitCount { sentences = Array(sentences.prefix(limit)) }
    return sentences
}

func mainEntry() async throws {
    let options = try parse(Array(CommandLine.arguments.dropFirst()))
    let sentences = try loadSentences(options)
    try FileManager.default.createDirectory(at: options.setDir, withIntermediateDirectories: true)
    switch options.command {
    case "synth": try synth(sentences, options)
    case "record": try await record(sentences, options)
    case "manifest": try manifestCommand(sentences, options)
    case "transcribe": try await transcribe(sentences, options)
    case "score": try score(sentences, options)
    default: throw Failure("unknown command \(options.command)")
    }
}

do {
    try await mainEntry()
} catch {
    let redactedError = PrivacyScanner.redactHomePath("\(error)")
    FileHandle.standardError.write(Data("taipo-asr: \(redactedError)\n".utf8))
    exit(1)
}
