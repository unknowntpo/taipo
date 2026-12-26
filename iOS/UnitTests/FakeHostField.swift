import Foundation
@testable import Taipo
import UIKit

/// A host that has the method `documentIdentifier` and answers nil, as a real one does while the keyboard is hidden.
@MainActor
final class NilIdentifierHostField: FakeHostField {
    private static let answersNil: Void = {
        let answer: @convention(block) (AnyObject) -> NSUUID? = { _ in nil }
        class_replaceMethod(NilIdentifierHostField.self, #selector(getter: UITextDocumentProxy.documentIdentifier),
                            imp_implementationWithBlock(answer), "@@:")
    }()

    init() {
        Self.answersNil
        super.init(id: nil)
    }

    override func responds(to selector: Selector!) -> Bool {
        selector == #selector(getter: UITextDocumentProxy.documentIdentifier) || super.responds(to: selector)
    }
}

/// One text field of a host, in place of the keyboard's `textDocumentProxy` (`hostProxyForTesting`). It holds text
/// like a UIKit field, and can tell it late, cut short, or not at all.
@MainActor
class FakeHostField: NSObject, @preconcurrency UITextDocumentProxy {
    static let identifierSelector = #selector(getter: UITextDocumentProxy.documentIdentifier)
    var id: UUID?
    /// The text before and after the caret, without the marked text.
    var before: String
    var after: String
    private(set) var marked = ""
    private(set) var lastMarkedSelection: NSRange?
    /// Every text written here, in order: marked or inserted.
    private(set) var writes: [String] = []
    private(set) var sends = 0
    /// The text of each send, in order.
    private(set) var sent: [String] = []
    /// UIKit fields do not count the marked text as text before the caret; other hosts do.
    var countsMarked: Bool
    /// The host made it a password field; the keyboard is not told by this alone.
    var isSecureTextEntry = false
    /// What kind of field the host says it is.
    var textContentType: UITextContentType!
    /// What the host tells instead of the real text before the caret.
    var tells: ((String) -> String?)?
    /// The host says for a moment that its full field is empty (Spec 065 Behavior 13).
    var looksEmpty = false
    /// Runs at the end of every write, before it returns: the host may change the field or call the keyboard there.
    var didWrite: (() -> Void)?
    /// Runs when the host has told its identifier: whatever changes here, the keyboard still holds the old answer.
    var didTellIdentifier: (() -> Void)?

    init(_ before: String = "", after: String = "", id: UUID? = UUID(), countsMarked: Bool = false) {
        self.before = before
        self.after = after
        self.id = id
        self.countsMarked = countsMarked
    }

    var text: String { before + marked + after }

    /// The app empties the field, as after 傳送: the marked text goes too, and nothing is written by the keyboard.
    func empty() {
        (before, after, marked) = ("", "", "")
        (writes, sent, sends) = ([], [], 0)
    }

    /// The app takes only the draft out and keeps the text around it.
    func emptyDraft() {
        marked = ""
        (writes, sent, sends) = ([], [], 0)
    }

    /// The focus leaves: the host keeps the marked text as text.
    func loseFocus() {
        before += marked
        marked = ""
        writes = []
        sends = 0
        sent = []
    }

    /// Another keyboard is chosen, as measured in iOS (Spec 065 Evidence): first the host empties the marked text, then the
    /// keyboard is told. Its proxy tells nothing of that: it still says that the field has text, and tells back what the
    /// keyboard writes from then on, which reaches no field.
    func cutOff() {
        frozen = (shownBefore, hasText)
        marked = ""
        echo = ""
        writes = []
        sends = 0
    }
    /// The keyboard is connected again.
    func reconnect() { (echo, frozen) = (nil, nil) }
    private var echo: String?
    private var frozen: (before: String, hasText: Bool)?
    private var shownBefore: String { countsMarked ? before + marked : before }

    /// While the focus moves a real proxy has no identifier.
    override func responds(to selector: Selector!) -> Bool {
        selector == #selector(getter: UITextDocumentProxy.documentIdentifier) ? id != nil : super.responds(to: selector)
    }

    var documentIdentifier: UUID {
        defer { didTellIdentifier?() }
        return id!
    }
    var documentContextBeforeInput: String? {
        if looksEmpty { return nil }
        let real = (frozen?.before ?? shownBefore) + (echo ?? "")
        if let tells { return tells(real) }
        return real.isEmpty ? nil : real
    }
    var documentContextAfterInput: String? { after.isEmpty || looksEmpty ? nil : after }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var hasText: Bool { frozen?.hasText ?? (!text.isEmpty && !looksEmpty) }

    func setMarkedText(_ text: String, selectedRange: NSRange) {
        guard echo == nil else { return }
        writes.append(text)
        lastMarkedSelection = selectedRange
        marked = text
        didWrite?()
    }
    func unmarkText() {
        guard echo == nil else { return }
        sends += 1
        sent.append(marked)
        before += marked
        marked = ""
        didWrite?()
    }
    func insertText(_ text: String) {
        guard echo == nil else { return echo! += text }
        writes.append(text)
        sends += 1
        sent.append(text)
        marked = ""
        before += text
        didWrite?()
    }
    func deleteBackward() {
        writes.append("⌫")
        if !before.isEmpty { before.removeLast() }
        didWrite?()
    }
    func adjustTextPosition(byCharacterOffset offset: Int) { writes.append("→\(offset)") }
}

/// Host proxy that omits `isSecureTextEntry` (so Swift observes `nil`, i.e. unknown security attribute).
@MainActor
final class UnknownSecurityHostProxy: NSObject, @preconcurrency UITextDocumentProxy {
    var id: UUID = UUID()
    var before = "hello"
    var documentIdentifier: UUID { id }
    var documentContextBeforeInput: String? { before }
    var documentContextAfterInput: String? { nil }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var hasText: Bool { !before.isEmpty }
    func insertText(_ text: String) { before += text }
    func deleteBackward() { if !before.isEmpty { before.removeLast() } }
    func adjustTextPosition(byCharacterOffset offset: Int) {}
    private(set) var marks: [String] = []
    func setMarkedText(_ markedText: String, selectedRange: NSRange) { marks.append(markedText) }
    func unmarkText() {}
}
