import Foundation
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 057 GT6: the emoji panel in the real keyboard. Nothing moves under a finger that taps one spot again and again.
@MainActor
// Named so XCTest (alphabetical) runs it after the engine memory tests, like `IOSTrialDraftRailTests`.
final class IOSTrialEmojiPanelTests: XCTestCase {
    private static let five = ["😀", "👍", "🎉", "💡", "🔥"]
    private static let faces = EmojiCatalog.categories[0].emoji

    private let settings = IOSKey2TextSettings()
    private var savedTree = false
    private var savedKey2Text = false
    private var savedTrial: Any?
    private var savedRecents: Any?
    private var window: UIWindow?
    private var controller: KeyboardViewController?

    override func setUp() async throws {
        savedTree = AccessibilityTree.turn(on: true)
        savedKey2Text = settings.key2textEnabled
        savedTrial = IOSAppGroup.defaults.object(forKey: GboardTrialFeature.emojiPanel.defaultsKey)
        savedRecents = UserDefaults.standard.object(forKey: EmojiCatalog.recentsKey)
        settings.key2textEnabled = false
        GboardTrialSettings().setEnabled(.emojiPanel, true)
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    private func close() {
        controller?.beginAppearanceTransition(false, animated: false)
        controller?.endAppearanceTransition()
        window?.isHidden = true
        window?.rootViewController = nil
        (window, controller) = (nil, nil)
    }

    override func tearDown() async throws {
        close()
        settings.key2textEnabled = savedKey2Text
        IOSAppGroup.defaults.set(savedTrial, forKey: GboardTrialFeature.emojiPanel.defaultsKey)
        UserDefaults.standard.set(savedRecents, forKey: EmojiCatalog.recentsKey)
        AccessibilityTree.turn(on: savedTree)
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    // MARK: - The keyboard with its panel open

    private func openPanel(recents: [String], field: UITextDocumentProxy) throws -> (KeyboardModel, UIView) {
        close()
        UserDefaults.standard.set(recents, forKey: EmojiCatalog.recentsKey)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        // Without a scene SwiftUI updates only its accessibility tree: the views stay those of the key board, and the panel has
        // no `UIScrollView`.
        window.windowScene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let controller = KeyboardViewController()
        controller.hostProxyForTesting = field
        root.addChild(controller)
        controller.view.frame = CGRect(x: 0, y: 330, width: 390, height: GboardKeyboardMetrics.totalHeight)
        root.view.addSubview(controller.view)
        controller.didMove(toParent: root)
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        (self.window, self.controller) = (window, controller)
        settle()
        let model = try XCTUnwrap(controller.modelForLeakTest)
        XCTAssertEqual(model.emojiRecents.items, recents, "setup")
        model.toggleEmojiPanel()
        settle()
        XCTAssertTrue(model.isEmojiPanelOpen, "setup")
        return (model, controller.view)
    }

    private func settle() {
        for _ in 0 ..< 2 {
            window?.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        }
    }

    private struct Key: Equatable, CustomStringConvertible {
        let label: String
        let frame: CGRect
        var description: String { "\(label) (\(Int(frame.minX)), \(Int(frame.minY)))" }
    }

    private func buttons(in root: UIView) -> [NSObject] {
        var seen: [ObjectIdentifier: NSObject] = [:], out: [NSObject] = []
        func walk(_ any: Any) {
            guard let node = any as? NSObject, seen.updateValue(node, forKey: ObjectIdentifier(node)) == nil else { return }
            if node.accessibilityLabel != nil, node.accessibilityTraits.contains(.button) { out.append(node) }
            node.accessibilityElements?.forEach(walk)
            let count = node.accessibilityElementCount()
            if count != NSNotFound, count > 0 { (0 ..< count).compactMap { node.accessibilityElement(at: $0) }.forEach(walk) }
            (node as? UIView)?.subviews.forEach(walk)
        }
        walk(root)
        return out
    }

    /// Every key that is wholly on the screen, the rail and the tabs included, with its place.
    private func keys(in view: UIView) -> [Key] {
        let screen = view.convert(view.bounds, to: nil)
        return buttons(in: view).map { Key(label: $0.accessibilityLabel ?? "", frame: $0.accessibilityFrame) }
            .filter { screen.insetBy(dx: -1, dy: -1).contains($0.frame) }
    }

    /// The emoji between the rail and the tabs, in reading order.
    private func grid(in view: UIView) -> [Key] {
        let screen = view.convert(view.bounds, to: nil)
        let all = Set(EmojiCatalog.categories.flatMap(\.emoji))
        return keys(in: view).filter {
            all.contains($0.label) && $0.frame.minY >= screen.minY + GboardKeyboardMetrics.candidateBarHeight - 1
                && $0.frame.maxY <= screen.maxY - 43
        }.sorted { ($0.frame.minY.rounded(), $0.frame.minX) < ($1.frame.minY.rounded(), $1.frame.minX) }
    }

    /// Presses whatever is at `spot` now, like a finger that stays where it is.
    private func tap(_ spot: CGPoint, in view: UIView) throws {
        let key = try XCTUnwrap(buttons(in: view).first { $0.accessibilityFrame.contains(spot) }, "GT6-ANOTHER-EMOJI: nothing at \(spot)")
        XCTAssertTrue(key.accessibilityActivate())
        settle()
    }

    private func tap(_ label: String, in view: UIView) throws {
        let key = try XCTUnwrap(buttons(in: view).first { $0.accessibilityLabel == label }, label)
        XCTAssertTrue(key.accessibilityActivate())
        settle()
    }

    /// The first keys that are not where they were. Short, so that the message of a failure is not cut.
    private func moved(_ before: [Key], _ after: [Key]) -> [String] {
        (before.filter { !after.contains($0) } + after.filter { !before.contains($0) }).prefix(4).map(\.description)
    }

    /// Three taps on one emoji: the same one three times, and no key of the keyboard anywhere else.
    private func tapThreeTimes(_ key: Key, in view: UIView, field: FakeHostField) throws {
        let before = keys(in: view), spot = CGPoint(x: key.frame.midX, y: key.frame.midY)
        for count in 1 ... 3 {
            try tap(spot, in: view)
            XCTAssertEqual(moved(before, keys(in: view)), [], "GT6-KEYS-MOVED after tap \(count)")
        }
        XCTAssertEqual(field.sent, Array(repeating: key.label, count: 3), "GT6-ANOTHER-EMOJI")
    }

    // MARK: - GT6

    func testGT6ThreeTapsOnOneSpotSendOneEmoji() throws {
        let field = FakeHostField()
        let (model, view) = try openPanel(recents: Self.five, field: field)
        let shown = grid(in: view)
        XCTAssertEqual(shown.map(\.label), Self.five, "setup")
        try tapThreeTimes(XCTUnwrap(shown.last), in: view, field: field)
        XCTAssertEqual(model.emojiRecents.items, ["🔥", "😀", "👍", "🎉", "💡"], "GT6-RECORDED in the background")
    }

    /// Without recents the tab shows the faces. The first tap must not replace them, and the list stays where it was scrolled to.
    func testGT6TheFirstRecentDoesNotReplaceAScrolledList() throws {
        let field = FakeHostField()
        let (model, view) = try openPanel(recents: [], field: field)
        XCTAssertEqual(grid(in: view).first?.label, Self.faces.first, "setup")
        func scrollView(_ view: UIView) -> UIScrollView? {
            if let found = view as? UIScrollView, found.contentSize.height > found.bounds.height + 100 { return found }
            for child in view.subviews { if let found = scrollView(child) { return found } }
            return nil
        }
        let scroll = try XCTUnwrap(scrollView(view), "setup")
        scroll.setContentOffset(CGPoint(x: 0, y: 84), animated: false)
        settle()
        let key = try XCTUnwrap(grid(in: view).first)
        XCTAssertNotEqual(key.label, Self.faces.first, "setup: scrolled")
        try tapThreeTimes(key, in: view, field: field)
        XCTAssertEqual(scroll.contentOffset.y, 84, accuracy: 0.5, "GT6-SCROLLED")
        XCTAssertEqual(model.emojiRecents.items, [key.label], "GT6-RECORDED in the background")
    }

    func testGT6TheNewOrderShowsAfterAnotherTabOrReopening() throws {
        let (model, view) = try openPanel(recents: Self.five, field: FakeHostField())
        try tap("🎉", in: view)
        try tap("最近使用", in: view)
        XCTAssertEqual(grid(in: view).map(\.label), Self.five, "GT6-KEYS-MOVED by the tab that is open already")
        try tap("表情", in: view)
        // Both lists begin with 😀: the first emoji alone would not tell that the tab changed.
        let others = grid(in: view).map(\.label)
        XCTAssertGreaterThan(others.count, Self.five.count, "setup: another tab")
        XCTAssertEqual(others, Array(Self.faces.prefix(others.count)), "setup: another tab")
        try tap("最近使用", in: view)
        XCTAssertEqual(grid(in: view).map(\.label), ["🎉", "😀", "👍", "💡", "🔥"], "GT6-OLD-ORDER-TAB")
        try tap("🔥", in: view)
        model.toggleEmojiPanel()
        settle()
        XCTAssertEqual(grid(in: view), [], "setup: closed")
        model.toggleEmojiPanel()
        settle()
        XCTAssertEqual(grid(in: view).map(\.label), ["🔥", "🎉", "😀", "👍", "💡"], "GT6-OLD-ORDER-OPEN")
    }

    func testGT6ClearingShowsAtOnce() throws {
        let (model, view) = try openPanel(recents: Self.five, field: FakeHostField())
        try tap("🎉", in: view)
        model.emojiRecents.clear()
        settle()
        let shown = grid(in: view).map(\.label)
        XCTAssertGreaterThan(shown.count, Self.five.count, "GT6-CLEARED-LIST-STAYS")
        XCTAssertEqual(shown, Array(Self.faces.prefix(shown.count)), "GT6-CLEARED-LIST-STAYS")
        XCTAssertNil(UserDefaults.standard.object(forKey: EmojiCatalog.recentsKey))
    }

    func testGT6APasswordFieldClosesThePanel() throws {
        let field = FakeHostField()
        let (model, view) = try openPanel(recents: Self.five, field: field)
        field.isSecureTextEntry = true
        model.hostChanged()
        settle()
        XCTAssertFalse(model.isEmojiPanelOpen)
        model.toggleEmojiPanel()
        settle()
        XCTAssertFalse(model.isEmojiPanelOpen)
        XCTAssertEqual(grid(in: view), [])
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: EmojiCatalog.recentsKey), Self.five)
        XCTAssertEqual(field.writes, [])
    }

