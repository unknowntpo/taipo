import Foundation
import Testing
@testable import TaipoIME

// Spec 012 W26: the microphone device starts off the main thread, so a device failure can arrive
// after `start()` returned. The session then ends the recording with the same error bar as a start
// that throws, and the recorder is cancelled, so a `MutingRecorder` restores the output (Spec 027).

@Test("W26: a microphone failure while recording shows the start error, discards the recording and cancels the recorder")
@MainActor func w26MicrophoneFailureWhileRecording() async {
    let rig = Rig()
    rig.session.handle(.triggerDown)
    rig.scheduler.advance(0.31)
    #expect(rig.session.state == .recording)
    rig.session.microphoneFailed("沒有可用的麥克風")
    #expect(rig.session.state == .idle)
    #expect(rig.recorder.cancelled == 1)
    #expect(rig.host.bar == .error("麥克風無法使用：沒有可用的麥克風"), "the same text as a start that throws")
    // Releasing right Shift afterwards inserts nothing; the next hold records again (positive control).
    rig.session.handle(.triggerUp)
    await rig.session.settle()
    #expect(rig.host.inserted.isEmpty)
    #expect(rig.recognizer.calls == 0)
    await rig.hold(0.5)
    #expect(rig.host.inserted == ["這個 API 的 timeout 有點 short"])
}

@Test("W26: a start that throws shows the same bar text (positive control for the text)")
@MainActor func w26ThrownStartSameText() {
    struct NoInput: LocalizedError { var errorDescription: String? { "沒有可用的麥克風" } }
    let rig = Rig()
    rig.recorder.startError = NoInput()
    rig.session.handle(.triggerDown)
    rig.scheduler.advance(0.31)
    #expect(rig.host.bar == .error("麥克風無法使用：沒有可用的麥克風"))
}

@Test("W26: a microphone failure outside recording (idle, armed, recognizing) changes nothing")
@MainActor func w26MicrophoneFailureOutsideRecording() async {
    let idle = Rig()
    idle.session.microphoneFailed("x")
    #expect(idle.session.state == .idle)
    #expect(idle.host.log.isEmpty)
    #expect(idle.recorder.cancelled == 0)

    let armed = Rig()
    armed.session.handle(.triggerDown)
    armed.session.microphoneFailed("x")
    #expect(armed.session.state == .armed)
    #expect(armed.recorder.cancelled == 0)

    let recognizing = Rig(.hang)
    recognizing.session.handle(.triggerDown)
    recognizing.scheduler.advance(0.5)
    recognizing.session.handle(.triggerUp)
    #expect(recognizing.session.state == .recognizing)
    recognizing.session.microphoneFailed("x")
    #expect(recognizing.session.state == .recognizing)
    #expect(recognizing.recorder.cancelled == 0)
    #expect(!recognizing.host.showsError)
    recognizing.session.cancel()
}

@Test("W26: through MutingRecorder, a microphone failure restores the output and clears the marker (Spec 027)")
@MainActor func w26MicrophoneFailureRestoresMute() throws {
    let fixture = try MuteFixture()
    let scheduler = FakeScheduler()
    let host = FakeHost()
    let session = VoiceSession(recorder: fixture.recorder, recognizer: FakeRecognizer(.text("x")), isAvailable: { true },
                               schedule: { scheduler.schedule($0, $1) }, now: { scheduler.now })
    session.host = host
    session.handle(.triggerDown)
    scheduler.advance(0.31)
    #expect(fixture.device.mutes["builtin"] == true, "muted while recording")
    #expect(fixture.marker == "builtin")
    session.microphoneFailed("device start failed")
    #expect(fixture.device.mutes["builtin"] == false)
    #expect(fixture.marker == nil)
    #expect(fixture.events == [.muted, .restored])
    #expect(fixture.inner.cancelled == 1)
}
