@testable import Taipo
import Darwin
import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// SwiftUI builds its accessibility tree only while an assistive or automation client is on; without it no key can be found.
@MainActor
enum AccessibilityTree {
    /// Returns what it was before.
    @discardableResult
    static func turn(on isOn: Bool) -> Bool {
        let root = ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] ?? ""
        let library = dlopen(root + "/usr/lib/libAccessibility.dylib", RTLD_NOW)
        guard let get = dlsym(library, "_AXSAutomationEnabled"), let set = dlsym(library, "_AXSSetAutomationEnabled") else {
            XCTFail("the accessibility tree cannot be turned on")
            return false
        }
        let before = unsafeBitCast(get, to: (@convention(c) () -> UInt8).self)() != 0
        unsafeBitCast(set, to: (@convention(c) (UInt8) -> Void).self)(isOn ? 1 : 0)
        return before
    }

    /// The first element with this label.
    static func find(_ label: String, in root: UIView) -> NSObject? {
        var seen: Set<ObjectIdentifier> = []
        func walk(_ any: Any) -> NSObject? {
            guard let node = any as? NSObject, seen.insert(ObjectIdentifier(node)).inserted else { return nil }
            if node.accessibilityLabel == label { return node }
            let count = node.accessibilityElementCount()
            let children = (node.accessibilityElements ?? [])
                + (count != NSNotFound && count > 0 ? (0 ..< count).compactMap { node.accessibilityElement(at: $0) } : [])
                + ((node as? UIView)?.subviews ?? [])
            // Not `lazy.compactMap(walk).first`: it calls `walk` twice for the match, and the second time the node is seen.
            for child in children { if let found = walk(child) { return found } }
            return nil
        }
        return walk(root)
    }
}

/// A finger on the letters, through the touch layer of the real keyboard.
@MainActor
final class LetterFinger {
    private final class Touch: UITouch {
        var point = CGPoint.zero
        override func location(in view: UIView?) -> CGPoint { point }
    }

    private let touch = Touch()
    private let layer: MultiTouchCaptureUIView

    static func layer(in view: UIView) -> MultiTouchCaptureUIView? {
        if let layer = view as? MultiTouchCaptureUIView { return layer }
        for child in view.subviews { if let found = layer(in: child) { return found } }
        return nil
    }

    /// The layer of `page`. After a page change the old one may stay a moment, and a finger there would press a key of the
    /// page that is gone: their heights tell them apart. It waits only when the right one is not there yet.
    private static func layer(of page: KeyboardPage, in view: UIView) -> MultiTouchCaptureUIView? {
        let height = page == .english ? GboardKeyboardMetrics.englishThreeRowGridHeight : CGFloat(GboardZhuyinGeometry.fourRowGridHeight)
        func all(_ view: UIView) -> [MultiTouchCaptureUIView] {
            (view as? MultiTouchCaptureUIView).map { [$0] } ?? view.subviews.flatMap(all)
        }
        for _ in 0 ..< 100 {
            if let layer = all(view).first(where: { abs($0.bounds.height - height) < 1 }) { return layer }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            view.layoutIfNeeded()
        }
        return nil
    }

    /// Goes down on `key` in the layout of the settings and stays.
    init(on key: Character, in view: UIView, page: KeyboardPage = .zhuyin) throws {
        layer = try XCTUnwrap(Self.layer(of: page, in: view), "the letters are on the screen")
        touch.point = try point(of: key, page: page)
        layer.touchesBegan([touch], with: nil)
    }

    /// Goes down on `⌫` and stays.
    init(onBackspaceIn view: UIView) throws {
        layer = try XCTUnwrap(Self.layer(in: view), "the letters are on the screen")
        touch.point = CGPoint(x: layer.backspaceFrame.midX, y: layer.backspaceFrame.midY)
        layer.touchesBegan([touch], with: nil)
    }

    func slide(by dx: CGFloat) {
        touch.point.x += dx
        layer.touchesMoved([touch], with: nil)
    }

    func slide(to key: Character, page: KeyboardPage = .zhuyin) throws {
        touch.point = try point(of: key, page: page)
        layer.touchesMoved([touch], with: nil)
    }

    func lift() { layer.touchesEnded([touch], with: nil) }

    /// Moves up, off the letters.
    func slideOut() {
        touch.point.y = -60
        layer.touchesMoved([touch], with: nil)
    }

    /// The system takes the finger away.
    func cancel() { layer.touchesCancelled([touch], with: nil) }

