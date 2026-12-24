import Foundation
import TaipoKey2Text

/// Pure-Swift layout-agnostic Top-K soft key probability estimator and soft-key-vs-v2 touch dispatcher.
public enum SpatialTouchNormalizer {
    public static let defaultSoftKeyK = Key2TextSoftKey.maxCandidates
    public static let defaultSigmaXRatio: Double = 0.35
    public static let defaultSigmaYRatio: Double = 0.38

    /// Computes a layout-agnostic Top-K 2D anisotropic Gaussian soft key posterior over any touch grid
    /// (41-key Zhuyin, 36-key English QWERTY, or custom key geometry).
    ///
    /// Scores every key in `keys` with log-likelihood `-0.5 * ((dx / sx)^2 + (dy / sy)^2)` where
    /// `sx = max(sigmaXRatio * sigmaScale * unitKeyWidth, 1e-6)` and
    /// `sy = max(sigmaYRatio * sigmaScale * keyHeight, 1e-6)`, selects the Top-K highest-likelihood
    /// keys (breaking ties deterministically by layout order), and applies numerically stable softmax
    /// strictly over those Top-K keys so probabilities sum to `1.0`.
    public static func computeTopKSoftKeys(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        unitKeyWidth: Double,
        keyHeight: Double,
        k: Int = defaultSoftKeyK,
        sigmaXRatio: Double = defaultSigmaXRatio,
        sigmaYRatio: Double = defaultSigmaYRatio,
        sigmaScale: Double = 1.0
    ) -> Key2TextSoftKey? {
        guard !keys.isEmpty,
              x.isFinite, y.isFinite,
              unitKeyWidth.isFinite, unitKeyWidth > 0,
              keyHeight.isFinite, keyHeight > 0,
              k > 0,
              sigmaXRatio.isFinite, sigmaXRatio > 0,
              sigmaYRatio.isFinite, sigmaYRatio > 0,
              sigmaScale.isFinite, sigmaScale > 0 else {
            return nil
        }

        let sx = max(sigmaXRatio * sigmaScale * unitKeyWidth, 1e-6)
        let sy = max(sigmaYRatio * sigmaScale * keyHeight, 1e-6)
        let invSx = 1.0 / sx
        let invSy = 1.0 / sy

        var scored: [(ll: Double, index: Int, char: Character)] = []
        scored.reserveCapacity(keys.count)
        for (idx, key) in keys.enumerated() {
            let dx = (x - key.frame.midX) * invSx
            let dy = (y - key.frame.midY) * invSy
            let ll = -0.5 * (dx * dx + dy * dy)
            scored.append((ll: ll, index: idx, char: key.char))
        }

        scored.sort { lhs, rhs in
            if lhs.ll != rhs.ll { return lhs.ll > rhs.ll }
            return lhs.index < rhs.index
        }

        let topCount = min(k, min(Key2TextSoftKey.maxCandidates, scored.count))
        let top = scored.prefix(topCount)
        guard let maxLL = top.first?.ll else { return nil }

        var exps: [Double] = []
        exps.reserveCapacity(topCount)
        var denom = 0.0
        for item in top {
            let e = exp(item.ll - maxLL)
            exps.append(e)
            denom += e
        }
        guard denom.isFinite, denom > 0 else {
            return .oneHot(top[0].char)
        }

        let chars = top.map(\.char)
        let probs = exps.map { Float($0 / denom) }
        return Key2TextSoftKey(keys: chars, probabilities: probs, fallbackKey: chars[0])
    }

