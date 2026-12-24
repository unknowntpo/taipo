import TaipoCore
import TaipoIME
import TaipoKey2Text
import UIKit

extension KeyboardModel {
    var canCorrectWithSpacebar: Bool {
        isTrialEnabled(.spacebarCorrection) && !isSecureInput && activePage == .zhuyin
            && isComposing && (!inlineDraft.tokens.isEmpty || bridge?.session.isDraftRetyping == true)
    }

    var spacebarSyllableIsUnfinished: Bool {
        guard let session = bridge?.session, let lastKey = session.buffer.last else { return false }
        if session.isDraftRetyping { return session.draftRetypeHasUnfinishedSyllable }
        return session.spacebarUnfinishedTokenCount > 0
            || (inlineDraft.tokens.last?.isEnglish == false && inlineDraft.tokens.last?.isEditable == true
                && !" 6347".contains(lastKey))
    }

    var draftCaret: DraftCaret? {
        guard let stored = spacebarCaret, stored.revision == bridge?.session.draftRevision,
              stored.caret.lowerBound == bridge?.session.confirmedDraftPrefixCount,
              canCorrectWithSpacebar else { return nil }
        return stored.caret
    }

    var draftCaretChoices: [NearCharacter] {
        guard let index = draftCaret?.leftIndex else { return [] }
        return spacebarLines[index]?.choices ?? []
    }

    var draftCaretPhonetics: String? {
        guard DraftCaret.showsPhonetics(at: draftCaret, grainCount: inlineDraft.tokens.count,
                                      unfinished: spacebarSyllableIsUnfinished),
              let session = bridge?.session else { return nil }
        let keys = String(session.buffer.reversed().prefix { !" 6347".contains($0) && Key.isLayoutCharacter($0) }.reversed())
        return keys.isEmpty ? nil : Layout.bopomofoLiteral(forKeys: keys)
    }

    var draftSlidePosition: (position: Int, grainCount: Int, lowerBound: Int)? {
        guard canCorrectWithSpacebar, !spacebarSyllableIsUnfinished, let session = bridge?.session else { return nil }
        let count = inlineDraft.tokens.count
        let position = session.draftRetypeCaretPosition ?? draftCaret?.position ?? count
        return (position, count, session.confirmedDraftPrefixCount)
    }

    func slideDraftCaret(by steps: Int) {
        guard enter(.user), canCorrectWithSpacebar, !spacebarSyllableIsUnfinished,
              inlineDraft.mayEdit(), let session = bridge?.session else { return }
        if session.isDraftRetyping { finishDraftReplacement(useContext: true) }
        guard let draft = session.inlineDraft(), !draft.grains.isEmpty else { return }
        session.closeDraftRetypeReview()
        session.movedDraftCaret()
        var caret = draftCaret ?? DraftCaret(atEndOf: draft.grains.count, lowerBound: session.confirmedDraftPrefixCount)
        caret.slide(by: steps, grainCount: draft.grains.count)
        beginSpacebarCorrection()
        prepareSpacebarChoices(for: caret, draft: draft)
        displayCaret(caret, in: draft)
        inlineDraft.afterWrite()
        if steps != 0 { tickDraftCaret(count: abs(steps)) }
        UIAccessibility.post(notification: .announcement, argument: caret.accessibilityLabel(in: inlineDraft.tokens))
    }

    func handleSpacebarShortFlick(_ direction: SpacebarFlickDirection, now: TimeInterval, needsHaptic: Bool = true) -> Bool {
        let atHome = draftCaret?.isAtHome(grainCount: inlineDraft.tokens.count) ?? true
        guard !spacebarSyllableIsUnfinished,
              !SpacebarFlick.isTypingTap(atHome: atHome, sinceLastCharacter: lastDraftCharacterKeyAt.map({ now - $0 }))
        else { return false }
        flickSpacebar(direction, needsHaptic: needsHaptic)
        return true
    }

