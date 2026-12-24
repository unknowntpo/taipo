import SwiftUI

public struct VoiceRecordingPalette {
    public let canvas: UInt32
    public let text: UInt32
    public let secondaryText: UInt32
    public let recording: UInt32
    public let neutral: UInt32
    public let neutralBorder: UInt32?
    public let accent: (background: UInt32, foreground: UInt32)

    public init(dark: Bool, increasedContrast: Bool) {
        canvas = KeyboardColorTokens.voiceAppCanvas(dark: dark, increasedContrast: increasedContrast)
        text = KeyboardColorTokens.returnLineBreakForeground(dark: dark, increasedContrast: increasedContrast)
        accent = KeyboardColorTokens.prominentAccent(dark: dark, increasedContrast: increasedContrast)
        switch (dark, increasedContrast) {
        case (false, false):
            (secondaryText, recording, neutral, neutralBorder) = (0x515866, 0xC5221F, 0xDCE1E7, nil)
        case (false, true):
            (secondaryText, recording, neutral, neutralBorder) = (0x394150, 0xB31412, 0xCDD5DE, 0x626C7B)
        case (true, false):
            (secondaryText, recording, neutral, neutralBorder) = (0xADB5C2, 0xF28B82, 0x272930, nil)
        case (true, true):
            (secondaryText, recording, neutral, neutralBorder) = (0xCDD3DD, 0xF28B82, 0x2C2F36, 0x999FA9)
        }
    }

    public static func color(_ hex: UInt32) -> Color {
        let rgb = WCAGContrast.RGB(hex: hex)
        return Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b)
    }
}

/// The voice dashboard uses the same controls as the in-keyboard recording panel.
public struct VoiceRecordingControls: View {
    public enum Placement {
        case keyboard, app

        public var finishAccessibilityLabel: String {
            switch self {
            case .keyboard: "完成語音並輸入"
            case .app: "完成錄音並辨識"
            }
        }

        fileprivate var cancelID: String { self == .keyboard ? "cancelVoiceButton" : "cancelButton" }
        fileprivate var finishID: String { self == .keyboard ? "voiceKey" : "stopButton" }
        fileprivate var statusID: String { self == .keyboard ? "voiceBanner" : "voiceStatus" }
        fileprivate var actionWidth: CGFloat { self == .app ? 268 : .infinity }
    }

