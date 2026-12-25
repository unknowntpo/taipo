import Foundation
import TaipoIOSShared
import TaipoKey2Text
import XCTest

/// Spec 054 Behavior 15–18: which model the iPhone loads. A real engine with a fake network, so these also run where no
/// weights are bundled (the public ios-sim job).
final class IOSKey2TextDefaultModelTests: XCTestCase {
    private final class Network: Key2TextNetwork, @unchecked Sendable {
        let config = Key2TextConfig(encLen: 160, cacheLen: 8, decLayers: 1, nHeads: 1, dModel: 4, outVocabSize: 10, variant: "test")
        struct Pass: Key2TextDecoding {
            mutating func next(token: Int, position: Int) throws -> Int { 5 }
            mutating func nextLogProbabilities(token: Int, position: Int) throws -> [Float] { [Float](repeating: 0, count: 10) }
        }
        func start(keyIDs: [Int32]) throws -> any Key2TextDecoding { Pass() }
    }

    /// Records every load and how many networks are alive when it starts. The first load waits when `gate` is set.
    private final class Loader: @unchecked Sendable {
        private struct Weak { weak var network: Network? }
        private let lock = NSLock()
        private var networks: [Weak] = []
        private var folders: [String] = []
        private var mostLive = 0
        let started = DispatchSemaphore(value: 0)
        let gate: DispatchSemaphore?

        init(gate: DispatchSemaphore? = nil) { self.gate = gate }

        var loads: [String] { lock.withLock { folders } }
        var live: Int { lock.withLock { networks.filter { $0.network != nil }.count } }
        var mostLiveAtLoad: Int { lock.withLock { mostLive } }