    func flickSpacebar(_ direction: SpacebarFlickDirection, needsHaptic: Bool = true) {
        guard enter(.user), canCorrectWithSpacebar, !spacebarSyllableIsUnfinished,
              inlineDraft.mayEdit(), let session = bridge?.session else { return }
        if session.isDraftRetyping { finishDraftReplacement(useContext: true) }
        if let step = direction.candidateStep, let index = session.draftRetypeChoiceIndex {
            pickDraftReplacement(index + step, epoch: railEpoch, needsHaptic: needsHaptic)
            return
        }
        session.closeDraftRetypeReview()
        guard let draft = session.inlineDraft(), !draft.grains.isEmpty else { return }
        session.movedDraftCaret()
        var caret = draftCaret ?? DraftCaret(atEndOf: draft.grains.count, lowerBound: session.confirmedDraftPrefixCount)
        let startedAtHome = caret.isAtHome(grainCount: draft.grains.count)
        let ranked = spacebarConfidence?.revision == draft.revision ? spacebarConfidence?.scores.map(\.index) ?? [] : []
        let selectsCandidate = caret.flick(direction, grainCount: draft.grains.count, ranked: ranked)
        if startedAtHome && direction == .right { return }
        beginSpacebarCorrection()
        prepareSpacebarChoices(for: caret, draft: draft)
        displayCaret(caret, in: draft)
        if selectsCandidate, let index = caret.leftIndex,
           let pick = spacebarLines[index]?.neighboring(direction, from: draft.grains[index].text) {
            pickDraftCaretCandidate(pick, epoch: railEpoch, needsHaptic: needsHaptic)
        } else {
            inlineDraft.afterWrite()
            UIAccessibility.post(notification: .announcement, argument: caret.accessibilityLabel(in: inlineDraft.tokens))
        }
    }

    private func prepareSpacebarChoices(for caret: DraftCaret, draft: InlineDraft) {
        guard let index = caret.leftIndex, draft.grains.indices.contains(index), spacebarLines[index] == nil else { return }
        guard let target = draft.target(at: index) else {
            spacebarLines[index] = SpacebarCandidateLine(shown: draft.grains[index].text, ranked: [])
            return
        }
        let tokens = draft.grains.map(InlineDraftToken.init)
        let sentences = (bridge?.session.spacebarModelSentences ?? []) + candidates
        let cache = SpacebarCandidateLine.cachedChoices(in: tokens, at: index, sentences: sentences)
        let local = inlineDraft.homophones(of: target.grain).compactMap { text -> NearCharacter? in
            let words = InlineDraftToken.tokens(of: text)
            guard words.count == 1, words[0].isEditable, words[0].isEnglish == target.grain.isEnglish else { return nil }
            return NearCharacter(text: text, keys: nil)
        }
        spacebarLines[index] = SpacebarCandidateLine(shown: target.grain.text, ranked: cache + local)
    }

    private func displayCaret(_ caret: DraftCaret, in draft: InlineDraft, keepsBoundarySelection: Bool = false) {
        // A confirmed English prefix can own a trailing separator. Keep the caret
        // after that separator while reopening the prefix.
        let selection = keepsBoundarySelection ? DraftCaret(atEndOf: caret.position, lowerBound: caret.position) : caret
        bridge?.draftSelection = selection.utf16Selection(in: draft.grains.map(InlineDraftToken.init))
        if draftRetypeNeedsPicker { draftRetypeNeedsPicker = false }
        spacebarCaret = (draft.revision, caret)
        spacebarLinesRevision = draft.revision
        railEpoch += 1
    }

    func pickDraftCaretCandidate(_ pick: NearCharacter, epoch: Int, needsHaptic: Bool = true) {
        guard enter(.user), epoch == railEpoch, inlineDraft.mayEdit(), let caret = draftCaret, let index = caret.leftIndex,
              let session = bridge?.session, let target = session.inlineDraft()?.target(at: index),
              pick.text != target.grain.text, spacebarLines[index]?.choices.contains(pick) == true else { return }
        let reading = session.spacebarReading(for: target, touches: inlineDraft.draftTouches())
        guard case let .applied(draft) = session.applySpacebarChoice(pick, at: target, reading: reading,
                                                                     staysWhole: isTrialEnabled(.segmentPrefixCommit)) else { return }
        keepConfidenceAfterEdit(draft)
        displayCaret(caret, in: draft)
        if needsHaptic { inlineDraft.haptic() }
        inlineDraft.afterWrite()
        UIAccessibility.post(notification: .announcement, argument: caret.accessibilityLabel(in: inlineDraft.tokens))
    }

    var draftReplacementText: String? { bridge?.session.draftRetypeText }
    var liveDraftReplacementChoices: [String] { bridge?.session.liveDraftRetypeChoices ?? [] }
    var draftReplacementChoices: [String] { bridge?.session.draftRetypeChoices ?? [] }
    var draftReplacementChoiceIndex: Int? { bridge?.session.draftRetypeChoiceIndex }

    func pickDraftReplacement(_ index: Int, epoch: Int, needsHaptic: Bool = true) {
        guard enter(.user), epoch == railEpoch, canCorrectWithSpacebar, inlineDraft.mayEdit(),
              let position = bridge?.session.selectDraftRetypeChoice(index) else { return }
        showDraftRetypeBoundary(at: position)
        if needsHaptic { inlineDraft.haptic() }
    }

