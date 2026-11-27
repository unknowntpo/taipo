import Foundation

/// Spec 004 and Spec 034 Stage 4: which decider the IME uses, from `decisionModelEnabled` and
/// `decisionModelSource`. Moved out of the IME's `main.swift` in Stage 5 so its rules have behaviour
/// tests (the Stage 4 verifier's surviving mutants S2, S4):
/// - The switch off: nothing changes (a loaded ClefMini stays until the IME restarts).
/// - A change of source drops the old coordinator (ClefMini's memory is not reliably returned
///   in-process; restart the IME to compare memory).
/// - Shared Qwen helper: a coordinator at once, never a ClefMini load. Stage 5 (Owner decision D1):
///   nothing here reads the voice settings; only the decision-model setting decides.
/// - ClefMini: loaded once in the background; used only if the source is still ClefMini when the
///   load ends, and a source change during the load is applied when it ends.
@MainActor
public final class DecisionSourceSwitch {
    public private(set) var coordinator: DecisionCoordinator?
    private var source: DecisionSource?
    private var loading = false
    private let isEnabled: () -> Bool
    private let wantedSource: () -> DecisionSource
    private let makeShared: () -> any CandidateDecider
    private let loadClef: () async throws -> any CandidateDecider
    private let onLog: (String) -> Void
    /// The running ClefMini load (tests await it).
    public private(set) var loadTask: Task<Void, Never>?

    public init(isEnabled: @escaping () -> Bool, source: @escaping () -> DecisionSource,
                makeShared: @escaping () -> any CandidateDecider,
                loadClef: @escaping () async throws -> any CandidateDecider,
                onLog: @escaping (String) -> Void = { _ in }) {
        self.isEnabled = isEnabled
        wantedSource = source
        self.makeShared = makeShared
        self.loadClef = loadClef
        self.onLog = onLog
    }

    public func refresh() {
        guard isEnabled() else { return }
        let wanted = wantedSource()
        if source != wanted {
            coordinator = nil
            source = nil
        }
        guard coordinator == nil, !loading else { return }
        switch wanted {
        case .sharedQwenHelper:
            coordinator = DecisionCoordinator(decider: makeShared(), delay: .zero)
            source = wanted
            onLog("decision model: shared Qwen3-ASR helper")
        case .clefMini:
            loading = true
            loadTask = Task { @MainActor in
                let start = Date()
                do {
                    let clef = try await self.loadClef()
                    // The source may have changed while loading.
                    if self.wantedSource() == .clefMini {
                        self.coordinator = DecisionCoordinator(decider: clef, delay: .zero)  // the IME already waits for the pause
                        self.source = .clefMini
                    }
                    self.onLog("decision model loaded in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
                } catch {
                    self.onLog("decision model unavailable: \(String(describing: error))")
                }
                self.loading = false
                if self.wantedSource() != .clefMini { self.refresh() }
            }
        }
    }
}
