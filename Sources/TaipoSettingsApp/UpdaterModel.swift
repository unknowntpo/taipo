import AppKit
import Combine
@preconcurrency import Sparkle

/// Spec 050 Behavior 14: Sparkle 2 updates this app from `SUFeedURL` (https://taipo.dev/appcast.xml),
/// verifying each download with `SUPublicEDKey`. The updater starts only inside a real `.app` bundle
/// that carries both keys, so `swift run` and other bare executables never show Sparkle's
/// "updater failed to start" alert; there the buttons are disabled.
@MainActor
final class UpdaterModel: ObservableObject {
    private let controller: SPUStandardUpdaterController?
    @Published private(set) var canCheckForUpdates = false
    @Published var automaticallyChecksForUpdates: Bool {
        didSet { controller?.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates }
    }
    private var observation: AnyCancellable?

    var available: Bool { controller != nil }

    init(bundle: Bundle = .main) {
        if Self.canStart(bundle: bundle) {
            let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
            self.controller = controller
            automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates
            observation = controller.updater.publisher(for: \.canCheckForUpdates)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.canCheckForUpdates = $0 }
        } else {
            controller = nil
            automaticallyChecksForUpdates = false
        }
    }

    func checkForUpdates() {
        guard canCheckForUpdates, controller?.updater.canCheckForUpdates == true else { return }
        controller?.checkForUpdates(nil)
    }

    nonisolated static func canStart(bundle: Bundle) -> Bool {
        guard bundle.bundleURL.pathExtension == "app",
              let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String, !feed.isEmpty,
              let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String, !key.isEmpty
        else { return false }
        return true
    }
}
