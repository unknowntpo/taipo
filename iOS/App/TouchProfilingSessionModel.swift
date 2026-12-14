import CoreGraphics
import Foundation
import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoKey2Text
import UIKit

/// In-memory `TextTarget` for the main-app Touch Profiling Sandbox (never touches any system proxy).
final class SandboxInMemoryTextTarget: TextTarget {
    private(set) var committedText = ""
    private(set) var markedText = ""

    var displayText: String { committedText + markedText }

    func insert(_ string: String) {
        committedText.append(string)
    }

    func setMarked(_ string: String) {
        markedText = string
    }

    func unmark() {
        committedText.append(markedText)
        markedText = ""
    }

    func deleteBackward() {
        if !markedText.isEmpty {
            markedText.removeLast()
        } else if !committedText.isEmpty {
            committedText.removeLast()
        }
    }

    func moveCursor(by offset: Int) {
        // Not needed in the profiling sandbox; keep cursor at end.
    }

    func clear() {
        committedText = ""
        markedText = ""
    }
}

/// Shift state for the profiling sandbox 26-key English board (mirrors `KeyboardViewController`).
enum ProfilingShiftState: Equatable {
    case off
    case once
    case capsLock
}

/// Live main-app Touch Profiling Sandbox controller.
///
/// Shares the exact same geometry (`GboardKeyboardMetrics` / `GboardZhuyinGeometry` / `GboardEnglishGeometry`),
/// hit-testing (`SpatialTouchNormalizer` / `InvisibleTouchResolver` / `TouchOffsetCalibrator`),
/// Top-3 soft-key math (`SpatialTouchNormalizer.computeTopKSoftKeys`), and live `IOSKey2TextEngine`
/// as `TaipoKeyboard` — while living strictly inside `iOS/App/`.
@MainActor
final class TouchProfilingSessionModel: ObservableObject {
    @Published private(set) var keyboardMode: TouchProfilingKeyboardMode = .zh
    @Published private(set) var shiftState: ProfilingShiftState = .off
    @Published private(set) var committedText = ""
    @Published private(set) var markedText = ""
    @Published private(set) var composingRawKeys = ""
    @Published private(set) var candidates: [String] = []
    @Published private(set) var isRecording = false
    @Published private(set) var eventCount = 0
    @Published private(set) var overlayDots: [TouchOverlayDot] = []
    @Published private(set) var summary: TouchProfilingSummary = .empty
    @Published var showRedDotOverlay = false
    @Published var intendedText = "" {
        didSet {
            if !isRecording, recorder.eventCount > 0 {
                refreshExportFile()
            }
        }
    }
    @Published private(set) var exportFileURL: URL?
    @Published private(set) var activeModelVariant: IOSKey2TextModelVariant
    @Published private(set) var engineState: IOSKey2TextEngineState = .unloaded
    @Published private(set) var lastLatencyMs: Double = 0
    @Published private(set) var copiedSummary = false
    @Published private(set) var keyboardWidthPt: CGFloat = 0

    let key2TextSettings: IOSKey2TextSettings
    private let target = SandboxInMemoryTextTarget()
    private var bridge: KeyboardBridge?
    private var englishComposition = EnglishKey2TextComposition()
    private var spatialTouchBuffer = SpatialTouchBuffer()
    private var touchResolver: InvisibleTouchResolver?
    private var touchCalibrator: TouchOffsetCalibrator
    private let key2TextEngine: IOSKey2TextEngine
    private var pauseWork: DispatchWorkItem?
    private var recorder: TouchProfilingRecorder
    private var lastShiftTapTime: TimeInterval = 0
    private var lightHaptic: UIImpactFeedbackGenerator?
    private var rigidHaptic: UIImpactFeedbackGenerator?

    private static let englishPauseBeamSize = 2

    init(
        settings: IOSKey2TextSettings = IOSKey2TextSettings(),
        engine: IOSKey2TextEngine? = nil,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.key2TextSettings = settings
        self.recorder = TouchProfilingRecorder(clock: clock)
        self.touchCalibrator = TouchOffsetCalibrator(snapshot: settings.readGripCalibrationSnapshot())
        let bundled = IOSKey2TextEngine.bundledVariants
        let resolvedVariant = settings.modelVariant(bundled: bundled) ?? IOSKey2TextModelVariant.defaultVariant
        self.activeModelVariant = resolvedVariant
        self.key2TextEngine = engine ?? IOSKey2TextEngine(
            modelDirectories: IOSKey2TextEngine.bundledModelDirectories,
            initialVariant: resolvedVariant,
            computeUnits: .cpuOnly,
            settings: nil
        )
        self.engineState = self.key2TextEngine.currentState

        do {
            let lexicon = try Lexicon.bundled()
            self.touchResolver = InvisibleTouchResolver(lexicon: lexicon)
            let decoder = try Decoder(
                lexicon: lexicon,
                userDictionaryURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("taipo-sandbox-readonly-user.json")
            )
            let session = CompositionSession(
                decoder: decoder,
                isLearningEnabled: { false },
                wholeSentenceKey2Text: { [weak self] in
                    MainActor.assumeIsolated { self?.isKey2TextActiveForZhuyin ?? false }
                },
                isSecureInput: { false }
            )
            self.bridge = KeyboardBridge(session: session, target: target)
        } catch {
            self.bridge = nil
        }

        prepareHaptics()
    }