    /// Resolves a touch on any 4-row keyboard grid with strict no-double-override dispatch:
    /// - Always applies Tier 1 grip-offset calibration first when enabled and not in Secure Input.
    /// - When `supportsSoftKeyMix == true` and `!isSecureInput`: bypasses `InvisibleTouchResolver`
    ///   single-syllable/prefix prior rewriting and returns the literal calibrated geometric nearest key
    ///   paired 1:1 with its layout-agnostic Top-3 `Key2TextSoftKey`.
    /// - When `supportsSoftKeyMix == false` or `isSecureInput == true`: preserves existing
    ///   `InvisibleTouchResolver` behavior unchanged with `softKey = nil`.
    public static func resolveGridTouch(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double,
        rawBuffer: String,
        calibrator: TouchOffsetCalibrator,
        gripCalibrationEnabled: Bool,
        resolver: InvisibleTouchResolver?,
        invisibleTouchEnabled: Bool,
        mode: TouchPriorMode,
        supportsSoftKeyMix: Bool,
        isSecureInput: Bool
    ) -> TouchResolution? {
        let fallbackWidth = mode == .bilingual
            ? GboardZhuyinGeometry.unitKeyWidth(forKeyboardWidth: keyboardWidth)
            : GboardEnglishGeometry.unitKeyWidth(forKeyboardWidth: keyboardWidth)
        let fallbackHeight = mode == .bilingual
            ? GboardZhuyinGeometry.keyHeight
            : GboardEnglishGeometry.keyHeight
        let unitKeyWidth = keys.first?.frame.width ?? fallbackWidth
        let keyHeight = keys.first?.frame.height ?? fallbackHeight

        let effectivePoint: (x: Double, y: Double)
        if gripCalibrationEnabled && !isSecureInput {
            effectivePoint = calibrator.compensatedPoint(
                x: x,
                y: y,
                keyboardWidth: keyboardWidth,
                unitKeyWidth: unitKeyWidth,
                keyHeight: keyHeight,
                isSecureInput: false
            )
        } else {
            effectivePoint = (x: x, y: y)
        }

        if supportsSoftKeyMix && !isSecureInput {
            guard let geometric = InvisibleTouchResolver.geometricKey(
                atX: effectivePoint.x,
                y: effectivePoint.y,
                keys: keys
            ) else {
                return nil
            }
            let softKey = computeTopKSoftKeys(
                x: effectivePoint.x,
                y: effectivePoint.y,
                keys: keys,
                unitKeyWidth: unitKeyWidth,
                keyHeight: keyHeight
            ) ?? .oneHot(geometric.char)
            return TouchResolution(
                key: geometric.char,
                geometricKey: geometric.char,
                wasAdapted: false,
                tapObservation: nil,
                softKey: softKey
            )
        }

        let bypassAdaptation = isSecureInput || !invisibleTouchEnabled
        if let resolver {
            return resolver.resolve(
                x: effectivePoint.x,
                y: effectivePoint.y,
                keys: keys,
                rawBuffer: rawBuffer,
                isSecureInput: bypassAdaptation,
                mode: mode
            )
        }
        guard let geometric = InvisibleTouchResolver.geometricKey(
            atX: effectivePoint.x,
            y: effectivePoint.y,
            keys: keys
        ) else {
            return nil
        }
        return TouchResolution(
            key: geometric.char,
            geometricKey: geometric.char,
            wasAdapted: false
        )
    }

    /// Convenience wrapper for the 41-key Zhuyin mixed-input grid.
    public static func resolveZhuyinTouch(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double,
        rawBuffer: String,
        calibrator: TouchOffsetCalibrator,
        gripCalibrationEnabled: Bool,
        resolver: InvisibleTouchResolver?,
        invisibleTouchEnabled: Bool,
        supportsSoftKeyMix: Bool,
        isSecureInput: Bool
    ) -> TouchResolution? {
        resolveGridTouch(
            x: x,
            y: y,
            keys: keys,
            keyboardWidth: keyboardWidth,
            rawBuffer: rawBuffer,
            calibrator: calibrator,
            gripCalibrationEnabled: gripCalibrationEnabled,
            resolver: resolver,
            invisibleTouchEnabled: invisibleTouchEnabled,
            mode: .bilingual,
            supportsSoftKeyMix: supportsSoftKeyMix,
            isSecureInput: isSecureInput
        )
    }

