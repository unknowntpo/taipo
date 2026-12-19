import SwiftUI
import TaipoVoiceIPC
import UIKit

/// Spec 061 UX1 / ADR 007: the voice standby and recording screen. The user came here from the
/// keyboard's voice key and wants to go straight back to the other app, so the screen shows one
/// clear state in the middle and the swipe-back hint at the bottom, next to the Home Indicator.
/// Stop and cancel stay as low-key single taps; 「結束語音待命」 is quiet small text.
struct VoiceSessionView: View {
    @ObservedObject var model: AppModel
    let statusText: String
    var onShowSettings: () -> Void = {}

    private var recognizing: Bool { model.code == .recognizing }

    private var title: String {
        if model.isRecording { return "錄音中" }
        if recognizing { return "辨識中" }
        if model.code == .modelUnavailable { return statusText }  // the model was there but did not load
        if model.s2Active { return "語音待命中" }
        return statusText
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            VStack(spacing: 12) {
                Image(systemName: model.isRecording ? "waveform" : "mic.fill")
                    .font(.system(size: 44, weight: .regular))
                    .foregroundStyle(model.isRecording ? Color.red : Color.settingsAccent)
                    .symbolEffect(.pulse, isActive: model.isRecording)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.title2.weight(.semibold))
                    .accessibilityIdentifier("voiceStatus")
                if model.s2Active, !model.isRecording, !recognizing, model.code != .modelUnavailable {
                    MicKeyHint(text: "語音鍵：在任何 App 直接講")
                        .font(.subheadline)
                        .foregroundStyle(.settingsSecondaryText)
                }
                if model.isRecording, !model.previewText.isEmpty {
                    Text(model.previewText)
                        .font(.body)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityIdentifier("appVoicePreview")
                }
                if model.isRecording {
                    HStack(spacing: 16) {
                        Button("停止") { model.stop() }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .accessibilityIdentifier("stopButton")
                        Button { model.cancel() } label: { Text("取消").touchTarget() }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.settingsSecondaryText)
                            .accessibilityIdentifier("cancelButton")
                    }
                    .font(.body.weight(.medium))
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, 24)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("s2StandbyBanner")

            Spacer(minLength: 24)

            VStack(spacing: 0) {
                if model.s2Active {
                    Button { model.endSession() } label: { Text("結束語音待命").touchTarget() }
                        .font(.footnote)
                        .foregroundStyle(.settingsSecondaryText)
                        .accessibilityIdentifier("endSession")
                }
                Button(action: onShowSettings) { Text("查看設定").touchTarget() }
                    .font(.footnote)
                    .foregroundStyle(.settingsSecondaryText)
                    .accessibilityIdentifier("voiceShowSettings")
                SwipeBackHint(manual: model.returnStatus == .manualReturn)
                    .padding(.top, 20) // the hand is drawn above the bar
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private extension View {
    /// The text keeps its size; the area that takes the tap is at least 44 × 44 pt.
    func touchTarget() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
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
/// back to the other app. The top-left system back link stays the single-tap alternative.
private struct SwipeBackHint: View {
    let manual: Bool
    @State private var shift = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 6) {
            Capsule()
                .fill(Color.secondary.opacity(0.35))
                .frame(width: 120, height: 5)
                .overlay(alignment: .leading) {
                    Image(systemName: "hand.point.up.left.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(Color.settingsAccent)
                        .offset(x: shift ? 96 : 0, y: -14)
                        .accessibilityHidden(true)
                }
            Text(manual ? "沿底部橫條往右滑，回原 App（或點左上角返回）" : "沿底部橫條往右滑，回原 App")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.settingsSecondaryText)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("manualReturn")
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: false)) { shift = true }
        }
    }
}