    deinit {
        pauseWork?.cancel()
        key2TextEngine.unload()
    }

    /// Release CoreML weights when leaving the sandbox sheet.
    func teardown() {
        pauseWork?.cancel()
        key2TextEngine.cancelPending()
        key2TextEngine.unload()
        syncEngineState()
    }

    func syncSettingsFromApp() {
        let bundled = key2TextEngine.availableModelVariants
        if let wanted = key2TextSettings.modelVariant(bundled: bundled) {
            if wanted != activeModelVariant {
                activeModelVariant = wanted
            }
            if !isComposing {
                _ = key2TextEngine.selectModelVariant(wanted)
            }
        }
        touchCalibrator = TouchOffsetCalibrator(snapshot: key2TextSettings.readGripCalibrationSnapshot())
        syncEngineState()
    }

    func updateMeasuredKeyboardWidth(_ width: CGFloat) {
        guard width > 0 else { return }
        if abs(width - keyboardWidthPt) > 0.5 {
            keyboardWidthPt = width
            recorder.updateKeyboardWidth(Double(width))
        }
    }

    // MARK: - Derived State

    var isEnglishComposing: Bool { !englishComposition.isEmpty }

    var isZhuyinComposing: Bool { !(bridge?.session.buffer.isEmpty ?? true) }

    var isComposing: Bool { isZhuyinComposing || isEnglishComposing }

    var key2TextEnabled: Bool { key2TextSettings.key2textEnabled }

    var softKeyMixEnabled: Bool { key2TextSettings.softKeyMixEnabled }

    var enKey2TextEnabled: Bool { key2TextSettings.enKey2TextEnabled }

    var gripCalibrationEnabled: Bool { key2TextSettings.gripCalibrationEnabled }

    var invisibleTouchEnabled: Bool { key2TextSettings.invisibleTouchEnabled }

    var homingHapticsEnabled: Bool { key2TextSettings.homingHapticsEnabled }

    var beamSize: Int { key2TextSettings.key2textBeamSize }

    var isKey2TextActiveForZhuyin: Bool {
        key2TextEnabled
            && keyboardMode == .zh
            && key2TextEngine.isModelBundled
            && !key2TextEngine.isHeldByMemoryWarning
    }

    var isKey2TextActiveForEnglish: Bool {
        key2TextEnabled
            && enKey2TextEnabled
            && keyboardMode == .en
            && key2TextEngine.isModelBundled
            && !key2TextEngine.isHeldByMemoryWarning
            && key2TextEngine.selectedModelVariant == .v4
    }

    var isSoftKeyMixActiveForZhuyin: Bool {
        isKey2TextActiveForZhuyin && softKeyMixEnabled
    }

    var activeModeOverlayDots: [TouchOverlayDot] {
        overlayDots.filter { $0.keyboardMode == keyboardMode }
    }

    /// Phonetic Zhuyin symbols for the currently composing Zhuyin keys (or raw English keys).
    var composingDisplayBuffer: String {
        if isEnglishComposing {
            return englishComposition.keys
        }
        let raw = bridge?.session.buffer ?? ""
        guard !raw.isEmpty else { return "" }
        return String(raw.map { ch -> Character in
            if let sym = Layout.zhuyinSymbol(for: ch), let first = sym.first {
                return first
            }
            return ch
        })
    }

    var currentSessionSnapshot: TouchProfilingSession? {
        recorder.buildSession(intendedText: intendedText)
    }

    // MARK: - Recording Controls

    func startRecording() {
        syncSettingsFromApp()
        clearExportFile()
        copiedSummary = false
        showRedDotOverlay = false
        let meta = TouchProfilingSessionMetadata.current(
            keyboardWidth: keyboardWidthPt,
            activeModel: activeModelVariant
        )
        recorder.start(metadata: meta)
        isRecording = true
        refreshRecordedOutputs()
    }

