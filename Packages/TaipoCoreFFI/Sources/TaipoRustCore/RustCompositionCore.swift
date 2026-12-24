// Spec 079: Swift adapter for CompositionCore v2 over UniFFI, with revocable shared personal memory and
// pressed-moment candidate snapshot validation. Public types and factory live outside `#if canImport` so
// no-Rust iOS simulator builds compile and cleanly degrade (`Factory` returns `nil`).
import Foundation
import TaipoCore

public enum RustCompositionMemoryMode: Sendable, Equatable {
    case none
    case replaceAfterDecode
    case hintBeforeDecode
}

public struct RustCompositionSettings: Sendable, Equatable {
    public var segmentPrefix: Bool
    public var learning: Bool

    public init(segmentPrefix: Bool = false, learning: Bool = false) {
        self.segmentPrefix = segmentPrefix
        self.learning = learning
    }
}

public struct RustCompositionKeyProb: Sendable, Equatable {
    public let ch: String
    public let prob: Float

    public init(ch: String, prob: Float) {
        self.ch = ch
        self.prob = prob
    }
}

public struct RustCompositionTouch: Sendable, Equatable {
    public let x: Float
    public let y: Float
    public let keyProbs: [RustCompositionKeyProb]

    public init(x: Float, y: Float, keyProbs: [RustCompositionKeyProb] = []) {
        self.x = x
        self.y = y
        self.keyProbs = keyProbs
    }
}

public enum RustCompositionDir: Sendable, Equatable {
    case left
    case right
    case up
    case down
}

public enum RustCompositionSide: Sendable, Equatable {
    case left
    case right
}

public enum RustCompositionCandidateKind: Sendable, Equatable {
    case sentence
    case caseVariant
    case homophone
    case memory
    case raw
}

public struct RustCompositionCandidate: Sendable, Equatable {
    public let text: String
    public let kind: RustCompositionCandidateKind

    public init(text: String, kind: RustCompositionCandidateKind) {
        self.text = text
        self.kind = kind
    }
}

public struct RustCompositionReplyRow: Sendable, Equatable {
    public let text: String
    public let margins: [Float]?

    public init(text: String, margins: [Float]? = nil) {
        self.text = text
        self.margins = margins
    }
}

public enum RustCompositionEvent: Sendable, Equatable {
    case key(ch: String, touch: RustCompositionTouch? = nil)
    case backspace
    case confirm
    case cancel
    case pause
    case decodeReply(id: UInt64, rows: [RustCompositionReplyRow])
    case decodeFailed(id: UInt64)
    case tapSegment(revision: UInt64, text: String)
    case tapHomophone(revision: UInt64, text: String)
    case pickCharacter(revision: UInt64, index: Int, text: String)
    case sendPicked(token: UInt64)
    case sendRejected(token: UInt64)
    case chooseCandidate(revision: UInt64, text: String, kind: RustCompositionCandidateKind)
    case flick(RustCompositionDir)
    case step(RustCompositionSide)
    case setSecure(Bool)
    case setSegmentPrefix(Bool)
    case setLearning(Bool)
    case setContext(String)
    case fieldLost
}

public enum RustCompositionPassKey: Sendable, Equatable {
    case char(String)
    case backspace
    case confirm
    case cancel
    case flick(RustCompositionDir)
    case step(RustCompositionSide)
}

public enum RustCompositionPurpose: Sendable, Equatable {
    case pause
    case lock
    case recompute
    case commitWait
}

public struct RustCompositionHint: Sendable, Equatable {
    public let keys: String
    public let text: String

    public init(keys: String, text: String) {
        self.keys = keys
        self.text = text
    }
}

public struct RustCompositionDecodeRequest: Sendable, Equatable {
    public let id: UInt64
    public let purpose: RustCompositionPurpose
    public let keys: String
    public let forcedPrefix: String?
    public let beam: UInt8
    public let hints: [RustCompositionHint]
    public let touches: [RustCompositionTouch?]