    private func assertRecents(_ expected: [String], _ model: KeyboardModel, _ message: String) {
        XCTAssertEqual(model.emojiRecents.items, expected, message)
        XCTAssertEqual(UserDefaults.standard.stringArray(forKey: EmojiCatalog.recentsKey), expected, message)
    }

    /// The host made it a password field and told nothing: the tap finds out. The emoji goes in, as any key, and leaves no trace.
    func testGT6AnEmojiInAPasswordFieldIsNotRecorded() throws {
        let field = FakeHostField()
        let (model, view) = try openPanel(recents: Self.five, field: field)
        field.isSecureTextEntry = true
        XCTAssertFalse(model.isSecureInput, "setup: not told yet")
        try tap("🎉", in: view)
        XCTAssertEqual(field.sent, ["🎉"])
        XCTAssertTrue(model.isSecureInput)
        XCTAssertFalse(model.isEmojiPanelOpen)
        assertRecents(Self.five, model, "GT6-PASSWORD-FIELD-RECORDED not told")
    }

    /// The emoji waits for the next field. What counts is the field that gets it, not the one of the tap.
    func testGT6AnEmojiThatWaitedIsRecordedOnlyInAnOrdinaryField() throws {
        for isSecure in [true, false] {
            let old = FakeHostField(), next = FakeHostField()
            let (model, view) = try openPanel(recents: Self.five, field: old)
            old.id = nil
            try tap("🎉", in: view)
            XCTAssertEqual(old.writes, [], "secure \(isSecure): it waits")
            assertRecents(Self.five, model, "GT6-PASSWORD-FIELD-RECORDED while it waits")
            next.isSecureTextEntry = isSecure
            controller?.hostProxyForTesting = next
            model.hostChanged()
            RunLoop.main.run(until: Date().addingTimeInterval(0.45))
            XCTAssertEqual(old.writes, [], "secure \(isSecure)")
            XCTAssertEqual(next.sent, ["🎉"], "secure \(isSecure)")
            if isSecure {
                assertRecents(Self.five, model, "GT6-PASSWORD-FIELD-RECORDED after the wait")
            } else {
                assertRecents(["🎉", "😀", "👍", "💡", "🔥"], model, "GT6-RECORDED in the next field")
            }
        }
    }

