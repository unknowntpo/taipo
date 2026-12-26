// Spec 055 Behaviors 12 and 15: the iPhone side of the simulator. The gate, the outlet, the bridge and the guard against
// our own echoes are the ones the iOS keyboard ships. The ORDER in which they are called is copied by hand from
// `KeyboardModel` (iOS/Keyboard/KeyboardViewController.swift), which this target cannot compile: a green scenario does not
// replace an iOS test and is no reason to merge. `SimWiringTests` compares the settings and the time limits with that file.
import Foundation
import TaipoCore
import TaipoIME

/// One text field of the host app.
@MainActor
final class SimField: @preconcurrency TextTarget {
    let name: String
    /// Nil: the host has no field to write to (`leave`).
    let document: UUID?
    var isSecure = false
    /// Ordinary text around the caret, and the marked text at the caret.
    private(set) var before = "", after = "", marked = ""
    /// Every write in order; an empty text counts.
    private(set) var writes: [String] = []
    /// The writes that arrived while this was a password field.
    private(set) var passwordWrites: [String] = []
    var willMutate: () -> Void = {}, willMark: () -> Void = {}, didMutate: () -> Void = {}, wasEdited: () -> Void = {}
    var onSend: (String) -> Void = { _ in }

    init(name: String, document: UUID?) { (self.name, self.document) = (name, document) }

    private func write(_ name: String, _ act: () -> Void) {
        willMutate()
        writes.append(name)
        if isSecure { passwordWrites.append(name) }
        act()
        didMutate()
    }

    func insert(_ string: String) {
        onSend(string)
        write("insert \(string)") { before += string; marked = "" }
        wasEdited()
    }
    func setMarked(_ string: String) {
        write("mark \(string)") {
            willMark()
            marked = string
        }
    }
    func unmark() {
        onSend(marked)
        write("unmark") { before += marked; marked = "" }
        wasEdited()
    }
    func deleteBackward() {
        write("delete") { if marked.isEmpty { before = String(before.dropLast()) } else { marked = "" } }
        wasEdited()
    }
    func moveCursor(by offset: Int) {
        write("cursor \(offset)") {
            if offset < 0 {
                after = String(before.suffix(-offset)) + after
                before = String(before.dropLast(-offset))
            } else {
                before += after.prefix(offset)
                after = String(after.dropFirst(offset))
            }
        }
    }

    var result: SimFieldResult {
        SimFieldResult(name: name, isPassword: isSecure, text: before + after, marked: marked, writes: writes, passwordWrites: passwordWrites)
    }
}

/// `KeyboardModel` as far as the Zhuyin draft and its field go.
@MainActor
final class SimPhone: DraftFocusOwner {
    /// Spec 055 SM18: the copied time limits, in milliseconds.
    nonisolated static let pauseMs = 120, commitWaitMs = 250, recomputeTimeoutMs = 3000
    /// `KeyboardModel.railHomophoneLimit`.
    nonisolated static let homophoneLimit = 3
    nonisolated static let firstField = "main", noField = "(no field)"

    private let clock: SimClock
    private let decoder: Decoder
    private let sendsMarks: Bool
    private(set) var gate: DraftFocusGate!
    private var outlet: HostOutlet!
    private(set) var bridge: KeyboardBridge!
    private var session: CompositionSession { bridge.session }
    private(set) var fields: [SimField] = []
    private var field: SimField
    private var hostChangeGuard = HostTextChangeGuard()
    /// `KeyboardModel.draftStartDocument`: what the host told just before the first key of the draft.
    private(set) var draftStartDocument: UUID?
    var railEpoch = 0

