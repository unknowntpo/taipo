// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Taipo",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .executable(name: "TaipoSettingsApp", targets: ["TaipoSettingsApp"]),
        .library(name: "TaipoCore", targets: ["TaipoCore"]),
        .library(name: "TaipoIME", targets: ["TaipoIME"]),
        .executable(name: "TaipoIMEApp", targets: ["TaipoIMEApp"]),
        .executable(name: "taipo", targets: ["taipo"]),
        .executable(name: "taipo-bench", targets: ["taipo-bench"]),
        .executable(name: "taipo-dev", targets: ["taipo-dev"]),
        .executable(name: "taipo-asr", targets: ["taipo-asr"]),
        .executable(name: "taipo-asr-prompt", targets: ["taipo-asr-prompt"]),
        .executable(name: "taipo-asr-preview", targets: ["taipo-asr-preview"]),
        .executable(name: "taipo-voice-helper", targets: ["taipo-voice-helper"]),
    ],
    dependencies: [
        // Item #180: Sparkle 2 (MIT) auto-updater, pinned. Linked only by TaipoSettingsApp (macOS);
        // the input method, TaipoCore and TaipoIME never link it.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0"),
    ],
    targets: [
        .target(name: "TaipoCore", resources: [
            .copy("Resources/zh.tsv"),
            .copy("Resources/en.tsv"),
            .copy("Resources/zh.tlex"),
            .copy("Resources/en.tlex"),
        ]),
        // Item #186 / Spec 055: `taipo sim | trace | model` add the simulator and the CoreML Key2Text (CLI only).
        .executableTarget(name: "taipo", dependencies: ["TaipoCore", "TaipoIME", "TaipoSim", "TaipoKey2Text", "TaipoKey2TextCoreML"]),
        // Spec 055: platform-neutral E2E IME simulator (CompositionSession + a Key2Text closure). No CoreML, never in an app.
        .target(name: "TaipoSim", dependencies: ["TaipoCore", "TaipoIME", "TaipoKey2Text"]),
        .target(name: "TaipoIME", dependencies: ["TaipoCore", "TaipoVoiceHelperProtocol", "TaipoKey2Text"]),
        .executableTarget(
            name: "TaipoSettingsApp",
            dependencies: ["TaipoCore", "TaipoIME", "TaipoKey2Text",
                           .product(name: "Sparkle", package: "Sparkle", condition: .when(platforms: [.macOS]))]
        ),
        .executableTarget(
            name: "TaipoIMEApp",
            dependencies: ["TaipoCore", "TaipoIME", "TaipoVoice", "TaipoKey2Text"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("InputMethodKit")]
        ),
        .executableTarget(name: "taipo-bench", dependencies: ["TaipoCore", "TaipoIME", "TaipoSherpa"]),
        .executableTarget(name: "taipo-dev"),
        .target(name: "TaipoSherpa"),
        .target(name: "TaipoSpeech", dependencies: ["TaipoIME"]),
        // Spec 012: whisper.cpp (MIT) official XCFramework, release b5454; checksum verified against two downloads.
        .binaryTarget(
            name: "whisper",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/b5454/whisper-b5454-xcframework.zip",
            checksum: "e57f8c48933000acabc13bb913fbe82805d483a2deff692cc6738836bd92393b"
        ),
        .target(
            name: "TaipoVoice",
            dependencies: ["TaipoIME", "TaipoSherpa", "TaipoVoiceHelperProtocol", "whisper"],
            resources: [.copy("Resources/opencc")]
        ),
        // Spec 033: frame protocol and helper runtime shared by the IME and TaipoVoiceHelper; no sherpa-onnx.
        .target(name: "TaipoVoiceHelperProtocol"),
        // Spec 037: iOS voice round trip (App Group files, keyboard and app state machines). Foundation only.
        .target(name: "TaipoVoiceIPC"),
        // Spec 033: the SenseVoice helper process (installed as Contents/Helpers/TaipoVoiceHelper in Stage 2). No AppKit.
        .executableTarget(name: "taipo-voice-helper", dependencies: ["TaipoVoiceHelperProtocol", "TaipoSherpa"]),
        // Spec 033 FC13: test-only fake helper (no model) for real crash, timeout and orphan tests. Never installed.
        .executableTarget(name: "taipo-voice-helper-fake", dependencies: ["TaipoVoiceHelperProtocol"]),
        // Spec 043: Key2Text. TaipoKey2Text is pure Swift (tokenizer, greedy loop, frames) and is the only
        // Key2Text target the IME may link; CoreML lives in TaipoKey2TextCoreML, linked only by the helper and the CLI.
        .target(name: "TaipoKey2Text"),
        .target(name: "TaipoKey2TextCoreML", dependencies: ["TaipoKey2Text"], linkerSettings: [.linkedFramework("CoreML")]),
        .executableTarget(name: "taipo-key2text-helper", dependencies: ["TaipoKey2Text", "TaipoKey2TextCoreML", "TaipoVoiceHelperProtocol"]),
        .executableTarget(name: "taipo-key2text", dependencies: ["TaipoKey2Text", "TaipoKey2TextCoreML"]),
        // Spec 050: release smoke test. Drives a TaipoKey2TextHelper binary through the IME client.
        .executableTarget(name: "taipo-key2text-smoke", dependencies: ["TaipoIME", "TaipoKey2Text"]),
        // Spec 044: reads the typing traces; numbers only unless the user marked a sentence.
        .executableTarget(name: "taipo-trace", dependencies: ["TaipoIME"]),
        .executableTarget(name: "taipo-asr", dependencies: ["TaipoSpeech", "TaipoVoice", "TaipoSherpa"]),
        // Spec 031 budget bench (J17-J20); separate from the Spec 029 taipo-asr sources.
        .executableTarget(name: "taipo-asr-preview", dependencies: ["TaipoIME", "TaipoVoice"]),
        // Exp 3 (evaluation only): Breeze-ASR-25 with whisper.cpp initial_prompt; production code untouched.
        .target(name: "TaipoPromptEval"),
        .executableTarget(name: "taipo-asr-prompt", dependencies: ["TaipoPromptEval", "TaipoSpeech", "TaipoIME", "whisper"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "TaipoCoreTests", dependencies: ["TaipoCore"], resources: [.copy("Cases")]),
        .testTarget(name: "TaipoIMETests", dependencies: ["TaipoCore", "TaipoIME", "TaipoKey2Text", "TaipoVoiceIPC", "TaipoVoice",
                    .target(name: "TaipoSettingsApp", condition: .when(platforms: [.macOS]))],
                    exclude: ["Fixtures"], resources: [.copy("Cases")]),
        .testTarget(name: "TaipoSpeechTests", dependencies: ["TaipoSpeech", "TaipoSherpa", "TaipoIME"]),
        .testTarget(
            name: "TaipoVoiceTests",
            dependencies: ["TaipoVoice", "TaipoIME", "TaipoCore", "TaipoSherpa", "TaipoVoiceHelperProtocol",
                           "taipo-voice-helper", "taipo-voice-helper-fake"],
            resources: [.copy("Cases")]
        ),
        // Spec 043 & Spec 046: Key2Text units, Beam=4, the IME client against the real helper, and the IME boundary.
        .testTarget(name: "TaipoKey2TextTests", dependencies: ["TaipoKey2Text", "TaipoIME", "TaipoCore", "taipo-key2text-helper"], resources: [.copy("Cases")]),
        // TaipoKey2TextCoreMLTests also imports TaipoIME for GboardZhuyinGeometry / SpatialTouchNormalizer in real-model spatial smoke tests.
        .testTarget(name: "TaipoKey2TextCoreMLTests", dependencies: ["TaipoKey2Text", "TaipoKey2TextCoreML", "TaipoIME"]),
        // Spec 019: drives scripts/public-sync.sh and scripts/public_leak_gate.py against fixture git repos.
        .testTarget(name: "TaipoDevTests", dependencies: ["taipo-dev"]),
        .testTarget(name: "TaipoPromptEvalTests", dependencies: ["TaipoPromptEval"]),
        .testTarget(name: "TaipoSimTests", dependencies: ["TaipoSim", "TaipoIME", "TaipoCore", "taipo"], resources: [.copy("Cases")]),
    ]
)

// Spec 062 Behavior 10: opt-in Rust personal memory for the macOS apps. Without TAIPO_RUST_CORE=1 nothing below
// runs, so a checkout or CI job without Rust sees the same targets as before. With it, run
// scripts/build-taipo-core-xcframework.sh first. Do not set it for Packages/TaipoCoreFFI, which declares the same targets.
if Context.environment["TAIPO_RUST_CORE"] == "1" {
    package.targets += [
        .binaryTarget(name: "TaipoCoreFFI", path: "Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework"),
        .target(name: "TaipoRustCore", dependencies: ["TaipoCoreFFI", "TaipoCore"],
                path: "Packages/TaipoCoreFFI/Sources/TaipoRustCore", swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
    for target in package.targets where ["TaipoIMEApp", "TaipoSettingsApp"].contains(target.name) {
        target.dependencies.append("TaipoRustCore")
        target.swiftSettings = (target.swiftSettings ?? []) + [.define("TAIPO_RUST_CORE")]
    }
}