    private func point(of key: Character, page: KeyboardPage) throws -> CGPoint {
        let width = layer.bounds.width + 2 * (page == .english ? GboardKeyboardMetrics.englishHorizontalPadding : GboardKeyboardMetrics.horizontalPadding)
        let keys = page == .english ? GboardKeyboardMetrics.englishKeyGeometries(forKeyboardWidth: width)
            : GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: width, alignment: IOSKey2TextSettings().zhuyinLayoutAlignment)
        let frame = try XCTUnwrap(keys.first { $0.char == key }).frame
        return CGPoint(x: frame.midX, y: frame.midY)
    }
}

/// A tap that goes the whole way of a real one: `UIApplication.sendEvent`, UIKit's hit test and the gestures of SwiftUI.
/// `accessibilityActivate` cannot show which key gets a touch on an edge. UIKit has no public way to make a touch, so
/// this uses its private setters; every test with it needs a tap that is known to work. The keyboard must begin at the top left
/// corner of `window`: with the keyboard lower in a taller window no key gets the touch.
@MainActor
enum ScreenFinger {
    /// Fails the test: a skipped one would look as if the edges were checked.
    private struct Missing: Error { let name: String }

    /// `during` runs while the finger is down, before it moves through `path`; it lifts at the last point, or the system takes
    /// it away there (`cancels`).
    static func tap(_ point: CGPoint, in window: UIWindow, hold: TimeInterval = 0.02, rest: TimeInterval = 0.03,
                    path: [CGPoint] = [], cancels: Bool = false, during: () -> Void = {}) throws {
        let touch = UITouch()
        try set(touch, "setWindow:", window)
        let target = try target(at: point, in: window)
        try set(touch, "setView:", target)
        if touch.responds(to: NSSelectorFromString("setGestureView:")) { try set(touch, "setGestureView:", target) }
        typealias SetInt = @convention(c) (NSObject, Selector, Int) -> Void
        typealias SetPoint = @convention(c) (NSObject, Selector, CGPoint, Bool) -> Void
        typealias SetBool = @convention(c) (NSObject, Selector, Bool) -> Void
        let (count, countName) = try method(touch, "setTapCount:", SetInt.self)
        count(touch, countName, 1)
        let (locate, locateName) = try method(touch, "_setLocationInWindow:resetPrevious:", SetPoint.self)
        locate(touch, locateName, point, true)
        if touch.responds(to: NSSelectorFromString("_setIsFirstTouchForView:")) {
            let (first, firstName) = try method(touch, "_setIsFirstTouchForView:", SetBool.self)
            first(touch, firstName, true)
        }
        try send(touch, .began, at: point)
        RunLoop.main.run(until: Date().addingTimeInterval(hold))
        during()
        for next in path {
            locate(touch, locateName, next, false)
            try send(touch, .moved, at: next)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        try send(touch, cancels ? .cancelled : .ended, at: path.last ?? point)
        RunLoop.main.run(until: Date().addingTimeInterval(rest))
    }

    /// What UIKit gives a real touch. Since iOS 18 the keys of SwiftUI are responders that only the hit test with a context
    /// finds; `hitTest(_:with:)` stops at the hosting view, and a touch there reaches no key.
    static func target(at point: CGPoint, in window: UIWindow) throws -> AnyObject {
        let plain = try XCTUnwrap(window.hitTest(point, with: nil), "nothing at \(point)")
        guard #available(iOS 18.0, *) else { return plain }
        typealias Make = @convention(c) (AnyClass, Selector, CGPoint, CGFloat) -> Unmanaged<NSObject>?
        typealias Hit = @convention(c) (UIView, Selector, NSObject) -> Unmanaged<AnyObject>?
        let make = NSSelectorFromString("contextWithPoint:radius:"), hit = NSSelectorFromString("_hitTestWithContext:")
        guard let kind = NSClassFromString("_UIHitTestContext"), let maker = class_getClassMethod(kind, make),
              plain.responds(to: hit) else { throw Missing(name: "UIKit _hitTestWithContext:") }
        var view: UIView? = plain
        while let current = view {
            let local = current.convert(point, from: window)
            if let context = unsafeBitCast(method_getImplementation(maker), to: Make.self)(kind, make, local, 0)?.takeUnretainedValue(),
               let found = unsafeBitCast(current.method(for: hit), to: Hit.self)(current, hit, context)?.takeUnretainedValue() { return found }
            view = current.superview
        }
        return plain
    }

    private static func method<F>(_ object: NSObject, _ name: String, _: F.Type) throws -> (F, Selector) {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector) else { throw Missing(name: "UIKit \(name)") }
        return (unsafeBitCast(object.method(for: selector), to: F.self), selector)
    }

