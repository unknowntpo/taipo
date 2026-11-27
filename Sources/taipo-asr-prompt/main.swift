// taipo-asr-prompt (Exp 3, evaluation only): Breeze-ASR-25 through whisper.cpp with an optional
// `initial_prompt`. Decoding parameters copy Sources/TaipoVoice/WhisperRecognizer.swift exactly;
// the only difference is `params.initial_prompt`.
//
//   taipo-asr-prompt --set-dir DIR --condition c0|c1|c2|c3 --engine-name NAME
//                    [--hotwords FILE] [--limit N] [--distractors 10] [--model FILE] [--seed 2026]
//
// Writes DIR/results/NAME.jsonl (same format as taipo-asr) and DIR/prompts/NAME.{prompts.tsv,stats.tsv}.
// stdout carries counts only, never sentence, reference, prompt, or transcript text.
import AVFoundation
import Foundation
import TaipoIME
import TaipoPromptEval
import TaipoSpeech
import whisper

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

var flags: [String: String] = [:]
var args = CommandLine.arguments.dropFirst()
while let flag = args.popFirst() {
    guard flag.hasPrefix("--"), let value = args.popFirst() else { throw Failure("bad argument \(flag)") }
    flags[String(flag.dropFirst(2))] = value
}
func path(_ key: String) -> URL? { flags[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) } }

guard let setDir = path("set-dir"), let condition = flags["condition"], let engineName = flags["engine-name"] else {
    throw Failure("need --set-dir, --condition, --engine-name")
}
guard ["c0", "c1", "c2", "c3"].contains(condition) else { throw Failure("--condition must be c0|c1|c2|c3") }
let modelURL = path("model") ?? VoiceSettings.modelURL
let seedBase = UInt64(flags["seed"] ?? "2026") ?? 2026
let maxDistractors = Int(flags["distractors"] ?? "10") ?? 10

let all = Corpus.sentences(tsv: try String(contentsOf: setDir.appendingPathComponent("sentences.tsv"), encoding: .utf8))
let sentences = flags["limit"].flatMap(Int.init).map { Array(all.prefix($0)) } ?? all
let termsByID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, PromptBuilder.englishTerms(in: $0.text)) })
let hotwords = try path("hotwords").map { PromptBuilder.hotwordTerms(fileContents: try String(contentsOf: $0, encoding: .utf8)) } ?? []
if condition == "c1" && hotwords.isEmpty { throw Failure("--condition c1 needs --hotwords") }

func monoSamples(_ url: URL) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1 else {
        throw Failure("\(url.lastPathComponent): need 16 kHz mono")
    }
    if file.length == 0 { return [] }
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
        throw Failure("cannot allocate buffer")
    }
    try file.read(into: buffer)
    return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
}

// Same context parameters as WhisperRecognizer.loadIfNeeded().
var cparams = whisper_context_default_params()
cparams.use_gpu = true
cparams.flash_attn = true
let clock = ContinuousClock()
let loadStart = clock.now
guard let ctx = whisper_init_from_file_with_params(modelURL.path, cparams) else { throw Failure("model load failed") }
let nTextCtx = Int(whisper_model_n_text_ctx(ctx))
let maxTokens = PromptBuilder.maxPromptTokens(nTextCtx: nTextCtx)
print("model loaded in \(clock.now - loadStart) model=\(modelURL.lastPathComponent) n_text_ctx=\(nTextCtx) max_prompt_tokens=\(maxTokens) condition=\(condition)")
func tokenCount(_ text: String) -> Int { text.isEmpty ? 0 : Int(whisper_token_count(ctx, text)) }

func promptFor(_ s: Sentence) -> PromptBuilder.Built? {
    var rng = TaipoPromptEval.SplitMix64(seed: PromptBuilder.stableSeed(base: seedBase, id: s.id))
    switch condition {
    case "c1":
        return PromptBuilder.build(gold: [], distractors: hotwords, maxTokens: maxTokens, tokenCount: tokenCount, rng: &rng, shuffle: false)
    case "c2", "c3":
        let gold = termsByID[s.id] ?? []
        let others = all.filter { $0.id != s.id }.flatMap { termsByID[$0.id] ?? [] }
        let pool = PromptBuilder.distractorPool(allTerms: others, excluding: gold, rng: &rng)
        return PromptBuilder.build(
            gold: gold, distractors: pool, maxDistractors: condition == "c2" ? maxDistractors : .max,
            maxTokens: maxTokens, tokenCount: tokenCount, rng: &rng
        )
    default:
        return nil
    }
}

let resultsDir = setDir.appendingPathComponent("results")
let promptsDir = setDir.appendingPathComponent("prompts")
try FileManager.default.createDirectory(at: resultsDir, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: promptsDir, withIntermediateDirectories: true)
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
var lines: [String] = []
var promptLines: [String] = []
var statLines = ["id\tprompt_tokens\tgold_total\tgold_kept\tdistractors_kept\tseconds\taudio_seconds"]

for s in sentences {
    let wav = setDir.appendingPathComponent("\(s.id).wav")
    guard FileManager.default.fileExists(atPath: wav.path) else { continue }
    let samples = try monoSamples(wav)
    let built = promptFor(s)
    if let built, built.tokens > maxTokens { throw Failure("prompt over cap for \(s.id)") }
    let start = clock.now
    var text = ""
    if !samples.isEmpty {
        // Same full parameters as WhisperRecognizer.run(), plus initial_prompt.
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = 4
        params.translate = false
        params.no_context = true
        params.no_timestamps = true
        params.print_special = false
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        let prompt = built?.prompt ?? ""
        let status = "zh".withCString { language in
            prompt.withCString { promptPtr in
                params.language = language
                params.initial_prompt = prompt.isEmpty ? nil : promptPtr
                return samples.withUnsafeBufferPointer { whisper_full(ctx, params, $0.baseAddress, Int32($0.count)) }
            }
        }
        guard status == 0 else { throw Failure("whisper_full returned \(status) for \(s.id)") }
        for i in 0..<whisper_full_n_segments(ctx) {
            if let seg = whisper_full_get_segment_text(ctx, i) { text += String(cString: seg) }
        }
    }
    let elapsed = clock.now - start
    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    let audio = Double(samples.count) / 16_000
    lines.append(String(decoding: try encoder.encode(
        ResultRecord(id: s.id, engine: engineName, text: text, seconds: seconds, audioSeconds: audio)), as: UTF8.self))
    promptLines.append("\(s.id)\t\(built?.prompt ?? "")")
    statLines.append("\(s.id)\t\(built?.tokens ?? 0)\t\((termsByID[s.id] ?? []).count)\t\(built?.goldKept ?? 0)\t\(built?.distractorsKept ?? 0)\t\(seconds)\t\(audio)")
    print(String(format: "%@  %.2fs  audio=%.2fs  prompt_tokens=%d  chars=%d", s.id, seconds, audio, built?.tokens ?? 0, text.count))
}
whisper_free(ctx)

try (lines.joined(separator: "\n") + "\n").write(to: resultsDir.appendingPathComponent("\(engineName).jsonl"), atomically: true, encoding: .utf8)
try (promptLines.joined(separator: "\n") + "\n").write(to: promptsDir.appendingPathComponent("\(engineName).prompts.tsv"), atomically: true, encoding: .utf8)
try (statLines.joined(separator: "\n") + "\n").write(to: promptsDir.appendingPathComponent("\(engineName).stats.tsv"), atomically: true, encoding: .utf8)
print("wrote \(lines.count) results (engine=\(engineName))")
