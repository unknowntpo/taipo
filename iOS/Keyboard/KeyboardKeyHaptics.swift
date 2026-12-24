import TaipoIOSShared

@MainActor
final class KeyboardKeyHaptics {
    typealias Feedback = @MainActor (IOSKeyHapticPreset.Pulse) -> Void

    private let settings: IOSKey2TextSettings
    private let preparePulse: Feedback
    private let playPulse: Feedback
    private var preset: IOSKeyHapticPreset

    convenience init(settings: IOSKey2TextSettings) {
        let feedback = IOSKeyHapticFeedback()
        self.init(settings: settings, prepare: feedback.prepare, play: feedback.play)
    }

    init(settings: IOSKey2TextSettings, prepare: @escaping Feedback, play: @escaping Feedback) {
        self.settings = settings
        preset = settings.keyHapticPreset
        preparePulse = prepare
        playPulse = play
    }

    func apply(_ preset: IOSKeyHapticPreset) {
        guard self.preset != preset else { return }
        self.preset = preset
        prepare()
    }

    func prepare() {
        guard settings.hapticsEnabled else { return }
        preparePulse(preset.regular)
        if settings.homingHapticsEnabled { preparePulse(preset.homing) }
    }

    /// False tells the commit handler that this contact already handled key feedback.
    func touchDown(_ character: Character? = nil) -> Bool {
        press(character)
        return false
    }

    func press(_ character: Character? = nil, needsHaptic: Bool = true) {
        guard needsHaptic, let pulse = preset.pulse(for: character, enabled: settings.hapticsEnabled,
                                                  homingEnabled: settings.homingHapticsEnabled) else { return }
        playPulse(pulse)
    }
}