    func pickLiveDraftReplacement(_ text: String, epoch: Int) {
        guard enter(.user), epoch == railEpoch, canCorrectWithSpacebar, inlineDraft.mayEdit(),
              let position = bridge?.session.chooseLiveDraftRetype(text) else { return }
        showDraftRetypeBoundary(at: position)
        inlineDraft.haptic()
    }

    func cancelDraftReplacement() {
        guard enter(.user), canCorrectWithSpacebar, inlineDraft.mayEdit(), let session = bridge?.session else { return }
        let replacing = session.isReplacingDraftGrain
        guard let position = session.cancelDraftRetype() else { return }
        showDraftRetypeBoundary(at: position, restoredFrame: replacing)
    }

    private func showDraftRetypeBoundary(at position: Int, restoredFrame: Bool = false, keepsBoundarySelection: Bool = false) {
        guard let draft = bridge?.session.inlineDraft() else { return }
        spacebarLines.removeAll()
        var caret = DraftCaret(atEndOf: draft.grains.count, lowerBound: bridge?.session.confirmedDraftPrefixCount ?? 0)
        caret.afterEditing(at: position, restoredFrame: restoredFrame)
        if restoredFrame || bridge?.session.draftRetypeChoiceIndex == nil {
            prepareSpacebarChoices(for: caret, draft: draft)
        }
        displayCaret(caret, in: draft, keepsBoundarySelection: keepsBoundarySelection)
        inlineDraft.afterWrite()
    }

    private func draftReplacementContext(for session: CompositionSession) -> String? {
        guard isKey2TextActive, let input = session.draftRetypeContextInput else { return nil }
        let answer = Self.key2TextEngine.convertSync(keys: input.keys,
            softKeys: isSoftKeyMixActive ? input.touches : nil, beamSize: 1, timeout: 0.25)
        modelWaitEndedForTesting?()
        return inlineDraft.mayEdit() ? answer?.candidateTexts.first : nil
    }

    private func finishDraftReplacement(allowContinuation: Bool = false, useContext: Bool = false) {
        guard let session = bridge?.session else { return }
        let revision = session.draftRevision
        let answer = useContext ? draftReplacementContext(for: session) : nil
        guard session.draftRevision == revision, inlineDraft.mayEdit(),
              let position = session.finishDraftRetype(allowContinuation: allowContinuation, useContext: useContext,
                                                       contextualAnswer: answer) else { return }
        showDraftRetypeBoundary(at: position)
    }

    private func handleDraftReplacementKey(_ key: Key, session: CompositionSession, touch: Key2TextSoftKey?) -> Bool {
        switch key {
        case let .char(ch) where Key.isLayoutCharacter(ch):
            session.typeDraftRetype(ch, touch: touch)
        case .space where session.draftRetypeAcceptsFirstTone:
            session.typeDraftRetype(" ", touch: touch)
        case .space:
            finishDraftReplacement(useContext: true)
            return true
        case .backspace:
            let replacing = session.isReplacingDraftGrain
            if let position = session.backspaceInDraftRetype() {
                showDraftRetypeBoundary(at: position, restoredFrame: replacing)
                return true
            }
        case .escape:
            cancelDraftReplacement()
            return true
        default:
            // The ordinary confirmation path submits the exact visible slot.
            return false
        }
        if session.draftRetypeToneFinished {
            finishDraftReplacement(allowContinuation: true, useContext: true)
        } else {
            bridge?.draftCaretUTF16Offset = session.markedCaretLocation
            inlineDraft.afterWrite()
        }
        return true
    }

