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
    /// UIKit fields do not count the marked text as text before the caret; other hosts do.
    var countsMarked: Bool
    /// The host made it a password field; the keyboard is not told by this alone.
    var isSecureTextEntry = false
    /// What the host tells instead of the real text before the caret.
    var tells: ((String) -> String?)?
    /// Runs at the end of every write, before it returns: the host may change the field or call the keyboard there.
    var didWrite: (() -> Void)?

    init(_ before: String = "", after: String = "", id: UUID? = UUID(), countsMarked: Bool = false) {
        self.before = before
        self.after = after
        self.id = id
        self.countsMarked = countsMarked
    }

    var text: String { before + marked + after }

    /// The focus leaves: the host keeps the marked text as text.
    func loseFocus() {
        before += marked
        marked = ""
        writes = []
        sends = 0
    }

    /// While the focus moves a real proxy has no identifier.
    override func responds(to selector: Selector!) -> Bool {
        selector == #selector(getter: UITextDocumentProxy.documentIdentifier) ? id != nil : super.responds(to: selector)
    }

    var documentIdentifier: UUID { id! }
    var documentContextBeforeInput: String? {
        let real = countsMarked ? before + marked : before
        if let tells { return tells(real) }
        return real.isEmpty ? nil : real
    }
    var documentContextAfterInput: String? { after.isEmpty ? nil : after }
    var selectedText: String? { nil }
    var documentInputMode: UITextInputMode? { nil }
    var hasText: Bool { !text.isEmpty }

    func setMarkedText(_ text: String, selectedRange: NSRange) {
        writes.append(text)
        lastMarkedSelection = selectedRange
        marked = text
        didWrite?()
    }
    func unmarkText() {
        sends += 1
        before += marked
        marked = ""
        didWrite?()
    }
    func insertText(_ text: String) {
        writes.append(text)
        sends += 1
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
