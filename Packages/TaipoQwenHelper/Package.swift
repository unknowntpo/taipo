// swift-tools-version:6.0
// Spec 034 Behavior 3, 15 (OD6 option A): TaipoQwenHelper is its own SwiftPM package, so the root
// package keeps mlx-swift 0.32.3 / mlx-swift-lm 3.32.3 / swift-transformers 1.3.5 for ClefMini
// (Spec 004) while this helper uses mlx-audio-swift 0.2.1 (mlx-swift 0.33.0, swift-transformers 1.4.0).
// `Sources/TaipoVoiceHelperProtocol` is a symlink to the root package's protocol target: one source
// of the frame protocol and helper runtime (Spec 033 Behavior 7, 8), no copy.
// Built by scripts/install-ime.sh with xcodebuild (the Metal shaders need it).
import PackageDescription

let package = Package(
    name: "TaipoQwenHelper",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "TaipoQwenHelper", targets: ["TaipoQwenHelper"]),
    ],
    dependencies: [
        // MIT. Stage 0 measured this release (commit ff174ab2).
        .package(url: "https://github.com/Blaizzy/mlx-audio-swift", exact: "0.2.1"),
        // Apache-2.0. Already resolved through mlx-audio-swift (1.4.0); named here because the
        // helper's own loader (Stage 5, D4) builds the tokenizer itself.
        .package(url: "https://github.com/huggingface/swift-transformers.git", exact: "1.4.0"),
    ],
    targets: [
        .target(name: "TaipoVoiceHelperProtocol"),
        .executableTarget(
            name: "TaipoQwenHelper",
            dependencies: [
                "TaipoVoiceHelperProtocol",
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