    /// `KeyboardModel.Recompute`: the decode after a pick that is on its way.
    struct Recompute {
        let request: InlineRecomputeRequest, started: Int
        /// The draft before the pick: the host may still show it.
        let textBeforePick: String
    }
    private(set) var recompute: Recompute?
    /// The picker is open on this place of the draft with this revision (`InlineDraftCoordinator.mode == .picking`).
    private var picking: (place: Int, revision: Int)?
    /// Lives as long as one visit to the picker: it keeps the model's other sentences.
    private var picker = SegmentPicker()
    var isPicking: Bool { picking != nil }
    /// `KeyboardModel.segmentPrefixes` and what of the rail can be tapped.
    private(set) var segmentPrefixes: [SegmentPrefixCandidate] = []
    private var visibleTailRail: [RailCandidate] = [], railWaitsForPause = false

    /// Text that arrived in a field, one entry per send.
    var onSend: (String) -> Void = { _ in }
    var log: (String) -> Void = { _ in }
    /// The user could not do this, or it did nothing.
    var refused: (String) -> Void = { _ in }
    var schedulePause: () -> Void = {}
    /// The pause and the model request on its way are of no use any more.
    var cancelWork: () -> Void = {}
    /// The bounded wait for the model at Enter and punctuation. False: the draft or its field is another one after it.
    var commitWait: (Key) -> Bool = { _ in true }

    /// `TextTarget` of whatever field has the focus.
    private final class Focus: @preconcurrency TextTarget {
        unowned let phone: SimPhone
        init(_ phone: SimPhone) { self.phone = phone }
        @MainActor func insert(_ string: String) { phone.field.insert(string) }
        @MainActor func setMarked(_ string: String) { phone.field.setMarked(string) }
        @MainActor func unmark() { phone.field.unmark() }
        @MainActor func deleteBackward() { phone.field.deleteBackward() }
        @MainActor func moveCursor(by offset: Int) { phone.field.moveCursor(by: offset) }
    }

    /// `sendsMarks`: a punctuation mark sends the draft, as it does without the trial 「打標點先不送出」.
    init(clock: SimClock, decoder: Decoder, sendsMarks: Bool) {
        (self.clock, self.decoder, self.sendsMarks) = (clock, decoder, sendsMarks)
        field = SimField(name: Self.firstField, document: UUID())
        add(field)
        gate = DraftFocusGate(owner: self, now: { [clock] in MainActor.assumeIsolated { Double(clock.now) / 1000 } }) { [clock] delay, act in
            clock.after(Int((delay * 1000).rounded()), act)
        }
        outlet = HostOutlet(host: Focus(self)) { [unowned self] in MainActor.assumeIsolated { gate.ordinaryField() } }
            document: { [unowned self] in MainActor.assumeIsolated { hostDocument } }
            mayTakeKey: { [unowned self] id in MainActor.assumeIsolated { gate.mayWriteKey(into: id) } }
    }

    func start(_ session: CompositionSession) {
        bridge = KeyboardBridge(session: session, target: outlet)
        bridge.isFieldEmptied = { [unowned self] in MainActor.assumeIsolated { gate.isEmptied } }
        gate.enter()
        gate.match()
    }

    private func add(_ field: SimField) {
        fields.append(field)
        field.willMutate = { [unowned self] in
            gate.willWrite()
            hostChangeGuard.beginSelfMutation(now: seconds)
        }
        field.willMark = { [unowned self] in gate.marksDraft() }
        field.didMutate = { [unowned self] in hostChangeGuard.endSelfMutation(now: seconds, buffer: session.buffer) }
        field.wasEdited = { [unowned self] in gate.edited() }
        field.onSend = { [unowned self] text in
            railEpoch += 1
            onSend(text)
        }
    }

    private var seconds: Double { Double(clock.now) / 1000 }
    var isSecure: Bool { gate?.isSecure ?? false }

    // MARK: - DraftFocusOwner

