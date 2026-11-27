import Foundation

// Spec 037 Behavior 1: the iOS project compiles the SwiftPM targets' sources as Xcode frameworks.
// SwiftPM generates `Bundle.module`; an Xcode framework does not, so each framework gets this file.
private final class BundleToken {}

extension Bundle {
    static var module: Bundle { Bundle(for: BundleToken.self) }
}