    public init(
        id: UInt64,
        purpose: RustCompositionPurpose,
        keys: String,
        forcedPrefix: String?,
        beam: UInt8,
        hints: [RustCompositionHint],
        touches: [RustCompositionTouch?]
    ) {
        self.id = id
        self.purpose = purpose
        self.keys = keys
        self.forcedPrefix = forcedPrefix
        self.beam = beam
        self.hints = hints
        self.touches = touches
    }
}

public enum RustCompositionSendKind: Sendable, Equatable {
    case endOfDraft
    case confirm
}

public struct RustCompositionSendWait: Sendable, Equatable {
    public let token: UInt64
    public let kind: RustCompositionSendKind

    public init(token: UInt64, kind: RustCompositionSendKind) {
        self.token = token
        self.kind = kind
    }
}

public enum RustCompositionEffect: Sendable, Equatable {
    case commit(text: String)
    case passThrough(key: RustCompositionPassKey)
    case decode(request: RustCompositionDecodeRequest)
    case cancelDecode(id: UInt64)
    case learn(keys: String, text: String, context: String)
    case sendReady(token: UInt64, kind: RustCompositionSendKind)
}

public struct RustCompositionGrainView: Sendable, Equatable {
    public let text: String
    public let start: Int
    public let end: Int
    public let chosen: Bool
    public let locked: Bool
    public let margin: Float?

    public init(text: String, start: Int, end: Int, chosen: Bool, locked: Bool, margin: Float?) {
        self.text = text
        self.start = start
        self.end = end
        self.chosen = chosen
        self.locked = locked
        self.margin = margin
    }
}

public struct RustCompositionDisplayState: Sendable, Equatable {
    public let revision: UInt64
    public let preedit: String
    public let grains: [RustCompositionGrainView]
    public let locked: Int
    public let caret: Int
    public let framed: Bool
    public let suspicious: [Int]
    public let candidates: [RustCompositionCandidate]
    public let segments: [String]
    public let homophones: [String]
    public let consumed: Bool
    public let sendWait: RustCompositionSendWait?
    public let segmentPrefix: Bool
    public let protectedDigits: Bool

    public init(
        revision: UInt64 = 0,
        preedit: String = "",
        grains: [RustCompositionGrainView] = [],
        locked: Int = 0,
        caret: Int = 0,
        framed: Bool = false,
        suspicious: [Int] = [],
        candidates: [RustCompositionCandidate] = [],
        segments: [String] = [],
        homophones: [String] = [],
        consumed: Bool = false,
        sendWait: RustCompositionSendWait? = nil,
        segmentPrefix: Bool = false,
        protectedDigits: Bool = false
    ) {
        self.revision = revision
        self.preedit = preedit
        self.grains = grains
        self.locked = locked
        self.caret = caret
        self.framed = framed
        self.suspicious = suspicious
        self.candidates = candidates
        self.segments = segments
        self.homophones = homophones
        self.consumed = consumed
        self.sendWait = sendWait
        self.segmentPrefix = segmentPrefix
        self.protectedDigits = protectedDigits
    }
}

public struct RustCompositionStep: Sendable, Equatable {
    public let display: RustCompositionDisplayState
    public let effects: [RustCompositionEffect]

    public init(display: RustCompositionDisplayState, effects: [RustCompositionEffect]) {
        self.display = display
        self.effects = effects
    }
}

/// Pressed-moment candidate identity recorded at touch-down (Spec 078 §1, Spec 079 §4.3).
public struct RustCandidatePressSnapshot: Sendable, Equatable {
    public let revision: UInt64
    public let text: String
    public let kind: RustCompositionCandidateKind

    public init(revision: UInt64, text: String, kind: RustCompositionCandidateKind) {
        self.revision = revision
        self.text = text
        self.kind = kind
    }
}

#if canImport(taipo_core_ffiFFI)
internal struct RustDictCoreConstructors: Sendable {
    let makeBundled: @Sendable (CompositionSettings, CompositionMemoryMode) -> TaipoCompositionCore
    let makeWithTsv: @Sendable (CompositionSettings, String, CompositionMemoryMode) throws -> TaipoCompositionCore
}

