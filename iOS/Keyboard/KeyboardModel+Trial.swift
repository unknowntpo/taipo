import TaipoIOSShared
import UIKit

// EXP-TRIAL-1P1 + Spec 057: small keyboard-model helpers kept out of `KeyboardViewController.swift`.
extension KeyboardModel {
    /// The Return key title; nil shows the system return glyph.
    /// - Composing: 「確認」 (UI/UX 設計師 P0 #2).
    /// - Otherwise, with the trial switch on: the field's `returnKeyType` (搜尋 / 前往 / 傳送 …).
    func returnKeyTitle(composing: Bool) -> String? {
        if composing { return ReturnKeyLabel.composingTitle }
        guard isTrialEnabled(.dynamicReturnKey) else { return nil }
        return TrialReturnKeyTitle.title(for: hostReturnKeyType)
    }
}

extension KeyboardModel {
    /// EXP-TRIAL-1P1 Behavior 11: a symbol from `?123`. A common Chinese punctuation mark returns
    /// to the letter page it was opened from (Zhuyin unless `?123` was opened from English).
    func insertSymbol(_ symbol: String) {
        insertDirect(symbol)
        guard isTrialEnabled(.symbolsAutoReturn), SymbolsAutoReturn.returns(after: symbol),
              activePage == .symbols1 || activePage == .symbols2 else { return }
        let back: KeyboardPage = isSecureInput ? .english : pageBeforeSymbols
        activePage = back
    }

    /// EXP-TRIAL-1P1 Behavior 11: a light selection tick while sliding across a punctuation popup.
    func popupSelectionStepped() {
        guard isTrialEnabled(.symbolsAutoReturn), trialHapticsEnabled else { return }
        TrialHaptics.selection.selectionChanged()
        TrialHaptics.selection.prepare()
    }
}

extension KeyboardModel {
    /// EXP-TRIAL-1P1 Behavior 12: hold Backspace and slide left. Each word step ticks; release
    /// deletes that many words before the cursor. Off while composing (Backspace edits the draft).
    func backspaceSwipe(words: Int, ended: Bool) {
        guard isTrialEnabled(.backspaceSwipeDelete), !isComposing, !isEnglishComposing else { return }
        guard ended else {
            if trialHapticsEnabled {
                TrialHaptics.selection.selectionChanged()
                TrialHaptics.selection.prepare()
            }
            return
        }
        let context = controller?.hostProxy.documentContextBeforeInput ?? ""
        let count = BackspaceSwipeDelete.characterCount(toDelete: words, before: context)
        guard count > 0 else { return }
        if trialHapticsEnabled { TrialHaptics.light.impactOccurred() }
        for _ in 0..<count { controller?.hostProxy.deleteBackward() }
    }
}

@MainActor
enum TrialHaptics {
    static let selection = UISelectionFeedbackGenerator()
    static let light = UIImpactFeedbackGenerator(style: .light)
}
