import Foundation
import SwiftUI
import TaipoCore
import TaipoIME

/// Spec 057 Behavior 8 / Spec 061: the draft rail's UI state. It holds only a read-only projection
/// of the draft (`InlineDraft`), the open target and the picker list; every write goes through
/// `CompositionSession.applyInlineEdit`, so the session keeps the only writable draft and the host
/// shows exactly what the session shows. Spec 061 removed the in-place retype slot: retyping goes
/// through the host text field and the spacebar cursor glide.
@MainActor
final class InlineDraftCoordinator: ObservableObject {
    /// `focusing`: Spec 061 GB1 `previewFocusOnly` — a spacebar glide moved the highlight to a grain
    /// without opening the grid. A tap on that grain (or a spacebar tap) opens the grid.
    enum Mode: Equatable { case idle, focusing, picking }
    /// Spec 057 Behavior 7: what the composing rail shows outside picking. A new
    /// composition starts on the sentence candidates; `⌄` (Spec 062 CX1) switches to the per-grain draft.
    enum RailView: Equatable { case sentenceCandidates, grainEditing }

    struct GridCandidate: Hashable {
        let text: String
        let index: Int
    }

    /// What the rail draws: a cheap split of `markedText`, or the full draft's grains while picking.
    @Published private(set) var tokens: [InlineDraftToken] = []
    @Published private(set) var canUndo = false
    @Published private(set) var mode: Mode = .idle
    @Published private(set) var railView: RailView = .sentenceCandidates
    @Published private(set) var selectedIndex: Int?
    @Published private(set) var grid: [GridCandidate] = []
    /// The grain that just changed, for the short confirmation flash.
    @Published private(set) var justSavedIndex: Int?

    private var lastSyncedBuffer = ""
    /// The full draft (keys per grain), computed on a tap only: it costs a decode on long input.
    private var draft: InlineDraft?
    private var target: InlineEditTarget?
    private weak var bridge: KeyboardBridge?
    private var lexicon: SegmentCorrectionLexicon?
    /// Called after every write: sync the host's marked text and the keyboard model.
    var afterWrite: () -> Void = {}
    var haptic: () -> Void = {}
    var onPickerOpen: () -> Void = {}
    /// Spec 062 CX2: after a pick go on with the next character (the 「分段上字」 trial); otherwise collapse.
    var keepsPickerOpen: () -> Bool = { false }
    /// Spec 062 CX1 (trial on): the sentence for the last keys is still on its way.
    var isAnswerPending: () -> Bool = { false }
    /// Starts that conversion again: an earlier grid may have stopped it.
    var requestAnswer: () -> Void = {}
    /// `⌄` was tapped before that sentence arrived: its first character opens then.
    private var opensFirstGrainWithAnswer = false
    /// Spec 062 CX3 (trial on): the last character of the draft was picked: the keyboard sends the sentence.
    var onPickedLast: () -> Void = {}
    /// Asked before such a pick changes anything. False: the field of the draft is not there now; the tap does nothing.
    var maySendPick: () -> Bool = { true }
    /// Spec 062 LK7: a pick was written (the trial is on): the keyboard decodes the text to its right again.
    var onPicked: () -> Void = {}
    /// Spec 062 LK7: the user went to another grain, or lifted the finger from the grid.
    var onUserMoved: () -> Void = {}
    var onGridReleased: () -> Void = {}
    /// The draft right before the last pick; the host may still show it for a moment.
    private(set) var textBeforePick = ""
    /// Counts the lists the grid showed. A tap on a cell of an older list is dropped.
    private(set) var gridEpoch = 0
    private(set) var isGridPressed = false

    func attach(bridge: KeyboardBridge, lexicon: SegmentCorrectionLexicon?) {
        self.bridge = bridge
        self.lexicon = lexicon
    }

    var isPicking: Bool { mode == .picking }
    var isFocusing: Bool { mode == .focusing }
    var selectedGrain: InlineDraftGrain? {
        guard let selectedIndex, let draft, draft.grains.indices.contains(selectedIndex) else { return nil }
        return draft.grains[selectedIndex]
    }

