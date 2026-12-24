import Foundation
import Testing
@testable import TaipoIME

// Spec 012 Behavior 10: voice input stops at its checkpoints while macOS Secure Input is on.
// Removing any single check fails a test.

@MainActor private final class SecureInput { var isOn = false }

/// Runs until it is cancelled; gives up after 5 s so a missing cancel fails instead of hanging.
private final class CancelSpy: SpeechRecognizer, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var wasCancelled: Bool { lock.withLock { cancelled } }

    func transcribe(_ samples: [Float]) async throws -> String {
        do { try await Task.sleep(for: .seconds(5)) } catch {
            lock.withLock { cancelled = true }
            throw error
        }
        return "太晚"
    }
}

@MainActor
private struct SecureRig {
    let secure = SecureInput()
    let scheduler = FakeScheduler()
    let recorder = FakeRecorder()
    let host = FakeHost()
    let session: VoiceSession

    init(_ recognizer: SpeechRecognizer = FakeRecognizer(.text("乙")), secure on: Bool = false) {
        let secure = secure, scheduler = scheduler
        secure.isOn = on
        session = VoiceSession(recorder: recorder, recognizer: recognizer, isAvailable: { true },
                               isSecureInput: { MainActor.assumeIsolated { secure.isOn } },
                               schedule: { scheduler.schedule($0, $1) }, now: { scheduler.now })
        session.host = host
    }

    func tap() {
        session.handle(.triggerDown)
        session.handle(.triggerUp)
    }

    /// The recording was discarded, nothing was sent, and the bar says why for 2 s.
    func expectStopped(cancelled: Int, commits: Int, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(session.state == .idle, sourceLocation: sourceLocation)
        #expect(recorder.cancelled == cancelled, sourceLocation: sourceLocation)
        #expect(!recorder.isRunning, sourceLocation: sourceLocation)
        #expect(host.log.filter { $0 == "commit" }.count == commits, sourceLocation: sourceLocation)
        #expect(host.inserted.isEmpty, sourceLocation: sourceLocation)
        #expect(host.bar == .error("安全輸入開啟中，不能使用語音"), sourceLocation: sourceLocation)
        scheduler.advance(1.9)
        #expect(host.showsError, sourceLocation: sourceLocation)
        scheduler.advance(0.2)
        #expect(host.bar == .hidden, sourceLocation: sourceLocation)
    }

    /// Positive control: with Secure Input off again, the next tap records.
    func expectNextRecordingStarts(sourceLocation: SourceLocation = #_sourceLocation) {
        secure.isOn = false
        let before = recorder.started
        tap()
        #expect(recorder.started == before + 1, sourceLocation: sourceLocation)
        #expect(session.state == .recording, sourceLocation: sourceLocation)
        session.cancel()
    }
}

@Test("W29: Secure Input on: neither a hold nor a tap records or sends the composition; off again, voice works")
@MainActor func secureInputBlocksRecording() async {
    for hold in [true, false] {
        let rig = SecureRig(secure: true)
        if hold {
            rig.session.handle(.triggerDown)
            rig.scheduler.advance(0.31)
        } else {
            rig.tap()
        }
        #expect(rig.recorder.started == 0)
        rig.expectStopped(cancelled: 0, commits: 0)
        if hold { rig.session.handle(.triggerUp) }
        #expect(rig.recorder.started == 0, "the later release does not start a recording")

        rig.secure.isOn = false
        rig.tap()
        #expect(rig.recorder.isRunning, "positive control: Secure Input is off")
        rig.scheduler.advance(1)
        rig.tap()
        await rig.session.settle()
        #expect(rig.host.inserted == ["乙"])
    }
}

@Test("W29: Secure Input turning on within the 0.3 s hold blocks the recording")
@MainActor func secureInputDuringArmingBlocksRecording() {
    let rig = SecureRig()
    rig.session.handle(.triggerDown)
    rig.scheduler.advance(0.2)
    rig.secure.isOn = true
    rig.scheduler.advance(0.11)
    #expect(rig.recorder.started == 0)
    rig.expectStopped(cancelled: 0, commits: 0)
}

@Test("W29: Secure Input turning on while the composition is sent: the microphone never starts")
@MainActor func secureInputDuringStartCommitBlocksRecording() {
    let rig = SecureRig()
    let secure = rig.secure
    rig.host.onCommit = { secure.isOn = true }
    rig.tap()
    #expect(rig.recorder.started == 0)
    rig.expectStopped(cancelled: 0, commits: 1)
    rig.host.onCommit = nil
    rig.expectNextRecordingStarts()
}