    func stopRecording() {
        guard isRecording else { return }
        if isComposing {
            commitActiveComposition(recordEvent: true)
        }
        recorder.stop()
        isRecording = false
        refreshRecordedOutputs()
        if recorder.tapCount > 0 {
            showRedDotOverlay = true
        }
        refreshExportFile()
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    func clearAll() {
        pauseWork?.cancel()
        key2TextEngine.cancelPending()
        bridge?.discardComposition()
        englishComposition.clear()
        spatialTouchBuffer.clear()
        target.clear()
        recorder.clear()
        clearExportFile()
        isRecording = false
        showRedDotOverlay = false
        copiedSummary = false
        syncDisplayState()
        refreshRecordedOutputs()
    }

    func clearTextOnly() {
        pauseWork?.cancel()
        key2TextEngine.cancelPending()
        bridge?.discardComposition()
        englishComposition.clear()
        spatialTouchBuffer.clear()
        target.clear()
        syncDisplayState()
    }

    func copyDiagnosticSummary() {
        UIPasteboard.general.string = recorder.diagnosticSummaryText(intendedText: intendedText)
        copiedSummary = true
    }

    func diagnosticSummaryText() -> String {
        recorder.diagnosticSummaryText(intendedText: intendedText)
    }

    // MARK: - Shared Geometry & Exact Hit-Testing (Parity with TaipoKeyboard)

    func resolveZhuyinTouch(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double
    ) -> TouchResolution? {
        guard let resolved = SpatialTouchNormalizer.resolveZhuyinTouch(
            x: x,
            y: y,
            keys: keys,
            keyboardWidth: keyboardWidth,
            rawBuffer: bridge?.session.buffer ?? "",
            calibrator: touchCalibrator,
            gripCalibrationEnabled: gripCalibrationEnabled,
            resolver: touchResolver,
            invisibleTouchEnabled: invisibleTouchEnabled,
            supportsSoftKeyMix: isSoftKeyMixActiveForZhuyin,
            isSecureInput: false
        ) else {
            return nil
        }

        return attachRawObservationAndSoftKey(
            to: resolved,
            rawX: x,
            rawY: y,
            keys: keys,
            keyboardWidth: keyboardWidth,
            mode: .zh
        )
    }

    func resolveEnglishTouch(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double
    ) -> TouchResolution? {
        guard let resolved = SpatialTouchNormalizer.resolveEnglishTouch(
            x: x,
            y: y,
            keys: keys,
            keyboardWidth: keyboardWidth,
            rawBuffer: "",
            calibrator: touchCalibrator,
            gripCalibrationEnabled: gripCalibrationEnabled,
            resolver: touchResolver,
            invisibleTouchEnabled: invisibleTouchEnabled,
            supportsSoftKeyMix: isKey2TextActiveForEnglish && softKeyMixEnabled,
            isSecureInput: false
        ) else {
            return nil
        }

        return attachRawObservationAndSoftKey(
            to: resolved,
            rawX: x,
            rawY: y,
            keys: keys,
            keyboardWidth: keyboardWidth,
            mode: .en
        )
    }

    /// Always computes exact `SpatialTouchNormalizer.computeTopKSoftKeys` and attaches the raw
    /// `(x, y)` + resolved key center `(midX, midY)` so multi-touch rollover carries them intact.
    private func attachRawObservationAndSoftKey(
        to resolution: TouchResolution,
        rawX: Double,
        rawY: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double,
        mode: TouchProfilingKeyboardMode
    ) -> TouchResolution {
        let resolvedFrame = keys.first(where: { $0.char == resolution.key })?.frame
            ?? keys.first?.frame
            ?? PanelRect(x: 0, y: 0, width: 34, height: 38)

        let unitKeyWidth = keys.first?.frame.width
            ?? (mode == .zh
                ? GboardZhuyinGeometry.unitKeyWidth(forKeyboardWidth: keyboardWidth)
                : GboardEnglishGeometry.unitKeyWidth(forKeyboardWidth: keyboardWidth))
        let keyHeight = keys.first?.frame.height
            ?? (mode == .zh ? GboardZhuyinGeometry.keyHeight : GboardEnglishGeometry.keyHeight)

        let effectivePoint: (x: Double, y: Double)
        if gripCalibrationEnabled {
            effectivePoint = touchCalibrator.compensatedPoint(
                x: rawX,
                y: rawY,
                keyboardWidth: keyboardWidth,
                unitKeyWidth: unitKeyWidth,
                keyHeight: keyHeight,
                isSecureInput: false
            )
        } else {
            effectivePoint = (rawX, rawY)
        }

        let softKey = resolution.softKey ?? SpatialTouchNormalizer.computeTopKSoftKeys(
            x: effectivePoint.x,
            y: effectivePoint.y,
            keys: keys,
            unitKeyWidth: unitKeyWidth,
            keyHeight: keyHeight
        ) ?? .oneHot(resolution.key)

        let observation = TouchOffsetCalibrator.PendingTap(
            rawX: rawX,
            rawY: rawY,
            keyCenterX: resolvedFrame.midX,
            keyCenterY: resolvedFrame.midY,
            keyboardWidth: keyboardWidth,
            unitKeyWidth: resolvedFrame.width,
            keyHeight: resolvedFrame.height
        )

        return TouchResolution(
            key: resolution.key,
            geometricKey: resolution.geometricKey,
            wasAdapted: resolution.wasAdapted,
            tapObservation: observation,
            softKey: softKey
        )
    }

    // MARK: - Key Actions

    func commitResolvedZhuyinTouch(
        _ resolution: TouchResolution,
        gridWidth: Double,
        gridHeight: Double
    ) {
        triggerHaptic(for: resolution.key)
        guard let bridge else { return }

        let bufferBefore = bridge.session.buffer
        let wasEmpty = bufferBefore.isEmpty
        if wasEmpty {
            key2TextEngine.clearMemoryWarningHoldForNextComposition()
        }

        let softKeyForInference = isSoftKeyMixActiveForZhuyin ? resolution.softKey : nil
        bridge.press(.char(resolution.key))
        spatialTouchBuffer.reconcile(
            previousBuffer: bufferBefore,
            currentBuffer: bridge.session.buffer,
            appendedSoftKey: softKeyForInference,
            isSecureInput: false
        )
        syncDisplayState()

        let obs = resolution.tapObservation
        recorder.recordKeyTap(
            mode: .zh,
            touchX: obs?.rawX ?? 0,
            touchY: obs?.rawY ?? 0,
            gridWidth: gridWidth,
            gridHeight: gridHeight,
            primaryKey: resolution.key,
            keyCenterX: obs?.keyCenterX ?? 0,
            keyCenterY: obs?.keyCenterY ?? 0,
            softKey: resolution.softKey,
            composingKeysAfter: bridge.session.buffer,
            decodedTop1After: candidates.first ?? markedText,
            decodedCandidatesAfter: candidates
        )
        refreshRecordedOutputs()

        if bridge.session.buffer.isEmpty {
            spatialTouchBuffer.clear()
            pauseWork?.cancel()
            key2TextEngine.cancelPending()
            return
        }

        if wasEmpty, isKey2TextActiveForZhuyin {
            key2TextEngine.prewarmIfNeeded()
        }
        scheduleZhuyinConversion()
    }

    func commitResolvedEnglishTouch(
        _ resolution: TouchResolution,
        gridWidth: Double,
        gridHeight: Double
    ) {
        let ch: Character = shiftState != .off
            ? Character(String(resolution.key).uppercased())
            : resolution.key
        triggerHaptic(for: ch)

        let obs = resolution.tapObservation
        let effectiveSoftKey = shiftState != .off
            ? resolution.softKey?.uppercasedLetters()
            : resolution.softKey

        if isKey2TextActiveForEnglish {
            if isZhuyinComposing {
                commitActiveComposition(recordEvent: true)
            }
            if englishComposition.isFull {
                commitEnglishComposition(recordEvent: true)
            }
            let wasEmpty = englishComposition.isEmpty
            englishComposition.append(ch, softKey: softKeyMixEnabled ? effectiveSoftKey : nil)
            if shiftState == .once { shiftState = .off }
            target.setMarked(englishComposition.markedText)
            syncDisplayState()

            recorder.recordKeyTap(
                mode: .en,
                touchX: obs?.rawX ?? 0,
                touchY: obs?.rawY ?? 0,
                gridWidth: gridWidth,
                gridHeight: gridHeight,
                primaryKey: ch,
                keyCenterX: obs?.keyCenterX ?? 0,
                keyCenterY: obs?.keyCenterY ?? 0,
                softKey: effectiveSoftKey,
                composingKeysAfter: englishComposition.keys,
                decodedTop1After: candidates.first ?? englishComposition.markedText,
                decodedCandidatesAfter: candidates
            )
            refreshRecordedOutputs()

            if wasEmpty {
                key2TextEngine.prewarmIfNeeded()
            }
            scheduleEnglishConversion()
        } else {
            if isComposing {
                commitActiveComposition(recordEvent: true)
            }
            target.insert(String(ch))
            if shiftState == .once { shiftState = .off }
            syncDisplayState()

            recorder.recordKeyTap(
                mode: .en,
                touchX: obs?.rawX ?? 0,
                touchY: obs?.rawY ?? 0,
                gridWidth: gridWidth,
                gridHeight: gridHeight,
                primaryKey: ch,
                keyCenterX: obs?.keyCenterX ?? 0,
                keyCenterY: obs?.keyCenterY ?? 0,
                softKey: effectiveSoftKey,
                composingKeysAfter: "",
                decodedTop1After: target.displayText,
                decodedCandidatesAfter: []
            )
            refreshRecordedOutputs()
        }
    }

    func pressBackspace() {
        triggerHaptic()
        let beforeText = target.displayText
        var deletedKey: String?

        if isEnglishComposing {
            deletedKey = englishComposition.keys.last.map(String.init)
            englishComposition.deleteBackward()
            target.setMarked(englishComposition.markedText)
            syncDisplayState()
            if englishComposition.isEmpty {
                pauseWork?.cancel()
                key2TextEngine.cancelPending()
            } else {
                scheduleEnglishConversion()
            }
        } else if let bridge, !bridge.session.buffer.isEmpty {
            let bufferBefore = bridge.session.buffer
            deletedKey = bufferBefore.last.map(String.init)
            bridge.press(.backspace)
            spatialTouchBuffer.reconcile(
                previousBuffer: bufferBefore,
                currentBuffer: bridge.session.buffer,
                appendedSoftKey: nil,
                isSecureInput: false
            )
            syncDisplayState()
            if bridge.session.buffer.isEmpty {
                spatialTouchBuffer.clear()
                pauseWork?.cancel()
                key2TextEngine.cancelPending()
            } else {
                scheduleZhuyinConversion()
            }
        } else {
            deletedKey = target.committedText.last.map(String.init)
            target.deleteBackward()
            syncDisplayState()
        }

        recorder.recordBackspace(
            mode: keyboardMode,
            deletedKey: deletedKey,
            beforeText: beforeText,
            afterText: target.displayText,
            composingKeysAfter: composingRawKeys,
            decodedTop1After: candidates.first ?? markedText,
            decodedCandidatesAfter: candidates
        )
        refreshRecordedOutputs()
    }

    func pressSpace() {
        triggerHaptic()
        let beforeText = target.displayText

        if keyboardMode == .zh, let bridge {
            let bufferBefore = bridge.session.buffer
            bridge.press(.space)
            spatialTouchBuffer.reconcile(
                previousBuffer: bufferBefore,
                currentBuffer: bridge.session.buffer,
                appendedSoftKey: nil,
                isSecureInput: false
            )
            syncDisplayState()
            if !bridge.session.buffer.isEmpty {
                scheduleZhuyinConversion()
            }
        } else if isEnglishComposing && isKey2TextActiveForEnglish {
            if englishComposition.isFull {
                commitEnglishComposition(recordEvent: true)
                target.insert(" ")
            } else {
                englishComposition.appendSpace()
                target.setMarked(englishComposition.markedText)
                scheduleEnglishConversion()
            }
            syncDisplayState()
        } else {
            if isComposing {
                commitActiveComposition(recordEvent: true)
            }
            target.insert(" ")
            syncDisplayState()
        }

        recorder.recordSpace(
            mode: keyboardMode,
            beforeText: beforeText,
            afterText: target.displayText,
            composingKeysAfter: composingRawKeys,
            decodedTop1After: candidates.first ?? markedText,
            decodedCandidatesAfter: candidates
        )
        refreshRecordedOutputs()
    }

    func pressEnter() {
        triggerHaptic()
        let beforeText = target.displayText

        if isEnglishComposing {
            commitEnglishComposition(recordEvent: false)
            recorder.recordEnter(mode: keyboardMode, beforeText: beforeText, afterText: target.displayText)
            recorder.recordCommit(mode: keyboardMode, beforeText: beforeText, afterText: target.displayText)
            refreshRecordedOutputs()
            return
        }

        if keyboardMode == .zh, let bridge, !bridge.session.buffer.isEmpty {
            finishZhuyinKey2TextBeforeCommit()
            bridge.press(.enter)
            spatialTouchBuffer.clear()
            pauseWork?.cancel()
            key2TextEngine.cancelPending()
            syncDisplayState()
            recorder.recordEnter(mode: keyboardMode, beforeText: beforeText, afterText: target.displayText)
            recorder.recordCommit(mode: keyboardMode, beforeText: beforeText, afterText: target.displayText)
            refreshRecordedOutputs()
            return
        }

        target.insert("\n")
        syncDisplayState()
        recorder.recordEnter(mode: keyboardMode, beforeText: beforeText, afterText: target.displayText)
        refreshRecordedOutputs()
    }

    func pressPunctuation(_ char: Character) {
        triggerHaptic()
        let beforeText = target.displayText

        if keyboardMode == .zh, let bridge {
            if !bridge.session.buffer.isEmpty {
                finishZhuyinKey2TextBeforeCommit()
            }
            let wasComposing = !bridge.session.buffer.isEmpty
            bridge.press(.punctuation(char))
            spatialTouchBuffer.clear()
            pauseWork?.cancel()
            key2TextEngine.cancelPending()
            syncDisplayState()
            if wasComposing {
                recorder.recordCommit(mode: .zh, beforeText: beforeText, afterText: target.displayText)
            } else {
                recorder.recordCommit(mode: .zh, beforeText: beforeText, afterText: target.displayText)
            }
            refreshRecordedOutputs()
            return
        }

        if isComposing {
            commitActiveComposition(recordEvent: true)
        }
        target.insert(String(char))
        syncDisplayState()
        recorder.recordCommit(mode: keyboardMode, beforeText: beforeText, afterText: target.displayText)
        refreshRecordedOutputs()
    }

    /// Resolves a candidate chip tap by the rendered text snapshot (Spec 051 Behavior 10 parity
    /// with `TaipoKeyboard`), preventing stale-index selection if an async Key2Text decode inserts
    /// a new top-1 candidate while the user taps.
    func selectCandidate(snapshotIndex: Int, text: String) {
        if isEnglishComposing {
            if let resolvedIndex = englishComposition.candidates.firstIndex(of: text) {
                selectCandidate(at: resolvedIndex)
            }
            return
        }
        switch CandidateTapResolver.resolve(tappedText: text, snapshotIndex: snapshotIndex, current: candidates) {
        case let .index(resolvedIndex):
            selectCandidate(at: resolvedIndex)
        case let .literal(literal):
            guard let bridge else { return }
            let session = bridge.session
            guard let commitText = CandidateTapResolver.literalCommitText(
                shown: session.markedText,
                currentTail: session.currentDisplayCandidates.indices.contains(session.currentIndex)
                    ? session.currentDisplayCandidates[session.currentIndex] : session.markedText,
                tapped: literal
            ) else { return }
            let beforeText = target.displayText
            triggerHaptic()
            pauseWork?.cancel()
            key2TextEngine.cancelPending()
            bridge.commitEdited(commitText)
            spatialTouchBuffer.clear()
            syncDisplayState()
            recorder.recordCandidateSelect(
                mode: .zh,
                selectedCandidate: literal,
                beforeText: beforeText,
                afterText: target.displayText,
                composingKeysAfter: bridge.session.buffer
            )
            refreshRecordedOutputs()
        case .ignore:
            break
        }
    }

    func selectCandidate(at index: Int) {
        let beforeText = target.displayText
        if isEnglishComposing {
            let options = englishComposition.candidates
            guard options.indices.contains(index) else { return }
            let chosen = options[index]
            triggerHaptic()
            commitEnglishText(chosen)
            recorder.recordCandidateSelect(
                mode: .en,
                selectedCandidate: chosen,
                beforeText: beforeText,
                afterText: target.displayText,
                composingKeysAfter: ""
            )
            refreshRecordedOutputs()
            return
        }

        guard let bridge, candidates.indices.contains(index) else { return }
        let chosen = candidates[index]
        triggerHaptic()
        pauseWork?.cancel()
        key2TextEngine.cancelPending()
        bridge.tapCandidate(index)
        spatialTouchBuffer.trimLeading(toBuffer: bridge.session.buffer, isSecureInput: false)
        syncDisplayState()
        recorder.recordCandidateSelect(
            mode: .zh,
            selectedCandidate: chosen,
            beforeText: beforeText,
            afterText: target.displayText,
            composingKeysAfter: bridge.session.buffer
        )
        refreshRecordedOutputs()
    }

    func switchMode(to newMode: TouchProfilingKeyboardMode) {
        guard newMode != keyboardMode else { return }
        triggerHaptic()
        let previousMode = keyboardMode
        let beforeText = target.displayText
        if isComposing {
            commitActiveComposition(recordEvent: false)
        } else {
            spatialTouchBuffer.clear()
        }
        keyboardMode = newMode
        if newMode != .en {
            shiftState = .off
        }
        syncDisplayState()
        recorder.recordModeSwitch(
            from: previousMode,
            to: newMode,
            beforeText: beforeText,
            afterText: target.displayText
        )
        refreshRecordedOutputs()
    }

    func toggleMode() {
        switchMode(to: keyboardMode == .zh ? .en : .zh)
    }

    func tapShift() {
        triggerHaptic()
        let now = Date().timeIntervalSince1970
        switch shiftState {
        case .off:
            shiftState = .once
        case .once:
            shiftState = (now - lastShiftTapTime < 0.38) ? .capsLock : .off
        case .capsLock:
            shiftState = .off
        }
        lastShiftTapTime = now
    }

    // MARK: - Live Key2Text Decoding

    private func commitActiveComposition(recordEvent: Bool) {
        let beforeText = target.displayText
        if isEnglishComposing {
            commitEnglishComposition(recordEvent: recordEvent)
            return
        }
        if let bridge, !bridge.session.buffer.isEmpty {
            finishZhuyinKey2TextBeforeCommit()
            bridge.commitComposition()
            spatialTouchBuffer.clear()
            pauseWork?.cancel()
            key2TextEngine.cancelPending()
            syncDisplayState()
            if recordEvent {
                recorder.recordCommit(mode: .zh, beforeText: beforeText, afterText: target.displayText)
                refreshRecordedOutputs()
            }
        }
    }

    private func commitEnglishComposition(recordEvent: Bool) {
        guard isEnglishComposing else { return }
        let beforeText = target.displayText
        pauseWork?.cancel()
        let keys = englishComposition.keys
        if englishComposition.converted == nil,
           key2TextEnabled,
           keys.contains(where: { !$0.isWhitespace }),
           let conversion = key2TextEngine.convertSync(
               keys: keys,
               softKeys: englishSoftKeysForModel(),
               beamSize: 1,
               timeout: 0.25
           ),
           let first = conversion.candidateTexts.first {
            englishComposition.applyConversion(first, forKeys: keys)
            syncEngineState()
        }
        commitEnglishText(englishComposition.commitText)
        if recordEvent {
            recorder.recordCommit(mode: .en, beforeText: beforeText, afterText: target.displayText)
            refreshRecordedOutputs()
        }
    }

    private func commitEnglishText(_ text: String) {
        pauseWork?.cancel()
        key2TextEngine.cancelPending()
        englishComposition.clear()
        target.setMarked(text)
        target.unmark()
        syncDisplayState()
    }

    private func englishSoftKeysForModel() -> [Key2TextSoftKey]? {
        guard softKeyMixEnabled,
              englishComposition.softKeys.count == englishComposition.keys.count else { return nil }
        return englishComposition.softKeys
    }

    private func scheduleZhuyinConversion() {
        pauseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let bridge = self.bridge else { return }
                let session = bridge.session
                guard !session.buffer.isEmpty else { return }

                if !session.hasGeneratedForCurrentBuffer {
                    bridge.pause()
                    self.syncDisplayState()
                }

                guard self.isKey2TextActiveForZhuyin,
                      !session.hasGeneratedForCurrentBuffer,
                      Key2TextPolicy.shouldConvert(session) else { return }

                let input = session.key2TextInput
                let currentBeam = self.beamSize
                let softKeys = self.isSoftKeyMixActiveForZhuyin
                    ? self.spatialTouchBuffer.softKeys(forKey2TextInput: input, isSecureInput: false)
                    : nil
                self.key2TextEngine.convertAsync(
                    keys: input,
                    softKeys: softKeys,
                    beamSize: currentBeam
                ) { [weak self] result in
                    MainActor.assumeIsolated {
                        guard let self, let bridge = self.bridge else { return }
                        if case let .success(conversion) = result, !conversion.candidateTexts.isEmpty {
                            _ = bridge.insertGenerated(conversion.candidateTexts, ifBuffer: input)
                            self.syncDisplayState()
                            self.recorder.annotateLatestDecode(
                                forComposingKeys: input,
                                top1: self.candidates.first ?? conversion.text,
                                candidates: self.candidates
                            )
                            self.refreshRecordedOutputs()
                        }
                        self.syncEngineState()
                    }
                }
            }
        }
        pauseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func finishZhuyinKey2TextBeforeCommit() {
        guard isKey2TextActiveForZhuyin, let bridge else { return }
        let session = bridge.session
        guard !session.isEnglishMode,
              !session.hasGeneratedForCurrentBuffer,
              session.candidates.first?.source != .learned,
              Key2TextPolicy.shouldConvert(session) else { return }

        pauseWork?.cancel()
        let input = session.key2TextInput
        let softKeys = isSoftKeyMixActiveForZhuyin
            ? spatialTouchBuffer.softKeys(forKey2TextInput: input, isSecureInput: false)
            : nil
        if let conversion = key2TextEngine.convertSync(
            keys: input,
            softKeys: softKeys,
            beamSize: 1,
            timeout: 0.25
        ), !conversion.candidateTexts.isEmpty {
            _ = bridge.insertGenerated(conversion.candidateTexts, ifBuffer: input)
            syncDisplayState()
            recorder.annotateLatestDecode(
                forComposingKeys: input,
                top1: candidates.first ?? conversion.text,
                candidates: candidates
            )
            syncEngineState()
        }
    }

