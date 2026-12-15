// Spec 043 & Spec 046: TaipoKey2TextHelper. Loads the CoreML Key2Text model (default `.cpuOnly`)
// and answers v2 convert frames (Greedy for maxCandidates=1, Beam=4 for maxCandidates=2...4) with
// cooperative per-step cancellation (`cancel` frame 0x02) for stale Beam=4 decodes (FB3).
// Usage (by the IME only): TaipoKey2TextHelper <model dir> [--compute-units cpuOnly|cpuAndNeuralEngine]
//                                              [--domain none|mac|ios]
// `--domain` (Key2Text v4.2) sends the platform token after `<bos>`; models without it ignore it.
// No logging (Spec 033 Behavior 11 rule): fd 1 and 2 point at /dev/null; error codes travel in frames.
import Darwin
import Foundation
import TaipoKey2Text
import TaipoKey2TextCoreML
import TaipoVoiceHelperProtocol

// Occupy fd 0–2 before anything else (CoreML included) opens an fd (Spec 033 Stage 0 lesson).
let channel = VoiceHelperRuntime.prepareChannel()
VoiceHelperRuntime.startParentWatch(channel)

let arguments = Array(CommandLine.arguments.dropFirst())
var directory: URL?
var computeUnits: Key2TextComputeUnits = .default
var domainPrefix: Key2TextDomainPrefix = .none
var argError: Key2TextErrorCode?

var argIndex = 0
while argIndex < arguments.count {
    let arg = arguments[argIndex]
    if arg == "--compute-units" {
        if argIndex + 1 < arguments.count,
           let parsed = Key2TextComputeUnits(rawValue: arguments[argIndex + 1]) {
            computeUnits = parsed
            argIndex += 2
        } else {
            argError = .loadFailed
            break
        }
    } else if arg == "--domain" {
        if argIndex + 1 < arguments.count,
           let parsed = Key2TextDomainPrefix(rawValue: arguments[argIndex + 1]) {
            domainPrefix = parsed
            argIndex += 2
        } else {
            argError = .loadFailed
            break
        }
    } else if directory == nil {
        directory = URL(fileURLWithPath: arg, isDirectory: true)
        argIndex += 1
    } else {
        argIndex += 1
    }
}

// Load once at start; a failed load is answered on every request instead of exiting, so the IME
// does not restart the helper in a loop (Spec 043 Behavior 8).
var loadError: Key2TextErrorCode? = argError
var converter: Key2TextConverter?
if loadError == nil {
    if let directory {
        do {
            converter = try Key2TextConverter.load(directory: directory, computeUnits: computeUnits,
                                                  domainPrefix: domainPrefix)
        } catch let error as Key2TextError {
            loadError = Key2TextErrorCode(error)
        } catch {
            loadError = .loadFailed
        }
    } else {
        loadError = .missingModelFiles
    }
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
    // Late cooperative cancel arriving after the target request already responded: discard cleanly.
    if header.type == .cancel {
        continue
    }
    let payload = VoiceHelperRuntime.readExactly(channel, Int(header.length))
    guard let request = try? Key2TextFrame.decodeConvert(payload) else {
        _exit(VoiceHelperRuntime.ExitCode.protocolError)
    }
    guard let converter else {
        respond(header.requestID, .error(loadError ?? .loadFailed))
        continue
    }
    let response = Key2TextHelperDispatch.handleConvert(
        request: request,
        requestID: header.requestID,
        converter: converter,
        inputFD: channel.input,
        readExactly: { VoiceHelperRuntime.readExactly(channel, $0) },
        nowMs: VoiceHelperRuntime.monotonicMs,
        onProtocolError: { _exit(VoiceHelperRuntime.ExitCode.protocolError) }
    )
    respond(header.requestID, response)
}
