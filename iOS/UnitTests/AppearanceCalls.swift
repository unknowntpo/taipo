import UIKit
import XCTest

extension XCTestCase {
    /// All that was put on the main queue before this call is done, such as what the keyboard does in the turn after its
    /// container came into a window. A short time does not promise that: the first picture of a new keyboard can take longer.
    @MainActor func finishMainQueueTurn() {
        let turn = expectation(description: "the turn of the main queue")
        DispatchQueue.main.async { turn.fulfill() }
        wait(for: [turn], timeout: 10)
    }
}

/// Keeps the appearance calls of UIKit from chosen controllers. All other controllers get them as usual. A test that uses it
/// calls `restore()` at its end.
@MainActor
enum AppearanceCalls {
    /// On the controller itself, so it goes with it: a new controller can get the address of a freed one.
    private static let mark = malloc(1)!
    private static var originals: [(method: Method, call: IMP)] = []

    static func drop(for vc: KeyboardViewController) {
        if originals.isEmpty { install() }
        objc_setAssociatedObject(vc, mark, true, .OBJC_ASSOCIATION_RETAIN)
    }

    static func restore() {
        for (method, call) in originals { method_setImplementation(method, call) }
        originals = []
    }

    private static func install() {
        typealias Call = @convention(c) (Unmanaged<AnyObject>, Selector, Bool) -> Void
        let names = [#selector(UIViewController.viewWillAppear(_:)), #selector(UIViewController.viewDidAppear(_:)),
                     #selector(UIViewController.viewDidDisappear(_:))]
        for name in names {
            guard let method = class_getInstanceMethod(KeyboardViewController.self, name) else { continue }
            let implementation = method_getImplementation(method)
            originals.append((method, implementation))
            let original = unsafeBitCast(implementation, to: Call.self), mark = mark
            // Unmanaged: the filter itself must not keep a controller alive.
            let filtered: @convention(block) (Unmanaged<AnyObject>, Bool) -> Void = { controller, isAnimated in
                let isSilenced = objc_getAssociatedObject(controller.takeUnretainedValue(), mark) != nil
                if !isSilenced { original(controller, name, isAnimated) }
            }
            method_setImplementation(method, imp_implementationWithBlock(filtered))
        }
    }
}