internal final class BoundHandleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: (any PersonalMemoryReadHandle)?

    init(_ handle: (any PersonalMemoryReadHandle)?) {
        self.handle = handle
    }

    func get() -> (any PersonalMemoryReadHandle)? {
        lock.withLock { handle }
    }

    func clear() {
        lock.withLock { handle = nil }
    }
}

internal final class RustReadBindingRegistry: @unchecked Sendable {
    static let shared = RustReadBindingRegistry()
    private let lock = NSLock()
    private var entries: [ObjectIdentifier: RustDictCoreConstructors] = [:]

    private init() {}

    func register(_ ctors: RustDictCoreConstructors, for token: PersonalMemoryReadToken) {
        let key = ObjectIdentifier(token)
        lock.withLock { entries[key] = ctors }
        // Remove immediately upon revocation so the registered closures release their strong ref to TaipoUserDict.
        token.observeRevocation { [weak self] in
            _ = self?.lock.withLock { self?.entries.removeValue(forKey: key) }
        }
    }

    func constructors(for token: PersonalMemoryReadToken) -> RustDictCoreConstructors? {
        guard !token.isRevoked else { return nil }
        return lock.withLock { entries[ObjectIdentifier(token)] }
    }

    internal func contains(token: PersonalMemoryReadToken) -> Bool {
        lock.withLock { entries[ObjectIdentifier(token)] != nil }
    }
}

internal final class RustPersonalMemoryReadHandle: PersonalMemoryReadHandle, @unchecked Sendable {
    public let token: PersonalMemoryReadToken
    private let lock = NSLock()
    private var dict: TaipoUserDict?

    init(dict: TaipoUserDict, token: PersonalMemoryReadToken) {
        self.token = token
        self.dict = dict
        token.observeRevocation { [weak self] in
            self?.clearDict()
        }
    }

    private func clearDict() {
        lock.withLock { dict = nil }
    }

    internal func _debugDict() -> TaipoUserDict? {
        lock.withLock { dict }
    }

    public func applyClock(_ reading: PersonalMemoryClockReading) throws {
        guard !token.isRevoked else { throw PersonalMemoryStoreError.unavailable }
        let current: TaipoUserDict? = lock.withLock { dict }
        guard let current, !token.isRevoked else { throw PersonalMemoryStoreError.unavailable }
        switch reading {
        case let .finite(seconds):
            guard seconds.isFinite else { throw PersonalMemoryStoreError.unavailable }
            try current.setNow(now: seconds)
        case .invalid:
            throw PersonalMemoryStoreError.unavailable
        }
    }
}
#endif

public final class RustCompositionCore {
    #if canImport(taipo_core_ffiFFI)
    private let ffiCore: TaipoCompositionCore
    internal let handleBox: BoundHandleBox
    private var lastDisplay: RustCompositionDisplayState
    private var trackedRevision: UInt64
    private var capturedPresses: [RustCandidatePressSnapshot] = []

    fileprivate init(ffiCore: TaipoCompositionCore, handleBox: BoundHandleBox) {
        self.ffiCore = ffiCore
        self.handleBox = handleBox
        let initial = RustCompositionDisplayState(ffiCore.display())
        self.lastDisplay = initial
        self.trackedRevision = initial.revision
    }

    internal func _debugFFICore() -> TaipoCompositionCore { ffiCore }
    #else
    private init() {}
    #endif

    public func display() -> RustCompositionDisplayState {
        #if canImport(taipo_core_ffiFFI)
        let current = RustCompositionDisplayState(ffiCore.display())
        syncDisplay(current)
        return current
        #else
        return RustCompositionDisplayState()
        #endif
    }

    public func keys() -> String {
        #if canImport(taipo_core_ffiFFI)
        return ffiCore.keys()
        #else
        return ""
        #endif
    }