@Test("W29: a quick capital letter with right Shift under Secure Input shows no message")
@MainActor func secureInputQuickCapitalShowsNothing() {
    let rig = SecureRig(secure: true)
    rig.session.handle(.triggerDown)
    rig.scheduler.advance(0.1)
    #expect(!rig.session.handle(.otherKey), "the key goes to the app")
    rig.session.handle(.triggerUp)
    rig.scheduler.advance(1)
    #expect(rig.host.log.isEmpty)
    #expect(rig.recorder.started == 0)
}

@Test("W30: Secure Input turning on while recording: the next level update discards the recording")
@MainActor func secureInputStopsAtLevelUpdate() {
    let rig = SecureRig()
    rig.tap()
    rig.session.updateLevels([0.5])
    #expect(rig.host.levels.count == 1, "positive control: levels show while Secure Input is off")
    rig.secure.isOn = true
    rig.session.updateLevels([0.5])
    #expect(rig.host.levels.count == 1)
    rig.expectStopped(cancelled: 1, commits: 1)
}

@Test("W30: Secure Input turning on while recording: the next preview does not run")
@MainActor func secureInputStopsAtPreviewTick() {
    let previewer = FakePreviewer(.text("甲"), final: "乙")
    let rig = SecureRig(previewer)
    rig.tap()
    rig.secure.isOn = true
    rig.scheduler.advance(VoiceSession.previewInterval + 0.01)
    #expect(rig.session.previewLaunches == 0)
    rig.expectStopped(cancelled: 1, commits: 1)
}

@Test("W30: Secure Input turning on during a preview: its text is never shown")
@MainActor func secureInputDropsPreviewResult() async {
    let previewer = FakePreviewer(.hold, final: "乙")
    let rig = SecureRig(previewer)
    rig.tap()
    rig.session.updateLevels([0.5])
    rig.scheduler.advance(VoiceSession.previewInterval + 0.01)
    guard await previewer.waitForCalls(1) else { return }
    rig.secure.isOn = true
    previewer.finish(.text("甲"))
    await rig.session.settlePreview()
    #expect(rig.host.texts == [""])
    rig.expectStopped(cancelled: 1, commits: 1)
}

@Test("W30: Secure Input turning on before the recording ends: nothing is recognized")
@MainActor func secureInputStopsAtFinish() async {
    let recognizer = FakeRecognizer(.text("乙"))
    let rig = SecureRig(recognizer)
    rig.tap()
    rig.scheduler.advance(1)
    rig.secure.isOn = true
    rig.tap()
    await rig.session.settle()
    #expect(recognizer.calls == 0)
    rig.expectStopped(cancelled: 1, commits: 1)
}

@Test("W30: a key while recording under Secure Input: discarded with the message; the key goes where it always goes")
@MainActor func secureInputStopsAtKeyWhileRecording() {
    for (event, consumed) in [(VoiceEvent.otherKey, false), (.escape, true)] {
        let rig = SecureRig()
        rig.tap()
        rig.secure.isOn = true
        #expect(rig.session.handle(event) == consumed)
        rig.expectStopped(cancelled: 1, commits: 1)
        rig.expectNextRecordingStarts()
    }
}

@Test("W31: a key while recognizing under Secure Input cancels it; the late result is dropped after Secure Input ends")
@MainActor func secureInputStopsAtKeyWhileRecognizing() async {
    for event in [VoiceEvent.otherKey, .escape] {
        let previewer = FakePreviewer(.text("甲"), final: "乙")
        previewer.holdFinal()
        let rig = SecureRig(previewer)
        rig.tap()
        rig.tap()
        #expect(rig.session.state == .recognizing)
        rig.secure.isOn = true
        #expect(!rig.session.handle(event), "the key goes to the app")
        rig.secure.isOn = false
        await previewer.finishFinal()
        await rig.session.settle()
        rig.expectStopped(cancelled: 0, commits: 1)
        rig.expectNextRecordingStarts()
    }
}

@Test("W31: a key while recognizing under Secure Input cancels the running recognition")
@MainActor func secureInputCancelsRecognitionTask() async {
    let recognizer = CancelSpy()
    let rig = SecureRig(recognizer)
    rig.tap()
    rig.tap()
    rig.secure.isOn = true
    rig.session.handle(.otherKey)
    await rig.session.settle()
    #expect(recognizer.wasCancelled)
}