    /// Re-reads the session. Called by the keyboard model after every change; cheap on every key.
    func sync() {
        guard let session = bridge?.session else { reset(); return }
        // Spec 062 RV1: a new key ends the flash, so the strip follows the end of the draft again.
        if session.buffer != lastSyncedBuffer {
            lastSyncedBuffer = session.buffer
            if justSavedIndex != nil { justSavedIndex = nil }
            opensFirstGrainWithAnswer = false
        }
        if session.buffer.isEmpty, railView != .sentenceCandidates { railView = .sentenceCandidates }
        if mode != .idle, session.draftRevision == target?.revision { return }
        if mode != .idle { closePicker() }
        let fresh = session.buffer.isEmpty ? [] : InlineDraftToken.tokens(of: session.markedText)
        if fresh != tokens { tokens = fresh }
        let undo = session.canUndoInlineEdit
        if undo != canUndo { canUndo = undo }
        if !keepsPickerOpen() { opensFirstGrainWithAnswer = false }
        if opensFirstGrainWithAnswer, !isAnswerPending() { openFirstGrain() }
    }

    func reset() {
        railView = .sentenceCandidates
        tokens = []
        canUndo = false
        closePicker()
    }

    // MARK: - Rail view

    /// The rail shows the draft grains to tap and pick (`⌄`, a spacebar glide).
    func enterGrainEditing() {
        guard !tokens.isEmpty, railView != .grainEditing else { return }
        haptic()
        railView = .grainEditing
    }

    /// Spec 062 CX1: `⌄` on the composing rail. Trial on: the grid of the first character that can be changed
    /// opens at once. Trial off: only when one is left; otherwise the per-grain draft shows.
    func expand() {
        if keepsPickerOpen() {
            if isAnswerPending() {
                // An open grid would stop the conversion: wait for the sentence on the per-grain draft.
                enterGrainEditing()
                opensFirstGrainWithAnswer = railView == .grainEditing
                requestAnswer()
            } else {
                openFirstGrain()
            }
            return
        }
        let editable = tokens.indices.filter { tokens[$0].isEditable }
        if editable.count == 1, railView != .grainEditing {
            railView = .grainEditing
            if openGrain(editable[0]) { return }
        }
        enterGrainEditing()
    }

    /// The trial was switched off: nothing opens on its own any more.
    func trialEnded() { opensFirstGrainWithAnswer = false }

    private func openFirstGrain() {
        opensFirstGrainWithAnswer = false
        guard !tokens.isEmpty else { return }
        railView = .grainEditing
        // The full draft may not let the first one be changed: then the next.
        for index in tokens.indices where tokens[index].isEditable && openGrain(index) { return }
    }

    /// The composing rail shows the grains after `⌄`, and also when there is no sentence
    /// candidate: an applied edit pins the whole draft, so the session has no sentence list
    /// until more keys arrive.
    func showsGrains(sentenceCandidateCount: Int) -> Bool {
        railView == .grainEditing || sentenceCandidateCount == 0
    }

    /// `⌃`: back to the sentence candidates; every applied edit stays.
    func showSentenceCandidates() {
        collapse()
        opensFirstGrainWithAnswer = false
        railView = .sentenceCandidates
    }

    // MARK: - Picking

    /// Tap on token `index`: compute the full draft, find the grain at that character, and open
    /// the full homophone grid on it. A second tap on the open grain closes the grid; a tap on the
    /// focused grain (Spec 061 GB1 `previewFocusOnly`) opens it.
    func tapGrain(_ index: Int) {
        guard tokens.indices.contains(index) else { return }
        if mode == .picking, selectedIndex == index { collapse(); return }
        onUserMoved()
        openGrain(index)
    }

    /// Spec 061 GB1: a spacebar tap while a glide left the focus on a grain opens that grain's grid.
    /// False when nothing is focused (the tap stays a space).
    @discardableResult
    func openFocusedGrain() -> Bool {
        guard mode == .focusing, let index = selectedIndex else { return false }
        return openGrain(index)
    }

