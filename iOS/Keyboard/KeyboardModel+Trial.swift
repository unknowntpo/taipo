import TaipoIME
import TaipoIOSShared
import UIKit

// EXP-TRIAL-1P1 + Spec 057: small keyboard-model helpers kept out of `KeyboardViewController.swift`.
extension KeyboardModel {
    func returnKeyPresentation(composing: Bool) -> ReturnKeyPresentation {
        Self.returnKeyPresentation(composing: composing, fieldType: hostReturnKeyType,
                                   showsFieldAction: isTrialEnabled(.dynamicReturnKey))
    }

    static func returnKeyPresentation(composing: Bool, fieldType: UIReturnKeyType?,
                                      showsFieldAction: Bool) -> ReturnKeyPresentation {
        let action: ReturnKeyPresentation.FieldAction?
        switch fieldType ?? .default {
        case .search, .google, .yahoo: action = .search
        default: action = TrialReturnKeyTitle.title(for: fieldType).map(ReturnKeyPresentation.FieldAction.labeled)
        }
        return ReturnKeyPresentation(composing: composing, action: action, showsFieldAction: showsFieldAction)
    }
}

extension KeyboardModel {
    /// EXP-TRIAL-1P1 Behavior 11: a symbol from `?123`. A common Chinese punctuation mark returns
    /// to the letter page it was opened from (Zhuyin unless `?123` was opened from English).
    func insertSymbol(_ symbol: String, needsHaptic: Bool = true) {
        guard enter(.key) || isSecureInput else { return }
        insertDirect(symbol, needsHaptic: needsHaptic)
        guard mayReachHost, isTrialEnabled(.symbolsAutoReturn), SymbolsAutoReturn.returns(after: symbol),
              activePage == .symbols1 || activePage == .symbols2 else { return }
        let back: KeyboardPage = isSecureInput ? .english : pageBeforeSymbols
        activePage = back
    }

    /// EXP-TRIAL-1P1 Behavior 11: a light selection tick while sliding across a punctuation popup.
    func popupSelectionStepped() {
        enter(.user)
        guard isTrialEnabled(.symbolsAutoReturn), trialHapticsEnabled else { return }
        TrialHaptics.selection.selectionChanged()
        TrialHaptics.selection.prepare()
    }
}

extension KeyboardModel {
    /// EXP-TRIAL-1P1 Behavior 12: hold Backspace and slide left. Each word step ticks; release
    /// deletes that many words before the cursor. Off while composing (Backspace edits the draft).
    /// `origin`: where the finger went down on `⌫`; in another field it deletes nothing (Spec 080 Behavior 14).
    func backspaceSwipe(words: Int, ended: Bool, from origin: KeyTouchOrigin? = nil) {
        guard enter(.user), isTrialEnabled(.backspaceSwipeDelete), !isComposing, !isEnglishComposing else { return }
        guard ended else {
            if trialHapticsEnabled {
                TrialHaptics.selection.selectionChanged()
                TrialHaptics.selection.prepare()
            }
            return
        }
        if let origin, focusGate.hasLeft(origin) { return }
        let context = controller?.hostProxy.documentContextBeforeInput ?? ""
        let count = BackspaceSwipeDelete.characterCount(toDelete: words, before: context)
        guard count > 0 else { return }
        if trialHapticsEnabled { TrialHaptics.light.impactOccurred() }
        focusGate.during(origin) { deleteBeforeCaret(count) }
    }
}

@MainActor
enum TrialHaptics {
    static let selection = UISelectionFeedbackGenerator()
    static let light = UIImpactFeedbackGenerator(style: .light)
}