    /// Convenience wrapper for the 36-key English + Number Row QWERTY grid.
    public static func resolveEnglishTouch(
        x: Double,
        y: Double,
        keys: [KeyGeometry],
        keyboardWidth: Double,
        rawBuffer: String,
        calibrator: TouchOffsetCalibrator,
        gripCalibrationEnabled: Bool,
        resolver: InvisibleTouchResolver?,
        invisibleTouchEnabled: Bool,
        supportsSoftKeyMix: Bool,
        isSecureInput: Bool
    ) -> TouchResolution? {
        resolveGridTouch(
            x: x,
            y: y,
            keys: keys,
            keyboardWidth: keyboardWidth,
            rawBuffer: rawBuffer,
            calibrator: calibrator,
            gripCalibrationEnabled: gripCalibrationEnabled,
            resolver: resolver,
            invisibleTouchEnabled: invisibleTouchEnabled,
            mode: .englishOnly,
            supportsSoftKeyMix: supportsSoftKeyMix,
            isSecureInput: isSecureInput
        )
    }
}

/// Spec 068 NR7: the whole draft's keys and the touch of each, one by one.
public struct DraftTouches: Equatable, Sendable {
    public let keys: String
    public let softKeys: [Key2TextSoftKey]

    public init(keys: String, softKeys: [Key2TextSoftKey]) {
        self.keys = keys
        self.softKeys = softKeys
    }
}