    private static func set(_ object: NSObject, _ name: String, _ value: AnyObject?) throws {
        typealias SetObject = @convention(c) (NSObject, Selector, AnyObject?) -> Void
        let (call, selector) = try method(object, name, SetObject.self)
        call(object, selector, value)
    }

    private static func send(_ touch: UITouch, _ phase: UITouch.Phase, at point: CGPoint) throws {
        typealias SetInt = @convention(c) (NSObject, Selector, Int) -> Void
        typealias SetDouble = @convention(c) (NSObject, Selector, Double) -> Void
        typealias SetPointer = @convention(c) (NSObject, Selector, UnsafeRawPointer) -> Void
        typealias Get = @convention(c) (NSObject, Selector) -> Unmanaged<UIEvent>?
        typealias Do = @convention(c) (NSObject, Selector) -> Void
        typealias Add = @convention(c) (NSObject, Selector, UITouch, Bool) -> Void
        let (setPhase, phaseName) = try method(touch, "setPhase:", SetInt.self)
        setPhase(touch, phaseName, phase.rawValue)
        let (setTime, timeName) = try method(touch, "setTimestamp:", SetDouble.self)
        setTime(touch, timeName, ProcessInfo.processInfo.systemUptime)
        let hid = try hidEvent(at: point, isDown: phase != .ended && phase != .cancelled)
        defer { Unmanaged<AnyObject>.fromOpaque(hid).release() }
        let (setTouchHID, touchHIDName) = try method(touch, "_setHidEvent:", SetPointer.self)
        setTouchHID(touch, touchHIDName, hid)

        let app = UIApplication.shared
        let (current, currentName) = try method(app, "_touchesEvent", Get.self)
        let event = try XCTUnwrap(current(app, currentName)?.takeUnretainedValue())
        let (clear, clearName) = try method(event, "_clearTouches", Do.self)
        clear(event, clearName)
        let (setHID, hidName) = try method(event, "_setHIDEvent:", SetPointer.self)
        setHID(event, hidName, hid)
        let (add, addName) = try method(event, "_addTouch:forDelayedDelivery:", Add.self)
        add(event, addName, touch, false)
        app.sendEvent(event)
    }

    /// One finger of one hand; the caller releases it.
    private static func hidEvent(at point: CGPoint, isDown: Bool) throws -> UnsafeMutableRawPointer {
        typealias MakeHand = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32, UInt32, UInt32,
                                             Double, Double, Double, Double, Double, UInt8, UInt8, UInt32) -> UnsafeMutableRawPointer?
        typealias MakeFinger = @convention(c) (CFAllocator?, UInt64, UInt32, UInt32, UInt32,
                                               Double, Double, Double, Double, Double, Double, Double, Double, Double, Double,
                                               UInt8, UInt8, UInt32) -> UnsafeMutableRawPointer?
        typealias SetValue = @convention(c) (UnsafeMutableRawPointer, UInt32, Int) -> Void
        typealias Append = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32) -> Void
        let library = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
        func symbol<F>(_ name: String, _: F.Type) throws -> F {
            guard let address = dlsym(library, name) else { throw Missing(name: "IOKit \(name)") }
            return unsafeBitCast(address, to: F.self)
        }
        let now = mach_absolute_time(), rangeAndTouch: UInt32 = 1 | 2, displayIntegrated: UInt32 = 0xB0019
        let hand = try XCTUnwrap(symbol("IOHIDEventCreateDigitizerEvent", MakeHand.self)(
            nil, now, 3, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 1, 0))
        let down: UInt8 = isDown ? 1 : 0
        let finger = try XCTUnwrap(symbol("IOHIDEventCreateDigitizerFingerEventWithQuality", MakeFinger.self)(
            nil, now, 1, 2, rangeAndTouch, point.x, point.y, 0, 0, 0, 5, 5, 1, 1, 1, down, down, 0))
        defer { Unmanaged<AnyObject>.fromOpaque(finger).release() }
        let set = try symbol("IOHIDEventSetIntegerValue", SetValue.self)
        set(hand, displayIntegrated, 1)
        set(finger, displayIntegrated, 1)
        try symbol("IOHIDEventAppendEvent", Append.self)(hand, finger, 0)
        return hand
    }
}
