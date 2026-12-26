import Foundation

/// What the host tells about its field at one moment. Anything may be missing, late or cut short.
public struct HostFieldSnapshot: Equatable, Sendable {
    public var document: UUID?
    public var before: String?
    public var after: String?
    public var selected: String?
    /// Whether the field has any text. Marked text counts here, although it is in none of the texts above.
    public var hasText: Bool?

    public init(document: UUID? = nil, before: String? = nil, after: String? = nil, selected: String? = nil, hasText: Bool? = nil) {
        self.document = document
        self.before = before
        self.after = after
        self.selected = selected
        self.hasText = hasText
    }
}

/// Spec 065: the field a draft was started in. The one place that decides whether the host still shows that
/// field: used before every key, candidate, late result and closing of the keyboard.
public struct HostDraftField: Equatable, Sendable {
    public enum Match: Equatable, Sendable {
        /// The caret is still at the end of the draft: there is evidence for it.
        case same
        /// Another field: the host contradicts what it told before.
        case moved
        /// The host tells too little. Keys stay with the draft; a late result is not written.
        case unknown
    }

    private(set) var document: UUID?
    /// The text before the draft, without the draft.
    private var anchor: String
    private var after: String
    /// The anchor was seen again after the first key: only then can other text prove another field.
    private var isConfirmed = false
    /// This host counts the marked text as text before the caret (UIKit fields do not).
    private var showsDraft = false
    /// The host told that this field had text while the draft was open. Else "no text" proves nothing: it may not count marked text.
    private var hadText = false
    /// The host wrote or reported something since the anchor was learned. Two looks at one moment are one sight.
    private var isNewMoment = false
    /// The host reported a change after the draft was last put into the field as marked text. In iOS no report follows a write of ours, so the app did something.
    private var isReported = false
    /// Every version of this draft that was written, each once: the host may show any of them, also long after
    /// it, when it made plain text of the marked text on its own. Gone with the draft.
    private var written: Set<String> = []
    /// The host as it last told its text without the draft: what `around` knows when it cannot be asked any more.
    private var clean: HostFieldSnapshot

    public var hasDocument: Bool { document != nil }

    /// Taken before the first key of a draft writes anything.
    public init(_ host: HostFieldSnapshot) {
        document = host.document
        anchor = Self.plain(host.before)
        after = Self.start(host.after)
        clean = host
    }

    /// `drafts`: what the field may show now: the draft, and the one before the last pick.
    /// `mayBeLate`: the host may not have shown our last send or deletion yet. With the same identifier its text then
    /// proves nothing: it can be old, and cut short on the left as well.
    public func match(_ host: HostFieldSnapshot, drafts: [String], mayBeLate: Bool = false) -> Match {
        if let document, let now = host.document {
            if document != now { return .moved }
            if mayBeLate { return .unknown }
        }
        let before = Self.plain(host.before), drafts = drafts.map(Self.plain).filter { !$0.isEmpty }
        if isConfirmed, contradicts(before, drafts) { return .moved }
        return isHere(host, before, drafts) ? .same : .unknown
    }

    /// The draft as it was just written.
    public mutating func wrote(_ draft: String) {
        newMoment()
        let draft = Self.plain(draft)
        if !draft.isEmpty { written.insert(draft) }
    }

    /// Something was written, or the host reported a change: what it tells from now on is a new sight.
    public mutating func newMoment() { isNewMoment = true }

    /// The draft goes into the field as marked text now. New candidates for the same text write nothing, so they do not count.
    public mutating func marked() { isReported = false }

    /// The host reported a change of its text.
    public mutating func reported() {
        newMoment()
        isReported = true
    }

    /// Part of the draft was sent: the text before the rest is another one now.
    public mutating func sent() { isConfirmed = false }

    /// The host shows this field: learns the text before the draft. The first key may have seen it late.
    public mutating func observe(_ host: HostFieldSnapshot, mayBeLate: Bool = false) {
        // While the focus moves the host has no identifier yet.
        if document == nil { document = host.document }
        if showsText(host) { hadText = true }
        let before = Self.plain(host.before)
        defer {
            if host.document != nil, before == anchor { clean = host } else if host.document != nil { clean.hasText = host.hasText }
        }
        if mayBeLate, document != nil { isConfirmed = false }
        guard !isConfirmed, !before.isEmpty else { return }
        defer {
            isNewMoment = false
            if mayBeLate, document != nil { isConfirmed = false }
        }
        if before == anchor {
            isConfirmed = isNewMoment
        } else if let draft = written.filter({ before.hasSuffix($0) }).max(by: { $0.count < $1.count }) {
            anchor = String(before.dropLast(draft.count))
            isConfirmed = true
            showsDraft = true
        } else if !written.contains(where: { $0.hasSuffix(before) }) {  // else perhaps only the end of the draft
            anchor = before
        }
        after = Self.start(host.after)
    }