        func load(_ directory: URL) -> Key2TextConverter {
            let first: Bool = lock.withLock {
                mostLive = max(mostLive, networks.filter { $0.network != nil }.count)
                folders.append(directory.lastPathComponent)
                return folders.count == 1
            }
            if first, let gate {
                started.signal()
                _ = gate.wait(timeout: .now() + 10)
            }
            let network = Network()
            lock.withLock { networks.append(Weak(network: network)) }
            let keys = KeyTokenizer(charToID: Dictionary(uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) }),
                                    bos: 1, eos: 2)
            return Key2TextConverter(network: network, tokenizer: keys, decoder: ByteLevelDecoder(tokens: [nil, nil, nil, nil, nil, "a"]))
        }
    }

    private static let v2p9a = "key2text-v2p9a-30k", v4 = "key2text-v4"
    private static let shipped: Set<IOSKey2TextModelVariant> = [.v2p9a, .v4]

    private func makeDefaults(stored: String?) throws -> UserDefaults {
        let suite = "com.unknowntpo.taipo.ios.test.default-model.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(stored, forKey: IOSKey2TextSettings.Keys.modelVariant)
        return defaults
    }

    /// An engine as the keyboard makes it: both shipped folders, and the choice read from the settings.
    private func makeEngine(stored: String?, _ loader: Loader) throws -> IOSKey2TextEngine {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-054-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var directories: [IOSKey2TextModelVariant: URL] = [:]
        for variant in Self.shipped {
            let directory = root.appendingPathComponent(variant.bundledFolderName)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in Key2TextModelFiles.all { try Data().write(to: directory.appendingPathComponent(name)) }
            directories[variant] = directory
        }
        return IOSKey2TextEngine(modelDirectories: directories, settings: IOSKey2TextSettings(defaults: try makeDefaults(stored: stored)),
                                 converterLoader: { directory, _ in loader.load(directory) })
    }

    private func prewarm(_ engine: IOSKey2TextEngine) {
        engine.prewarmIfNeeded()
        engine.drainWorkerForTesting()
    }

    func testDM1EveryoneWithoutAChoiceGetsV2p9aAndAChosenV42Stays() throws {
        for stored in [nil, "l2c", "v3.1", "v9", "", "v5", "v2p5-30k", "v2p6-30k", "v2p7-30k", "v2p9a-30k"] {
            let defaults = try makeDefaults(stored: stored)
            let settings = IOSKey2TextSettings(defaults: defaults)
            XCTAssertEqual(settings.modelVariant(bundled: Self.shipped), .v2p9a, "stored \(stored ?? "nothing")")
            XCTAssertEqual(defaults.string(forKey: IOSKey2TextSettings.Keys.modelVariant), stored, "resolving never writes a choice")
        }
        let chosen = IOSKey2TextSettings(defaults: try makeDefaults(stored: "v4"))
        XCTAssertEqual(chosen.modelVariant(bundled: Self.shipped), .v4)
        XCTAssertEqual(IOSKey2TextSettings(defaults: try makeDefaults(stored: "v5")).modelVariant(bundled: [.v2p9a, .v4, .v5]), .v5)

        // Without the default model nothing else takes its place, except for whoever chose v4.2.
        XCTAssertNil(IOSKey2TextSettings(defaults: try makeDefaults(stored: nil)).modelVariant(bundled: [.v4]))
        XCTAssertNil(IOSKey2TextSettings(defaults: try makeDefaults(stored: "l2c")).modelVariant(bundled: [.v4]))
        XCTAssertEqual(chosen.modelVariant(bundled: [.v4]), .v4)
        XCTAssertNil(chosen.modelVariant(bundled: []))
    }

    func testDM2TheEngineLoadsTheResolvedModelAndKeepsOne() throws {
        for (stored, folder) in [(nil, Self.v2p9a), ("l2c", Self.v2p9a), ("v2p5-30k", Self.v2p9a), ("v2p6-30k", Self.v2p9a), ("v2p7-30k", Self.v2p9a), ("v4", Self.v4)] {
            let loader = Loader()
            let engine = try makeEngine(stored: stored, loader)
            XCTAssertEqual(loader.loads, [], "nothing loads before the first key")
            prewarm(engine)
            XCTAssertEqual(loader.loads, [folder], "stored \(stored ?? "nothing")")
        }

        let loader = Loader()
        let engine = try makeEngine(stored: nil, loader)
        prewarm(engine)
        for variant in [IOSKey2TextModelVariant.v4, .v2p9a, .v4] {
            XCTAssertTrue(engine.selectModelVariant(variant))
            engine.drainWorkerForTesting()
            XCTAssertEqual(loader.live, 0, "the old model goes before the next one loads")
            XCTAssertNil(engine.loadedModelVariant)
            prewarm(engine)
            XCTAssertEqual(engine.loadedModelVariant, variant)
            XCTAssertEqual(loader.live, 1)
        }
        XCTAssertEqual(loader.loads, [Self.v2p9a, Self.v4, Self.v2p9a, Self.v4])
        XCTAssertEqual(loader.mostLiveAtLoad, 0)
    }

    /// Runs `during` while the default model is loading, then lets that load end.
    private func whileLoading(_ during: (IOSKey2TextEngine) -> Void) throws -> (IOSKey2TextEngine, Loader) {
        let loader = Loader(gate: DispatchSemaphore(value: 0))
        let engine = try makeEngine(stored: nil, loader)
        engine.prewarmIfNeeded()
        XCTAssertEqual(loader.started.wait(timeout: .now() + 10), .success)
        during(engine)
        loader.gate?.signal()
        engine.drainWorkerForTesting()
        return (engine, loader)
    }

    func testDM3ASwitchDuringThePrewarmLoadsOnlyTheNewModel() throws {
        let (engine, loader) = try whileLoading {
            XCTAssertTrue($0.selectModelVariant(.v4))
            $0.prewarmIfNeeded()  // the next key
        }
        XCTAssertEqual(loader.loads, [Self.v2p9a, Self.v4])
        XCTAssertEqual(loader.mostLiveAtLoad, 0, "the discarded model is gone before v4.2 loads")
        XCTAssertEqual(loader.live, 1)
        XCTAssertEqual(engine.loadedModelVariant, .v4)
        XCTAssertEqual(engine.currentState, .ready)
    }

    func testDM3ASwitchThereAndBackDuringThePrewarmKeepsNoOldLoad() throws {
        let (engine, loader) = try whileLoading {
            XCTAssertTrue($0.selectModelVariant(.v4))
            $0.prewarmIfNeeded()  // waits behind the load, for a model that is no longer wanted
            XCTAssertTrue($0.selectModelVariant(.v2p9a))
        }
        XCTAssertEqual(loader.loads, [Self.v2p9a], "v4.2 never loads")
        XCTAssertEqual(loader.live, 0)
        XCTAssertNil(engine.loadedModelVariant)
        XCTAssertEqual(engine.currentState, .unloaded, "not stuck in loading")

        prewarm(engine)
        XCTAssertEqual(engine.loadedModelVariant, .v2p9a)
        XCTAssertEqual(loader.live, 1)
        XCTAssertEqual(loader.mostLiveAtLoad, 0)
    }

    func testDM4PickerTitlesAndEnglish() {
        XCTAssertEqual(IOSKey2TextModelVariant.allCases.map(\.optionTitle), ["Clean-Room v2p9a-30k（預設）", "v4.2（備援）", "v5（實驗）"])
        XCTAssertEqual(IOSKey2TextModelVariant.allCases.filter(\.correctsEnglish), [.v2p9a, .v4])
    }
}
