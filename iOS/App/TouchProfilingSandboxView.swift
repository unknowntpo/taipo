import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import UIKit

/// Single-source geometry accessor used by `TouchProfilingSandboxView`, guaranteeing exact 0.0 pt
/// parity with `TaipoKeyboard`'s `GboardKeyboardMetrics` / `GboardZhuyinGeometry` / `GboardEnglishGeometry`.
enum TouchProfilingKeyboardGeometry {
    static func zhuyinKeys(forKeyboardWidth width: CGFloat) -> [KeyGeometry] {
        GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: width)
    }

    static func zhuyinBackspaceFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardKeyboardMetrics.backspaceFrame(forKeyboardWidth: width)
    }

    static func englishKeys(forKeyboardWidth width: CGFloat) -> [KeyGeometry] {
        GboardKeyboardMetrics.englishKeyGeometries(forKeyboardWidth: width)
    }

    static func englishShiftFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardKeyboardMetrics.englishShiftFrame(forKeyboardWidth: width)
    }

    static func englishBackspaceFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardKeyboardMetrics.englishBackspaceFrame(forKeyboardWidth: width)
    }
}

/// Main-app Touch Profiling Sandbox (`觸控落點分析`), gated behind Developer Mode (`開發者／實驗功能`).
/// Allows freeform blind typing with the exact shared 41-key Zhuyin & 26-key English geometry + live
/// `IOSKey2TextEngine`, one-tap recording, red-dot offset overlay, single-screenshot summary banner,
/// and one-tap JSON / diagnostic summary export.
struct TouchProfilingSandboxSheet: View {
    @StateObject private var session = TouchProfilingSessionModel()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isIntendedFieldFocused: Bool

