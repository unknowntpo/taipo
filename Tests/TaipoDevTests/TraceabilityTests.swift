import Foundation
import Testing

// Spec 034 Behavior 14: `taipo-dev check-traceability` must read two-letter ID prefixes (`QW`).
// Each case runs the real taipo-dev binary in a fixture repository (docs/specs + Tests).

private final class BundleMarker {}

/// The built taipo-dev executable, next to the test bundle in the build products directory.
private let taipoDev = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("taipo-dev")

private func traceability(spec: String, tests: String) throws -> Run {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-trace-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let specDir = dir.appendingPathComponent("docs/specs/900-fixture")
    let testDir = dir.appendingPathComponent("Tests/FixtureTests")
    try FileManager.default.createDirectory(at: specDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true)
    try spec.write(to: specDir.appendingPathComponent("spec.md"), atomically: true, encoding: .utf8)
    try tests.write(to: testDir.appendingPathComponent("FixtureTests.swift"), atomically: true, encoding: .utf8)
    return try run(taipoDev.path, ["check-traceability"], cwd: dir)
}

private let fixtureSpec = """
# Spec 900: fixture

Traceability: enforced

## Acceptance

### Behavior
- T9：具名測試：one covered single-letter ID.
- ZZ1：具名測試：a two-letter ID.
- ZZ2：[measure] a measured two-letter ID is not checked.

## Non-goals
- ZZ9：outside the Acceptance section, never checked.
"""

@Test("Spec 034 Behavior 14: check-traceability reads a two-letter prefix: an untested two-letter ID fails and is named (positive control: the covered single-letter ID alone passes)")
func traceabilityReadsTwoLetterPrefix() throws {
    #expect(FileManager.default.isExecutableFile(atPath: taipoDev.path))
    let missing = try traceability(spec: fixtureSpec, tests: #"@Test("T9: covered") func a() {}"#)
    #expect(missing.status == 1)
    #expect(missing.out.contains("no test or case row for acceptance ID: 900-fixture ZZ1"))
    #expect(!missing.out.contains("ZZ2"))
    #expect(!missing.out.contains("ZZ9"))
    #expect(!missing.out.contains("T9"))

    let covered = try traceability(spec: fixtureSpec, tests: #"@Test("T9: covered") func a() {} @Test("ZZ1: covered") func b() {}"#)
    #expect(covered.status == 0)
    #expect(covered.out.contains("traceability ok: 2 IDs"))
}

@Test("Spec 034 Behavior 14: ZZ1 is not satisfied by a test named ZZ10 (the ID match ends at the colon)")
func traceabilityMatchesWholeID() throws {
    let r = try traceability(spec: fixtureSpec, tests: #"@Test("T9: covered") func a() {} @Test("ZZ10: other") func b() {}"#)
    #expect(r.status == 1)
    #expect(r.out.contains("acceptance ID: 900-fixture ZZ1"))
}

// Spec 019 G53: docs/ is private, so the public repository has no specs.

private let rootFiles = ["Package.swift": "\n", "Sources/taipo-dev/main.swift": "\n"]

/// Runs both spec checks in a folder that holds only `files`; `repository` = TAIPO_REPOSITORY ("" counts as not set).
private func specChecks(_ files: [String: String], repository: String) throws -> [Run] {
    let dir = try tempDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try write(dir, files)
    return try [["check-traceability"], ["render-test-plan", "--check"]].map { try run(taipoDev.path, $0, cwd: dir, env: ["TAIPO_REPOSITORY": repository]) }
}

@Test("G53: without docs/specs the spec checks pass in a public checkout and print why they are skipped")
func specChecksSkipInPublicCheckout() throws {
    for r in try specChecks(rootFiles, repository: "public") {
        #expect(r.status == 0, "\(r.all)")
        #expect(r.out.contains("skipped: docs/specs is not in the public repository"), "\(r.all)")
    }
}

@Test("G53: without docs/specs the spec checks fail unless the caller says that this root is the public repository")
func specChecksFailInPrivateCheckout() throws {
    let cases: [(String, [String: String])] = [
        ("", [:]),                                          // nobody said which repository this is
        ("private", [:]),
        ("", ["private/x": "x\n"]),
        ("public", ["private/x": "x\n"]),
        ("public", [".public-exclude": "docs/\n"]),
        ("public", ["docs/specs/README.md": "no spec here\n"]),
    ]
    for (repository, extra) in cases {
        for r in try specChecks(rootFiles.merging(extra) { $1 }, repository: repository) {
            #expect(r.status == 1, "\(repository) \(extra.keys): \(r.all)")
            #expect(!r.out.contains("skipped"), "\(repository) \(extra.keys): \(r.all)")
        }
    }
    // The root of a package in Packages/ has Package.swift, but it is not the root of the repository.
    for r in try specChecks(["Package.swift": "\n"], repository: "public") { #expect(r.status == 1 && !r.out.contains("skipped"), "\(r.all)") }
}