    /// The host changes the field inside the write and tells it at once. What counts is the field right before the write.
    func testGT6TheFieldThatChangesDuringTheWriteDoesNotDecide() throws {
        for isSecure in [true, false] {
            let field = FakeHostField()
            let (model, view) = try openPanel(recents: Self.five, field: field)
            field.isSecureTextEntry = isSecure
            field.didWrite = {
                field.isSecureTextEntry = !isSecure
                model.hostChanged()
            }
            try tap("🎉", in: view)
            field.didWrite = nil
            XCTAssertEqual(field.sent, ["🎉"], "secure \(isSecure)")
            XCTAssertEqual(model.isSecureInput, !isSecure, "setup: the keyboard knows the new kind")
            if isSecure {
                assertRecents(Self.five, model, "GT6-PASSWORD-FIELD-RECORDED during the write")
            } else {
                assertRecents(["🎉", "😀", "👍", "💡", "🔥"], model, "GT6-RECORDED before the change")
            }
        }
    }

    /// A host that does not say what kind of field it is.
    func testGT6AnEmojiInAnUnknownFieldIsNotRecorded() throws {
        let field = UnknownSecurityHostProxy()
        let (model, view) = try openPanel(recents: Self.five, field: field)
        try tap("🎉", in: view)
        XCTAssertEqual(field.before, "hello🎉")
        XCTAssertFalse(model.isSecureInput)
        assertRecents(Self.five, model, "GT6-UNKNOWN-FIELD-RECORDED")
    }
}
