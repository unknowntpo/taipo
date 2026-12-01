// Spec 043: TaipoKey2TextHelper. Loads the CoreML Key2Text model and answers convert frames.
// Usage (by the IME only): TaipoKey2TextHelper <model dir>
// No logging (Spec 033 Behavior 11 rule): fd 1 and 2 point at /dev/null; error codes travel in frames.
import Darwin
import Foundation
import TaipoKey2Text
import TaipoKey2TextCoreML
import TaipoVoiceHelperProtocol

// Occupy fd 0–2 before anything else (CoreML included) opens an fd (Spec 033 Stage 0 lesson).
let channel = VoiceHelperRuntime.prepareChannel()
VoiceHelperRuntime.startParentWatch(channel)

let arguments = CommandLine.arguments
let directory = arguments.count >= 2 ? URL(fileURLWithPath: arguments[1], isDirectory: true) : nil

// Load once at start; a failed load is answered on every request instead of exiting, so the IME
// does not restart the helper in a loop (Behavior 8).
var loadError: Key2TextErrorCode?
var converter: Key2TextConverter?
if let directory {
    do {
        converter = try Key2TextConverter.load(directory: directory)
    } catch let error as Key2TextError {
        loadError = Key2TextErrorCode(error)
    } catch {
        loadError = .loadFailed
    }
} else {
    loadError = .missingModelFiles
}

func respond(_ id: UInt32, _ response: Key2TextFrame.Response) {
    guard let bytes = try? Key2TextFrame.encodeResponse(id: id, response) else {
        _exit(VoiceHelperRuntime.ExitCode.protocolError)
    }
    VoiceHelperRuntime.write(channel, bytes)
}

while true {
    let headerBytes = VoiceHelperRuntime.readExactly(channel, Key2TextFrame.headerSize)
    guard let header = try? Key2TextFrame.decodeHeader(headerBytes), header.type.isRequest else {
        _exit(VoiceHelperRuntime.ExitCode.protocolError)
    }
    let payload = VoiceHelperRuntime.readExactly(channel, Int(header.length))
    guard let keys = try? Key2TextFrame.decodeConvert(payload) else {
        _exit(VoiceHelperRuntime.ExitCode.protocolError)
    }
    guard let converter else {
        respond(header.requestID, .error(loadError ?? .loadFailed))
        continue
    }
    let start = VoiceHelperRuntime.monotonicMs()
    do {
        var text = try converter.convert(keys)
        // Never send more than the frame allows; the IME treats an empty text as "no candidate".
        if text.utf8.count > Key2TextFrame.maxTextBytes { text = "" }
        respond(header.requestID, .text(text, inferenceMs: VoiceHelperRuntime.monotonicMs() - start))
    } catch let error as Key2TextError {
        respond(header.requestID, .error(Key2TextErrorCode(error)))
    } catch {
        respond(header.requestID, .error(.inferenceFailed))
    }
}
