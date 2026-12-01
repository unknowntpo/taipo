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
        // On-device decision model runtime (Spec 004). FoundationModels integration is off by request.
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.32.3", traits: []),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
    ],
    targets: [
        .target(name: "TaipoCore", resources: [.copy("Resources/zh.tsv"), .copy("Resources/en.tsv")]),
        .executableTarget(name: "taipo", dependencies: ["TaipoCore"]),
        .target(name: "TaipoIME", dependencies: ["TaipoCore", "TaipoVoiceHelperProtocol", "TaipoKey2Text"]),
        .target(name: "TaipoDecision", dependencies: [
            "TaipoCore",
            "TaipoIME",
            .product(name: "Tokenizers", package: "swift-transformers"),
            .product(name: "MLXLLM", package: "mlx-swift-lm"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        ]),
        .executableTarget(name: "TaipoSettingsApp", dependencies: ["TaipoCore", "TaipoIME", "TaipoDecision", "TaipoKey2Text"]),
        .executableTarget(
            name: "TaipoIMEApp",
            dependencies: ["TaipoCore", "TaipoIME", "TaipoDecision", "TaipoVoice", "TaipoKey2Text"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("InputMethodKit")]
        ),
        .executableTarget(name: "taipo-bench", dependencies: ["TaipoCore", "TaipoIME", "TaipoDecision", "TaipoVoice", "TaipoSherpa"]),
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
        .executableTarget(name: "taipo-asr", dependencies: ["TaipoSpeech", "TaipoVoice", "TaipoSherpa"]),
        // Spec 031 budget bench (J17-J20); separate from the Spec 029 taipo-asr sources.
        .executableTarget(name: "taipo-asr-preview", dependencies: ["TaipoIME", "TaipoVoice"]),
        // Exp 3 (evaluation only): Breeze-ASR-25 with whisper.cpp initial_prompt; production code untouched.
        .target(name: "TaipoPromptEval"),
        .executableTarget(name: "taipo-asr-prompt", dependencies: ["TaipoPromptEval", "TaipoSpeech", "TaipoIME", "whisper"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "TaipoCoreTests", dependencies: ["TaipoCore"], resources: [.copy("Cases")]),
        .testTarget(name: "TaipoIMETests", dependencies: ["TaipoCore", "TaipoIME", "TaipoVoiceIPC", "TaipoVoice"], resources: [.copy("Cases")]),
        .testTarget(name: "TaipoSpeechTests", dependencies: ["TaipoSpeech", "TaipoSherpa", "TaipoIME"]),
        .testTarget(
            name: "TaipoVoiceTests",
            dependencies: ["TaipoVoice", "TaipoIME", "TaipoCore", "TaipoSherpa", "TaipoVoiceHelperProtocol",
                           "taipo-voice-helper", "taipo-voice-helper-fake"],
            resources: [.copy("Cases")]
        ),
        // Spec 043: Key2Text units, the IME client against the real helper, and the IME boundary.
        .testTarget(name: "TaipoKey2TextTests", dependencies: ["TaipoKey2Text", "TaipoIME", "TaipoCore", "taipo-key2text-helper"]),
        .testTarget(name: "TaipoDecisionTests", dependencies: ["TaipoCore", "TaipoIME", "TaipoDecision"]),
        // Spec 019: drives scripts/public-sync.sh and scripts/public_leak_gate.py against fixture git repos.
        .testTarget(name: "TaipoDevTests", dependencies: ["taipo-dev"]),
        .testTarget(name: "TaipoPromptEvalTests", dependencies: ["TaipoPromptEval"]),
    ]
)