    let placement: Placement
    let recognizing: Bool
    let elapsedSeconds: Int
    let level: Double
    let preview: String
    let cancel: () -> Void
    let finish: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        placement: Placement, recognizing: Bool, elapsedSeconds: Int, level: Double,
        preview: String, cancel: @escaping () -> Void, finish: @escaping () -> Void
    ) {
        self.placement = placement
        self.recognizing = recognizing
        self.elapsedSeconds = elapsedSeconds
        self.level = level
        self.preview = preview
        self.cancel = cancel
        self.finish = finish
    }

    private var palette: VoiceRecordingPalette {
        VoiceRecordingPalette(dark: colorScheme == .dark, increasedContrast: contrast == .increased)
    }

    var status: String { recognizing ? "辨識中…" : "聆聽中" }

    public var body: some View {
        VStack(spacing: 10) {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(VoiceRecordingPalette.color(recognizing ? palette.accent.background : palette.recording))
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    Text(status)
                        .font(.headline)
                        .foregroundStyle(VoiceRecordingPalette.color(palette.text))
                        .accessibilityIdentifier(placement.statusID)
                }
                Text("\(elapsedSeconds / 60):\(String(format: "%02d", elapsedSeconds % 60))")
                    .monospacedDigit()
                    .font(.footnote)
                    .foregroundStyle(VoiceRecordingPalette.color(palette.secondaryText))
                    .opacity(recognizing ? 0 : 1)
                    .accessibilityHidden(recognizing)
            }
            activity.padding(.top, 8)
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 10))
                : AnyLayout(VoiceRecordingActionLayout())
            layout {
                Button(action: cancel) { Text("取消") }
                    .buttonStyle(VoiceCapsuleButtonStyle(icon: "xmark"))
                    .accessibilityLabel("取消語音輸入")
                    .accessibilityIdentifier(placement.cancelID)
                Button(action: finish) { Text("完成") }
                    .buttonStyle(VoiceCapsuleButtonStyle(
                        icon: "checkmark", emphasized: !recognizing
                    ))
                    .disabled(recognizing)
                    .accessibilityLabel(placement.finishAccessibilityLabel)
                    .accessibilityIdentifier(placement.finishID)
            }
            .frame(maxWidth: placement.actionWidth)
            if placement == .keyboard {
                // Keep the preview slot when recognition clears the text so the controls stay in place.
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(preview)
                            .font(.body)
                            .foregroundStyle(VoiceRecordingPalette.color(palette.text))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("voicePreviewText")
                        Color.clear.frame(height: 1).id("previewEnd")
                    }
                    .frame(height: 46)
                    .onAppear { proxy.scrollTo("previewEnd", anchor: .bottom) }
                    .onChange(of: preview) { _, _ in proxy.scrollTo("previewEnd", anchor: .bottom) }
                }
                .opacity(recognizing || preview.isEmpty ? 0 : 1)
                .accessibilityHidden(recognizing || preview.isEmpty)
                .allowsHitTesting(!recognizing && !preview.isEmpty)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var activity: some View {
        Group {
            if recognizing {
                TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion)) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate * 5
                    HStack(spacing: 8) {
                        ForEach(0..<3) { index in
                            Circle()
                                .fill(VoiceRecordingPalette.color(palette.accent.background))
                                .frame(width: 8, height: 8)
                                .scaleEffect(reduceMotion ? 1 : 0.8 + 0.2 * sin(phase - Double(index)))
                        }
                    }
                }
            } else {
                let weights: [Double] = [0.35, 0.55, 0.78, 0.92, 1, 0.92, 0.78, 0.55, 0.35]
                HStack(spacing: 6) {
                    ForEach(weights.indices, id: \.self) { index in
                        let height = 6 + weights[index] * (8 + 22 * min(max(level, 0), 1))
                        Capsule()
                            .fill(VoiceRecordingPalette.color(palette.recording).opacity(0.75))
                            .frame(width: 4, height: height)
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: level)
            }
        }
        .frame(height: 36)
        .accessibilityHidden(true)
    }
}

/// Shares the remaining width between Cancel and Finish after reserving the gap.
struct VoiceRecordingActionLayout: Layout {
    static let gap: CGFloat = 10

    static func widths(for width: CGFloat) -> (cancel: CGFloat, finish: CGFloat) {
        let available = max(0, width - gap)
        let half = available / 2
        return (half, half)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 44)).width
        let widths = Self.widths(for: width)
        let height = max(subviews[0].sizeThatFits(.init(width: widths.cancel, height: nil)).height,
                         subviews[1].sizeThatFits(.init(width: widths.finish, height: nil)).height)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = Self.widths(for: bounds.width)
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: .init(width: widths.cancel, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.minX + widths.cancel + Self.gap, y: bounds.minY),
                          anchor: .topLeading, proposal: .init(width: widths.finish, height: bounds.height))
    }
}

/// The main app's secondary actions use the same neutral capsule as Cancel.
public struct VoiceCapsuleButtonStyle: ButtonStyle {
    let icon: String?
    let emphasized: Bool
    let outlineInIncreasedContrast: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    public init(icon: String?, emphasized: Bool = false, outlineInIncreasedContrast: Bool = false) {
        self.icon = icon
        self.emphasized = emphasized
        self.outlineInIncreasedContrast = outlineInIncreasedContrast
    }

    public func makeBody(configuration: Configuration) -> some View {
        let palette = VoiceRecordingPalette(dark: colorScheme == .dark, increasedContrast: contrast == .increased)
        HStack(spacing: 6) {
            if let icon { Image(systemName: icon).fontWeight(.medium).accessibilityHidden(true) }
            configuration.label
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
        .foregroundStyle(VoiceRecordingPalette.color(emphasized ? palette.accent.foreground : palette.text))
        .background(VoiceRecordingPalette.color(emphasized ? palette.accent.background : palette.neutral), in: Capsule())
        .overlay {
            if outlineInIncreasedContrast, let border = palette.neutralBorder {
                Capsule().strokeBorder(VoiceRecordingPalette.color(border), lineWidth: 1 / displayScale)
            }
        }
        .contentShape(Rectangle())
        .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}