    var hostDocument: UUID? { field.document }
    var hostField: HostFieldSnapshot {
        // Like a UIKit field: the marked text is in none of the texts, but the field has text.
        field.isSecure ? HostFieldSnapshot(document: field.document)
            : HostFieldSnapshot(document: field.document, before: field.before, after: field.after,
                                hasText: !(field.before + field.after + field.marked).isEmpty)
    }
    var isFieldSecure: Bool { field.isSecure }
    var isDraftOpen: Bool { bridge != nil && (!session.buffer.isEmpty || bridge.showsDeletedDraft) }
    var shownDrafts: [String] { [session.markedText, recompute?.textBeforePick ?? ""] }

    func dropDraft() {
        if !session.buffer.isEmpty { log("the draft \(SimRunner.quote(session.markedText)) is dropped") }
        cancelWork()
        closeWithoutWriting()
        bridge.discardComposition()
        update()
    }
    func fieldBecameSecure() {
        dropDraft()
        draftStartDocument = nil
        hostChangeGuard.reset()
    }
    func fieldBecameOrdinary() { hostChangeGuard.reset() }
    func resumeDraft(rewrite: Bool) {
        if rewrite { bridge.reassertMarked() }
        bridge.syncMarkedText()
        guard isDraftOpen else { return update() }
        if !session.hasGeneratedForCurrentBuffer { schedulePause() }
    }

    /// `closeSegmentEditWithoutWriting`.
    private func closeWithoutWriting() {
        recompute = nil
        closePicker()
    }
    private func closePicker() {
        picking = nil
        picker.close()
    }

    /// `KeyboardModel.update()`, the lines about the gate, the recompute, the picker and the rail.
    func update(railTyping: Bool? = nil) {
        gate.wrote(session.markedText)
        if let railTyping { railWaitsForPause = railTyping }
        if session.buffer.isEmpty { railWaitsForPause = false }
        if let recompute, session.inlineRecomputeRequest != recompute.request { self.recompute = nil }
        if let picking, picking.revision != session.draftRevision { closePicker() }
        segmentPrefixes = currentSegmentPrefixes()
        let offered = offeredTailRail
        visibleTailRail = railWaitsForPause ? RailCandidate.retainingMatches(from: visibleTailRail, in: offered) : offered
    }

    // MARK: - What the host does

    /// `told`: the host tells the keyboard at once. Otherwise the keyboard finds out when it asks.
    func go(to name: String, told: Bool) {
        if let known = fields.first(where: { $0.name == name }) {
            field = known
        } else {
            field = SimField(name: name, document: name == Self.noField ? nil : UUID())
            add(field)
        }
        if told { hostChanged() }
    }

    func setSecure(_ isSecure: Bool, told: Bool) {
        field.isSecure = isSecure
        if told { hostChanged() }
    }

    private func hostChanged() {
        gate.enter()
        gate.hostReported()
        let match = gate.match()
        if recompute != nil, gate.match() != .same { recompute = nil }
        guard !hostChangeGuard.shouldIgnoreHostChange(now: seconds, currentBuffer: session.buffer) else { return }
        gate.hostChanged()
        let showsDraft = isDraftOpen && (match == .same || HostDraftField.shows(shownDrafts, hostField) != false)
        if !showsDraft { closeWithoutWriting() }
    }

    // MARK: - What the user does

    /// A letter or `⌫` belongs to the field where its finger went down (`beginKeyTouch`, `holdBackspace`). Here a finger
    /// goes down and up in the same moment; a slow finger cannot be tested.
    /// While the picker is open it covers the keys: Enter is its 「確認」; for any other key the user closes it first.
    func tapKey(_ key: Key) {
        if isPicking {
            if key == .enter { return confirmPicked() }
            closePicker()
            update()
        }
        switch key {
        case .char, .backspace:
            gate.enter()
            gate.match()
            gate.during(gate.touchOrigin()) { press(key) }
        default: press(key)
        }
    }

