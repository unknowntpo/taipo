import Foundation
import SwiftUI
import TaipoCore
import TaipoIME
import TaipoKey2Text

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
    /// Spec 069, with 「分段上字」 on: the sentence on top, the phrases and characters, and their pages. `grid` then holds
    /// all its cells. Closed with the trial off: the grid is the list of characters as before.
    @Published private(set) var picker = SegmentPicker()
    /// Spec 068 NR13: the readings left of the grid, and the keys of the highlighted one. Empty: no column.
    @Published private(set) var readings: [NearReading] = []
    @Published private(set) var selectedReadingKeys: String?
    /// The grain that just changed, for the short confirmation flash.
    @Published private(set) var justSavedIndex: Int?

    private var lastSyncedBuffer = ""
    /// The full draft (keys per grain), computed on a tap only: it costs a decode on long input.
    private var draft: InlineDraft?
    private var target: InlineEditTarget?
    private weak var bridge: KeyboardBridge?
    private var lexicon: SegmentCorrectionLexicon?
    /// Spec 065 Behavior 10: the first step of every tap (`true`) and of every answer (`false`). False: a password field.
    var enter: (_ isUser: Bool) -> Bool = { _ in true }
    /// The same first step before the draft itself changes; also false when the draft is of another field.
    var mayEdit: () -> Bool = { true }
    /// Called after every write: sync the host's marked text and the keyboard model.
    var afterWrite: () -> Void = {}
    var haptic: () -> Void = {}
    var onPickerOpen: () -> Void = {}
    /// The 「分段上字」 trial is on: `picker` is used, and after a pick it goes on (Spec 069 SH5); otherwise collapse.
    var keepsPickerOpen: () -> Bool = { false }
    /// Spec 062 CX1 (trial on): the sentence for the last keys is still on its way.
    var isAnswerPending: () -> Bool = { false }
    /// Starts that conversion again: an earlier grid may have stopped it.
    var requestAnswer: () -> Void = {}
    /// `⌄` was tapped before that sentence arrived: the first character nobody picked opens then.
    private var opensFirstGrainWithAnswer = false
    /// Spec 062 CX3 (trial on): the last character of the draft was picked: the keyboard sends the sentence.
    var onPickedLast: () -> Void = {}
    /// Asked before such a pick changes anything. False: the field of the draft is not there now; the tap does nothing.
    var maySendPick: () -> Bool = { true }
    /// Spec 062 LK7: a pick was written (the trial is on): the keyboard decodes the text to its right again.
    var onPicked: () -> Void = {}
    /// Spec 069 SH16: 「刪除」 took back a step or a key; given the keys before it. The touches have to follow.
    var onSteppedBack: (String) -> Void = { _ in }
    /// The sentence candidates show again: they and the prefix words may be older than the last change.
    var onShowCandidates: () -> Void = {}
    /// Spec 062 LK7: the user went to another grain, or lifted the finger from the grid.
    var onUserMoved: () -> Void = {}
    var onGridReleased: () -> Void = {}
    /// The draft right before the last pick; the host may still show it for a moment.
    private(set) var textBeforePick = ""
    /// Counts the lists the grid showed. A tap on a cell of an older list is dropped.
    var gridEpoch: Int { gate.epoch }
    var isGridPressed: Bool { gate.isPressed }

    // Spec 068: the near readings of the open grain, and the fingers and answers that may change the picker.
    private let gate: PickerGate
    private var near: NearReadingPicker { gate.near }
    /// Nil: there are no near readings; the grid is as before.
    var nearRanker: () -> NearReadingRanker? = { nil }
    /// The touch of every key of the draft; nil when not known.
    var draftTouches: () -> [Key2TextSoftKey]? = { nil }
    /// Asks the model; it may never reply.
    var askNext: (NearReadingModelInput, @escaping @MainActor (Key2TextNextCharacters?) -> Void) -> Void = { _, _ in }
    var cancelNext: () -> Void = {}
    /// Spec 065: an answer that comes after the tap may change the draft now.
    var mayWriteLate: () -> Bool = { true }

    /// `after`: 0 is the next turn. A test gives a clock of its own.
    init(after: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = InlineDraftCoordinator.onMainQueue) {
        gate = PickerGate(after: after)
        gate.ranker = { [weak self] in self?.nearRanker() }
        gate.onOutcome = { [weak self] in self?.finish($0) }
        gate.onReleased = { [weak self] in self?.onGridReleased() }
    }

    static func onMainQueue(_ delay: TimeInterval, _ act: @escaping @MainActor () -> Void) {
        if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: act) } else { DispatchQueue.main.async(execute: act) }
    }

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
        if opensFirstGrainWithAnswer, !isAnswerPending() { openFirstLeft() }
    }

    func reset() {
        lastSyncedBuffer = ""
        railView = .sentenceCandidates
        tokens = []
        canUndo = false
        closePicker()
    }

    // MARK: - Rail view

    /// The rail shows the draft grains to tap and pick (`⌄`, a spacebar glide).
    func enterGrainEditing() {
        guard enter(true), !tokens.isEmpty, railView != .grainEditing else { return }
        haptic()
        railView = .grainEditing
    }

    /// Spec 062 CX1: `⌄` on the composing rail. Trial on: the grid of the first character nobody picked (Spec 069 SH19)
    /// opens at once. Trial off: only when one is left; otherwise the per-grain draft shows.
    func expand(preferredGrainAt index: Int? = nil) {
        guard enter(true) else { return }
        if let index, let full = bridge?.session.inlineDraft(),
           openPlace(index, in: full, tokens: full.grains.map(InlineDraftToken.init)) {
            railView = .grainEditing
            return
        }
        if keepsPickerOpen() {
            if isAnswerPending() {
                // An open grid would stop the conversion: wait for the sentence on the per-grain draft.
                enterGrainEditing()
                opensFirstGrainWithAnswer = railView == .grainEditing
                requestAnswer()
            } else {
                openFirstLeft()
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

    /// The trial was switched off: nothing opens on its own any more, and `picker` closes.
    func trialEnded() {
        opensFirstGrainWithAnswer = false
        if picker.target != nil { collapse() }
    }

    private func openFirstLeft() {
        opensFirstGrainWithAnswer = false
        guard !tokens.isEmpty else { return }
        railView = .grainEditing
        guard let full = bridge?.session.inlineDraft(), let place = full.placeToPick else { return }
        openPlace(place, in: full, tokens: full.grains.map(InlineDraftToken.init))
    }

    /// The composing rail shows the grains after `⌄`, and also when there is no sentence
    /// candidate: an applied edit pins the whole draft, so the session has no sentence list
    /// until more keys arrive.
    func showsGrains(sentenceCandidateCount: Int) -> Bool {
        railView == .grainEditing || sentenceCandidateCount == 0
    }

    /// `⌃`: back to the sentence candidates; every applied edit stays.
    func showSentenceCandidates() {
        guard enter(true) else { return }
        collapse()
        opensFirstGrainWithAnswer = false
        railView = .sentenceCandidates
        onShowCandidates()
    }

    // MARK: - Picking

    /// Tap on token `index`: compute the full draft, find the grain at that character, and open
    /// the full homophone grid on it. A second tap on the open grain closes the grid (trial on: it stays, Spec 069
    /// SH2); a tap on the focused grain (Spec 061 GB1 `previewFocusOnly`) opens it. `list`: what the strip showed when the
    /// finger landed; another text at that place now is not opened.
    func tapGrain(_ index: Int, of list: [InlineDraftToken]? = nil) {
        guard enter(true), tokens.indices.contains(index),
              list.map({ InlineDraftToken.isSamePlace(index, from: $0, to: tokens) }) ?? true else { return }
        if mode == .picking, selectedIndex == index {
            if !keepsPickerOpen() { collapse() }
            return
        }
        onUserMoved()
        openGrain(index)
    }

    /// Spec 061 GB1: a spacebar tap while a glide left the focus on a grain opens that grain's grid.
    /// False when nothing is focused (the tap stays a space).
    @discardableResult
    func openFocusedGrain(needsHaptic: Bool = true) -> Bool {
        guard enter(true), mode == .focusing, let index = selectedIndex else { return false }
        return openGrain(index, needsHaptic: needsHaptic)
    }

    /// Spacebar glide in the per-grain draft or the picker: step `offset` editable grains (left
    /// < 0, right > 0), skipping punctuation and stopping at both ends. With no grain open, a
    /// left glide starts on the last editable grain and a right glide on the first. Each step
    /// opens that grain's grid through the same path as a tap (`openGrain`), never the toggle.
    /// Spec 061 GB1: with `openGrid == false` (`previewFocusOnly`) each step only moves the focus.
    func stepSelection(by offset: Int, openGrid: Bool = true) {
        guard enter(true), offset != 0 else { return }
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
    private func openGrain(_ index: Int, openGrid: Bool = true, needsHaptic: Bool = true) -> Bool {
        guard let session = bridge?.session, tokens.indices.contains(index) else { return false }
        let offset = InlineDraftToken.offsets(tokens)[index]
        guard let full = (mode != .idle && draft?.revision == session.draftRevision) ? draft : session.inlineDraft()
        else { return false }
        let grainTokens = full.grains.map(InlineDraftToken.init)
        let grainOffsets = InlineDraftToken.offsets(grainTokens)
        guard let real = grainOffsets.indices.last(where: { grainOffsets[$0] <= offset }) else { return false }
        return openPlace(real, in: full, tokens: grainTokens, openGrid: openGrid, needsHaptic: needsHaptic)
    }

    /// `place`: a character or word of `full`.
    @discardableResult
    private func openPlace(_ place: Int, in full: InlineDraft, tokens grainTokens: [InlineDraftToken], openGrid: Bool = true, needsHaptic: Bool = true) -> Bool {
        guard let target = full.target(at: place), target.grain.isPickable || !keepsPickerOpen() else { return false }
        if needsHaptic { haptic() }
        opensFirstGrainWithAnswer = false
        draft = full
        tokens = grainTokens
        self.target = target
        selectedIndex = place
        guard openGrid else {
            grid = []
            mode = .focusing
            return true
        }
        let question = showGrid(for: target)
        mode = .picking
        // It stops the model's work; the question for this grid comes after it.
        onPickerOpen()
        ask(question)
        return true
    }

    /// The question for the model goes to `ask`.
    private func showGrid(for target: InlineEditTarget) -> NearReadingPicker.Question? {
        let others = Self.candidates(for: target.grain, lexicon: lexicon)
        var question: NearReadingPicker.Question?
        gate.near.close()
        if let request = bridge?.session.nearReadingRequest(for: target, touches: draftTouches()) {
            question = gate.near.open(request, others: others, ranker: nearRanker())
        }
        let characters = near.isOpen ? near.cells : Self.plain(others)
        if keepsPickerOpen(), let session = bridge?.session {
            picker.open(target.grainIndex, in: session, characters: characters)
        } else if picker.target != nil {
            picker.close()
        }
        showList(characters)
        return question
    }

    private static func plain(_ texts: [String]) -> [NearCharacter] { texts.map { NearCharacter(text: $0, keys: nil) } }

    /// The characters of the open place; with the trial on `picker` puts the phrases between them. `keepsPhrases`: false
    /// while a tapped reading is not written yet.
    private func showList(_ characters: [NearCharacter], keepsPhrases: Bool = true) {
        let isPaged = picker.target != nil
        if isPaged { picker.setCharacters(characters, keepsPhrases: keepsPhrases) }
        showTexts(isPaged ? picker.cells.map(\.text) : characters.map(\.text))
    }

    private func showTexts(_ texts: [String]) {
        grid = texts.enumerated().map { GridCandidate(text: $1, index: $0) }
        if readings != near.column { readings = near.column }
        if selectedReadingKeys != near.selectedKeys { selectedReadingKeys = near.selectedKeys }
        gate.showedNewList()
    }

    // MARK: - Spec 069: pages

    /// The rows of the page on screen; each cell keeps its index in `grid`. Empty with the trial off.
    var rows: [[GridCandidate]] {
        let rows = picker.rows
        var next = rows.first?.first.flatMap { first in grid.firstIndex { $0.text == first.text } } ?? 0
        return rows.map { row in
            defer { next += row.count }
            return Array(grid[min(next, grid.count) ..< min(next + row.count, grid.count)])
        }
    }

    /// SH4. Nothing turns while a finger is on a cell (Spec 068 NR15), and a tap on a cell of the page before is dropped.
    func turnPage(by offset: Int) {
        guard enter(true), isPicking, picker.target != nil, gate.mayTap(nil) else { return }
        let page = picker.pageIndex
        picker.turnPage(by: offset)
        guard picker.pageIndex != page else { return }
        haptic()
        gate.showedNewList()
    }

    /// SH8: 「只看單字」.
    func showOnlyCharacters(_ isOn: Bool) {
        guard enter(true), isPicking, picker.target != nil, gate.mayTap(nil) else { return }
        haptic()
        picker.showOnlyCharacters(isOn)
        showTexts(picker.cells.map(\.text))
    }

    /// The text to the right changed and the open character did not: its phrases may be others; the page stays.
    private func refreshPicker(at target: InlineEditTarget, in session: CompositionSession) {
        guard picker.target != nil else { return }
        let before = picker.cells.map(\.text)
        picker.open(target.grainIndex, in: session,
                    characters: near.isOpen ? near.cells : Self.plain(Self.candidates(for: target.grain, lexicon: lexicon)))
        let now = picker.cells.map(\.text)
        if now != before { showTexts(now) }
    }

    // MARK: - Spec 068: near readings

    private func ask(_ question: NearReadingPicker.Question?) {
        if let question { gate.ask(question, model: askNext) }
    }

    /// A tap on a reading: its characters show at once; the model's first one is written. The grid stays on this
    /// character and nothing is sent, also on the last one: the user can still take another character.
    func pickReading(_ reading: NearReading, epoch: Int? = nil) {
        guard enter(true), gate.mayTap(.reading(keys: reading.keys), epoch: epoch), mode == .picking, let question = gate.near.tap(reading) else { return }
        haptic()
        onUserMoved()
        showList(near.cells, keepsPhrases: false)
        gate.ask(question, limit: PickerGate.readingTimeout, model: askNext)
    }

    private func finish(_ outcome: NearReadingPicker.Outcome) {
        guard enter(false), mode == .picking else { return }
        switch outcome {
        case .nothing: break
        case .refreshed: showList(near.cells)
        case let .fill(cell): fill(cell)
        }
    }

    private func fill(_ cell: NearCharacter) {
        guard let session = bridge?.session, let request = near.request, let index = selectedIndex else { collapse(); return }
        // Nothing is written; a tap on one of the listed characters still can.
        guard mayWriteLate() else {
            // The check may have found another field and closed the picker.
            if near.isOpen { showList(near.cells) }
            return
        }
        let before = session.markedText
        guard case .applied = session.applyNearReading(cell, for: request, staysWhole: keepsPickerOpen()) else { collapse(); afterWrite(); return }
        var kept = near
        closePicker(isOver: false)
        afterWrite()
        guard openGrain(index, openGrid: false), let target,
              let next = session.nearReadingRequest(for: target, touches: draftTouches()) else { collapse(); return }
        kept.filled(next)
        gate.near = kept
        if keepsPickerOpen() { picker.open(target.grainIndex, in: session, characters: near.cells) }
        showList(near.cells)
        mode = .picking
        onPickerOpen()
        if keepsPickerOpen() { decodeRight(of: before) }
    }

    /// Spec 062 LK7: the host may still show `before` for a moment.
    private func decodeRight(of before: String) {
        textBeforePick = before
        onPicked()
        textBeforePick = ""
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
        guard mode == .picking else { return }
        // Spec 068 NR15: the same character: its lists, and an answer on its way, stay good for the new revision.
        if isSame, !near.isOpen { return refreshPicker(at: target, in: session) }
        if isSame, let request = session.nearReadingRequest(for: target, touches: draftTouches()), gate.near.follow(request) {
            return refreshPicker(at: target, in: session)
        }
        ask(showGrid(for: target))
    }

    /// Spec 062 LK7: a finger is on a grid cell: the list under it must not change.
    /// Spec 068 NR15: nor the readings; two fingers may be on both. `epoch`: the list the cell belongs to.
    func cellPressChanged(_ isPressed: Bool, on item: PickerGate.Item = .cell(0), epoch: Int? = nil) {
        guard enter(true) else { return }
        if isPressed { gate.press(item, epoch: epoch) } else { gate.lift(item, epoch: epoch) }
    }

    /// Spec 057 Behavior 8 / Spec 061 PK1: a pick applies at once, changes only that grain, and
    /// collapses back to the keyboard. Trial on: see `pickCell`. `epoch`: the list the tapped cell belongs to.
    /// `item`: the cell; while another finger is on the picker the tap does nothing (Spec 068 NR15).
    func pick(_ text: String, on item: PickerGate.Item? = nil, epoch: Int? = nil) {
        guard mayEdit(), gate.mayTap(item, epoch: epoch), let session = bridge?.session, let target else { return }
        // The trial was switched while the picker is open: the list is of the other kind.
        guard keepsPickerOpen() == (picker.target != nil) else { return collapse() }
        if picker.target != nil { return pickCell(text, at: target, in: session) }
        // Spec 068 NR5: with near readings the keys change with the character.
        let result = near.request.map { request in
            session.applyNearReading(near.cells.first { $0.text == text } ?? NearCharacter(text: text, keys: nil), for: request, staysWhole: false)
        } ?? session.applyInlineEdit(target, .replace(text), staysWhole: false)
        guard case .applied = result else { collapse(); afterWrite(); return }
        haptic()
        closePicker()
        flash(target.grainIndex)
        afterWrite()
    }

    /// Spec 069 SH5, SH7: writes a phrase or a character in one edit and opens the next place nobody picked, or stays
    /// when nothing to the right is left. The end of the draft ends the edit: the keyboard sends the sentence (CX3).
    /// Spec 062 LK7: then the text to the right is decoded again.
    private func pickCell(_ text: String, at target: InlineEditTarget, in session: CompositionSession) {
        guard let cell = picker.cells.first(where: { $0.text == text }) else { return }
        if picker.endsSentence(cell), !maySendPick() { return }
        let before = session.markedText
        guard case .applied = session.applySegmentPick(cell, at: target, near: near.request) else { collapse(); afterWrite(); return }
        haptic()
        let next: Int
        switch SegmentPicker.actionAfterPick(in: session) {
        case .sendSentence:
            closePicker()
            railView = .sentenceCandidates
            onPickedLast()
            return
        case let .open(place): next = place
        case .stay: next = target.grainIndex
        }
        closePicker(isOver: false)
        flash(target.grainIndex)
        afterWrite()
        reopen(next)
        decodeRight(of: before)
    }

    /// After a write: the same visit to the picker goes on at `place`, or ends.
    private func reopen(_ place: Int?) {
        if let place, let full = bridge?.session.inlineDraft(),
           openPlace(place, in: full, tokens: full.grains.map(InlineDraftToken.init)) { return }
        collapse()
    }

    /// Open the precise picker at the grain selected with the spacebar.
    func openSpacebarGrain(_ index: Int) {
        guard enter(true) else { return }
        _ = openGrain(index)
    }

    /// Spec 062 SP14: the texts the grid offers for `grain`, in the grid's order.
    func homophones(of grain: InlineDraftGrain) -> [String] { Self.candidates(for: grain, lexicon: lexicon) }

    /// 「刪除」. Trial on (Spec 069 SH16): the last step is taken back, as Backspace does; otherwise the character goes.
    func deleteSelected() {
        guard mayEdit(), let session = bridge?.session, let target else { return }
        if keepsPickerOpen() {
            guard gate.mayTap(nil) else { return }
            onUserMoved()
            let keys = session.buffer, place = session.stepBackInPicker(at: target.grainIndex)
            onSteppedBack(keys)
            haptic()
            closePicker(isOver: false)
            afterWrite()
            return reopen(place)
        }
        _ = session.applyInlineEdit(target, .delete, staysWhole: false)
        haptic()
        closePicker()
        afterWrite()
    }

    /// `chevron.down`: close the grid (or drop the glide focus); every applied edit stays.
    func collapse() {
        guard mode != .idle || picker.target != nil else { return }
        closePicker()
    }

    func undo() {
        guard mayEdit(), let session = bridge?.session, session.undoInlineEdit() != nil else { return }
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

    /// `isOver`: false between a write and the next place (`reopen`): `picker` keeps its page, 「只看單字」 and the
    /// model's other sentences.
    private func closePicker(isOver: Bool = true) {
        if isOver, picker.target != nil { picker.close() }
        if near.isOpen { cancelNext() }
        gate.near.close()
        if !readings.isEmpty { readings = [] }
        if selectedReadingKeys != nil { selectedReadingKeys = nil }
        mode = .idle
        target = nil
        draft = nil
        grid = []
        gate.forgetFingers()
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
