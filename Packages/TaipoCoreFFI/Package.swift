// swift-tools-version: 6.2
// Item #232 Phase 1 (Spec 062): opt-in Swift side of the Rust UniFFI prototype.
//
// Its own package so the root package never references the Rust build: a Swift-only checkout or CI job
// never needs Rust, and `swift build` / `swift test` at the root stay unchanged. Build the artifacts first:
//
//   scripts/build-taipo-core-xcframework.sh
//   swift test --package-path Packages/TaipoCoreFFI
//
// `Artifacts/TaipoCoreFFI.xcframework` and `Sources/TaipoRustCore/Generated/` are build outputs (gitignored).
// `Tests/TaipoCoreFFITests` is a symlink to the root `Tests/TaipoCoreFFITests`, so the repository's
// traceability gate (`taipo-dev check-traceability`, which reads root `Tests/`) sees these tests.
import PackageDescription

let package = Package(
    name: "TaipoCoreFFI",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "TaipoRustCore", targets: ["TaipoRustCore"]),
    ],
    dependencies: [
        // Parity tests compare against the shipping Swift `UserDictionary` (TaipoCore) and calibrators (TaipoIME).
        .package(name: "Taipo", path: "../.."),
    ],
    targets: [
        .binaryTarget(name: "TaipoCoreFFI", path: "Artifacts/TaipoCoreFFI.xcframework"),
        // uniffi-bindgen output, the `PersonalMemoryStore` adapter and the device checks. Generated code predates
        // strict concurrency.
        .target(
            name: "TaipoRustCore",
            dependencies: ["TaipoCoreFFI", .product(name: "TaipoCore", package: "Taipo")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "taipo-core-ffi-bench",
            dependencies: ["TaipoRustCore", .product(name: "TaipoCore", package: "Taipo"), .product(name: "TaipoIME", package: "Taipo")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "TaipoCoreFFITests",
            dependencies: ["TaipoRustCore", .product(name: "TaipoCore", package: "Taipo"), .product(name: "TaipoIME", package: "Taipo")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