    /// The host tells that this very field has text.
    public func showsText(_ host: HostFieldSnapshot) -> Bool { document != nil && document == host.document && host.hasText == true }

    /// Spec 065 Behavior 13: the field of the draft, with nothing in it any more.
    public func isEmptied(_ host: HostFieldSnapshot) -> Bool {
        hadText && document != nil && document == host.document && host.hasText == false
            && [host.before, host.after, host.selected].allSatisfy { $0?.isEmpty ?? true }
    }

    /// Whether the text before the caret ends with one of `drafts` (perhaps cut short); nil when the host tells no text.
    public static func shows(_ drafts: [String], _ host: HostFieldSnapshot) -> Bool? {
        let before = plain(host.before)
        guard !before.isEmpty else { return nil }
        return drafts.map(plain).contains { !$0.isEmpty && (before.hasSuffix($0) || $0.hasSuffix(before)) }
    }

    /// Behavior 14: the text around the draft, without the draft. Nil when this is not surely the field of the draft, or
    /// when it shows an older version of it, or when the app may have taken the draft out, as after 傳送. When iOS takes it out for
    /// another keyboard, it tells the keyboard nothing: the field still says that it has text.
    /// `told` nil: the keyboard lost its host and the last answer counts.
    public func around(_ told: HostFieldSnapshot?, drafts: [String]) -> HostFieldSnapshot? {
        let host = told ?? clean
        guard document != nil, document == host.document, host.selected?.isEmpty ?? true else { return nil }
        if Self.plain(host.before) == anchor {
            // The draft is in none of the texts. In a field with nothing else, `hasText` tells that it is there; next to other
            // text only this: the app did nothing since it was written.
            let isAlone = [host.before, host.after].allSatisfy { $0?.isEmpty ?? true }
            return (isAlone ? host.hasText == true : !isReported && host.hasText != false) ? host : nil
        }
        let before = host.before ?? ""
        guard let draft = drafts.first(where: { !$0.isEmpty && before.hasSuffix($0) }) else { return nil }
        var rest = host
        rest.before = String(before.dropLast(draft.count))
        return Self.plain(rest.before) == anchor ? rest : nil
    }

    private func isHere(_ host: HostFieldSnapshot, _ before: String, _ drafts: [String]) -> Bool {
        guard host.selected?.isEmpty ?? true, Self.isPrefixOfOther(Self.start(host.after), after) else { return false }
        let sameDocument = document != nil && document == host.document
        // Without an identifier an empty text is no evidence at all.
        if before.isEmpty { return sameDocument && anchor.isEmpty && !showsDraft }
        // A host that does not count the marked text shows the anchor alone.
        return (showsDraft ? drafts : drafts + [""]).contains { draft in
            let whole = anchor + draft
            if before == whole { return sameDocument || !anchor.isEmpty }
            guard sameDocument else { return false }
            // Cut short, or longer than the first time.
            return whole.hasSuffix(before) || (!anchor.isEmpty && before.hasSuffix(whole))
        }
    }

    private func contradicts(_ before: String, _ drafts: [String]) -> Bool {
        guard !before.isEmpty else { return false }
        if !anchor.isEmpty, before.hasPrefix(anchor) { return false }
        return !written.union(drafts + [""]).contains { draft in
            let whole = anchor + draft
            // An older draft, a cut or longer context, or the caret inside the draft.
            return !whole.isEmpty && (before.hasSuffix(whole) || whole.hasSuffix(before) || whole.hasPrefix(before))
        }
    }

    private static func isPrefixOfOther(_ a: String, _ b: String) -> Bool {
        a == b || (!a.isEmpty && !b.isEmpty && (a.hasPrefix(b) || b.hasPrefix(a)))
    }

    /// Letters and digits only: a host may change spaces, quotes and line ends on its own.
    private static func plain(_ text: String?) -> String { letters((text ?? "").suffix(200)) }
    private static func start(_ text: String?) -> String { letters((text ?? "").prefix(200)) }
    private static func letters(_ text: Substring) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
}