    private func press(_ key: Key) {
        gate.enter()
        if gate.waits({ [unowned self] in press(key) }) { return log("\(key) waits: the host has no field") }
        gate.match()
        let document = hostDocument, epoch = railEpoch
        closePicker()
        gate.match()
        guard gate.takesKey() else { return log("\(key) goes nowhere: its field was left") }
        if sendsDraft(key), gate.keepsDraftFromSending() { return log("\(key) does nothing: no field to send the draft to") }
        guard !isSecure else { return passThrough(key) }
        guard commitWait(key) else { return press(key) }

        let before = session.buffer
        if outlet.losesKey({ bridge.press(key) }) { passThrough(key) }
        guard !isSecure else { return }
        if before.isEmpty || (key != .backspace && railEpoch != epoch && session.buffer.count == 1) { draftStartDocument = document }
        update(railTyping: before != session.buffer && !session.buffer.isEmpty ? true : nil)
        if session.buffer.isEmpty { cancelWork() } else { schedulePause() }
    }

    private func sendsDraft(_ key: Key) -> Bool {
        switch key {
        case .enter: true
        case .punctuation: sendsMarks
        default: false
        }
    }

    /// `directPassThrough`.
    private func passThrough(_ key: Key) {
        switch key {
        case let .char(c), let .punctuation(c): outlet.insert(String(c))
        case .space: outlet.insert(" ")
        case .enter: outlet.insert("\n")
        case .backspace: outlet.deleteBackward()
        case .left: outlet.moveCursor(by: -1)
        case .right: outlet.moveCursor(by: 1)
        default: break
        }
    }

    /// `InlineDraftCoordinator.confirm`, `confirmPickedDraft`: now or not at all, it never waits for a field.
    private func confirmPicked() {
        let origin = draftOrigin
        guard gate.enter(), isPicking, gate.mayTapToSend(), draftOrigin == origin,
              sendDraft(from: origin.field, asEnter: true) == .sent else { return refused("enter") }
    }

    enum Tap { case written, sent, refused }

    /// A tap on sentence `index` of the candidates. The shown sentence is the chip on the left (`tapCurrentDraft`), any
    /// other one has to be on the rail now (`tapCandidate(snapshotIndex:text:)`, `tap`).
    func tapCandidate(_ index: Int) -> Tap {
        let texts = session.currentDisplayCandidates
        guard gate.enter(), !isPicking, texts.indices.contains(index) else { return .refused }
        if texts[index] == session.unconfirmedDraftText {
            let origin = draftOrigin
            guard gate.mayTapToSend(), draftOrigin == origin else { return .refused }
            return sendDraft(from: origin.field, asEnter: false)
        }
        guard canTap(.sentence(index)), gate.mayTapToSend() else { return .refused }
        cancelWork()
        bridge.tapCandidate(index)
        update()
        return .sent
    }

    /// `KeyboardModel.DraftOrigin`: what an answer was asked for.
    struct DraftOrigin: Equatable {
        let field: UUID?, revision: Int, keys: String, text: String, confirmed: Int
    }
    var draftOrigin: DraftOrigin {
        DraftOrigin(field: hostDocument, revision: session.draftRevision, keys: session.buffer, text: session.markedText,
                    confirmed: session.confirmedDraftPrefixCount)
    }

    // MARK: - The rail

    /// `refreshSegmentPrefixes` with the trial on: the first word, the first character, its homophones.
    /// The keyboard may put one more in front, the cut before the character the model is least sure of. That one needs the
    /// scores of the model on the phone, so it cannot be tested here and has no number.
    private func currentSegmentPrefixes() -> [SegmentPrefixCandidate] {
        guard !session.buffer.isEmpty, !isSecure, !isPicking else { return [] }
        let texts = session.firstSegmentCharacter.map { homophones(of: $0) } ?? []
        return session.caretSegmentPrefixes(before: nil) + session.segmentHomophoneCandidates(Array(texts.prefix(Self.homophoneLimit)))
    }