    private func scheduleEnglishConversion() {
        pauseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isEnglishComposing, self.isKey2TextActiveForEnglish else { return }
                let keys = self.englishComposition.keys
                guard keys.contains(where: { !$0.isWhitespace }) else { return }
                self.key2TextEngine.convertAsync(
                    keys: keys,
                    softKeys: self.englishSoftKeysForModel(),
                    beamSize: Self.englishPauseBeamSize
                ) { [weak self] result in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if case let .success(conversion) = result,
                           let first = conversion.candidateTexts.first,
                           self.englishComposition.applyConversion(first, forKeys: keys) {
                            self.syncDisplayState()
                            self.recorder.annotateLatestDecode(
                                forComposingKeys: keys,
                                top1: self.candidates.first ?? first,
                                candidates: self.candidates
                            )
                            self.refreshRecordedOutputs()
                        }
                        self.syncEngineState()
                    }
                }
            }
        }
        pauseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    /// Test hook: synchronously injects Key2Text candidates into the active Zhuyin composition
    /// so deterministic unit tests can verify chip ordering and `CandidateTapResolver` parity.
    @discardableResult
    func applyGeneratedForTesting(_ texts: [String], ifBuffer expected: String) -> Bool {
        guard let bridge else { return false }
        let inserted = bridge.insertGenerated(texts, ifBuffer: expected)
        if inserted {
            syncDisplayState()
            recorder.annotateLatestDecode(
                forComposingKeys: expected,
                top1: candidates.first ?? texts.first ?? "",
                candidates: candidates
            )
            refreshRecordedOutputs()
        }
        return inserted
    }

    // MARK: - Sync & Helpers

    private func syncDisplayState() {
        committedText = target.committedText
        markedText = target.markedText
        if isEnglishComposing {
            composingRawKeys = englishComposition.keys
            candidates = englishComposition.candidates
        } else if let session = bridge?.session {
            composingRawKeys = session.buffer
            candidates = session.currentDisplayCandidates
        } else {
            composingRawKeys = ""
            candidates = []
        }
    }

    private func syncEngineState() {
        let telemetry = key2TextEngine.currentTelemetry()
        engineState = telemetry.state
        lastLatencyMs = telemetry.lastLatencyMs
        if let selected = key2TextEngine.selectedModelVariant, selected != activeModelVariant {
            activeModelVariant = selected
        }
    }

    private func refreshRecordedOutputs() {
        eventCount = recorder.eventCount
        overlayDots = recorder.overlayDots(for: nil)
        summary = recorder.summary(for: nil)
    }

    private func refreshExportFile() {
        guard let session = recorder.buildSession(intendedText: intendedText),
              !session.events.isEmpty else {
            clearExportFile()
            return
        }
        clearExportFile()
        exportFileURL = try? TouchProfilingFileExporter.writeSessionJSON(session)
    }

    private func clearExportFile() {
        if let url = exportFileURL {
            try? FileManager.default.removeItem(at: url)
            exportFileURL = nil
        }
    }

    private func prepareHaptics() {
        guard key2TextSettings.hapticsEnabled else { return }
        if lightHaptic == nil { lightHaptic = UIImpactFeedbackGenerator(style: .light) }
        lightHaptic?.prepare()
        if key2TextSettings.homingHapticsEnabled {
            if rigidHaptic == nil { rigidHaptic = UIImpactFeedbackGenerator(style: .rigid) }
            rigidHaptic?.prepare()
        }
    }

    private func triggerHaptic(for key: Character? = nil) {
        let kind = IOSKeyboardHomingKey.hapticKind(
            for: key,
            hapticsEnabled: key2TextSettings.hapticsEnabled,
            homingHapticsEnabled: key2TextSettings.homingHapticsEnabled
        )
        switch kind {
        case .none:
            break
        case .standardLight:
            let generator = lightHaptic ?? UIImpactFeedbackGenerator(style: .light)
            lightHaptic = generator
            generator.impactOccurred(intensity: IOSKeyboardHomingKey.standardIntensity)
            generator.prepare()
        case .homingRigid:
            let generator = rigidHaptic ?? UIImpactFeedbackGenerator(style: .rigid)
            rigidHaptic = generator
            generator.impactOccurred(intensity: IOSKeyboardHomingKey.homingIntensity)
            generator.prepare()
        }
    }
}