    public func pendingID() -> UInt64? {
        #if canImport(taipo_core_ffiFFI)
        return ffiCore.pendingId()
        #else
        return nil
        #endif
    }

    public func endsDraft(_ event: RustCompositionEvent) -> Bool {
        #if canImport(taipo_core_ffiFFI)
        guard let ffiEvent = event.toFFI() else { return false }
        return ffiCore.endsDraft(event: ffiEvent)
        #else
        return false
        #endif
    }

    /// Records the exact pressed-moment candidate identity at `index` in the currently displayed candidates.
    /// Valid across same-`revision` `DecodeReply` reorders (Spec 078:64, 74, 343).
    public func captureCandidatePress(at index: Int) -> RustCandidatePressSnapshot? {
        #if canImport(taipo_core_ffiFFI)
        guard index >= 0 && index < lastDisplay.candidates.count else { return nil }
        let cand = lastDisplay.candidates[index]
        let snap = RustCandidatePressSnapshot(revision: lastDisplay.revision, text: cand.text, kind: cand.kind)
        recordCapturedPress(snap)
        return snap
        #else
        return nil
        #endif
    }

    /// Records the exact pressed-moment candidate identity matching `text` (by `unicodeScalars`) and `kind`.
    /// Rejects strings not currently shown (including NFC-equivalent unshown compatibility forms).
    public func captureCandidatePress(text: String, kind: RustCompositionCandidateKind) -> RustCandidatePressSnapshot? {
        #if canImport(taipo_core_ffiFFI)
        let targetScalars = Array(text.unicodeScalars)
        guard let cand = lastDisplay.candidates.first(where: {
            $0.kind == kind && Array($0.text.unicodeScalars) == targetScalars
        }) else {
            return nil
        }
        let snap = RustCandidatePressSnapshot(revision: lastDisplay.revision, text: cand.text, kind: cand.kind)
        recordCapturedPress(snap)
        return snap
        #else
        return nil
        #endif
    }

    /// Commits a previously captured pressed-moment candidate snapshot.
    public func chooseCandidate(
        _ snapshot: RustCandidatePressSnapshot,
        clock: PersonalMemoryClockReading? = nil
    ) -> RustCompositionStep {
        handle(.chooseCandidate(revision: snapshot.revision, text: snapshot.text, kind: snapshot.kind), clock: clock)
    }

    public func handle(_ event: RustCompositionEvent, clock: PersonalMemoryClockReading? = nil) -> RustCompositionStep {
        #if canImport(taipo_core_ffiFFI)
        if case let .chooseCandidate(revision, text, kind) = event {
            guard isValidCandidateSelection(revision: revision, text: text, kind: kind) else {
                return RustCompositionStep(display: lastDisplay, effects: [])
            }
        }
        guard let ffiEvent = event.toFFI() else {
            return RustCompositionStep(display: lastDisplay, effects: [])
        }
        let allowLookup: Bool
        if let boundHandle = handleBox.get(), !boundHandle.token.isRevoked {
            if let clock {
                do {
                    try boundHandle.applyClock(clock)
                    allowLookup = !boundHandle.token.isRevoked
                } catch {
                    allowLookup = false
                }
            } else {
                allowLookup = !boundHandle.token.isRevoked
            }
        } else {
            allowLookup = false
        }
        let step = RustCompositionStep(ffiCore.handleWithLookup(event: ffiEvent, allowMemoryLookup: allowLookup))
        syncDisplay(step.display)
        return step
        #else
        return RustCompositionStep(display: RustCompositionDisplayState(), effects: [])
        #endif
    }

    #if canImport(taipo_core_ffiFFI)
    private func syncDisplay(_ display: RustCompositionDisplayState) {
        lastDisplay = display
        if display.revision != trackedRevision {
            trackedRevision = display.revision
            capturedPresses.removeAll()
        }
    }

