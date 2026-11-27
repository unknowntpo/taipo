// Spec 034 Behavior 3, 4, 15: TaipoQwenHelper. Loads Qwen3-ASR-0.6B (MLX 4-bit) through
// mlx-audio-swift and answers protocol version 2 frames. Same runtime as TaipoVoiceHelper (Spec 033
// Behavior 7–11): fd 0–2 on /dev/null before anything else, the parent watch, one request at a
// time. No logging of any kind: timings and error codes travel in response frames, and text leaves
// this process only inside a `text` frame.
import Darwin
import Foundation
import Metal
import MLX
import MLXAudioCore
import MLXAudioSTT
import TaipoVoiceHelperProtocol

// Step 1 of the Spec 033 Stage 0 lessons: occupy fd 0–2 before anything else opens an fd.
let channel = VoiceHelperRuntime.prepareChannel(version: VoiceHelperFrame.qwenVersion)
VoiceHelperRuntime.startParentWatch(channel)

// The model file list, the shader path and the stale `tokenizer.json` rule live in
// `QwenModelFiles` (shared with the IME and the settings app). The shaders are the helper's own
// (mlx-swift 0.33.0), loaded by an explicit path, so MLX never picks up the IME's mlx-swift 0.32.3
// bundle from `Contents/Resources/mlx-swift_Cmlx.bundle` (one of MLX's automatic search locations).
func exists(_ path: String) -> Bool { access(path, F_OK) == 0 }

/// Spec 034 Stage 5 (D4): the model, and whether its audio encoder is loaded yet.
var weights: QwenWeights?
var language = "Chinese"

/// Spec 034 Stage 4: text-only decision scores from the ASR text decoder (no audio features): for
/// each candidate, the sum of its token log-probabilities after `prefix` (float32 before the
/// log-softmax, as in the Stage 0 probe that measured 87.9%). An empty candidate, or an empty prefix,
/// scores −∞ (as in `ClefMini.languageScores`).
func decisionScores(_ model: Qwen3ASRModel, prefix: String, texts: [String]) -> [Double]? {
    guard let tokenizer = model.tokenizer else { return nil }
    let prefixIds = tokenizer.encode(text: prefix, addSpecialTokens: false)
    guard !prefixIds.isEmpty else { return texts.map { _ in -.infinity } }
    var sums: [MLXArray?] = []
    for text in texts {
        let textIds = tokenizer.encode(text: text, addSpecialTokens: false)
        guard !textIds.isEmpty else {
            sums.append(nil)
            continue
        }
        let ids = prefixIds + textIds
        let logits = model(inputIds: MLXArray(ids.map(Int32.init)).expandedDimensions(axis: 0))
        // Position i predicts token i + 1; score the candidate's tokens only.
        let predicted = logits[0, (prefixIds.count - 1) ..< (ids.count - 1)].asType(.float32)
        let logp = predicted - logSumExp(predicted, axis: -1, keepDims: true)
        let picked = takeAlong(logp, MLXArray(textIds.map(Int32.init)).expandedDimensions(axis: 1), axis: -1)
        sums.append(picked.sum())
    }
    eval(sums.compactMap { $0 })
    return sums.map { $0.map { Double($0.item(Float.self)) } ?? -.infinity }
}

while true {
    let header = VoiceHelperRuntime.readHeader(channel)
    let payload = VoiceHelperRuntime.readExactly(channel, Int(header.length))
    switch header.type {
    case .load:
        guard weights == nil, let request = try? VoiceHelperFrame.decodeQwenLoad(payload) else {
            _exit(VoiceHelperRuntime.ExitCode.protocolError)
        }
        let shaders = QwenModelFiles.metallibURL(executablePath: CommandLine.arguments[0])
        guard exists(shaders.path) else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.missingRuntime))
            continue
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.gpuUnavailable))
            continue
        }
        // Before the library runs: it writes a broken `tokenizer.json` when `tokenizer_config.json`
        // is missing (Stage 2 verifier B1), and keeps using a broken one it finds.
        let directory = URL(fileURLWithPath: request.modelDirectory)
        guard QwenModelFiles.missing(in: directory).isEmpty else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.missingModelFiles))
            continue
        }
        guard QwenModelFiles.discardStaleTokenizer(in: directory) else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.loadFailed))
            continue
        }
        // Stage 5 (D4): `memoryLimit` comes from the tensor bytes in the safetensors headers.
        let files = QwenModelFiles.weightFiles(in: directory)
        guard let bytes = QwenModelFiles.weightBytes(files: files) else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.loadFailed))
            continue
        }
        let start = VoiceHelperRuntime.monotonicMs()
        // Before any MLX work: the shader path, then the limits (Behavior 3; `memoryLimit` is set in
        // the loader, before any weight is evaluated), then the weights.
        GPU.metallib = shaders
        Memory.cacheLimit = Int(clamping: request.cacheLimitBytes)
        language = request.language
        do {
            if QwenModelFiles.hasTokenizerCache(in: directory) {
                weights = try await QwenWeights.load(directory: directory, files: files, bytes: bytes,
                                                     audioEncoder: request.audioEncoder)
            } else {
                // Writes `tokenizer.json` into the model directory (mlx-audio-swift 0.2.1).
                weights = try await QwenWeights.libraryLoad(directory: directory, bytes: bytes)
            }
            VoiceHelperRuntime.respond(channel, id: header.requestID,
                                       .ready(loadMs: VoiceHelperRuntime.monotonicMs() - start))
        } catch {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.loadFailed))
        }
    case .transcribe:
        guard let samples = try? VoiceHelperFrame.decodeSamples(payload) else {
            _exit(VoiceHelperRuntime.ExitCode.protocolError)
        }
        guard let weights else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.loadFailed))
            continue
        }
        let start = VoiceHelperRuntime.monotonicMs()
        // D4: the first voice request after a decision-only start loads the encoder (inside T).
        guard (try? weights.loadAudioEncoder()) != nil else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.loadFailed))
            continue
        }
        let model = weights.model
        let text = samples.isEmpty ? "" : model.generate(audio: MLXArray(samples), language: language).text
        let ms = VoiceHelperRuntime.monotonicMs() - start
        guard text.utf8.count <= VoiceHelperFrame.maxTextBytes else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.transcriptionFailed))
            continue
        }
        VoiceHelperRuntime.respond(channel, id: header.requestID, .text(text, inferenceMs: ms))
    case .score:
        guard let request = try? VoiceHelperFrame.decodeScore(payload) else {
            _exit(VoiceHelperRuntime.ExitCode.protocolError)
        }
        guard let model = weights?.model else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.loadFailed))
            continue
        }
        let start = VoiceHelperRuntime.monotonicMs()
        guard let scores = decisionScores(model, prefix: request.prefix, texts: request.texts) else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.transcriptionFailed))
            continue
        }
        VoiceHelperRuntime.respond(channel, id: header.requestID,
                                   .scores(scores, inferenceMs: VoiceHelperRuntime.monotonicMs() - start))
    case .ready, .text, .error, .scores:
        _exit(VoiceHelperRuntime.ExitCode.protocolError)
    }
}