    /// `offeredTailRail` for Zhuyin with the trial on.
    private var offeredTailRail: [RailCandidate] {
        let chips = RailCandidate.list(sentences: session.buffer.isEmpty ? [] : session.currentDisplayCandidates,
                                       shown: session.displayedRailCandidate, prefixes: segmentPrefixes,
                                       typedLetters: session.typedLettersBehindChinese, isTrialOn: true)
        guard !session.offersRestAfterPick, let modelTexts = session.generatedTextsForCurrentBuffer else { return chips }
        return chips.filter { chip in
            guard case let .sentence(index) = chip.action, session.candidates.indices.contains(index),
                  session.candidates[index].source == .partial else { return true }
            return modelTexts.contains(chip.text)
        }
    }

    /// `railCandidates`: while typing goes on, only chips that were there before and still fit can be tapped.
    private func canTap(_ action: RailCandidate.Action) -> Bool {
        RailCandidate.withCurrentDraft(session.unconfirmedDraftText, before: visibleTailRail).contains { $0.action == action }
    }

    /// `InlineDraftCoordinator.candidates` in the picker. The guesses of the phone's spelling checker, and near readings
    /// (Spec 068), which need the model, are not offered here.
    private func listed(for grain: InlineDraftGrain) -> [String] {
        guard grain.isEnglish else { return homophones(of: grain) }
        let lower = grain.text.lowercased()
        return [lower, lower.prefix(1).uppercased() + lower.dropFirst(), grain.text.uppercased()].filter { $0 != grain.text }
    }