    private var palette: ProfilingKeyboardPalette {
        ProfilingKeyboardPalette(colorScheme: colorScheme)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Upper scrollable/flexible diagnostic area
                VStack(spacing: 8) {
                    recordingControlBar
                    intendedTextRow
                    liveOutputCard
                    if session.summary.totalTaps > 0 || session.showRedDotOverlay {
                        summaryBannerCard
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 6)

                Spacer(minLength: 2)

                // Exact full-width 270 pt Gboard keyboard (zero outer horizontal margin so width == system keyboard)
                ProfilingEmbeddedKeyboardView(
                    session: session,
                    palette: palette
                )
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("觸控落點分析")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text("模型 \(session.activeModelVariant.displayTag)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                        .accessibilityIdentifier("profilingActiveModelBadge")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        session.teardown()
                        dismiss()
                    }
                    .accessibilityIdentifier("profilingDoneButton")
                }
            }
            .onAppear {
                session.syncSettingsFromApp()
            }
            .onDisappear {
                session.teardown()
            }
        }
    }

    // MARK: - Controls & Privacy Notice

    private var recordingControlBar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Button {
                    isIntendedFieldFocused = false
                    session.toggleRecording()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: session.isRecording ? "stop.circle.fill" : "record.circle")
                            .font(.subheadline.weight(.bold))
                        Text(session.isRecording ? "停止錄製（\(session.eventCount)）" : "開始錄製")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .tint(session.isRecording ? .red : .accentColor)
                .accessibilityIdentifier("profilingRecordToggleButton")

                Button {
                    session.showRedDotOverlay.toggle()
                } label: {
                    Label(session.showRedDotOverlay ? "隱藏紅點" : "紅點疊圖", systemImage: "scope")
                        .font(.caption.weight(.semibold))
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .tint(session.showRedDotOverlay ? .red : .secondary)
                .disabled(session.overlayDots.isEmpty)
                .accessibilityIdentifier("profilingOverlayToggleButton")

                Button(role: .destructive) {
                    session.clearAll()
                } label: {
                    Label("清除", systemImage: "trash")
                        .font(.caption.weight(.semibold))
                        .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .disabled(session.eventCount == 0 && session.committedText.isEmpty && session.markedText.isEmpty)
                .accessibilityIdentifier("profilingClearButton")
            }

            HStack(spacing: 6) {
                Image(systemName: "lock.shield")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("僅記錄你在此測試區手動錄製的觸控與解碼資料，系統鍵盤絕不記錄")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Optional Intended Text Note Field

    private var intendedTextRow: some View {
        HStack(spacing: 8) {
            Text("原意")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("我原本想打（選填，匯出時附在報告裡）", text: $session.intendedText)
                .font(.caption)
                .textFieldStyle(.plain)
                .submitLabel(.done)
                .focused($isIntendedFieldFocused)
                .accessibilityIdentifier("profilingIntendedTextField")
            if !session.intendedText.isEmpty {
                Button {
                    session.intendedText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            if isIntendedFieldFocused {
                Button("收起") {
                    isIntendedFieldFocused = false
                }
                .font(.caption.weight(.semibold))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Live Blind-Typing Output & Composing Buffer

    private var liveOutputCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("盲打結果")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                if !session.composingDisplayBuffer.isEmpty {
                    Text(session.composingDisplayBuffer)
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                        .lineLimit(1)
                        .accessibilityIdentifier("profilingComposingBufferLabel")
                }
                Spacer()
                if session.lastLatencyMs > 0 {
                    Text(String(format: "%.0f ms", session.lastLatencyMs))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if !session.committedText.isEmpty || !session.markedText.isEmpty {
                    Button("清字") {
                        session.clearTextOnly()
                    }
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }

            ScrollView(.vertical, showsIndicators: true) {
                Group {
                    if session.committedText.isEmpty && session.markedText.isEmpty {
                        Text("點上方「開始錄製」後，直接用下方鍵盤自然盲打中文、中英混打或英文句子…")
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                    } else {
                        (Text(session.committedText)
                            + Text(session.markedText)
                                .foregroundColor(.accentColor)
                                .underline())
                            .font(.body)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("profilingOutputText")
            }
            .frame(minHeight: 48, maxHeight: session.summary.totalTaps > 0 ? 78 : 130)
        }
        .padding(10)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Compact Single-Screenshot Summary Banner & One-Tap Export

    private var summaryBannerCard: some View {
        let s = session.summary
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("點擊 \(s.totalTaps)")
                    .font(.caption.weight(.bold).monospacedDigit())
                Text("· 退格 \(s.backspaceCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(s.backspaceCount > 0 ? .orange : .secondary)
                Text("· 平均偏移")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("dx \(TouchProfilingRecorder.signedPt(s.meanDxPt)), dy \(TouchProfilingRecorder.signedPt(s.meanDyPt)) pt")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.red)
                Spacer(minLength: 0)
            }
            .accessibilityIdentifier("profilingSummaryBanner")

            if !s.topOffCenterKeys.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        Text("Top5偏鍵")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(s.topOffCenterKeys) { item in
                            Text("\(item.displayLabel) \(TouchProfilingRecorder.signedPt(item.meanDxPt)),\(TouchProfilingRecorder.signedPt(item.meanDyPt))")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.red.opacity(0.11), in: Capsule())
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                if session.showRedDotOverlay {
                    HStack(spacing: 6) {
                        Label("落點", systemImage: "circle.fill")
                            .foregroundStyle(.red)
                        Label("≥10pt", systemImage: "target")
                            .foregroundStyle(.orange)
                        Label("隨即退格", systemImage: "circle")
                            .foregroundStyle(.orange)
                    }
                    .font(.system(size: 10, weight: .medium))
                }

                Spacer(minLength: 4)

                if !session.isRecording, let fileURL = session.exportFileURL {
                    ShareLink(item: fileURL) {
                        Label("匯出完整 JSON", systemImage: "square.and.arrow.up")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .accessibilityIdentifier("profilingExportJSONButton")
                }

                if s.totalTaps > 0 {
                    Button {
                        session.copyDiagnosticSummary()
                    } label: {
                        Label(session.copiedSummary ? "已複製" : "複製文字摘要", systemImage: session.copiedSummary ? "checkmark" : "doc.on.doc")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityIdentifier("profilingCopySummaryButton")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Embedded Exact-Geometry Keyboard & Red-Dot Overlay

private struct ProfilingKeyboardPalette {
    let colorScheme: ColorScheme

    var canvas: Color {
        colorScheme == .dark
            ? Color(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255)
            : Color(red: 0xEC / 255, green: 0xEF / 255, blue: 0xF1 / 255)
    }

    var keyBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x54 / 255, green: 0x54 / 255, blue: 0x56 / 255)
            : Color.white
    }

    var keyPressedBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x6C / 255, green: 0x6C / 255, blue: 0x70 / 255)
            : Color(red: 0xDC / 255, green: 0xE1 / 255, blue: 0xE6 / 255)
    }

    var functionalKey: Color {
        colorScheme == .dark
            ? Color(red: 0x34 / 255, green: 0x34 / 255, blue: 0x36 / 255)
            : Color(red: 0xCF / 255, green: 0xD8 / 255, blue: 0xDC / 255)
    }

    var functionalKeyPressed: Color {
        colorScheme == .dark
            ? Color(red: 0x54 / 255, green: 0x54 / 255, blue: 0x56 / 255)
            : Color(red: 0xB8 / 255, green: 0xC4 / 255, blue: 0xCA / 255)
    }

    var returnKey: Color {
        colorScheme == .dark
            ? Color(red: 0x8A / 255, green: 0xB4 / 255, blue: 0xF8 / 255)
            : Color(red: 0x1A / 255, green: 0x73 / 255, blue: 0xE8 / 255)
    }

    var returnKeyForeground: Color {
        colorScheme == .dark
            ? Color(red: 0x11 / 255, green: 0x13 / 255, blue: 0x17 / 255)
            : Color.white
    }

    var keyShadow: Color {
        colorScheme == .dark ? Color.black.opacity(0.6) : Color.black.opacity(0.22)
    }

    var pillBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x2A / 255, green: 0x2D / 255, blue: 0x33 / 255)
            : Color.white.opacity(0.92)
    }

    var accentForeground: Color {
        colorScheme == .dark
            ? Color(red: 0x8A / 255, green: 0xB4 / 255, blue: 0xF8 / 255)
            : Color(red: 0x1A / 255, green: 0x73 / 255, blue: 0xE8 / 255)
    }

    var zhuyinPrimary: Color {
        colorScheme == .dark
            ? Color.white
            : Color(red: 0x11 / 255, green: 0x18 / 255, blue: 0x27 / 255)
    }

    var englishAccent: Color {
        colorScheme == .dark
            ? Color(red: 0x7C / 255, green: 0xC4 / 255, blue: 0xFF / 255)
            : Color(red: 0x1A / 255, green: 0x6F / 255, blue: 0xE0 / 255)
    }

    var mutedHint: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.6)
            : Color(red: 0x4B / 255, green: 0x55 / 255, blue: 0x63 / 255).opacity(0.55)
    }

    var englishLeadPillBackground: Color {
        colorScheme == .dark
            ? Color(red: 0x7C / 255, green: 0xC4 / 255, blue: 0xFF / 255).opacity(0.22)
            : Color(red: 0x1A / 255, green: 0x6F / 255, blue: 0xE0 / 255).opacity(0.15)
    }

    var englishLeadPillBorder: Color {
        colorScheme == .dark
            ? Color(red: 0x7C / 255, green: 0xC4 / 255, blue: 0xFF / 255).opacity(0.65)
            : Color(red: 0x1A / 255, green: 0x6F / 255, blue: 0xE0 / 255).opacity(0.55)
    }
}

private struct ProfilingEmbeddedKeyboardView: View {
    @ObservedObject var session: TouchProfilingSessionModel
    let palette: ProfilingKeyboardPalette

    var body: some View {
        VStack(spacing: 0) {
            candidateAndModeBar
            Group {
                switch session.keyboardMode {
                case .zh:
                    ProfilingZhuyinBoard(session: session, palette: palette)
                case .en:
                    ProfilingEnglishBoard(session: session, palette: palette)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: GboardKeyboardMetrics.height)
        .background(palette.canvas)
    }

    private var candidateAndModeBar: some View {
        HStack(spacing: 6) {
            if !session.candidates.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(session.candidates.prefix(8).enumerated()), id: \.offset) { index, candidate in
                            Button {
                                session.selectCandidate(snapshotIndex: index, text: candidate)
                            } label: {
                                Text(candidate)
                                    .font(.system(size: 16, weight: index == 0 ? .semibold : .regular))
                                    .foregroundStyle(index == 0 ? palette.accentForeground : .primary)
                                    .padding(.horizontal, 11)
                                    .frame(height: 32)
                                    .background(
                                        index == 0 ? palette.accentForeground.opacity(0.14) : palette.pillBackground,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("profiling-candidate-\(index)")
                        }
                    }
                    .padding(.vertical, 4)
                }
            } else {
                HStack(spacing: 5) {
                    Circle()
                        .fill(session.isRecording ? Color.red : Color.green)
                        .frame(width: 6, height: 6)
                    Text(session.isRecording
                         ? "錄製中 · \(session.keyboardMode.displayName) · \(session.activeModelVariant.displayTag)"
                         : "Taipo \(session.activeModelVariant.displayTag) · \(session.keyboardMode.displayName)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(palette.pillBackground, in: Capsule())

                Spacer(minLength: 4)
            }

            // Exact top-right `EN / 注` switch matching TaipoKeyboard dimensions
            let onEnglish = session.keyboardMode == .en
            Button {
                session.toggleMode()
            } label: {
                Text(onEnglish ? "注" : "EN")
                    .font(.system(size: onEnglish ? 15 : 13.5, weight: .semibold))
                    .foregroundStyle(onEnglish ? palette.zhuyinPrimary : palette.englishAccent)
                    .frame(
                        width: GboardKeyboardMetrics.topRightLanguageSwitchWidth,
                        height: GboardKeyboardMetrics.topRightLanguageSwitchHeight
                    )
                    .background(
                        onEnglish ? palette.pillBackground : palette.englishLeadPillBackground,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            onEnglish ? Color.primary.opacity(0.14) : palette.englishLeadPillBorder,
                            lineWidth: 0.9
                        )
                    )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("profilingModeSwitchButton")
        }
        .padding(.horizontal, 6)
        .frame(height: GboardKeyboardMetrics.candidateBarHeight)
    }
}

private struct ProfilingZhuyinBoard: View {
    @ObservedObject var session: TouchProfilingSessionModel
    let palette: ProfilingKeyboardPalette

    @State private var activeResolution: TouchResolution?
    @State private var isBackspacePressed = false
    @StateObject private var flusher = ProfilingRolloverFlusher()

    private let keySpacing = GboardKeyboardMetrics.keySpacing
    private let rowSpacing = GboardKeyboardMetrics.rowSpacing
    private let keyHeight = GboardKeyboardMetrics.keyHeight

    var body: some View {
        GeometryReader { geo in
            let usableWidth = GboardKeyboardMetrics.usableWidth(forKeyboardWidth: geo.size.width)
            let unitWidth = GboardKeyboardMetrics.unitKeyWidth(forKeyboardWidth: geo.size.width)
            let pitch = GboardKeyboardMetrics.columnPitch(forKeyboardWidth: geo.size.width)
            let fourRowHeight = GboardKeyboardMetrics.fourRowGridHeight
            let row5 = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: geo.size.width, showGlobe: false)
            let keyGeometries = TouchProfilingKeyboardGeometry.zhuyinKeys(forKeyboardWidth: geo.size.width)
            let backspaceFrame = TouchProfilingKeyboardGeometry.zhuyinBackspaceFrame(forKeyboardWidth: geo.size.width)

            VStack(spacing: rowSpacing) {
                VStack(spacing: rowSpacing) {
                    zhuyinRow(KeyboardLayout.rows[0], unitWidth: unitWidth)

                    HStack(spacing: 0) {
                        Spacer(minLength: 0).frame(width: pitch * GboardKeyboardMetrics.row2LeadingPitchFraction)
                        zhuyinRow(KeyboardLayout.rows[1], unitWidth: unitWidth)
                        Spacer(minLength: 0).frame(width: pitch * GboardKeyboardMetrics.row2TrailingPitchFraction)
                    }

                    HStack(spacing: 0) {
                        Spacer(minLength: 0).frame(width: pitch * GboardKeyboardMetrics.row3LeadingPitchFraction)
                        zhuyinRow(KeyboardLayout.rows[2], unitWidth: unitWidth)
                        Spacer(minLength: 0).frame(width: pitch * GboardKeyboardMetrics.row3TrailingPitchFraction)
                    }

                    HStack(spacing: keySpacing) {
                        ForEach(KeyboardLayout.rows[3], id: \.self) { ch in
                            zhuyinKeyCap(ch, unitWidth: unitWidth)
                        }
                        Image(systemName: "delete.left")
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .frame(width: unitWidth, height: keyHeight)
                            .background(
                                isBackspacePressed ? palette.functionalKeyPressed : palette.functionalKey,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                }
                .allowsHitTesting(false)
                .frame(width: usableWidth, height: fourRowHeight, alignment: .topLeading)
                .overlay {
                    ProfilingMultiTouchCaptureView(
                        backspaceFrame: backspaceFrame,
                        flusher: flusher,
                        resolveChar: { x, y in
                            session.resolveZhuyinTouch(
                                x: x,
                                y: y,
                                keys: keyGeometries,
                                keyboardWidth: Double(usableWidth)
                            )
                        },
                        onCommitChar: { resolved in
                            session.commitResolvedZhuyinTouch(
                                resolved,
                                gridWidth: Double(usableWidth),
                                gridHeight: Double(fourRowHeight)
                            )
                        },
                        onBackspace: {
                            session.pressBackspace()
                        },
                        onHighlightChange: { resolved in
                            activeResolution = resolved
                        },
                        onBackspacePressedChange: { pressed in
                            isBackspacePressed = pressed
                        }
                    )
                    .frame(width: usableWidth, height: fourRowHeight)
                }
                .overlay {
                    if session.showRedDotOverlay {
                        TouchRedDotOverlayCanvas(dots: session.activeModeOverlayDots)
                            .frame(width: usableWidth, height: fourRowHeight)
                    }
                }

                // Row 5 matching GboardKeyboardMetrics.row5Layout(showGlobe: false)
                HStack(spacing: row5.spacing) {
                    Button {
                        flusher.flushPendingCharTouches()
                        session.toggleMode()
                    } label: {
                        Text("EN")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(palette.englishAccent)
                            .frame(width: row5.symbolsWidth, height: keyHeight)
                            .background(palette.functionalKey, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)

                    Button {
                        flusher.flushPendingCharTouches()
                        session.pressPunctuation("，")
                    } label: {
                        Text("，")
                            .font(.system(size: 18))
                            .foregroundStyle(.primary)
                            .frame(width: row5.commaWidth, height: keyHeight)
                            .background(palette.keyBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)

                    Button {
                        flusher.flushPendingCharTouches()
                        session.pressSpace()
                    } label: {
                        HStack(spacing: 3) {
                            Text("空白")
                                .font(.system(size: 14, weight: .regular))
                            Text("ˉ")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .frame(height: keyHeight)
                        .background(palette.keyBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)

                    Button {
                        flusher.flushPendingCharTouches()
                        session.pressPunctuation("。")
                    } label: {
                        Text("。")
                            .font(.system(size: 18))
                            .foregroundStyle(.primary)
                            .frame(width: row5.periodWidth, height: keyHeight)
                            .background(palette.keyBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)

                    Button {
                        flusher.flushPendingCharTouches()
                        session.pressEnter()
                    } label: {
                        Text(session.isComposing ? "送出" : "↵")
                            .font(.system(size: session.isComposing ? 14 : 18, weight: .semibold))
                            .foregroundStyle(palette.returnKeyForeground)
                            .frame(width: row5.returnWidth, height: keyHeight)
                            .background(palette.returnKey, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, GboardKeyboardMetrics.horizontalPadding)
            .padding(.top, GboardKeyboardMetrics.topPadding)
            .padding(.bottom, GboardKeyboardMetrics.bottomPadding)
            .onAppear {
                session.updateMeasuredKeyboardWidth(geo.size.width)
            }
            .onChange(of: geo.size.width) { _, newWidth in
                session.updateMeasuredKeyboardWidth(newWidth)
            }
        }
    }

    private func zhuyinRow(_ chars: [Character], unitWidth: CGFloat) -> some View {
        HStack(spacing: keySpacing) {
            ForEach(chars, id: \.self) { ch in
                zhuyinKeyCap(ch, unitWidth: unitWidth)
            }
        }
    }

    private func zhuyinKeyCap(_ ch: Character, unitWidth: CGFloat) -> some View {
        let isPressed = activeResolution?.key == ch
        let isLetter = ch.isASCII && ch.isLetter
        let zh = Layout.zhuyinSymbol(for: ch) ?? String(ch)
        let hasHoming = session.homingHapticsEnabled && IOSKeyboardHomingKey.isHomingKey(ch)

        return ZStack {
            Text(zh)
                .font(.system(size: 18.5, weight: .semibold))
                .foregroundStyle(palette.zhuyinPrimary)
                .minimumScaleFactor(0.75)
                .lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(.leading, 3.5)
                .padding(.bottom, 3)

            Text(isLetter ? String(ch).uppercased() : String(ch))
                .font(isLetter ? .system(size: 11.5, weight: .bold) : .system(size: 9.5, weight: .regular, design: .rounded))
                .foregroundStyle(isLetter ? palette.englishAccent : palette.mutedHint)
                .minimumScaleFactor(0.75)
                .lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .padding(.top, 2)
                .padding(.trailing, 2.5)
        }
        .frame(width: unitWidth, height: keyHeight)
        .background(
            isPressed ? palette.keyPressedBackground : palette.keyBackground,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
        .overlay(alignment: .bottom) {
            if hasHoming {
                Capsule()
                    .fill(palette.zhuyinPrimary.opacity(0.45))
                    .frame(width: 10, height: 1.5)
                    .padding(.bottom, 1.5)
            }
        }
    }
}

private struct ProfilingEnglishBoard: View {
    @ObservedObject var session: TouchProfilingSessionModel
    let palette: ProfilingKeyboardPalette

    @State private var activeResolution: TouchResolution?
    @State private var isBackspacePressed = false
    @State private var isShiftPressed = false
    @StateObject private var flusher = ProfilingRolloverFlusher()

    private let keySpacing = GboardKeyboardMetrics.englishKeySpacing
    private let rowSpacing = GboardKeyboardMetrics.englishRowSpacing
    private let keyHeight = GboardKeyboardMetrics.englishKeyHeight
    private let modifierGap = GboardKeyboardMetrics.englishModifierGap

    private var isUppercase: Bool { session.shiftState != .off }

    private static let digitHints: [Character: String] = [
        "q": "1", "w": "2", "e": "3", "r": "4", "t": "5", "y": "6", "u": "7", "i": "8", "o": "9", "p": "0",
    ]

    var body: some View {
        GeometryReader { geo in
            let usableWidth = GboardKeyboardMetrics.usableWidth(forKeyboardWidth: geo.size.width)
            let unitWidth = GboardKeyboardMetrics.englishUnitKeyWidth(forKeyboardWidth: geo.size.width)
            let homeRowInset = GboardKeyboardMetrics.englishHomeRowInset(forKeyboardWidth: geo.size.width)
            let modifierWidth = GboardKeyboardMetrics.englishModifierWidth(forKeyboardWidth: geo.size.width)
            let letterGridHeight = GboardKeyboardMetrics.englishThreeRowGridHeight
            let keyGeometries = TouchProfilingKeyboardGeometry.englishKeys(forKeyboardWidth: geo.size.width)
            let shiftFrame = TouchProfilingKeyboardGeometry.englishShiftFrame(forKeyboardWidth: geo.size.width)
            let backspaceFrame = TouchProfilingKeyboardGeometry.englishBackspaceFrame(forKeyboardWidth: geo.size.width)
            let row5 = GboardKeyboardMetrics.englishRow5Layout(forKeyboardWidth: geo.size.width, showGlobe: false)

            VStack(spacing: rowSpacing) {
                VStack(spacing: rowSpacing) {
                    HStack(spacing: keySpacing) {
                        ForEach(GboardEnglishGeometry.rows[0], id: \.self) { ch in
                            englishKeyCap(ch, unitWidth: unitWidth, digitHint: Self.digitHints[ch])
                        }
                    }

                    HStack(spacing: 0) {
                        Spacer(minLength: 0).frame(width: homeRowInset)
                        HStack(spacing: keySpacing) {
                            ForEach(GboardEnglishGeometry.rows[1], id: \.self) { ch in
                                englishKeyCap(ch, unitWidth: unitWidth)
                            }
                        }
                        Spacer(minLength: 0).frame(width: homeRowInset)
                    }

                    HStack(spacing: 0) {
                        shiftCap(width: modifierWidth)
                        Spacer(minLength: 0).frame(width: modifierGap)
                        HStack(spacing: keySpacing) {
                            ForEach(GboardEnglishGeometry.rows[2], id: \.self) { ch in
                                englishKeyCap(ch, unitWidth: unitWidth)
                            }
                        }
                        Spacer(minLength: 0).frame(width: modifierGap)
                        Image(systemName: "delete.left")
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .frame(width: modifierWidth, height: keyHeight)
                            .background(
                                isBackspacePressed ? palette.functionalKeyPressed : palette.functionalKey,
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                }
                .allowsHitTesting(false)
                .frame(width: usableWidth, height: letterGridHeight, alignment: .topLeading)
                .overlay {
                    ProfilingMultiTouchCaptureView(
                        backspaceFrame: backspaceFrame,
                        shiftFrame: shiftFrame,
                        flusher: flusher,
                        resolveChar: { x, y in
                            session.resolveEnglishTouch(
                                x: x,
                                y: y,
                                keys: keyGeometries,
                                keyboardWidth: Double(usableWidth)
                            )
                        },
                        onCommitChar: { resolved in
                            session.commitResolvedEnglishTouch(
                                resolved,
                                gridWidth: Double(usableWidth),
                                gridHeight: Double(letterGridHeight)
                            )
                        },
                        onBackspace: {
                            session.pressBackspace()
                        },
                        onShift: {
                            session.tapShift()
                        },
                        onHighlightChange: { resolved in
                            activeResolution = resolved
                        },
                        onBackspacePressedChange: { pressed in
                            isBackspacePressed = pressed
                        },
                        onShiftPressedChange: { pressed in
                            isShiftPressed = pressed
                        }
                    )
                    .frame(width: usableWidth, height: letterGridHeight)
                }
                .overlay {
                    if session.showRedDotOverlay {
                        TouchRedDotOverlayCanvas(dots: session.activeModeOverlayDots)
                            .frame(width: usableWidth, height: letterGridHeight)
                    }
                }

                // Row 4 matching GboardKeyboardMetrics.englishRow5Layout(showGlobe: false)
                HStack(spacing: row5.spacing) {
                    Button {
                        flusher.flushPendingCharTouches()
                        session.toggleMode()
                    } label: {
                        Text("注")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(palette.zhuyinPrimary)
                            .frame(width: row5.symbolsWidth, height: keyHeight)
                            .background(palette.functionalKey, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)

                    Button {
                        flusher.flushPendingCharTouches()
                        session.pressPunctuation(",")
                    } label: {
                        Text(",")
                            .font(.system(size: 20))
                            .foregroundStyle(.primary)
                            .frame(width: row5.commaWidth, height: keyHeight)
                            .background(palette.keyBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)

                    Button {
                        flusher.flushPendingCharTouches()
                        session.pressSpace()
                    } label: {
                        Text("space")
                            .font(.system(size: 14, weight: .regular))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity)
                            .frame(height: keyHeight)
                            .background(palette.keyBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)

                    Button {
                        flusher.flushPendingCharTouches()
                        session.pressPunctuation(".")
                    } label: {
                        Text(".")
                            .font(.system(size: 20))
                            .foregroundStyle(.primary)
                            .frame(width: row5.periodWidth, height: keyHeight)
                            .background(palette.keyBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)

                    Button {
                        flusher.flushPendingCharTouches()
                        session.pressEnter()
                    } label: {
                        Text(session.isEnglishComposing ? "送出" : "↵")
                            .font(.system(size: session.isEnglishComposing ? 14 : 18, weight: .semibold))
                            .foregroundStyle(palette.returnKeyForeground)
                            .frame(width: row5.returnWidth, height: keyHeight)
                            .background(palette.returnKey, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, GboardKeyboardMetrics.englishHorizontalPadding)
            .padding(.top, GboardKeyboardMetrics.englishTopPadding)
            .padding(.bottom, GboardKeyboardMetrics.englishBottomPadding)
            .onAppear {
                session.updateMeasuredKeyboardWidth(geo.size.width)
            }
            .onChange(of: geo.size.width) { _, newWidth in
                session.updateMeasuredKeyboardWidth(newWidth)
            }
        }
    }

    private func shiftCap(width: CGFloat) -> some View {
        let iconName: String
        switch session.shiftState {
        case .off: iconName = "shift"
        case .once: iconName = "shift.fill"
        case .capsLock: iconName = "capslock.fill"
        }
        let bg: Color = isShiftPressed
            ? (session.shiftState == .off ? palette.functionalKeyPressed : palette.keyPressedBackground)
            : (session.shiftState == .off ? palette.functionalKey : palette.keyBackground)
        return Image(systemName: iconName)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(session.shiftState == .off ? .primary : palette.accentForeground)
            .frame(width: width, height: keyHeight)
            .background(bg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
    }

    private func englishKeyCap(_ ch: Character, unitWidth: CGFloat, digitHint: String? = nil) -> some View {
        let isPressed = activeResolution?.key == ch
        let display = isUppercase ? String(ch).uppercased() : String(ch)
        let hasHoming = session.homingHapticsEnabled && IOSKeyboardHomingKey.isHomingKey(ch)

        return Text(display)
            .font(.system(size: 22, weight: .regular))
            .foregroundStyle(.primary)
            .minimumScaleFactor(0.75)
            .lineLimit(1)
            .frame(width: unitWidth, height: keyHeight)
            .background(
                isPressed ? palette.keyPressedBackground : palette.keyBackground,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .shadow(color: palette.keyShadow, radius: 0.5, x: 0, y: 1)
            .overlay(alignment: .topTrailing) {
                if let digitHint {
                    Text(digitHint)
                        .font(.system(size: 9.5, weight: .regular))
                        .foregroundStyle(palette.mutedHint)
                        .padding(.top, 2.5)
                        .padding(.trailing, 3)
                }
            }
            .overlay(alignment: .bottom) {
                if hasHoming {
                    Capsule()
                        .fill(Color.primary.opacity(0.38))
                        .frame(width: 10, height: 1.5)
                        .padding(.bottom, 3)
                }
            }
    }
}

// MARK: - Red-Dot Overlay Canvas

/// Draws every recorded tap's exact touch point, thin drift vector to assigned key center,
/// amber halo for off-center taps (`>= 10 pt`), and hollow ring for backspace-retyped taps.
private struct TouchRedDotOverlayCanvas: View {
    let dots: [TouchOverlayDot]

    var body: some View {
        Canvas { context, _ in
            for dot in dots {
                let touch = CGPoint(x: dot.touchPt.x, y: dot.touchPt.y)
                let center = CGPoint(x: dot.keyCenterPt.x, y: dot.keyCenterPt.y)

                // Thin line connecting touch coordinate to assigned key center
                var line = Path()
                line.move(to: center)
                line.addLine(to: touch)
                let lineColor: Color = dot.followedByBackspace
                    ? Color.orange.opacity(0.85)
                    : (dot.isFarFromCenter ? Color.orange.opacity(0.72) : Color.red.opacity(0.55))
                context.stroke(line, with: .color(lineColor), lineWidth: dot.followedByBackspace ? 1.4 : 1.0)

                // Subtle key-center anchor dot
                let centerDot = CGRect(x: center.x - 1.5, y: center.y - 1.5, width: 3.0, height: 3.0)
                context.fill(Path(ellipseIn: centerDot), with: .color(Color.blue.opacity(0.45)))

                if dot.followedByBackspace {
                    // Hollow amber ring + tiny inner red dot for taps followed by backspace
                    let ring = CGRect(x: touch.x - 5.0, y: touch.y - 5.0, width: 10.0, height: 10.0)
                    context.stroke(Path(ellipseIn: ring), with: .color(Color.orange), lineWidth: 2.0)
                    let inner = CGRect(x: touch.x - 1.8, y: touch.y - 1.8, width: 3.6, height: 3.6)
                    context.fill(Path(ellipseIn: inner), with: .color(Color.red.opacity(0.75)))
                } else if dot.isFarFromCenter {
                    // Vivid red dot with amber ring for off-center taps (>= 10 pt)
                    let outer = CGRect(x: touch.x - 5.5, y: touch.y - 5.5, width: 11.0, height: 11.0)
                    context.stroke(Path(ellipseIn: outer), with: .color(Color.orange), lineWidth: 1.5)
                    let fill = CGRect(x: touch.x - 3.5, y: touch.y - 3.5, width: 7.0, height: 7.0)
                    context.fill(Path(ellipseIn: fill), with: .color(Color.red.opacity(0.78)))
                } else {
                    // Semi-transparent vivid red dot at exact touch landing coordinate
                    let fill = CGRect(x: touch.x - 3.5, y: touch.y - 3.5, width: 7.0, height: 7.0)
                    context.fill(Path(ellipseIn: fill), with: .color(Color.red.opacity(0.68)))
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Main-App Multi-Touch Rollover Capture (Mirrors MultiTouchKeyGrid.swift)

@MainActor
private final class ProfilingRolloverFlusher: ObservableObject {
    weak var captureView: ProfilingMultiTouchCaptureUIView?

    func flushPendingCharTouches() {
        captureView?.flushPendingCharTouches()
    }
}

private struct ProfilingMultiTouchCaptureView: UIViewRepresentable {
    let backspaceFrame: PanelRect
    var shiftFrame: PanelRect? = nil
    var flusher: ProfilingRolloverFlusher? = nil
    let resolveChar: (Double, Double) -> TouchResolution?
    let onCommitChar: (TouchResolution) -> Void
    let onBackspace: () -> Void
    var onShift: () -> Void = {}
    let onHighlightChange: (TouchResolution?) -> Void
    let onBackspacePressedChange: (Bool) -> Void
    var onShiftPressedChange: (Bool) -> Void = { _ in }

    func makeUIView(context: Context) -> ProfilingMultiTouchCaptureUIView {
        let view = ProfilingMultiTouchCaptureUIView()
        applyConfig(to: view)
        flusher?.captureView = view
        return view
    }

    func updateUIView(_ uiView: ProfilingMultiTouchCaptureUIView, context: Context) {
        applyConfig(to: uiView)
        flusher?.captureView = uiView
    }

    private func applyConfig(to view: ProfilingMultiTouchCaptureUIView) {
        view.backspaceFrame = backspaceFrame
        view.shiftFrame = shiftFrame
        view.resolveChar = resolveChar
        view.onCommitChar = onCommitChar
        view.onBackspace = onBackspace
        view.onShift = onShift
        view.onHighlightChange = onHighlightChange
        view.onBackspacePressedChange = onBackspacePressedChange
        view.onShiftPressedChange = onShiftPressedChange
    }
}

private final class ProfilingMultiTouchCaptureUIView: UIView {
    var backspaceFrame = PanelRect(x: 0, y: 0, width: 0, height: 0)
    var shiftFrame: PanelRect?
    var resolveChar: ((Double, Double) -> TouchResolution?)?
    var onCommitChar: ((TouchResolution) -> Void)?
    var onBackspace: (() -> Void)?
    var onShift: (() -> Void)?
    var onHighlightChange: ((TouchResolution?) -> Void)?
    var onBackspacePressedChange: ((Bool) -> Void)?
    var onShiftPressedChange: ((Bool) -> Void)?

    private var tracker = MultiTouchRolloverTracker()
    private var lastHighlightedChar: TouchResolution?
    private var lastBackspacePressed = false
    private var lastShiftPressed = false
    private var backspaceDelayWork: DispatchWorkItem?
    private var backspaceRepeatTimer: Timer?

    private static let backspaceRepeatDelay: TimeInterval = 0.35
    private static let backspaceRepeatInterval: TimeInterval = 0.085
    private static let dragMargin: Double = 28.0

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    deinit {
        backspaceDelayWork?.cancel()
        backspaceRepeatTimer?.invalidate()
    }

    private func configure() {
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, bounds.contains(point) else {
            return nil
        }
        return self
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            apply(tracker.reset())
        }
    }

    func flushPendingCharTouches() {
        guard tracker.hasUncommittedCharTouch else { return }
        apply(tracker.commitPendingCharTouches())
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in sortedTouches(touches) {
            let pt = touch.location(in: self)
            let x = Double(pt.x)
            let y = Double(pt.y)
            let id = touchID(for: touch)

            if hitsBackspace(x: x, y: y) {
                apply(tracker.touchBegan(id: id, kind: .backspace))
            } else if hitsShift(x: x, y: y) {
                apply(tracker.touchBegan(id: id, kind: .shift))
            } else {
                if tracker.hasUncommittedCharTouch {
                    apply(tracker.commitPendingCharTouches())
                }
                if let resolution = resolveChar?(x, y) {
                    apply(tracker.touchBegan(id: id, kind: .char(resolution)))
                }
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = touchID(for: touch)
            guard tracker.isUncommittedCharTouch(id: id) else { continue }
            let pt = touch.location(in: self)
            let x = Double(pt.x)
            let y = Double(pt.y)
            if isWithinDragBounds(x: x, y: y) {
                apply(tracker.touchMoved(id: id, resolution: resolveChar?(x, y)))
            } else {
                apply(tracker.touchMoved(id: id, resolution: nil))
            }
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in sortedTouches(touches) {
            let id = touchID(for: touch)
            let resolution: TouchResolution?
            if tracker.isUncommittedCharTouch(id: id) {
                let pt = touch.location(in: self)
                let x = Double(pt.x)
                let y = Double(pt.y)
                resolution = isWithinDragBounds(x: x, y: y) ? resolveChar?(x, y) : nil
            } else {
                resolution = nil
            }
            apply(tracker.touchEnded(id: id, resolution: resolution))
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            apply(tracker.touchCancelled(id: touchID(for: touch)))
        }
    }

    private func touchID(for touch: UITouch) -> RolloverTouchID {
        UInt(bitPattern: ObjectIdentifier(touch))
    }

    private func sortedTouches(_ touches: Set<UITouch>) -> [UITouch] {
        guard touches.count > 1 else { return Array(touches) }
        return touches.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            return touchID(for: lhs) < touchID(for: rhs)
        }
    }

    private func hitsBackspace(x: Double, y: Double) -> Bool {
        guard backspaceFrame.width > 0, backspaceFrame.height > 0 else { return false }
        return x >= backspaceFrame.minX && y >= backspaceFrame.minY
    }

    private func hitsShift(x: Double, y: Double) -> Bool {
        guard let shiftFrame, shiftFrame.width > 0, shiftFrame.height > 0 else { return false }
        return x <= shiftFrame.maxX && y >= shiftFrame.minY
    }

    private func isWithinDragBounds(x: Double, y: Double) -> Bool {
        x >= -Self.dragMargin
            && x <= Double(bounds.width) + Self.dragMargin
            && y >= -Self.dragMargin
            && y <= Double(bounds.height) + Self.dragMargin
    }

    private func apply(_ result: RolloverStepResult) {
        for event in result.events {
            switch event {
            case let .commitChar(resolution):
                onCommitChar?(resolution)
            case .backspaceDelete:
                onBackspace?()
            case .startBackspaceRepeat:
                startBackspaceRepeatTimer()
            case .stopBackspaceRepeat:
                stopBackspaceRepeatTimer()
            case .triggerShift:
                onShift?()
            }
        }

        if result.highlightedChar != lastHighlightedChar {
            lastHighlightedChar = result.highlightedChar
            onHighlightChange?(result.highlightedChar)
        }
        if result.isBackspacePressed != lastBackspacePressed {
            lastBackspacePressed = result.isBackspacePressed
            onBackspacePressedChange?(result.isBackspacePressed)
        }
        if result.isShiftPressed != lastShiftPressed {
            lastShiftPressed = result.isShiftPressed
            onShiftPressedChange?(result.isShiftPressed)
        }
    }

    private func startBackspaceRepeatTimer() {
        stopBackspaceRepeatTimer()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.tracker.isBackspacePressed else { return }
            self.backspaceRepeatTimer?.invalidate()
            self.backspaceRepeatTimer = Timer.scheduledTimer(
                withTimeInterval: Self.backspaceRepeatInterval,
                repeats: true
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.tracker.isBackspacePressed else {
                        self?.stopBackspaceRepeatTimer()
                        return
                    }
                    self.onBackspace?()
                }
            }
        }
        backspaceDelayWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.backspaceRepeatDelay, execute: work)
    }

    private func stopBackspaceRepeatTimer() {
        backspaceDelayWork?.cancel()
        backspaceDelayWork = nil
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
    }
}