    /// Spacebar glide in the per-grain draft or the picker: step `offset` editable grains (left
    /// < 0, right > 0), skipping punctuation and stopping at both ends. With no grain open, a
    /// left glide starts on the last editable grain and a right glide on the first. Each step
    /// opens that grain's grid through the same path as a tap (`openGrain`), never the toggle.
    /// Spec 061 GB1: with `openGrid == false` (`previewFocusOnly`) each step only moves the focus.
    func stepSelection(by offset: Int, openGrid: Bool = true) {
        guard offset != 0 else { return }
        onUserMoved()
        for _ in 0 ..< abs(offset) {
            let editable = tokens.indices.filter { tokens[$0].isEditable }
            var ahead: [Int]
            if mode != .idle, let current = selectedIndex {
                ahead = editable.filter { offset > 0 ? $0 > current : $0 < current }
            } else {
                ahead = editable
            }
            if offset < 0 { ahead.reverse() }
            // The cheap split can call a grain editable that the full draft does not (the
            // undecoded tail): try the next one inward instead of stopping.
            guard ahead.contains(where: { openGrain($0, openGrid: openGrid) }) else { return }
        }
    }

    /// Opens the grid on token `index` (a tap or a glide step); false when nothing opened. With
    /// `openGrid == false` only the focus moves (Spec 061 GB1), the grid stays closed.
    @discardableResult
    private func openGrain(_ index: Int, openGrid: Bool = true) -> Bool {
        guard let session = bridge?.session, tokens.indices.contains(index) else { return false }
        let offset = InlineDraftToken.offsets(tokens)[index]
        guard let full = (mode != .idle && draft?.revision == session.draftRevision) ? draft : session.inlineDraft()
        else { return false }
        let grainTokens = full.grains.map(InlineDraftToken.init)
        let grainOffsets = InlineDraftToken.offsets(grainTokens)
        guard let real = grainOffsets.indices.last(where: { grainOffsets[$0] <= offset }),
              let target = full.target(at: real) else { return false }
        haptic()
        opensFirstGrainWithAnswer = false
        draft = full
        tokens = grainTokens
        self.target = target
        selectedIndex = real
        guard openGrid else {
            grid = []
            mode = .focusing
            return true
        }
        showGrid(for: target.grain)
        mode = .picking
        onPickerOpen()
        return true
    }

    private func showGrid(for grain: InlineDraftGrain) {
        grid = Self.candidates(for: grain, lexicon: lexicon).enumerated().map { GridCandidate(text: $1, index: $0) }
        gridEpoch += 1
        isGridPressed = false
    }

    /// Spec 062 LK7: the text to the right of the pick was decoded again. The open grain stays open; its grid
    /// changes only when the character did. Call before `sync()`, which closes a grid of an older revision.
    func followRecompute() {
        guard mode != .idle, let session = bridge?.session, let index = selectedIndex, let full = session.inlineDraft(),
              let target = full.target(at: index) else { return }
        let isSame = target.grain.text == self.target?.grain.text && target.grain.lookupKeys == self.target?.grain.lookupKeys
        draft = full
        tokens = full.grains.map(InlineDraftToken.init)
        self.target = target
        if mode == .picking, !isSame { showGrid(for: target.grain) }
    }

    /// Spec 062 LK7: a finger is on a grid cell: the list under it must not change.
    func cellPressChanged(_ isPressed: Bool) {
        guard isPressed != isGridPressed else { return }
        isGridPressed = isPressed
        // The tap itself runs first: a pick makes the waiting result stale.
        if !isPressed { DispatchQueue.main.async { [weak self] in self?.onGridReleased() } }
    }