/// Pure-Swift tracker keeping per-keystroke Top-3 `Key2TextSoftKey` distributions strictly 1:1
/// synchronized with the composing key buffer across touch insertions, Space/non-touch insertions,
/// Backspace deletions, explicit candidate prefix commits, resets, and Secure Input bypass.
public struct SpatialTouchBuffer: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let key: Character
        public let softKey: Key2TextSoftKey

        public init(key: Character, softKey: Key2TextSoftKey) {
            self.key = key
            self.softKey = softKey
        }
    }

    private var entries: [Entry] = []

    public init() {}

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    public var keys: String { String(entries.map(\.key)) }
    public var softKeys: [Key2TextSoftKey] { entries.map(\.softKey) }

    /// Appends one key and its Top-3 soft key distribution. Clears and ignores all input during Secure Input.
    public mutating func append(
        key: Character,
        softKey: Key2TextSoftKey,
        isSecureInput: Bool = false
    ) {
        if isSecureInput {
            clear()
            return
        }
        entries.append(Entry(key: key, softKey: softKey))
    }

    /// Appends a non-4-row key (e.g. Row 5 Spacebar, hardware key, or accessibility tap) as `.oneHot(key)`.
    public mutating func appendNonTouch(key: Character, isSecureInput: Bool = false) {
        append(key: key, softKey: .oneHot(key), isSecureInput: isSecureInput)
    }

    /// Removes the last recorded entry (called on Backspace).
    public mutating func removeLast() {
        guard !entries.isEmpty else { return }
        entries.removeLast()
    }

    /// Clears all stored soft keys (called on Commit, Reset, Mode switch, or Secure Input).
    public mutating func clear() {
        entries.removeAll(keepingCapacity: true)
    }

    /// Spec 068 NR7: takes the touches that belong to the draft after keys in the middle changed
    /// (a picked reading, or its undo). `reconcile` would count every touch as unknown there.
    /// False, and nothing changes, when there is not one touch per key.
    @discardableResult
    public mutating func adopt(_ touches: DraftTouches, isSecureInput: Bool = false) -> Bool {
        if isSecureInput {
            clear()
            return false
        }
        guard touches.keys.count == touches.softKeys.count else { return false }
        entries = zip(touches.keys, touches.softKeys).map { key, softKey in
            Entry(key: key, softKey: Self.validatedSoftKey(softKey, for: key))
        }
        return true
    }

    /// Validates that `candidate` actually includes `char` among its Top-K keys; otherwise falls back to `.oneHot(char)`.
    private static func validatedSoftKey(
        _ candidate: Key2TextSoftKey?,
        for char: Character
    ) -> Key2TextSoftKey {
        guard let candidate, candidate.keys.contains(char) else {
            return .oneHot(char)
        }
        return candidate
    }

    /// Rebuilds the buffer 1:1 with `buffer` using `.oneHot(ch)` for unknown historical keys,
    /// optionally preserving `lastSoftKey` for the newly pressed trailing key when valid.
    private mutating func rebuildOneHot(
        for buffer: String,
        lastSoftKey: Key2TextSoftKey? = nil
    ) {
        entries.removeAll(keepingCapacity: true)
        entries.reserveCapacity(buffer.count)
        for ch in buffer {
            entries.append(Entry(key: ch, softKey: .oneHot(ch)))
        }
        if let lastSoftKey, !entries.isEmpty {
            let lastIdx = entries.count - 1
            let lastChar = entries[lastIdx].key
            entries[lastIdx] = Entry(key: lastChar, softKey: Self.validatedSoftKey(lastSoftKey, for: lastChar))
        }
    }

    /// Reconciles the soft key buffer with a `CompositionSession` buffer transition (`previousBuffer` -> `currentBuffer`).
    ///
    /// Never guesses a leading trim via `hasSuffix`/`hasPrefix` (use `trimLeading(toBuffer:)` only for
    /// explicit candidate prefix commits). Any non-incremental transition (e.g. 158-key whole-sentence
    /// commit-and-append or periodic buffer shrink) rebuilds cleanly so subsequent keys remain 1:1
    /// synchronized without inheriting stale soft keys from an earlier sentence.
    public mutating func reconcile(
        previousBuffer: String,
        currentBuffer: String,
        appendedSoftKey: Key2TextSoftKey? = nil,
        isSecureInput: Bool = false
    ) {
        if isSecureInput || currentBuffer.isEmpty {
            clear()
            return
        }

        if currentBuffer == previousBuffer {
            if keys != currentBuffer {
                rebuildOneHot(for: currentBuffer)
            }
            return
        }

        if currentBuffer.count == previousBuffer.count + 1,
           currentBuffer.hasPrefix(previousBuffer),
           let appended = currentBuffer.last {
            let validated = Self.validatedSoftKey(appendedSoftKey, for: appended)
            if keys == previousBuffer || (previousBuffer.isEmpty && entries.isEmpty) {
                entries.append(Entry(key: appended, softKey: validated))
            } else {
                rebuildOneHot(for: currentBuffer, lastSoftKey: validated)
            }
            return
        }

        if currentBuffer.count == previousBuffer.count - 1,
           previousBuffer.hasPrefix(currentBuffer) {
            if keys == previousBuffer {
                removeLast()
            } else {
                rebuildOneHot(for: currentBuffer)
            }
            return
        }

        // Non-incremental transition (e.g. whole-sentence commit-and-append at 158 keys,
        // auto-commit replacement, or ambiguous periodic shrink): rebuild cleanly instead of
        // guessing prefix/suffix overlap or permanently emptying the buffer.
        rebuildOneHot(for: currentBuffer, lastSoftKey: appendedSoftKey)
    }

    /// Trims leading entries after an explicit prefix commit (e.g. `tapCandidate` locking leading keys).
    /// Preserves trailing soft keys when `buffer` is a strict suffix of recorded keys; otherwise
    /// rebuilds with `.oneHot` so subsequent keys stay 1:1 synchronized.
    public mutating func trimLeading(toBuffer buffer: String, isSecureInput: Bool = false) {
        if isSecureInput || buffer.isEmpty {
            clear()
            return
        }

        let currentKeys = keys
        if currentKeys == buffer {
            return
        }

        if entries.count > buffer.count, currentKeys.hasSuffix(buffer) {
            entries.removeFirst(entries.count - buffer.count)
            return
        }

        rebuildOneHot(for: buffer)
    }

    /// Verifies 1:1 alignment against `buffer` without guessing prefix/suffix trims.
    /// Preserves all recorded soft keys when keys already match `buffer`; otherwise rebuilds
    /// with `.oneHot` entries so subsequent keystrokes stay 1:1 synchronized.
    public mutating func sync(toBuffer buffer: String, isSecureInput: Bool = false) {
        if isSecureInput || buffer.isEmpty {
            clear()
            return
        }

        if keys == buffer {
            return
        }

        rebuildOneHot(for: buffer)
    }

    /// Returns 1:1 aligned Top-3 soft keys for `input` (`session.key2TextInput`), or `nil` if
    /// Secure Input is active, `input` is empty, or keys do not match character-for-character.
    public func softKeys(
        forKey2TextInput input: String,
        isSecureInput: Bool = false
    ) -> [Key2TextSoftKey]? {
        guard !isSecureInput, !input.isEmpty, entries.count >= input.count else {
            return nil
        }

        let startIndex = entries.count - input.count
        var slice: [Key2TextSoftKey] = []
        slice.reserveCapacity(input.count)
        var entryIndex = startIndex
        for ch in input {
            let entry = entries[entryIndex]
            guard entry.key == ch else { return nil }
            slice.append(entry.softKey)
            entryIndex += 1
        }
        return slice
    }
}