@Test("W31: Secure Input turning on while the bar hides: neither the composition nor the result is sent")
@MainActor func secureInputDuringDeliverHideDropsBoth() async {
    let rig = SecureRig()
    let secure = rig.secure
    rig.tap()
    rig.tap()
    rig.host.onHidden = { secure.isOn = true }
    await rig.session.settle()
    rig.host.onHidden = nil
    rig.expectStopped(cancelled: 0, commits: 1)
    rig.expectNextRecordingStarts()
}

@Test("W31: a voice input cancelled while the bar hides sends neither the composition nor the result")
@MainActor func cancelDuringDeliverHideDropsBoth() async {
    let rig = SecureRig()
    let session = rig.session
    rig.tap()
    rig.tap()
    rig.host.onHidden = { session.cancel() }
    await rig.session.settle()
    rig.host.onHidden = nil
    #expect(rig.host.log.filter { $0 == "commit" }.count == 1)
    #expect(rig.host.inserted.isEmpty)
    #expect(rig.host.bar == .hidden)
    rig.expectNextRecordingStarts()
}

@Test("W31: Secure Input turning on while the composition is sent: the result is not inserted")
@MainActor func secureInputDuringDeliverCommitDropsResult() async {
    let rig = SecureRig()
    let secure = rig.secure
    rig.tap()
    rig.host.onCommit = { secure.isOn = true }
    rig.tap()
    await rig.session.settle()
    rig.expectStopped(cancelled: 0, commits: 2)

    rig.host.onCommit = nil
    rig.secure.isOn = false
    rig.tap()
    rig.tap()
    await rig.session.settle()
    #expect(rig.host.inserted == ["乙"], "positive control: the next voice input is inserted")
}

@Test("W31: a voice input cancelled while the composition is sent is not inserted")
@MainActor func cancelDuringDeliverCommitDropsResult() async {
    let rig = SecureRig()
    let session = rig.session
    rig.tap()
    rig.host.onCommit = { session.cancel() }
    rig.tap()
    await rig.session.settle()
    #expect(rig.host.log.filter { $0 == "commit" }.count == 2)
    #expect(rig.host.inserted.isEmpty)
    #expect(rig.host.bar == .hidden)
    rig.host.onCommit = nil
    rig.expectNextRecordingStarts()
}

@Test("W33: a failure under Secure Input shows the Secure Input message, not the failure")
@MainActor func secureInputReplacesFailureMessages() async {
    let failed = SecureRig(FakeRecognizer(.fail))
    failed.tap()
    failed.tap()
    failed.secure.isOn = true
    await failed.session.settle()
    failed.expectStopped(cancelled: 0, commits: 1)
    failed.expectNextRecordingStarts()

    let timedOut = SecureRig(FakeRecognizer(.hang))
    timedOut.tap()
    timedOut.tap()
    timedOut.secure.isOn = true
    timedOut.scheduler.advance(VoiceSession.recognitionTimeout)
    timedOut.expectStopped(cancelled: 0, commits: 1)
    timedOut.expectNextRecordingStarts()

    let microphone = SecureRig()
    microphone.tap()
    microphone.secure.isOn = true
    microphone.session.microphoneFailed("沒有輸入裝置")
    microphone.expectStopped(cancelled: 1, commits: 1)
    microphone.expectNextRecordingStarts()
}

@Test("W31: Secure Input turning on while recognizing: neither the composition nor the result is sent")
@MainActor func secureInputDropsResult() async {
    let previewer = FakePreviewer(.text("甲"), final: "乙")
    previewer.holdFinal()
    let rig = SecureRig(previewer)
    rig.tap()
    rig.tap()
    #expect(rig.session.state == .recognizing)
    rig.secure.isOn = true
    await previewer.finishFinal()
    await rig.session.settle()
    #expect(rig.host.log == ["commit", "bar:arming", "bar:recognizing", "bar:error"], "straight to the message")
    rig.expectStopped(cancelled: 0, commits: 1)
}

@Test("W32: the input method gives its voice session the system's Secure Input state")
func voiceSessionReadsSecureInput() throws {
    let main = try String(contentsOf: repoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
    let start = try #require(main.range(of: "let session = VoiceSession("))
    let end = try #require(main.range(of: "let bridge = VoiceBridge()", range: start.upperBound..<main.endIndex))
    // Comments do not count: drop /* */ blocks, then everything after // on each line.
    let code = main[start.upperBound..<end.lowerBound]
        .replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        .components(separatedBy: "\n")
        .map { $0.components(separatedBy: "//")[0] }
        .joined(separator: "\n")
    #expect(code.contains("isSecureInput: { IsSecureEventInputEnabled() },"))
}
