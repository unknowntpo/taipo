import Darwin
import Foundation

/// Spec 046 FB3: testable helper-side cooperative cancel polling and single-request dispatch.
/// Called directly by `taipo-key2text-helper/main.swift` so unit tests exercise the exact
/// production pipe-polling and `shouldCancel` wiring without requiring CoreML models on disk.
public enum Key2TextHelperDispatch {
    public enum CancelPollResult: Equatable, Sendable {
        case notCancelled
        case cancelled
        case protocolError
    }

    /// Non-blocking poll on `inputFD` for a `cancel` frame targeting `requestID` (Spec 046 FB3).
    /// Late cancels for earlier completed request IDs are silently drained and discarded; any
    /// non-cancel or malformed frame arriving mid-request returns `.protocolError` (fail-closed).
    public static func pollCancel(
        inputFD: Int32,
        requestID: UInt32,
        readExactly: (Int) -> [UInt8]?
    ) -> CancelPollResult {
        while true {
            var p = pollfd(fd: inputFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, 0)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return .notCancelled }
            if (p.revents & Int16(POLLIN)) == 0 {
                return (p.revents & Int16(POLLHUP)) != 0 ? .cancelled : .notCancelled
            }
            guard let headerBytes = readExactly(Key2TextFrame.headerSize),
                  let header = try? Key2TextFrame.decodeHeader(headerBytes),
                  header.type == .cancel else {
                return .protocolError
            }
            if header.requestID == requestID { return .cancelled }
        }
    }

    /// Executes one decoded `convert` request against `converter`, wiring per-step cooperative
    /// cancellation (`pollCancel`) for `maxCandidates > 1`, fitting candidates within the IPC v2
    /// payload limit, and mapping `Key2TextError` (including `.cancelled`) to error response frames.
    /// Calls `onProtocolError` if a malformed or non-cancel frame arrives mid-decode (in production,
    /// `taipo-key2text-helper` exits fail-closed with `VoiceHelperRuntime.ExitCode.protocolError`).
    public static func handleConvert(
        request: Key2TextFrame.ConvertRequest,
        requestID: UInt32,
        converter: Key2TextConverter,
        inputFD: Int32,
        readExactly: (Int) -> [UInt8]?,
        nowMs: () -> Double,
        onProtocolError: () -> Void
    ) -> Key2TextFrame.Response {
        let start = nowMs()
        do {
            let shouldCancel: () -> Bool = request.maxCandidates > 1
                ? {
                    switch pollCancel(inputFD: inputFD, requestID: requestID, readExactly: readExactly) {
                    case .notCancelled:
                        return false
                    case .cancelled:
                        return true
                    case .protocolError:
                        onProtocolError()
                        return true
                    }
                }
                : { false }
            let rawCandidates = try converter.convertTopK(
                request.keys,
                beamSize: Int(request.maxCandidates),
                shouldCancel: shouldCancel
            )
            // Never exceed the frame payload cap; trim trailing candidates if needed instead of crashing.
            let candidates = Key2TextFrame.fitWithinPayloadLimit(rawCandidates)
            return .candidates(candidates, inferenceMs: nowMs() - start)
        } catch let error as Key2TextError {
            return .error(Key2TextErrorCode(error))
        } catch {
            return .error(.inferenceFailed)
        }
    }
}
