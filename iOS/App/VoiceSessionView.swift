import SwiftUI
import TaipoIOSShared
import TaipoVoiceIPC

struct VoiceSessionView: View {
    @ObservedObject var model: AppModel
    let statusText: String
    var onShowSettings: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var palette: VoiceRecordingPalette {
        VoiceRecordingPalette(dark: colorScheme == .dark, increasedContrast: contrast == .increased)
    }

    private var recognizing: Bool { model.code == .recognizing }

    static func showsStandbyControls(isRecording: Bool, recognizing: Bool) -> Bool {
        !isRecording && !recognizing
    }

    var body: some View {
        VStack(spacing: VoiceScreenMetrics.sectionGap) {
            Text("Taipo")
                .font(.title2.weight(.semibold))
                .foregroundStyle(VoiceRecordingPalette.color(palette.text))
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)

            if Self.showsStandbyControls(isRecording: model.isRecording, recognizing: recognizing) {
                GeometryReader { area in
                    ScrollView {
                        VStack(spacing: 0) {
                            standby.padding(.bottom, VoiceScreenMetrics.sectionGap)
                            actions
                            Spacer(minLength: VoiceScreenMetrics.hintGap - VoiceScreenMetrics.handRise)
                            swipeHint
                        }
                        .frame(minHeight: area.size.height)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            } else {
                VoiceRecordingControls(
                    placement: .app, recognizing: recognizing, elapsedSeconds: model.voiceElapsedSeconds,
                    level: model.audioLevel, preview: "",
                    cancel: { model.cancel() }, finish: { model.stop() }
                )
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: .infinity)
                swipeHint
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(VoiceRecordingPalette.color(palette.canvas).ignoresSafeArea())
    }

    private var standby: some View {
        let standingBy = model.s2Active && model.code != .modelUnavailable
        return VStack(spacing: 12) {
            Image(systemName: "mic.fill")
                .font(.system(size: 44))
                .foregroundStyle(VoiceRecordingPalette.color(palette.accent.background))
                .accessibilityHidden(true)
            Text(standingBy ? "語音待命中" : statusText)
                .font(.title2.weight(.semibold))
                .foregroundStyle(VoiceRecordingPalette.color(palette.text))
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("voiceStatus")
            if standingBy {
                MicKeyHint(text: "語音鍵：在任何 App 直接講")
                    .font(.subheadline)
                    .foregroundStyle(VoiceRecordingPalette.color(palette.secondaryText))
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("s2StandbyBanner")
    }

    private var swipeHint: some View {
        SwipeBackHint(ink: VoiceRecordingPalette.color(palette.secondaryText))
            .padding(.bottom, 8)
    }

    private var actions: some View {
        VStack(spacing: VoiceScreenMetrics.capsuleGap) {
            if model.s2Active {
                Button("結束語音待命") { model.endSession() }
                    .buttonStyle(VoiceCapsuleButtonStyle(icon: "mic.slash", outlineInIncreasedContrast: true))
                    .accessibilityIdentifier("endSession")
            }
            Button("查看設定", action: onShowSettings)
                .buttonStyle(VoiceCapsuleButtonStyle(icon: "gearshape", outlineInIncreasedContrast: true))
                .accessibilityIdentifier("voiceShowSettings")
        }
    }
}

enum VoiceScreenMetrics {
    static let sectionGap: CGFloat = 24
    static let capsuleGap: CGFloat = 12
    /// From the last button to the top of the hand that moves over the swipe hint.
    static let hintGap: CGFloat = 28
    /// How far the hand stands above its bar.
    static let handRise: CGFloat = 24
}

/// The voice key named with its icon: `mic.fill` (hidden from VoiceOver) + text with 「語音鍵」.
struct MicKeyHint: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Image(systemName: "mic.fill").accessibilityHidden(true)
            Text(text)
        }
    }
}

/// A short animated hint right above the Home Indicator: swipe right along the bottom bar to go
/// back to the other app. The illustration uses the same ink as its caption.
private struct SwipeBackHint: View {
    let ink: Color
    @State private var shift = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 6) {
            Capsule()
                .fill(ink.opacity(0.65))
                .frame(width: 120, height: 5)
                .overlay(alignment: .leading) {
                    Image(systemName: "hand.point.up.left.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(ink)
                        .offset(x: shift ? 96 : 0, y: -14)
                        .accessibilityHidden(true)
                }
                .padding(.top, VoiceScreenMetrics.handRise)
            Text("沿底部橫條往右滑回原 App")
                .font(.footnote.weight(.medium))
                .foregroundStyle(ink)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("manualReturn")
        }
        .allowsHitTesting(false)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: false)) { shift = true }
        }
    }
}