    private func recordCapturedPress(_ snap: RustCandidatePressSnapshot) {
        if snap.revision != trackedRevision {
            trackedRevision = snap.revision
            capturedPresses.removeAll()
        }
        let scalars = Array(snap.text.unicodeScalars)
        if !capturedPresses.contains(where: {
            $0.revision == snap.revision && $0.kind == snap.kind && Array($0.text.unicodeScalars) == scalars
        }) {
            capturedPresses.append(snap)
        }
    }

    private func isValidCandidateSelection(
        revision: UInt64,
        text: String,
        kind: RustCompositionCandidateKind
    ) -> Bool {
        guard revision == lastDisplay.revision else { return false }
        let targetScalars = Array(text.unicodeScalars)
        if lastDisplay.candidates.contains(where: {
            $0.kind == kind && Array($0.text.unicodeScalars) == targetScalars
        }) {
            return true
        }
        return capturedPresses.contains(where: {
            $0.revision == revision && $0.kind == kind && Array($0.text.unicodeScalars) == targetScalars
        })
    }
    #endif
}

public enum RustCompositionCoreFactory {
    public static func make(
        settings: RustCompositionSettings,
        memoryHandle: (any PersonalMemoryReadHandle)?,
        applier: RustCompositionMemoryMode
    ) -> RustCompositionCore? {
        #if canImport(taipo_core_ffiFFI)
        let ffiSettings = settings.toFFI()
        let ffiApplier = applier.toFFI()
        if let handle = memoryHandle,
           !handle.token.isRevoked,
           let ctors = RustReadBindingRegistry.shared.constructors(for: handle.token) {
            let ffiCore = ctors.makeBundled(ffiSettings, ffiApplier)
            let handleBox = BoundHandleBox(handle)
            // Capture ONLY Sendable objects (`BoundHandleBox` and `TaipoCompositionCore`), never `RustCompositionCore`.
            handle.token.observeRevocation { [weak handleBox, weak ffiCore] in
                ffiCore?.revokeMemory()
                handleBox?.clear()
            }
            return RustCompositionCore(ffiCore: ffiCore, handleBox: handleBox)
        }
        let ffiCore = TaipoCompositionCore(settings: ffiSettings, memory: nil, applier: ffiApplier)
        return RustCompositionCore(ffiCore: ffiCore, handleBox: BoundHandleBox(nil))
        #else
        return nil
        #endif
    }

    public static func makeWithTsv(
        settings: RustCompositionSettings,
        zhTsv: String,
        memoryHandle: (any PersonalMemoryReadHandle)?,
        applier: RustCompositionMemoryMode
    ) throws -> RustCompositionCore? {
        #if canImport(taipo_core_ffiFFI)
        let ffiSettings = settings.toFFI()
        let ffiApplier = applier.toFFI()
        if let handle = memoryHandle,
           !handle.token.isRevoked,
           let ctors = RustReadBindingRegistry.shared.constructors(for: handle.token) {
            let ffiCore = try ctors.makeWithTsv(ffiSettings, zhTsv, ffiApplier)
            let handleBox = BoundHandleBox(handle)
            handle.token.observeRevocation { [weak handleBox, weak ffiCore] in
                ffiCore?.revokeMemory()
                handleBox?.clear()
            }
            return RustCompositionCore(ffiCore: ffiCore, handleBox: handleBox)
        }
        let ffiCore = try TaipoCompositionCore.newWithTsv(
            settings: ffiSettings,
            zhTsv: zhTsv,
            memory: nil,
            applier: ffiApplier
        )
        return RustCompositionCore(ffiCore: ffiCore, handleBox: BoundHandleBox(nil))
        #else
        return nil
        #endif
    }
}

#if canImport(taipo_core_ffiFFI)
private extension RustCompositionMemoryMode {
    func toFFI() -> CompositionMemoryMode {
        switch self {
        case .none: return .none
        case .replaceAfterDecode: return .replaceAfterDecode
        case .hintBeforeDecode: return .hintBeforeDecode
        }
    }
}