    /// Spec 057 Behavior 8 / Spec 061 PK1: a pick applies at once, changes only that grain, and
    /// collapses back to the keyboard. Spec 062 CX2 (trial on): the grid goes on with the next
    /// character to the right, or stays when the rest cannot be changed. CX3: the last character of the draft
    /// ends the edit and the keyboard sends the sentence.
    /// Spec 062 LK7 (trial on): then the text to the right is decoded again. `epoch`: the list the tapped
    /// cell belongs to.
    func pick(_ text: String, epoch: Int? = nil) {
        guard let session = bridge?.session, let target, epoch == nil || epoch == gridEpoch else { return }
        let index = target.grainIndex
        let goesOn = keepsPickerOpen()
        let isLast = goesOn && index == (draft?.grains.count ?? 0) - 1
        if isLast, !maySendPick() { return }
        let before = session.markedText
        guard case .applied = session.applyInlineEdit(target, .replace(text), staysWhole: goesOn) else { collapse(); afterWrite(); return }
        haptic()
        closePicker()
        if isLast {
            railView = .sentenceCandidates
            afterWrite()
            onPickedLast()
            return
        }
        flash(index)
        afterWrite()
        guard goesOn else { return }
        defer {
            textBeforePick = before
            onPicked()
            textBeforePick = ""
        }
        let others = tokens.indices.filter { tokens[$0].isEditable && $0 != index }
        for next in others.filter({ $0 > index }) + [index] where openGrain(next) { return }
    }

    /// Spec 062 SP14: the texts the grid offers for `grain`, in the grid's order.
    func homophones(of grain: InlineDraftGrain) -> [String] { Self.candidates(for: grain, lexicon: lexicon) }

    func deleteSelected() {
        guard let session = bridge?.session, let target else { return }
        _ = session.applyInlineEdit(target, .delete, staysWhole: keepsPickerOpen())
        haptic()
        closePicker()
        afterWrite()
    }

    /// `chevron.down`: close the grid (or drop the glide focus); every applied edit stays.
    func collapse() {
        guard mode != .idle else { return }
        closePicker()
    }

    func undo() {
        guard let session = bridge?.session, session.undoInlineEdit() != nil else { return }
        haptic()
        closePicker()
        afterWrite()
    }

    /// Another action (page switch, emoji, host change): close the grid; every applied edit stays.
    func leave() {
        collapse()
    }

    /// Host change, Secure Input flip, keyboard gone: close everything without writing to the host.
    func dropWithoutWriting() {
        mode = .idle
        reset()
    }

    // MARK: - Helpers

    private func closePicker() {
        mode = .idle
        target = nil
        draft = nil
        grid = []
        isGridPressed = false
        selectedIndex = nil
    }

    private func flash(_ index: Int) {
        justSavedIndex = index
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
            if self?.justSavedIndex == index { self?.justSavedIndex = nil }
        }
    }

    /// Spec 057 Behavior 8: every homophone (no 24-cell cap) for a Chinese grain; for an English
    /// word its case variants, then the Chinese words its keys spell and the raw keys.
    /// An English word gets the offline spelling guesses too (`EnglishSpellingSuggester`): before
    /// the case variants when the word is misspelled, after them otherwise. Chinese grains never
    /// call the spell checker.
    static func candidates(for grain: InlineDraftGrain, lexicon: SegmentCorrectionLexicon?,
                           spellingGuesses: ((String) -> EnglishSpellingSuggester.Result)? = nil) -> [String] {
        var out: [String] = []
        var seen: Set<String> = [grain.text]
        func add(_ text: String) {
            let t = text.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, seen.insert(t).inserted else { return }
            out.append(t)
        }
        if grain.isEnglish {
            let spelling = spellingGuesses?(grain.text) ?? EnglishSpellingSuggester.shared.suggestions(for: grain.text)
            if spelling.misspelled { spelling.guesses.forEach(add) }
            let lower = grain.text.lowercased()
            add(lower)
            add(lower.prefix(1).uppercased() + lower.dropFirst())
            add(grain.text.uppercased())
            if !spelling.misspelled { spelling.guesses.forEach(add) }
        }
        let piece = SegmentEditPiece(text: grain.text, keys: grain.lookupKeys, language: grain.language,
                                     beamAlternatives: grain.beamAlternatives)
        let model = SegmentCorrectionModel(snapshot: SegmentEditSnapshot(text: grain.text, pieces: [piece],
                                                                         sentenceAlternatives: []),
                                           lexicon: lexicon)
        if model.segments.count == 1 {
            for replacement in model.allReplacements(at: 0) { add(replacement.text) }
        }
        return out
    }
}