/// Spec 068 NR7: the two readers of the draft's touches. They differ in one thing: whether a model has to run.
public struct DraftTouchReader: Sendable {
    private let touches: SpatialTouchBuffer
    private let modelReadsTouches: Bool
    private let isSecureInput: Bool

    /// `modelReadsTouches`: a model runs now and takes touches as input.
    public init(_ touches: SpatialTouchBuffer, modelReadsTouches: Bool, isSecureInput: Bool) {
        self.touches = touches
        self.modelReadsTouches = modelReadsTouches
        self.isSecureInput = isSecureInput
    }

    /// For an edit and its undo. The touches belong to the draft: they stay when the model is gone.
    public func forDraft(_ buffer: String) -> [Key2TextSoftKey]? {
        touches.softKeys(forKey2TextInput: buffer, isSecureInput: isSecureInput)
    }

    /// What the model reads.
    public func forModel(_ keys: String) -> [Key2TextSoftKey]? {
        modelReadsTouches ? forDraft(keys) : nil
    }
}

/// Guards iOS `UIInputViewController.textDidChange` (`hostChanged()`) against self-triggered
/// re-entrant or short-window XPC notifications caused by our own `UITextDocumentProxy` writes
/// (`setMarkedText`, `insertText`, `unmarkText`, `deleteBackward`, `adjustTextPosition`).
///
/// Without this guard, `textDidChange` firing inside `setMarkedText` (after `session.buffer`
/// has already advanced but before `SpatialTouchBuffer.reconcile` runs) causes `sync(toBuffer:)`
/// to see a 1-key mismatch and wipe prior soft keys back to `.oneHot`.
public struct HostTextChangeGuard: Equatable, Sendable {
    public static let defaultSuppressionWindowSeconds: Double = 0.15

    public let suppressionWindowSeconds: Double
    private var activeMutationDepth: Int = 0
    private var lastSelfMutationUptime: Double?
    private var lastMutationBuffer: String?

    public init(suppressionWindowSeconds: Double = defaultSuppressionWindowSeconds) {
        self.suppressionWindowSeconds = max(0, suppressionWindowSeconds)
    }

    public var isApplyingOwnMutation: Bool { activeMutationDepth > 0 }

    public mutating func beginSelfMutation(now: Double) {
        activeMutationDepth += 1
        if now.isFinite {
            lastSelfMutationUptime = now
        }
    }

    public mutating func endSelfMutation(now: Double, buffer: String? = nil) {
        activeMutationDepth = max(0, activeMutationDepth - 1)
        if now.isFinite {
            lastSelfMutationUptime = now
        }
        if let buffer {
            lastMutationBuffer = buffer
        }
    }

    /// Returns `true` when `hostChanged()` was triggered by our own text-proxy mutation and should
    /// preserve `SpatialTouchBuffer`, `TouchOffsetCalibrator`, and `englishTypingPrefix`.
    /// Never suppresses a Secure Input transition (`secureInputChanged == true`) or a change after
    /// `suppressionWindowSeconds` has elapsed.
    public func shouldIgnoreHostChange(
        now: Double,
        currentBuffer: String,
        secureInputChanged: Bool = false
    ) -> Bool {
        if secureInputChanged {
            return false
        }
        if activeMutationDepth > 0 {
            return true
        }
        guard now.isFinite,
              let last = lastSelfMutationUptime,
              now >= last,
              (now - last) <= suppressionWindowSeconds else {
            return false
        }
        if let expectedBuffer = lastMutationBuffer, expectedBuffer != currentBuffer {
            return false
        }
        return true
    }

    public mutating func reset() {
        activeMutationDepth = 0
        lastSelfMutationUptime = nil
        lastMutationBuffer = nil
    }
}