private extension RustCompositionSettings {
    func toFFI() -> CompositionSettings {
        CompositionSettings(segmentPrefix: segmentPrefix, learning: learning)
    }
}

private extension RustCompositionKeyProb {
    func toFFI() -> CompositionKeyProb {
        CompositionKeyProb(ch: ch, prob: prob)
    }

    init(_ ffi: CompositionKeyProb) {
        self.init(ch: ffi.ch, prob: ffi.prob)
    }
}

private extension RustCompositionTouch {
    func toFFI() -> CompositionTouch {
        CompositionTouch(x: x, y: y, keyProbs: keyProbs.map { $0.toFFI() })
    }

    init(_ ffi: CompositionTouch) {
        self.init(x: ffi.x, y: ffi.y, keyProbs: ffi.keyProbs.map(RustCompositionKeyProb.init))
    }
}

private extension RustCompositionDir {
    func toFFI() -> CompositionDir {
        switch self {
        case .left: return .left
        case .right: return .right
        case .up: return .up
        case .down: return .down
        }
    }

    init(_ ffi: CompositionDir) {
        switch ffi {
        case .left: self = .left
        case .right: self = .right
        case .up: self = .up
        case .down: self = .down
        }
    }
}

private extension RustCompositionSide {
    func toFFI() -> CompositionSide {
        switch self {
        case .left: return .left
        case .right: return .right
        }
    }

    init(_ ffi: CompositionSide) {
        switch ffi {
        case .left: self = .left
        case .right: self = .right
        }
    }
}

private extension RustCompositionCandidateKind {
    func toFFI() -> CompositionCandidateKind {
        switch self {
        case .sentence: return .sentence
        case .caseVariant: return .caseVariant
        case .homophone: return .homophone
        case .memory: return .memory
        case .raw: return .raw
        }
    }

    init(_ ffi: CompositionCandidateKind) {
        switch ffi {
        case .sentence: self = .sentence
        case .caseVariant: self = .caseVariant
        case .homophone: self = .homophone
        case .memory: self = .memory
        case .raw: self = .raw
        }
    }
}

private extension RustCompositionCandidate {
    init(_ ffi: CompositionCandidate) {
        self.init(text: ffi.text, kind: RustCompositionCandidateKind(ffi.kind))
    }
}

private extension RustCompositionReplyRow {
    func toFFI() -> CompositionReplyRow {
        // Strictly preserve `margins: nil` vs `margins: []`.
        CompositionReplyRow(text: text, margins: margins)
    }
}

private extension RustCompositionEvent {
    func toFFI() -> CompositionEvent? {
        switch self {
        case let .key(ch, touch):
            return .key(ch: ch, touch: touch?.toFFI())
        case .backspace:
            return .backspace
        case .confirm:
            return .confirm
        case .cancel:
            return .cancel
        case .pause:
            return .pause
        case let .decodeReply(id, rows):
            return .decodeReply(id: id, rows: rows.map { $0.toFFI() })
        case let .decodeFailed(id):
            return .decodeFailed(id: id)
        case let .tapSegment(revision, text):
            return .tapSegment(revision: revision, text: text)
        case let .tapHomophone(revision, text):
            return .tapHomophone(revision: revision, text: text)
        case let .pickCharacter(revision, index, text):
            // Explicit Swift-side range check before constructing UInt32 (no trap on negative or > UInt32.max).
            guard index >= 0 && index <= Int(UInt32.max) else { return nil }
            return .pickCharacter(revision: revision, index: UInt32(index), text: text)
        case let .sendPicked(token):
            return .sendPicked(token: token)
        case let .sendRejected(token):
            return .sendRejected(token: token)
        case let .chooseCandidate(revision, text, kind):
            return .chooseCandidate(revision: revision, text: text, kind: kind.toFFI())
        case let .flick(dir):
            return .flick(dir: dir.toFFI())
        case let .step(side):
            return .step(side: side.toFFI())
        case let .setSecure(enabled):
            return .setSecure(enabled: enabled)
        case let .setSegmentPrefix(enabled):
            return .setSegmentPrefix(enabled: enabled)
        case let .setLearning(enabled):
            return .setLearning(enabled: enabled)
        case let .setContext(text):
            return .setContext(text: text)
        case .fieldLost:
            return .fieldLost
        }
    }
}

