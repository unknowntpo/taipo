import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
@testable import TaipoVoiceIPC

// Spec 056 Behavior 11 (architecture audit #2): a cancel during the microphone prompt revokes the
// pending request, so a later "granted" reply never starts recording.

@Suite struct MicrophoneCancelRevokeTests {
    @Test("CC10: cancel during the microphone prompt, then grant: recording never starts")
    func grantAfterCancel() {
        let h = Harness()
        h.microphonePromptOpen = true
        h.app.handle(url: VoiceURL.start(session: "S1"), inForeground: true)
        h.app.cancelTapped()
        h.grantMicrophone()
        #expect(h.recorder.starts == 0)
        #expect(h.app.recordingSession == nil)
        #expect(h.store.state?.code != .recording)
        #expect(h.logs.contains { $0.hasPrefix("voice mic_reply_ignored") })
    }

    @Test("CC10: cancel during the prompt, then deny: no micDenied is written for the revoked start")
    func denyAfterCancel() {
        let h = Harness()
        h.microphonePromptOpen = true
        h.microphoneGranted = false
        h.app.handle(url: VoiceURL.start(session: "S1"), inForeground: true)
        h.app.cancelTapped()
        h.grantMicrophone()
        #expect(h.store.state?.code != .micDenied)
        #expect(h.recorder.starts == 0)
    }

    @Test("CC10: a keyboard cancel command during the prompt revokes it too")
    func cancelCommandRevokes() throws {
        let h = Harness()
        h.microphonePromptOpen = true
        h.app.handle(url: VoiceURL.start(session: "S1"), inForeground: true)
        try h.store.write(VoiceCommand(action: .cancel, session: "S1", createdAt: h.clock.now))
        h.app.commandSignal(inForeground: true)
        h.grantMicrophone()
        #expect(h.recorder.starts == 0)
        #expect(h.app.recordingSession == nil)
    }

    @Test("CC10: cancel, then start again with the same session ID: the revoked reply never records, the new one records once")
    func restartAfterCancel() {
        let h = Harness()
        h.microphonePromptOpen = true
        h.app.handle(url: VoiceURL.start(session: "S1"), inForeground: true)
        h.app.cancelTapped()
        h.app.handle(url: VoiceURL.start(session: "S1"), inForeground: true)
        h.answerOldestMicrophonePrompt()
        #expect(h.recorder.starts == 0, "the reply to the cancelled request is ignored even though the session ID matches")
        h.answerOldestMicrophonePrompt()
        #expect(h.recorder.starts == 1)
        #expect(h.app.recordingSession == "S1")
    }

    @Test("CC10: cancel during the PiP standby prompt revokes it; a start sent after the cancel still records")
    func pipPromptRevoked() {
        let h = Harness()
        h.microphonePromptOpen = true
        var pipResult: Bool?
        h.app.ensureStandbyS2ForPiP { pipResult = $0 }
        h.app.cancelTapped()
        h.app.handle(url: VoiceURL.start(session: "S1"), inForeground: true)
        h.answerOldestMicrophonePrompt()
        #expect(pipResult == false, "the revoked PiP request reports failure")
        #expect(!h.app.s2Active)
        h.answerOldestMicrophonePrompt()
        #expect(h.recorder.starts == 1)
        #expect(h.app.recordingSession == "S1")
    }
}
