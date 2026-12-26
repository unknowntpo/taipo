import MessageUI
import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import UIKit
import UniformTypeIdentifiers

/// Main-app Touch Profiling sandbox (`觸控落點分析`), opened from the main page (Spec 055).
/// The user types with the real Taipo system keyboard; there is no embedded keyboard, so every
/// text field shows exactly one keyboard.
struct TouchProfilingSandboxSheet: View {
    @StateObject private var session: TouchProfilingSessionModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var focusedField: Field?
    @State private var showReportPreview = false

    init(session: TouchProfilingSessionModel? = nil) {
        _session = StateObject(wrappedValue: session ?? TouchProfilingSessionModel())
    }

    /// What `TouchProfilingKeyboardTap` writes, in plain words (Spec 055 Behavior 13, TP15).
    static let recordingNote = "按「開始錄製」後，Taipo 鍵盤會記錄按了哪個鍵、按的位置、時間、注音或英文鍵盤，鍵盤寬度，觸控校準方式，以及觸控次數。"
        + "設計是只記錄這個測試欄，不記錄密碼欄、其他欄位和其他 App。資料存在這支手機，由自己決定寄不寄。"

    private enum Field: Hashable {
        case habit
        case intended
        case test
    }

    var body: some View {
        NavigationStack {
            Form {
                setupSection
                sentenceSection
                recordingSection
                if session.hasResult {
                    resultSection
                } else if session.canClear {
                    leftoverSection
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("觸控落點分析")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text("模型 \(session.activeModelVariant.displayTag)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.settingsAccent.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.settingsAccent)
                        .fixedSize()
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
            .onChange(of: scenePhase) { _, phase in
                session.handleScenePhase(isActive: phase == .active, isBackground: phase == .background)
            }
            .onAppear { session.findLeftoverFiles() }
            .onDisappear {
                session.teardown()
            }
            .sheet(isPresented: $showReportPreview) {
                TouchProfilingReportPreviewSheet(session: session)
            }
        }
    }

    // MARK: Setup

    private var setupSection: some View {
        Section {
            Picker("握法", selection: $session.gripMode) {
                ForEach(TouchProfilingGripMode.allCases) { grip in
                    Text(grip.displayName).tag(grip)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("profilingGripPicker")

            Picker("打字習慣", selection: $session.typingHabit) {
                ForEach(TouchProfilingTypingHabit.allCases) { habit in
                    Text(habit.displayName).tag(Optional(habit))
                }
            }
            .pickerStyle(.segmented)
            .disabled(session.isRecording)
            .accessibilityIdentifier("profilingTypingHabitPicker")

            if session.typingHabit == .custom {
                TextField("打字習慣", text: $session.customTypingHabit, prompt: prompt("請輸入你的打字習慣（例如：單手看鍵＋語音混用）"))
                    .focused($focusedField, equals: .habit)
                    .disabled(session.isRecording)
                    .accessibilityIdentifier("profilingCustomTypingHabitField")
            }
        } header: {
            SettingsCaption("設定")
        } footer: {
            if session.typingHabit == .custom { SettingsCaption("錄製中不能改「打字習慣」，只能在測試欄打字") }
        }
    }

    // MARK: Sentence

    private var sentenceSection: some View {
        Section {
            Picker("句子", selection: Binding(get: { session.textMode }, set: { session.setTextMode($0) })) {
                ForEach(TouchProfilingSessionModel.TextMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .disabled(session.isRecording)
            .accessibilityIdentifier("profilingTextModePicker")

            if session.textMode == .preset {
                let chips = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
                chips {
                    ForEach(TouchProfilingPresets.sentences.indices, id: \.self) { index in
                        Button { session.selectPreset(index) } label: {
                            Text(TouchProfilingPresets.label(at: index))
                                .foregroundStyle(index == session.presetIndex ? Color.white : Color.primary)
                                .frame(minHeight: 30)
                        }
                        .modifier(PresetChipStyle(isSelected: index == session.presetIndex))
                        .accessibilityAddTraits(index == session.presetIndex ? .isSelected : [])
                        .disabled(session.isRecording)
                        .accessibilityIdentifier("profilingPresetChip\(index + 1)")
                    }
                }
                .fullWidthRowDivider()
                Text(session.intendedText)
                    .font(.title3.weight(.semibold))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("profilingPresetSentence")
            } else {
                TextField("原意", text: $session.intendedText, prompt: prompt("原意：我原本想打（選填）"))
                    .focused($focusedField, equals: .intended)
                    .disabled(session.isRecording)
                    .accessibilityIdentifier("profilingIntendedTextField")
            }
        } header: {
            SettingsCaption("要打的句子")
        } footer: {
            SettingsCaption(session.textMode == .preset
                 ? "照著上面的句子，用 Taipo 鍵盤打一次。3 句合起來會用到大千注音的 4 列鍵、聲調鍵和英文。"
                 : "錄製中無法編輯「原意」，避免把它算進落點資料。")
        }
    }

    // MARK: Recording

    private var recordingSection: some View {
        Section {
            Button {
                session.toggleRecording()
                focusedField = session.isRecording ? .test : nil
            } label: {
                Label(
                    session.isRecording ? "停止錄製（\(session.liveTapCount) 次點擊）" : "開始錄製",
                    systemImage: session.isRecording ? "stop.circle.fill" : "record.circle"
                )
                .font(.body.weight(.semibold).monospacedDigit())
                .labelStyle(.titleAndIcon) // a Form gives the icon the accent colour, unreadable on this button
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(session.isRecording ? Color.settingsRecordingButton : Color.settingsPrimaryButton)
            .controlSize(.large)
            .fullWidthRowDivider()
            .accessibilityIdentifier("profilingRecordToggleButton")

            if session.showsKeyboardGuidance {
                Label("請切換至 Taipo 鍵盤並確認已開啟「允許完整取用」", systemImage: "keyboard.badge.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(.settingsWarning)
                    .accessibilityIdentifier("profilingKeyboardGuidance")
            }

            if let error = session.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.settingsDestructive)
            }

            // Not an overlay: at large text sizes the hint makes the field taller instead of being cut.
            ZStack(alignment: .topLeading) {
                if session.testText.isEmpty {
                    Text("按「開始錄製」後，用 Taipo 鍵盤在這裡自然地打字…")
                        .foregroundStyle(.settingsSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextEditor(text: $session.testText)
                    .scrollContentBackground(.hidden)
                    // How the keyboard knows this field (Spec 055 Behavior 15).
                    .textContentType(UITextContentType(rawValue: TouchProfilingField.contentType(id: session.testFieldID)))
                    .frame(minHeight: 110)
                    .focused($focusedField, equals: .test)
                    // The editor insets its text by 5 pt.
                    .padding(.horizontal, -5)
                    .accessibilityLabel("按「開始錄製」後，用 Taipo 鍵盤在這裡自然地打字")
                    .accessibilityIdentifier("profilingTestTextEditor")
                    .id(session.testFieldID) // a new mark is a new field for the keyboard
            }
        } header: {
            SettingsCaption("測試")
        } footer: {
            SettingsCaption(Self.recordingNote)
        }
    }

    // MARK: Result

    private var resultSection: some View {
        let s = session.stats
        return Section {
            TouchProfilingStatsGrid(stats: s)

            ForEach(session.analysis.modes, id: \.self) { mode in
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(mode.displayName)鍵盤落點")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.settingsSecondaryText)
                    TouchProfilingHeatmapView(
                        mode: mode,
                        keyboardWidth: CGFloat(session.analysis.dots(for: mode).last?.keyboardWidthPt ?? 402),
                        dots: session.analysis.dots(for: mode),
                        alignment: session.layoutAlignment
                    )
                }
                .padding(.vertical, 4)
            }

            Button {
                focusedField = nil
                showReportPreview = true
            } label: {
                Label("預覽並寄出報告", systemImage: "envelope")
                    .font(.body.weight(.semibold))
                    .labelStyle(.titleAndIcon)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.settingsPrimaryButton)
            .controlSize(.large)
            .fullWidthRowDivider()
            .accessibilityIdentifier("profilingPreviewReportButton")

            clearRows
        } header: {
            SettingsCaption("結果")
        } footer: {
            if session.hasLeftoverFiles { SettingsCaption(Self.leftoverNote) }
        }
    }

    // MARK: Clear

    static let leftoverNote = "這支手機還有之前留下的觸控測試檔案，按「清除結果」刪除"

    /// No new result, but files of a crash or an older version.
    private var leftoverSection: some View {
        Section {
            clearRows
        } footer: {
            if session.hasLeftoverFiles { SettingsCaption(Self.leftoverNote) }
        }
    }

    @ViewBuilder
    private var clearRows: some View {
        if let clearError = session.clearError {
            Text(clearError)
                .font(.footnote)
                .foregroundStyle(.settingsDestructive)
                .accessibilityIdentifier("profilingClearError")
        }
        ConfirmedButton(
            title: "清除結果", question: "清除結果？", verb: "清除", message: session.clearMessage,
            id: "profilingClearButton") { session.clearResult() }
    }
}

/// The chosen sentence is filled: white on the button colour keeps 4.5:1, accent on its own tint does not.
private struct PresetChipStyle: ViewModifier {
    let isSelected: Bool

    func body(content: Content) -> some View {
        if isSelected {
            content.buttonStyle(.borderedProminent).tint(Color.settingsPrimaryButton)
        } else {
            content.buttonStyle(.bordered).tint(Color.settingsSecondaryText)
        }
    }
}

/// A field's hint, readable on the row background.
private func prompt(_ text: String) -> Text {
    Text(text).foregroundStyle(.settingsSecondaryText)
}

// MARK: - Statistics Grid

private struct TouchProfilingStatsGrid: View {
    let stats: TouchProfilingStats

    var body: some View {
        let sp = TouchProfilingMath.signedPt
        VStack(alignment: .leading, spacing: 6) {
            Text(String(format: "%d 次點擊 · %.1f WPM · dt 中位數 %.0f ms", stats.tapCount, stats.wpm, stats.medianDtMs))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .accessibilityIdentifier("profilingSummaryBanner")
            Text(String(
                format: "偏移 平均 %.1f · 中位數 %.1f · p90 %.1f · 最大 %.1f pt",
                stats.meanDistancePt, stats.medianDistancePt, stats.p90DistancePt, stats.maxDistancePt
            ))
            .font(.caption.monospacedDigit())
            Text("平均方向 dx \(sp(stats.meanDxPt)), dy \(sp(stats.meanDyPt)) pt · ≥10 pt：\(stats.farTapCount) 次")
                .font(.caption.monospacedDigit())
            if !stats.rows.isEmpty {
                Text("各列：" + stats.rows.map { "\($0.label) \(sp($0.meanDxPt)),\(sp($0.meanDyPt))" }.joined(separator: "  "))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.settingsSecondaryText)
            }
            if !stats.zones.isEmpty {
                Text("左中右：" + stats.zones.map { "\($0.label) \(sp($0.meanDxPt)),\(sp($0.meanDyPt))" }.joined(separator: "  "))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.settingsSecondaryText)
            }
            if !stats.topOffCenterKeys.isEmpty {
                Text("Top 5 偏鍵：" + stats.topOffCenterKeys.map {
                    "\($0.displayLabel) \(String(format: "%.1f", $0.meanDistancePt))"
                }.joined(separator: "、"))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.settingsSecondaryText)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Static Red-Dot Heatmap

/// Draws the keys of `mode` at the recorded keyboard width (shared `GboardKeyboardMetrics`) and every
/// tap as a red dot joined to its key center; taps `>= 10 pt` off-center get an orange ring.
struct TouchProfilingHeatmapView: View {
    let mode: TouchProfilingKeyboardMode
    let keyboardWidth: CGFloat
    let dots: [TouchOverlayDot]
    var alignment: IOSZhuyinLayoutAlignment = .standard

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let grid = TouchProfilingKeyboardGeometry.gridSize(for: mode, keyboardWidth: keyboardWidth)
        let keys = TouchProfilingKeyboardGeometry.keys(for: mode, keyboardWidth: keyboardWidth, alignment: alignment)
        let keyFill = Color.settingsKeycap
        let canvasFill = colorScheme == .dark ? Color(white: 0.11) : Color(red: 0.925, green: 0.937, blue: 0.945)

        Canvas { context, size in
            let scale = size.width / max(grid.width, 1)
            context.scaleBy(x: scale, y: scale)
            for key in keys {
                let rect = CGRect(x: key.frame.x, y: key.frame.y, width: key.frame.width, height: key.frame.height)
                context.fill(Path(roundedRect: rect, cornerRadius: 5), with: .color(keyFill))
                let label = TouchProfilingAnalysis.displayLabel(forKey: String(key.char), mode: mode)
                context.draw(
                    Text(label).font(.system(size: 13, weight: .medium)).foregroundColor(.settingsSecondaryText),
                    at: CGPoint(x: rect.midX, y: rect.midY)
                )
            }
            for dot in dots {
                let touch = CGPoint(x: dot.touchPt.x, y: dot.touchPt.y)
                let center = CGPoint(x: dot.keyCenterPt.x, y: dot.keyCenterPt.y)
                var line = Path()
                line.move(to: center)
                line.addLine(to: touch)
                context.stroke(line, with: .color(dot.isFarFromCenter ? .orange.opacity(0.8) : .red.opacity(0.5)), lineWidth: 1)
                context.fill(Path(ellipseIn: CGRect(x: center.x - 1.5, y: center.y - 1.5, width: 3, height: 3)),
                             with: .color(.blue.opacity(0.5)))
                if dot.isFarFromCenter {
                    context.stroke(Path(ellipseIn: CGRect(x: touch.x - 5.5, y: touch.y - 5.5, width: 11, height: 11)),
                                   with: .color(.orange), lineWidth: 1.5)
                }
                context.fill(Path(ellipseIn: CGRect(x: touch.x - 3.5, y: touch.y - 3.5, width: 7, height: 7)),
                             with: .color(.red.opacity(0.72)))
            }
        }
        .aspectRatio(grid.width / max(grid.height, 1), contentMode: .fit)
        .padding(6)
        .background(canvasFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityLabel("\(mode.displayName)鍵盤落點熱圖，\(dots.count) 個點")
        .accessibilityIdentifier("profilingHeatmap-\(mode.rawValue)")
    }
}

// MARK: - Fixed-Template Report Preview & Native Mail

struct TouchProfilingReportPreviewSheet: View {
    @ObservedObject var session: TouchProfilingSessionModel
    @Environment(\.dismiss) private var dismiss
    @State private var export: TouchProfilingSessionModel.Export?
    @State private var exportError: String?
    @State private var mail = TouchProfilingMailState()
    @State private var copied = false
    @State private var shareError: String?

    /// What `TouchProfilingSession` writes, in plain words (Spec 055 Behavior 13, TP15).
    static let attachmentNote = "附檔有每次按了哪個鍵、按的位置和時間，也有觸控校準方式、開始時間、裝置與螢幕、版本、握法、打字習慣、注音鍵排列、觸控次數、錄製停止原因、原意和備註。"

    var body: some View {
        NavigationStack {
            Form {
                if let outcome = mail.outcome {
                    Section {
                        Label(outcome.banner, systemImage: outcome.systemImage)
                            .foregroundStyle(outcome.isFailure ? Color.settingsDestructive : Color.primary)
                            .accessibilityIdentifier("profilingMailOutcomeBanner")
                    }
                }
                Section {
                    TextField("備註", text: $session.userNote, prompt: prompt("例如：右手拿著、走路中打字"), axis: .vertical)
                        .lineLimit(1...4)
                        .accessibilityIdentifier("profilingReportNoteField")
                } header: {
                    SettingsCaption("備註（選填，會出現在內文）")
                }
                if let export {
                    Section {
                        Text(TouchProfilingReport.recipient)
                            .textSelection(.enabled)
                    } header: {
                        SettingsCaption("收件人")
                    }
                    Section {
                        Text(export.report.subject)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                            .accessibilityIdentifier("profilingReportSubject")
                    } header: {
                        SettingsCaption("主旨")
                    }
                    Section {
                        Text(export.report.body)
                            .font(.footnote.monospaced())
                            // Not selectable: the system's Copy goes to nearby devices too (Behavior 16).
                            .accessibilityIdentifier("profilingReportBody")
                    } header: {
                        SettingsCaption("內文")
                    }
                    Section {
                        Label(export.fileName, systemImage: "doc.text")
                            .font(.footnote)
                    } header: {
                        SettingsCaption("附檔")
                    } footer: {
                        SettingsCaption(Self.attachmentNote)
                    }
                    Section {
                        actionButtons(export)
                    } footer: {
                        SettingsCaption("Taipo 不會自動上傳。只有你在郵件 App 按下寄出，報告才會送出。")
                    }
                } else if let exportError {
                    Text(exportError).foregroundStyle(.settingsDestructive)
                }
            }
            .navigationTitle("預覽報告")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") { dismiss() }
                }
            }
            .background(TouchProfilingSharePresenter(share: session.share) { session.shareFinished($0) })
            .onAppear(perform: rebuild)
            .onChange(of: session.userNote) { _, _ in rebuild() }
            .sheet(isPresented: $mail.isPresented) {
                if let export {
                    TouchProfilingMailComposer(
                        subject: export.report.subject,
                        body: export.report.body,
                        attachment: export.jsonData,
                        fileName: export.fileName,
                        onFinish: { result, error in mail.finish(result: result, error: error) }
                    )
                    .ignoresSafeArea()
                }
            }
        }
    }

    @ViewBuilder
    private func actionButtons(_ export: TouchProfilingSessionModel.Export) -> some View {
        if MFMailComposeViewController.canSendMail() {
            Button {
                mail.open()
            } label: {
                Label("一鍵開啟信件寄出", systemImage: "paperplane.fill")
                    .font(.body.weight(.semibold))
                    .labelStyle(.titleAndIcon)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.settingsPrimaryButton)
            .accessibilityIdentifier("profilingOpenMailButton")
        } else {
            Text("這支手機沒有設定郵件帳號，可以改用分享或複製。")
                .font(.footnote)
                .foregroundStyle(.settingsSecondaryText)
            Button {
                do {
                    try session.startSharing(export)
                    shareError = nil
                } catch {
                    shareError = "無法分享：\(error.localizedDescription)"
                }
            } label: {
                Label("分享 JSON 與報告", systemImage: "square.and.arrow.up")
                    .labelStyle(.titleAndIcon)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.settingsPrimaryButton)
            .accessibilityIdentifier("profilingShareReportButton")
            if let shareError {
                Text(shareError)
                    .font(.footnote)
                    .foregroundStyle(.settingsDestructive)
            }
        }
        Button {
            TouchProfilingClipboard.copy("收件人：\(TouchProfilingReport.recipient)\n主旨：\(export.report.subject)\n\n\(export.report.body)")
            copied = true
        } label: {
            Label(copied ? "已複製" : "複製報告文字", systemImage: copied ? "checkmark" : "doc.on.doc")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("profilingCopyReportButton")
        SettingsCaption(TouchProfilingClipboard.note)
    }

    private func rebuild() {
        do {
            export = try session.makeExport()
            exportError = nil
            copied = false
        } catch {
            exportError = "無法產生報告：\(error.localizedDescription)"
        }
    }
}

/// 「複製報告文字」 (Spec 055 Behavior 16). The text holds what the user typed into the form, so iOS is asked to
/// keep it on this iPhone (no Universal Clipboard) and to drop it after `lifetime`.
enum TouchProfilingClipboard {
    static let lifetime: TimeInterval = 600
    static let note = "Taipo 會要求 iOS 把內容只留在這支手機的剪貼簿，10 分鐘後失效"

    static func options(now: Date) -> [UIPasteboard.OptionsKey: Any] {
        [.localOnly: true, .expirationDate: now.addingTimeInterval(lifetime)]
    }

    static func copy(_ text: String, to board: UIPasteboard = .general, now: Date = Date()) {
        board.setItems([[UTType.utf8PlainText.identifier: text]], options: options(now: now))
    }
}

/// Presents the system share sheet. `ShareLink` does not say when a share ends, and its file must not be deleted
/// before that. The sheet is presented by UIKit itself, so a swipe down is reported too.
struct TouchProfilingSharePresenter: UIViewControllerRepresentable {
    let share: TouchProfilingSessionModel.Share?
    let onFinish: (UUID) -> Void

    final class Coordinator {
        var presented: UUID?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        guard let share, context.coordinator.presented != share.id else { return }
        context.coordinator.presented = share.id
        let sheet = UIActivityViewController(activityItems: [share.fileURL, ReportText(share.report)], applicationActivities: nil)
        sheet.completionWithItemsHandler = { [onFinish] activity, completed, _, _ in
            if Self.isOver(activity: activity, completed: completed) { onFinish(share.id) }
        }
        host.present(sheet, animated: true)
    }

    /// Cancelling inside one app goes back to the share sheet, where another app can still take the file.
    static func isOver(activity: UIActivity.ActivityType?, completed: Bool) -> Bool {
        completed || activity == nil
    }

    /// The report as text, with the subject for apps that have one.
    private final class ReportText: NSObject, UIActivityItemSource {
        private let report: TouchProfilingReport
        init(_ report: TouchProfilingReport) { self.report = report }

        func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { report.body }
        func activityViewController(_ controller: UIActivityViewController,
                                    itemForActivityType type: UIActivity.ActivityType?) -> Any? { report.body }
        func activityViewController(_ controller: UIActivityViewController,
                                    subjectForActivityType type: UIActivity.ActivityType?) -> String { report.subject }
    }
}

/// What the mail sheet ended with, shown as an inline banner after the sheet closes.
enum TouchProfilingMailOutcome: Equatable {
    case sent
    case saved
    case cancelled
    case failed(String)

    init(result: MFMailComposeResult, error: Error?) {
        switch result {
        case .sent: self = .sent
        case .saved: self = .saved
        case .cancelled: self = .cancelled
        case .failed: self = .failed(error?.localizedDescription ?? "未知錯誤")
        @unknown default: self = .failed(error?.localizedDescription ?? "未知錯誤")
        }
    }

    var banner: String {
        switch self {
        case .sent: return "已寄出，感謝回報！"
        case .saved: return "已儲存草稿，可以稍後到郵件 App 寄出。"
        case .cancelled: return "已取消，報告沒有寄出。"
        case .failed(let reason): return "寄送失敗：\(reason)"
        }
    }

    var systemImage: String {
        switch self {
        case .sent: return "checkmark.circle.fill"
        case .saved: return "tray.and.arrow.down.fill"
        case .cancelled: return "xmark.circle"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// The mail sheet's presentation flag and its last outcome. Every mail result closes the sheet.
struct TouchProfilingMailState: Equatable {
    var isPresented = false
    var outcome: TouchProfilingMailOutcome?

    mutating func open() {
        outcome = nil
        isPresented = true
    }

    mutating func finish(result: MFMailComposeResult, error: Error?) {
        outcome = TouchProfilingMailOutcome(result: result, error: error)
        isPresented = false
    }
}

/// Native `MFMailComposeViewController` pre-filled with the fixed recipient, subject and body, and the JSON of a
/// touch-test report. 「回報問題」 (Spec 066) has no attachment.
/// The sheet closes through `onFinish`, which sets the parent's `isPresented` binding to false.
/// (An `@Environment(\.dismiss)` read in `makeCoordinator()` did not close the sheet after Send.)
struct TouchProfilingMailComposer: UIViewControllerRepresentable {
    let subject: String
    let body: String
    var attachment: Data?
    var fileName: String?
    let onFinish: (MFMailComposeResult, Error?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let controller = MFMailComposeViewController()
        controller.mailComposeDelegate = context.coordinator
        controller.setToRecipients([TouchProfilingReport.recipient])
        controller.setSubject(subject)
        controller.setMessageBody(body, isHTML: false)
        if let attachment, let fileName {
            controller.addAttachmentData(attachment, mimeType: TouchProfilingReport.attachmentMimeType, fileName: fileName)
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {
        context.coordinator.onFinish = onFinish
    }

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        var onFinish: (MFMailComposeResult, Error?) -> Void

        init(onFinish: @escaping (MFMailComposeResult, Error?) -> Void) {
            self.onFinish = onFinish
        }

        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
            onFinish(result, error)
        }
    }
}