    /// The same for a Chinese character, also on the rail.
    private func homophones(of grain: InlineDraftGrain) -> [String] {
        guard !grain.isEnglish else { return [] }
        let piece = SegmentEditPiece(text: grain.text, keys: grain.lookupKeys, language: grain.language, beamAlternatives: grain.beamAlternatives)
        let model = SegmentCorrectionModel(snapshot: SegmentEditSnapshot(text: grain.text, pieces: [piece], sentenceAlternatives: []), lexicon: decoder)
        guard model.segments.count == 1 else { return [] }
        var seen: Set<String> = [grain.text]
        return model.allReplacements(at: 0).map { $0.text.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// `tapSegmentPrefix` for lockable text `index`: the last part of a draft is sent with it, any other one is only locked.
    func tapPrefix(_ index: Int) -> Tap {
        guard !isPicking, segmentPrefixes.indices.contains(index), canTap(.prefix(index)) else { return .refused }
        let prefix = segmentPrefixes[index]
        guard gate.enter(), gate.mayTap(), segmentPrefixes.contains(prefix) else { return .refused }
        let isLast = prefix.tailText.isEmpty
        guard !isLast || maySendPicked else { return .refused }
        cancelWork()
        guard isLast ? session.lockSegment(prefix) : bridge.lockSegment(prefix) else {
            update()
            return .refused
        }
        if isLast { return sendPicked() }
        railEpoch += 1
        update(railTyping: false)
        return .written
    }

    // MARK: - Sending the whole draft

    /// `maySendPickedSentence`.
    private var maySendPicked: Bool {
        guard let start = draftStartDocument else { return false }
        return gate.mayTap() && hostDocument == start
    }

    /// `sendPickedSentence`.
    private func sendPicked() -> Tap {
        guard maySendPicked, let start = draftStartDocument else { return .refused }
        return sendDraft(from: start, asEnter: true)
    }

    /// `KeyboardModel.sendDraft`: into the field of the tap, or not at all.
    private func sendDraft(from start: UUID?, asEnter: Bool) -> Tap {
        guard !session.buffer.isEmpty, commitWait(.enter), !session.buffer.isEmpty,
              bridge.sendDraft(from: start, asEnter: asEnter) else { return .refused }
        cancelWork()
        update()
        return .sent
    }

    // MARK: - The picker

    /// `InlineDraftCoordinator.pick`, the trial off: one of the texts the grid lists.
    func pick(_ text: String, at place: Int) -> Tap {
        guard mayOpenPicker(), gate.mayEdit(), let target = session.inlineDraft()?.target(at: place),
              listed(for: target.grain).contains(text),
              case .applied = session.applyInlineEdit(target, .replace(text), staysWhole: false) else { return .refused }
        closePicker()
        afterWrite()
        return .written
    }

    /// `InlineDraftCoordinator.pickCell`, the trial on: only a text the picker offers, and the last one sends the sentence.
    /// The picker stays open on the next place.
    func pickCell(_ text: String, at place: Int) -> Tap {
        guard mayOpenPicker(), openPlace(place), gate.enter(), gate.mayEdit(), let target = picker.target,
              let cell = picker.cells.first(where: { $0.text == text }) else { return .refused }
        if picker.endsSentence(cell), !maySendPicked { return .refused }
        let before = session.markedText
        guard case .applied = session.applySegmentPick(cell, at: target) else {
            closePicker()
            afterWrite()
            return .refused
        }
        let next: Int
        switch SegmentPicker.actionAfterPick(in: session) {
        case .sendSentence:
            closePicker()
            return sendPicked()
        case let .open(place): next = place
        case .stay: next = target.grainIndex
        }
        picking = nil  // the same visit goes on: the picker keeps what it knows
        railEpoch += 1
        afterWrite()
        textBeforePick = before
        if !openPlace(next) { closePicker() }
        return .written
    }

    /// `InlineDraftCoordinator.openPlace`: opening it stops the pause and the model, and hides the rail.
    private func openPlace(_ place: Int) -> Bool {
        guard let grain = session.inlineDraft()?.target(at: place)?.grain,
              picker.open(place, in: session, characters: listed(for: grain).map { NearCharacter(text: $0, keys: nil) }) else { return false }
        picking = (place, session.draftRevision)
        segmentPrefixes = []
        cancelWork()
        return true
    }
    private var textBeforePick = ""

    /// A tap on a character of the draft: `tapGrain`, then `PickerGate.mayTap`.
    private func mayOpenPicker() -> Bool {
        guard gate.enter() else { return false }
        recompute = nil
        return true
    }

    /// `InlineDraftCoordinator.afterWrite`: the draft changed in the session, the host sees it now.
    private func afterWrite() {
        guard gate.mayTap() else { return }
        cancelWork()
        bridge.syncMarkedText()
        update()
    }

    // MARK: - The decode after a pick

    /// `runInlineRecompute`, up to the question for the model. Nil: nothing to ask.
    func startRecompute() -> Recompute? {
        recompute = nil
        guard let request = session.inlineRecomputeRequest else { return nil }
        let started = clock.now
        recompute = Recompute(request: request, started: started, textBeforePick: textBeforePick)
        clock.after(Self.recomputeTimeoutMs) { [unowned self] in
            guard gate.enter(), recompute?.started == started else { return }
            recompute = nil
        }
        return recompute
    }

    private func openAgain(_ place: Int) -> Bool {
        guard let grain = session.inlineDraft()?.target(at: place)?.grain else { return false }
        picking = (place, session.draftRevision)
        return picker.open(place, in: session, characters: listed(for: grain).map { NearCharacter(text: $0, keys: nil) })
    }

    /// `finishInlineRecompute`. Nil: too late, or for another draft or field; nothing is written.
    func finishRecompute(_ texts: [String]?, for request: InlineRecomputeRequest) -> Bool? {
        guard gate.enter(), let running = recompute, running.request == request else { return nil }
        guard let texts, !texts.isEmpty, gate.mayWriteLate(startedIn: draftStartDocument),
              clock.now - running.started <= Self.recomputeTimeoutMs else {
            recompute = nil
            return nil
        }
        recompute = nil
        guard bridge.applyInlineRecompute(texts, for: request) else { return false }
        railEpoch += 1
        // `followRecompute`: the picker stays on its place.
        if let place = picking?.place, !openAgain(place) { closePicker() }
        update()
        return true
    }
}