private extension RustCompositionPassKey {
    init(_ ffi: CompositionPassKey) {
        switch ffi {
        case let .char(ch): self = .char(ch)
        case .backspace: self = .backspace
        case .confirm: self = .confirm
        case .cancel: self = .cancel
        case let .flick(dir): self = .flick(RustCompositionDir(dir))
        case let .step(side): self = .step(RustCompositionSide(side))
        }
    }
}

private extension RustCompositionPurpose {
    init(_ ffi: CompositionPurpose) {
        switch ffi {
        case .pause: self = .pause
        case .lock: self = .lock
        case .recompute: self = .recompute
        case .commitWait: self = .commitWait
        }
    }
}

private extension RustCompositionHint {
    init(_ ffi: CompositionHint) {
        self.init(keys: ffi.keys, text: ffi.text)
    }
}

private extension RustCompositionDecodeRequest {
    init(_ ffi: CompositionDecodeRequest) {
        self.init(
            id: ffi.id,
            purpose: RustCompositionPurpose(ffi.purpose),
            keys: ffi.keys,
            forcedPrefix: ffi.forcedPrefix,
            beam: ffi.beam,
            hints: ffi.hints.map(RustCompositionHint.init),
            touches: ffi.touches.map { $0.map(RustCompositionTouch.init) }
        )
    }
}

private extension RustCompositionSendKind {
    init(_ ffi: CompositionSendKind) {
        switch ffi {
        case .endOfDraft: self = .endOfDraft
        case .confirm: self = .confirm
        }
    }
}

private extension RustCompositionSendWait {
    init(_ ffi: CompositionSendWait) {
        self.init(token: ffi.token, kind: RustCompositionSendKind(ffi.kind))
    }
}

private extension RustCompositionEffect {
    init(_ ffi: CompositionEffect) {
        switch ffi {
        case let .commit(text):
            self = .commit(text: text)
        case let .passThrough(key):
            self = .passThrough(key: RustCompositionPassKey(key))
        case let .decode(request):
            self = .decode(request: RustCompositionDecodeRequest(request))
        case let .cancelDecode(id):
            self = .cancelDecode(id: id)
        case let .learn(keys, text, context):
            self = .learn(keys: keys, text: text, context: context)
        case let .sendReady(token, kind):
            self = .sendReady(token: token, kind: RustCompositionSendKind(kind))
        }
    }
}

private extension RustCompositionGrainView {
    init(_ ffi: CompositionGrainView) {
        self.init(
            text: ffi.text,
            start: Int(ffi.start),
            end: Int(ffi.end),
            chosen: ffi.chosen,
            locked: ffi.locked,
            margin: ffi.margin
        )
    }
}

private extension RustCompositionDisplayState {
    init(_ ffi: CompositionDisplayState) {
        self.init(
            revision: ffi.revision,
            preedit: ffi.preedit,
            grains: ffi.grains.map(RustCompositionGrainView.init),
            locked: Int(ffi.locked),
            caret: Int(ffi.caret),
            framed: ffi.framed,
            suspicious: ffi.suspicious.map(Int.init),
            candidates: ffi.candidates.map(RustCompositionCandidate.init),
            segments: ffi.segments,
            homophones: ffi.homophones,
            consumed: ffi.consumed,
            sendWait: ffi.sendWait.map(RustCompositionSendWait.init),
            segmentPrefix: ffi.segmentPrefix,
            protectedDigits: ffi.protectedDigits
        )
    }
}

private extension RustCompositionStep {
    init(_ ffi: CompositionStep) {
        self.init(
            display: RustCompositionDisplayState(ffi.display),
            effects: ffi.effects.map(RustCompositionEffect.init)
        )
    }
}
#endif
