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
// `QwenModelFiles` (shared with the IME and the settings app). The shaders are loaded from
// `Contents/Resources/TaipoQwenHelper.metallib` by an explicit path.
func exists(_ path: String) -> Bool { access(path, F_OK) == 0 }

/// Loaded Qwen3-ASR model (always includes the audio encoder after OD11).
var weights: QwenWeights?
var language = "Chinese"
var context = ""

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
        context = VoiceHelperFrame.sanitizeQwenContext(request.context)
        do {
            if QwenModelFiles.hasTokenizerCache(in: directory) {
                weights = try await QwenWeights.load(directory: directory, files: files, bytes: bytes)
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
        let model = weights.model
        let text: String
        if samples.isEmpty {
            text = ""
        } else {
            let audio = MLXArray(samples)
            text = QwenContextEchoGuard.transcribeWithEchoRetry(
                context: context,
                initial: { model.generate(audio: audio, context: context, language: language).text },
                retryEmpty: { model.generate(audio: audio, context: "", language: language).text }
            )
        }
        let ms = VoiceHelperRuntime.monotonicMs() - start
        guard text.utf8.count <= VoiceHelperFrame.maxTextBytes else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.transcriptionFailed))
            continue
        }
        VoiceHelperRuntime.respond(channel, id: header.requestID, .text(text, inferenceMs: ms))
    case .scoreCandidates:
        guard let candidates = try? VoiceHelperFrame.decodeScoreCandidates(payload) else {
            _exit(VoiceHelperRuntime.ExitCode.protocolError)
        }
        guard let weights, let tokenizer = weights.model.tokenizer else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.loadFailed))
            continue
        }
        let start = VoiceHelperRuntime.monotonicMs()
        guard let scores = QwenCandidateScorer.score(candidates, model: weights.model, tokenizer: tokenizer),
              scores.count == candidates.count,
              scores.allSatisfy(\.isFinite) else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.scoringFailed))
            continue
        }
        let ms = VoiceHelperRuntime.monotonicMs() - start
        VoiceHelperRuntime.respond(channel, id: header.requestID, .candidateScores(scores, inferenceMs: ms))
    case .ready, .text, .error, .candidateScores:
        _exit(VoiceHelperRuntime.ExitCode.protocolError)
    }
}
