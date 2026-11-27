// Spec 033: TaipoVoiceHelper. Loads SenseVoice through sherpa-onnx and answers transcribe frames.
// No logging of any kind (Behavior 11): fd 1 and 2 point at /dev/null, timings and error codes
// travel in response frames. Text leaves this process only inside a `text` frame.
import Darwin
import TaipoSherpa
import TaipoVoiceHelperProtocol

// Step 1 of the probe lessons: occupy fd 0–2 before anything else opens an fd.
let channel = VoiceHelperRuntime.prepareChannel()
VoiceHelperRuntime.startParentWatch(channel)

var recognizer: SherpaOfflineRecognizer?

func exists(_ path: String) -> Bool { access(path, F_OK) == 0 }

while true {
    let header = VoiceHelperRuntime.readHeader(channel)
    let payload = VoiceHelperRuntime.readExactly(channel, Int(header.length))
    switch header.type {
    case .load:
        guard recognizer == nil, let request = try? VoiceHelperFrame.decodeLoad(payload) else {
            _exit(VoiceHelperRuntime.ExitCode.protocolError)
        }
        guard exists(request.libraryPath) else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.missingRuntime))
            continue
        }
        guard exists(request.modelPath), exists(request.tokensPath) else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.missingModelFiles))
            continue
        }
        let start = VoiceHelperRuntime.monotonicMs()
        do {
            recognizer = try SherpaOfflineRecognizer(
                libraryPath: request.libraryPath,
                modelPath: request.modelPath,
                tokensPath: request.tokensPath,
                numThreads: request.numThreads,
                language: request.language,
                useITN: request.useITN
            )
            VoiceHelperRuntime.respond(channel, id: header.requestID,
                                       .ready(loadMs: VoiceHelperRuntime.monotonicMs() - start))
        } catch {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.loadFailed))
        }
    case .transcribe:
        guard let samples = try? VoiceHelperFrame.decodeSamples(payload) else {
            _exit(VoiceHelperRuntime.ExitCode.protocolError)
        }
        guard let recognizer else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.loadFailed))
            continue
        }
        let start = VoiceHelperRuntime.monotonicMs()
        let text: String
        do {
            text = try recognizer.transcribe(samples: samples, sampleRate: 16_000)
        } catch {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.transcriptionFailed))
            continue
        }
        let ms = VoiceHelperRuntime.monotonicMs() - start
        guard text.utf8.count <= VoiceHelperFrame.maxTextBytes else {
            VoiceHelperRuntime.respond(channel, id: header.requestID, .error(.transcriptionFailed))
            continue
        }
        VoiceHelperRuntime.respond(channel, id: header.requestID, .text(text, inferenceMs: ms))
    case .ready, .text, .error, .score, .scores:
        // Spec 034 Stage 4: version 1 has no score frames (`readHeader` already rejects them).
        _exit(VoiceHelperRuntime.ExitCode.protocolError)
    }
}