    /// Handle selection navigation and the in-place slot before normal tail composition.
    func handleDraftCaretKey(_ key: Key, touch: Key2TextSoftKey?) -> Bool {
        guard canCorrectWithSpacebar, let session = bridge?.session else { return false }
        if session.isDraftRetyping {
            guard inlineDraft.mayEdit() else { return true }
            return handleDraftReplacementKey(key, session: session, touch: touch)
        }
        let current = draftCaret
        let boundary = session.confirmedDraftPrefixCount
        let caret = current ?? DraftCaret(atEndOf: inlineDraft.tokens.count, lowerBound: boundary)
        let reopensAtCaret = boundary > 0 && current?.position == boundary
        if key == .backspace, !spacebarSyllableIsUnfinished, reopensAtCaret || session.justConfirmedDraftPrefix {
            guard inlineDraft.mayEdit(), session.reopenConfirmedDraftPrefix() else { return true }
            if reopensAtCaret {
                showDraftRetypeBoundary(at: caret.position, keepsBoundarySelection: true)
            } else {
                closeSpacebarCorrection()
                inlineDraft.afterWrite()
            }
            return true
        }
        let atEnd = caret.position == inlineDraft.tokens.count
        if case let .char(ch) = key, Key.isLayoutCharacter(ch), current != nil {
            if !spacebarSyllableIsUnfinished, inlineDraft.mayEdit() {
                let boundary = caret.isFramed ? caret.leftIndex : (atEnd ? nil : caret.position)
                if session.resumeDraftRetype()
                    || (boundary.map {
                        session.beginDraftRetype(at: $0, replacing: caret.isFramed, touches: inlineDraft.draftTouches())
                    } ?? false) {
                    beginSpacebarCorrection()
                    closeSpacebarCorrection()
                    return handleDraftReplacementKey(key, session: session, touch: touch)
                }
            }
            // The field may have changed during mayEdit(). Only keep a frame that still belongs to this draft.
            if draftCaret?.isFramed == true {
                if !draftRetypeNeedsPicker {
                    draftRetypeNeedsPicker = true
                    UIAccessibility.post(notification: .announcement, argument: "無法原地重打，請展開選字")
                }
                return true
            }
        }
        if key == .space, !atEnd, !spacebarSyllableIsUnfinished {
            session.closeDraftRetypeReview()
            closeSpacebarCorrection(keepingChoices: true)
            inlineDraft.afterWrite()
            return true
        }
        if key == .backspace, !spacebarSyllableIsUnfinished, current != nil, !caret.isAtHome(grainCount: inlineDraft.tokens.count) {
            guard let index = caret.leftIndex, inlineDraft.mayEdit() else { return true }
            session.closeDraftRetypeReview()
            let previous = spacebarLines
            guard case let .applied(draft) = session.deleteCaretGrain(at: index, touches: inlineDraft.draftTouches(),
                                                       staysWhole: isTrialEnabled(.segmentPrefixCommit)) else { return true }
            var moved = caret
            moved.deletedLeftGrain()
            keepConfidenceAfterEdit(draft, deleting: index)
            if moved.isAtHome(grainCount: draft.grains.count) {
                closeSpacebarCorrection()
            } else {
                spacebarLines = Dictionary(uniqueKeysWithValues: previous.compactMap { place, line in
                    guard place != index else { return nil }
                    return (place < index ? place : place - 1, line)
                })
                prepareSpacebarChoices(for: moved, draft: draft)
                displayCaret(moved, in: draft)
            }
            inlineDraft.afterWrite()
            return true
        }
        switch key {
        case .enter, .punctuation: break
        default: session.closeDraftRetypeReview()
        }
        if current != nil { closeSpacebarCorrection() }
        return false
    }

    func expandSpacebarPicker(epoch: Int) {
        guard enter(.user), epoch == railEpoch, let caret = draftCaret, let session = bridge?.session,
              !session.isDraftRetyping, inlineDraft.mayEdit() else { return }
        session.closeDraftRetypeReview()
        closeSpacebarCorrection()
        inlineDraft.expand(preferredGrainAt: caret.leftIndex)
        bridge?.syncMarkedText()
    }

    func closeSpacebarCorrection(keepingChoices: Bool = false) {
        if spacebarCaret != nil { spacebarCaret = nil }
        if draftRetypeNeedsPicker { draftRetypeNeedsPicker = false }
        bridge?.draftCaretUTF16Offset = nil
        if !keepingChoices {
            spacebarLines.removeAll()
            spacebarLinesRevision = nil
        }
    }

    func keepSpacebarScores(_ scores: [SpacebarConfidence.GrainScore], in session: CompositionSession) {
        guard !scores.isEmpty, let draft = session.inlineDraft() else { spacebarConfidence = nil; return }
        spacebarConfidence = (draft.revision, draft.grains.map(\.text), scores)
    }

    private func keepConfidenceAfterEdit(_ draft: InlineDraft, deleting index: Int? = nil) {
        guard let confidence = spacebarConfidence,
              draft.grains.count == confidence.tokens.count - (index == nil ? 0 : 1) else { return }
        let scores: [SpacebarConfidence.GrainScore] = confidence.scores.compactMap { score in
            guard score.index != index else { return nil }
            let place = index.map { score.index > $0 ? score.index - 1 : score.index } ?? score.index
            guard draft.grains[place].text == confidence.tokens[score.index], !draft.grains[place].isChosen else { return nil }
            return SpacebarConfidence.GrainScore(index: place, margin: score.margin)
        }
        spacebarConfidence = (draft.revision, draft.grains.map(\.text), scores)
    }
}
