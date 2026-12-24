import Foundation
import Testing

// Spec 019: scripts/public-sync.sh and scripts/public_leak_gate.py against fixture git repositories.
// Every fixture sentence, email, key and home path here is made up. Fake keys and home paths are built
// at run time so this file itself passes the leak gate (G19).

let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let syncScript = repoRoot.appendingPathComponent("scripts/public-sync.sh").path
let gateScript = repoRoot.appendingPathComponent("scripts/public_leak_gate.py").path
let noreply = "10594519+unknowntpo@users.noreply.github.com"

/// Made-up corpus. S1 has an 11-letter ASCII run so the K boundary of the fragment rule can be tested.
let fixtureSentences = ["企鵝在 Zorbletonia 圖書館借了三本 cookbook", "河馬喜歡在月亮上烤 marshmallow", "短句測試"]
let fixtureCorpus = fixtureSentences.enumerated().map { "f\($0.offset + 1)\t\($0.element)" }.joined(separator: "\n") + "\n"
let fixturePatterns = "someone@example.com\n"
/// Made-up private phrase list (Behavior 5, rule 8).
let fixturePhrases = "# made up\nQuorvex Lattice Set\n"
/// The entries every exclude list must keep (Behavior 3), under a made-up rule ID (Behavior 19).
let requiredEntries = ["private/", ".public-exclude", ".github/workflows/public-sync.yml", "docs/", "AGENTS.md"]
let requiredExcludes = "# PRV-01 made up\n" + requiredEntries.map { "\($0)\n" }.joined()
/// The public entries of the fixtures: the sync refuses a path that the list does not classify (Behavior 19).
let fixturePublic = "# PUB-01 made up\n" + ["README.md", "CONTRIBUTING.md", "A.md", "B.md", "CustomerName.md", "data.txt", "private.md", "#notes.md",
                                            ".gitignore", ".gitattributes", "guide/", "Sources/", "site/", "notes/sub/", "notes/a.tmpx"]
    .map { "!\($0)\n" }.joined()

/// An exclude list that names the top-level file or folder of each path as public, and `links` as the allowed symlinks.
func exclusions(public paths: [String], links: [String: String] = [:]) -> String {
    let entries = Set(paths.map { path -> String in
        guard let slash = path.firstIndex(of: "/"), !path.hasPrefix(".github/") else { return path }
        return String(path[...slash])
    }).subtracting(requiredEntries)
    return requiredExcludes + "# PUB-01 made up\n" + entries.sorted().map { "!\($0)\n" }.joined()
        + links.sorted { $0.key < $1.key }.map { "!\($0.key) -> \($0.value)\n" }.joined()
}
let fakeSyncedFrom = String(repeating: "0123456789abcdef", count: 3).prefix(40)

struct Run {
    let status: Int32
    let out: String
    let err: String
    var all: String { out + err }
}

/// The interpreter for the gate: a uv-managed Python when uv is installed (never the system one), else python3 (CI).
let python: String = {
    if let p = ProcessInfo.processInfo.environment["TAIPO_PYTHON"], !p.isEmpty { return p }
    let candidates = ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", NSHomeDirectory() + "/.local/bin/uv"]
    if let uv = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
       let found = try? run(uv, ["python", "find", "--python-preference", "only-managed", "--no-project", ">=3.10"]),
       found.status == 0 {
        return found.out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return "python3"
}()

@discardableResult
func run(_ exe: String, _ args: [String], cwd: URL? = nil, env: [String: String] = [:]) throws -> Run {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = [exe] + args
    if let cwd { p.currentDirectoryURL = cwd }
    var environment = ProcessInfo.processInfo.environment
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_AUTHOR_NAME"] = "Fixture"
    environment["GIT_AUTHOR_EMAIL"] = "fixture@example.com"
    environment["GIT_COMMITTER_NAME"] = "Fixture"
    environment["GIT_COMMITTER_EMAIL"] = "fixture@example.com"
    for (k, v) in env { environment[k] = v }
    p.environment = environment
    let outURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let errURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    FileManager.default.createFile(atPath: outURL.path, contents: nil)
    FileManager.default.createFile(atPath: errURL.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: outURL); try? FileManager.default.removeItem(at: errURL) }
    p.standardOutput = try FileHandle(forWritingTo: outURL)
    p.standardError = try FileHandle(forWritingTo: errURL)
    try p.run()
    p.waitUntilExit()
    return Run(status: p.terminationStatus,
               out: (try? String(contentsOf: outURL, encoding: .utf8)) ?? "",
               err: (try? String(contentsOf: errURL, encoding: .utf8)) ?? "")
}

func git(_ dir: URL, _ args: String...) throws -> String {
    let r = try run("git", ["-C", dir.path] + args)
    guard r.status == 0 else { throw FixtureError(message: "git \(args.joined(separator: " ")): \(r.err)") }
    return r.out.trimmingCharacters(in: .whitespacesAndNewlines)
}

struct FixtureError: Error { let message: String }

func write(_ dir: URL, _ files: [String: String]) throws {
    for (path, text) in files {
        let url = dir.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}

func tempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-019-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A bare public repo whose main has one commit (P0, not a sync commit) and a private repo
/// whose first commit carries `Ported-From: unknowntpo/taipo@<P0>`.
struct Fixture {
    let dir: URL
    let priv: URL
    let pub: URL
    let seed: URL
    let p0: String

    static let baseFiles: [String: String] = [
        ".public-exclude": "# fixture\n" + requiredExcludes + fixturePublic,
        "private/asr-eval/sentences.tsv": fixtureCorpus,
        "private/leak-patterns.txt": fixturePatterns,
        "private/leak-phrases.txt": fixturePhrases,
        "README.md": "hello\n",
    ]

    init(files: [String: String] = Fixture.baseFiles, omit: [String] = []) throws {
        dir = try tempDir()
        priv = dir.appendingPathComponent("private")
        pub = dir.appendingPathComponent("public.git")
        seed = dir.appendingPathComponent("seed")
        try run("git", ["init", "-q", "--bare", "-b", "main", pub.path])
        try run("git", ["init", "-q", "-b", "main", seed.path])
        try write(seed, ["README.md": "hello\n"])
        _ = try git(seed, "add", "-A")
        try commitAs(seed, noreply, "Initial public release")
        _ = try git(seed, "push", "-q", pub.path, "main")
        p0 = try git(seed, "rev-parse", "HEAD")

        try run("git", ["init", "-q", "-b", "main", priv.path])
        var all = files
        for path in omit { all[path] = nil }
        try write(priv, all)
        _ = try git(priv, "add", "-A")
        _ = try git(priv, "commit", "-q", "-m", "Port the public release\n\nPorted-From: unknowntpo/taipo@\(p0)")
    }

    func commitPrivate(_ files: [String: String], _ message: String) throws {
        try write(priv, files)
        _ = try git(priv, "add", "-A")
        _ = try git(priv, "commit", "-q", "-m", message)
    }

    /// Pushes a commit made directly on the public repo (through the seed clone).
    func commitPublic(_ files: [String: String], _ message: String) throws -> String {
        _ = try git(seed, "pull", "-q", pub.path, "main")
        try write(seed, files)
        _ = try git(seed, "add", "-A")
        try commitAs(seed, noreply, message)
        _ = try git(seed, "push", "-q", pub.path, "main")
        return try git(seed, "rev-parse", "HEAD")
    }

    func publicState() throws -> String {
        try git(pub, "for-each-ref", "--format=%(refname) %(objectname)") + "|" + (try git(pub, "symbolic-ref", "HEAD"))
    }

    func publicHead() throws -> String { try git(pub, "rev-parse", "main") }

    /// Runs the sync in test mode (Behavior 15): local public repo, private main = refs/heads/main.
    func sync(dryRun: Bool = false, _ extra: [String] = [], env: [String: String] = [:], testMode: Bool = true) throws -> Run {
        var args = [syncScript, "--repo", priv.path, "--public", pub.path]
        if testMode { args += ["--main-ref", "refs/heads/main"] }
        if dryRun { args.append("--dry-run") }
        // A real sync refuses TAIPO_PYTHON (Behavior 15), so only test mode and dry runs pass the interpreter.
        // An empty value counts as unset, so an inherited TAIPO_PYTHON does not leak into a real-sync case.
        var environment = ["TAIPO_PYTHON": testMode || dryRun ? python : ""]
        if testMode { environment["PUBLIC_SYNC_TEST_MODE"] = "1" }
        return try run("bash", args + extra, env: environment.merging(env) { $1 })
    }
}

func commitAs(_ dir: URL, _ email: String, _ message: String) throws {
    let r = try run("git", ["-C", dir.path, "commit", "-q", "-m", message],
                    env: ["GIT_AUTHOR_EMAIL": email, "GIT_COMMITTER_EMAIL": email, "GIT_AUTHOR_NAME": "Eric Chang", "GIT_COMMITTER_NAME": "Eric Chang"])
    guard r.status == 0 else { throw FixtureError(message: r.err) }
}

/// The generated tree directory printed by a dry run (`tree: <dir>`).
func treeDir(_ r: Run) -> URL? {
    r.out.split(separator: "\n").first { $0.hasPrefix("tree: ") }.map { URL(fileURLWithPath: String($0.dropFirst(6))) }
}

/// The redacted code the gate prints for `path` (Behavior 16: findings never print paths), from `--code-of`.
func code(_ path: String, phrases: String = fixturePhrases) -> String {
    let dir = try! tempDir()
    try! write(dir, ["phrases.txt": phrases])
    let r = try! run(python, ["-I", gateScript, "--code-of", path, "--phrases", dir.appendingPathComponent("phrases.txt").path])
    return r.out.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// A gate finding for `path`: `redacted-<code>:<line> <rule>`.
func finding(_ path: String, _ lineAndRule: String, phrases: String = fixturePhrases) -> String {
    "\(code(path, phrases: phrases)):\(lineAndRule)"
}

func exists(_ dir: URL, _ path: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(path).path) }

/// Runs the gate directly on a tree directory built from `files` (or `data` for binary files).
func gate(_ files: [String: String], data: [String: Data] = [:], links: [String: String] = [:], meta: String? = nil,
          exclude: String? = nil,
          corpus: String = fixtureCorpus, patterns: String = fixturePatterns, phrases: String = fixturePhrases) throws -> Run {
    let dir = try tempDir()
    let tree = dir.appendingPathComponent("tree")
    try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
    try write(tree, files)
    for (path, bytes) in data {
        let url = tree.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }
    for (path, target) in links {
        let url = tree.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: target)
    }
    let list = exclude ?? exclusions(public: Array(files.keys) + data.keys + links.keys, links: links)
    try write(dir, ["exclude": list, "corpus.tsv": corpus, "patterns.txt": patterns, "phrases.txt": phrases])
    var args = ["-I", gateScript, "--tree", tree.path, "--exclude", dir.appendingPathComponent("exclude").path,
                "--corpus", dir.appendingPathComponent("corpus.tsv").path, "--patterns", dir.appendingPathComponent("patterns.txt").path,
                "--phrases", dir.appendingPathComponent("phrases.txt").path]
    if let meta {
        try write(dir, ["meta": meta])
        args += ["--meta", dir.appendingPathComponent("meta").path]
    }
    return try run(python, args)
}

func meta(author: String = noreply, committer: String = noreply,
          message: String = "Sync from private main\n\nSynced-From: \(fakeSyncedFrom)\n") -> String {
    "tree 0000000000000000000000000000000000000000\nauthor Eric Chang <\(author)> 1761609600 +0000\ncommitter Eric Chang <\(committer)> 1761609600 +0000\n\n\(message)"
}

// MARK: Behavior

@Test("G1: the generated tree drops excluded paths and keeps the rest (a folder and an exact file name)")
func g1Exclusion() throws {
    var files = Fixture.baseFiles
    files[".public-exclude"] = requiredExcludes + "notes/a.tmp\n" + fixturePublic
    files["private/a.tsv"] = "a\tb\n"
    files["guide/x.md"] = "x\n"
    files["private.md"] = "not the private directory\n"
    files["notes/a.tmp"] = "scratch\n"
    files["notes/sub/b.tmp"] = "another folder\n"
    files["notes/a.tmpx"] = "a longer name\n"
    let f = try Fixture(files: files)
    let r = try f.sync(dryRun: true)
    #expect(r.status == 0, "\(r.all)")
    let tree = try #require(treeDir(r))
    #expect(!exists(tree, "private/a.tsv"))
    #expect(!exists(tree, "private"))
    #expect(!exists(tree, ".public-exclude"))
    #expect(!exists(tree, "notes/a.tmp"))
    #expect(exists(tree, "guide/x.md"))      // positive control
    #expect(exists(tree, "private.md"))     // dir/ matches the directory only
    #expect(exists(tree, "notes/sub/b.tmp"))
    #expect(exists(tree, "notes/a.tmpx"))
}

@Test("G2: --dry-run leaves both repos unchanged, keeps the generated tree and lists the changed files")
func g2DryRun() throws {
    let f = try Fixture()
    try f.commitPrivate(["guide/x.md": "x\n"], "Add docs (#12)")
    let publicBefore = try f.publicState()
    let privateBefore = try git(f.priv, "for-each-ref", "--format=%(refname) %(objectname)")
    let r = try f.sync(dryRun: true)
    #expect(r.status == 0, "\(r.all)")
    #expect(try f.publicState() == publicBefore)
    #expect(try git(f.priv, "for-each-ref", "--format=%(refname) %(objectname)") == privateBefore)
    let tree = try #require(treeDir(r))
    #expect(exists(tree, "guide/x.md"))
    #expect(r.out.contains("A\tguide/x.md"))
}

@Test("G3: a second sync with no new private commit makes no public commit and says already in sync")
func g3Idempotent() throws {
    let f = try Fixture()
    try f.commitPrivate(["guide/x.md": "x\n"], "Add docs")
    let first = try f.sync()
    #expect(first.status == 0, "\(first.all)")
    let head = try f.publicHead()
    let second = try f.sync()
    #expect(second.status == 0, "\(second.all)")
    #expect(second.out.contains("already in sync"))
    #expect(try f.publicHead() == head)
}

@Test("G4: the sync commit sits on the old public head, by noreply, with the fixed message and Synced-From")
func g4CommitShape() throws {
    let f = try Fixture()
    try f.commitPrivate(["guide/x.md": "x\n"], "Add docs (#12)")
    try run("git", ["-C", f.priv.path, "checkout", "-q", "-b", "topic"])
    try f.commitPrivate(["guide/y.md": "y\n"], "Spec 099: y")
    try run("git", ["-C", f.priv.path, "checkout", "-q", "main"])
    _ = try git(f.priv, "merge", "-q", "--no-ff", "topic", "-m", "Merge pull request #13 from someone/topic\n\nSpec 099: add y for #7")
    let privateHead = try git(f.priv, "rev-parse", "HEAD")
    let r = try f.sync()
    #expect(r.status == 0, "\(r.all)")
    let shape = try git(f.pub, "log", "-1", "--format=%P%n%ae%n%ce", "main").split(separator: "\n").map(String.init)
    #expect(shape == [f.p0, noreply, noreply])
    let message = try git(f.pub, "log", "-1", "--format=%B", "main")
    #expect(message == "Sync from private main\n\nSynced-From: \(privateHead)")   // no private titles (Behavior 7)
    #expect(message.range(of: #"#[0-9]"#, options: .regularExpression) == nil)
}

@Test("G52: no public file links to a file that is not public")
func g52PublicLinks() throws {
    let suite = try pythonSuite("test_public_docs.py")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G55: each rule of the public boundary passes on good repositories and fails when it is broken; the sync stops at an unclassified path")
func g55PublicBoundary() throws {
    let suite = try pythonSuite("test_public_rules.py")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G54: checks that read docs/ say why they skip in a public checkout and fail in a private one")
func g54DocsChecks() throws {
    for (file, testClass) in [("test_check_release_consistency.py", "PrivatePhraseListTests"), ("test_ci_matrix.py", "SpecListSizeTests")] {
        let suite = try pythonSuite(file, testClass)
        #expect(suite.status == 0, "\(testClass): \(suite.all)")
    }
}

@Test("G91: an @allow line approves one whole line of one attribution file and nothing else; the rules and the release check agree")
func g91AllowedNames() throws {
    for (file, testClass) in [("test_public_leak_gate.py", "AllowedNameTests"), ("test_public_rules.py", "AllowedNameTests"),
                              ("test_public_leak_gate.py", "ApprovedLineTests"), ("test_public_rules.py", "ApprovedLineTests"),
                              ("test_check_release_consistency.py", "PrivatePhraseListTests")] {
        let suite = try pythonSuite(file, testClass)
        #expect(suite.status == 0, "\(file): \(suite.all)")
    }
}

// MARK: Failure and retry

@Test("G8: a full private sentence (other spacing and case) fails as path:line private-sentence without printing it")
func g8FullSentence() throws {
    let f = try Fixture()
    try f.commitPrivate(["guide/s.md": "intro\n企鵝在zorbletonia   圖書館借了三本 COOKBOOK!\n"], "Add s")
    let r = try f.sync(dryRun: true)
    #expect(r.status != 0)
    #expect(r.out.contains(finding("guide/s.md", "2 private-sentence")), "\(r.all)")
    for leak in ["Zorbletonia", "zorbletonia", "企鵝", "圖書館", "cookbook"] { #expect(!r.all.contains(leak)) }
    #expect(try f.publicHead() == f.p0)

    let control = try Fixture()
    try control.commitPrivate(["guide/s.md": "intro\n長頸鹿在 Quibbleton 公園跳了兩小時 tango\n"], "Add s")
    let ok = try control.sync(dryRun: true)
    #expect(ok.status == 0, "\(ok.all)")
}

@Test("G9: a 10-character fragment with 2 non-ASCII characters fails; 9 characters, 1 non-ASCII or ASCII-only pass")
func g9Fragment() throws {
    let hit = try gate(["guide/f.md": "note: 鵝在zorbleto\n"])
    #expect(hit.status != 0)
    #expect(hit.out.contains(finding("guide/f.md", "1 private-fragment")), "\(hit.all)")
    #expect(!hit.all.contains("zorbleto"))
    for line in ["note: 圖書館借了三本co", "note: 在zorbleton", "note: zorbletoni"] {
        let r = try gate(["guide/f.md": line + "\n"])
        #expect(r.status == 0, "\(line.count) chars: \(r.all)")
    }
}

@Test("G10: the gate fails a tree that still has an excluded path, independently of the generator")
func g10ExcludedPath() throws {
    let r = try gate(["private/x": "anything\n", "guide/ok.md": "ok\n"])
    #expect(r.status != 0)
    #expect(r.out.contains(finding("private/x", "0 excluded-path")), "\(r.all)")
    #expect(try gate(["guide/ok.md": "ok\n"]).status == 0)
}

@Test("G11: audio and weight files fail by extension, header or size; a 5 MB text file passes")
func g11Media() throws {
    let limit = 5 * 1024 * 1024
    var riff = Data("RIFF".utf8); riff.append(Data([0x24, 0, 0, 0])); riff.append(Data("WAVEfmt ".utf8))
    var gguf = Data("GGUF".utf8); gguf.append(Data(repeating: 3, count: 12))
    let cases: [(String, Data)] = [
        ("Data/clip.wav", Data("plain text\n".utf8)),
        ("Data/renamed.txt", riff),
        ("Data/model.dat", gguf),
        ("Data/big.txt", Data(repeating: 0x61, count: limit + 1)),
    ]
    for (path, bytes) in cases {
        let r = try gate([:], data: [path: bytes])
        #expect(r.status != 0, "\(path)")
        #expect(r.out.contains(finding("\(path)", "0 media")), "\(path): \(r.all)")
    }
    let ok = try gate([:], data: ["Data/exact.txt": Data(repeating: 0x61, count: limit)])
    #expect(ok.status == 0, "\(ok.all)")
}

@Test("G12: an absolute home path fails; ~/Library/Application Support/Taipo passes")
func g12HomePath() throws {
    let home = "/Us" + "ers/" + "alice/Projects/taipo"
    let r = try gate(["guide/p.md": "a\nsee \(home)\n"])
    #expect(r.status != 0)
    #expect(r.out.contains(finding("guide/p.md", "2 home-path")), "\(r.all)")
    #expect(!r.all.contains("alice"))
    #expect(try gate(["guide/p.md": "see ~/Library/Application Support/Taipo\n"]).status == 0)
}

@Test("G13: a string listed in leak-patterns.txt fails; an unlisted email passes")
func g13Identity() throws {
    let r = try gate(["guide/m.md": "contact Someone@Example.com\n"])
    #expect(r.status != 0)
    #expect(r.out.contains(finding("guide/m.md", "1 private-identity")), "\(r.all)")
    #expect(!r.all.lowercased().contains("someone@"))
    #expect(try gate(["guide/m.md": "contact other@example.com\n"]).status == 0)
}

@Test("G14: each key format fails; one character shorter passes")
func g14Keys() throws {
    let x = { (n: Int) in String(repeating: "x", count: n) }
    let keys: [(String, String)] = [
        ("gh" + "p_" + x(36), "gh" + "p_" + x(35)),
        ("gh" + "s_" + x(36), "gh" + "s_" + x(35)),
        ("github" + "_pat_" + x(82), "github" + "_pat_" + x(81)),
        ("h" + "f_" + x(30), "h" + "f_" + x(29)),
        ("AK" + "IA" + String(repeating: "X", count: 16), "AK" + "IA" + String(repeating: "X", count: 15)),
        ("-----BEGIN OPENSSH " + "PRIVATE KEY-----", "-----BEGIN OPENSSH " + "PRIVATE KEY----"),
        ("s" + "k-" + x(20), "s" + "k-" + x(19)),
        ("xo" + "xb-" + x(10), "xo" + "xb-" + x(9)),
    ]
    for (bad, short) in keys {
        let r = try gate(["guide/k.md": "key = \(bad)\n"])
        #expect(r.status != 0, "\(bad.prefix(4))")
        #expect(r.out.contains(finding("guide/k.md", "1 secret")), "\(bad.prefix(4)): \(r.all)")
        #expect(!r.all.contains(bad))
        let ok = try gate(["guide/k.md": "key = \(short)\n"])
        #expect(ok.status == 0, "\(short.prefix(4)) short: \(ok.all)")
    }
    #expect(try gate(["guide/k.md": "a desk-organizer-with-long-name\n"]).status == 0)
}

@Test("G15: commit author or committer other than noreply fails; a private sentence in the message fails")
func g15CommitMeta() throws {
    #expect(try gate(["guide/ok.md": "ok\n"], meta: meta()).status == 0)
    let author = try gate(["guide/ok.md": "ok\n"], meta: meta(author: "someone@example.org"))
    #expect(author.status != 0)
    #expect(author.out.contains("commit:0 author"), "\(author.all)")
    let committer = try gate(["guide/ok.md": "ok\n"], meta: meta(committer: "someone@example.org"))
    #expect(committer.status != 0)
    #expect(committer.out.contains("commit:0 committer"), "\(committer.all)")
    let message = try gate(["guide/ok.md": "ok\n"], meta: meta(message: "Sync from private main\n\n- 河馬喜歡在月亮上烤 marshmallow\n"))
    #expect(message.status != 0)
    #expect(message.out.contains("commit:3 private-sentence"), "\(message.all)")
    #expect(!message.all.contains("河馬"))
}

@Test("G16: a missing or empty corpus, missing leak-patterns.txt, missing .public-exclude or a missing or comment-only phrase list fails closed")
func g16FailClosed() throws {
    var empty = Fixture.baseFiles
    empty["private/asr-eval/sentences.tsv"] = "\n"
    var comments = Fixture.baseFiles
    comments["private/leak-phrases.txt"] = "# only\n  # comments\n"
    let fixtures = [
        ("missing corpus", try Fixture(omit: ["private/asr-eval/sentences.tsv"])),
        ("empty corpus", try Fixture(files: empty)),
        ("missing leak-patterns", try Fixture(omit: ["private/leak-patterns.txt"])),
        ("missing .public-exclude", try Fixture(omit: [".public-exclude"])),
        ("missing phrase list", try Fixture(omit: ["private/leak-phrases.txt"])),
        ("phrase list of comments", try Fixture(files: comments)),
    ]
    for (name, f) in fixtures {
        try f.commitPrivate(["guide/x.md": "x\n"], "Add docs")
        let before = try f.publicState()
        let r = try f.sync()
        #expect(r.status != 0, "\(name)")
        #expect(r.all.contains("fail closed"), "\(name): \(r.all)")
        #expect(try f.publicState() == before, "\(name)")
    }
}

@Test("G17: an unported public commit blocks the sync and is listed; after Ported-From the sync fast-forwards")
func g17ForeignCommit() throws {
    let f = try Fixture()
    let foreign = try f.commitPublic(["CONTRIBUTING.md": "be nice\n"], "Add contributing guide")
    let before = try f.publicState()
    let blocked = try f.sync()
    #expect(blocked.status != 0)
    #expect(blocked.all.contains(foreign), "\(blocked.all)")
    #expect(try f.publicState() == before)

    try f.commitPrivate(["CONTRIBUTING.md": "be nice\n", "guide/x.md": "x\n"], "Add contributing guide\n\nPorted-From: unknowntpo/taipo@\(foreign)")
    let r = try f.sync()
    #expect(r.status == 0, "\(r.all)")
    #expect(try git(f.pub, "log", "-1", "--format=%P", "main") == foreign)
}

@Test("G18: when public main moves during a sync the push is rejected without force; a rerun succeeds")
func g18Race() throws {
    let f = try Fixture()
    try f.commitPrivate(["guide/x.md": "x\n"], "Add docs")
    let root = try git(f.priv, "rev-list", "--max-parents=0", "HEAD")
    let racer = f.dir.appendingPathComponent("racer")
    try run("git", ["clone", "-q", f.pub.path, racer.path])
    // A concurrent sync of the root commit: its tree is exactly the public tree of root (Behavior 8).
    let racerCommit = try run("git", ["-C", racer.path, "commit", "-q", "--allow-empty", "-m", "Sync from private main\n\nSynced-From: \(root)"],
                              env: ["GIT_AUTHOR_EMAIL": noreply, "GIT_COMMITTER_EMAIL": noreply, "GIT_AUTHOR_NAME": "Eric Chang", "GIT_COMMITTER_NAME": "Eric Chang"])
    #expect(racerCommit.status == 0, "\(racerCommit.err)")
    let hook = "git -C '\(racer.path)' push -q origin main"
    let raced = try f.sync(env: ["PUBLIC_SYNC_BEFORE_PUSH": hook])
    #expect(raced.status != 0, "\(raced.all)")
    let racerHead = try git(racer, "rev-parse", "HEAD")
    #expect(try f.publicHead() == racerHead)

    let r = try f.sync()
    #expect(r.status == 0, "\(r.all)")
    #expect(try git(f.pub, "log", "-1", "--format=%P", "main") == racerHead)
}

@Test("G19: the gate passes this repository's own generated public tree")
func g19OwnTree() throws {
    var args = [syncScript, "--repo", repoRoot.path, "--dry-run", "--source", "worktree"]
    // The public copy has no private/ and no .public-exclude: scan it with made-up inputs and a list of its own files instead.
    if !exists(repoRoot, ".public-exclude") {
        let dir = try tempDir()
        // Built at run time: the fixture sentences above appear in this file, so they would match it.
        let token = UUID().uuidString
        let corpus = "g1\t企鵝 \(token) 圖書館\n", patterns = "\(token.lowercased())@example.invalid\n"
        let files = try git(repoRoot, "ls-files", "-co", "--exclude-standard", "-z").split(separator: "\0").map(String.init)
        let links = Dictionary(uniqueKeysWithValues: files.compactMap { path in
            (try? FileManager.default.destinationOfSymbolicLink(atPath: repoRoot.appendingPathComponent(path).path)).map { (path, $0) }
        })
        try write(dir, ["exclude": exclusions(public: files, links: links), "corpus.tsv": corpus, "patterns.txt": patterns,
                        "phrases.txt": "phrase \(token)\n"])
        args += ["--exclude-file", dir.appendingPathComponent("exclude").path,
                 "--corpus", dir.appendingPathComponent("corpus.tsv").path,
                 "--patterns", dir.appendingPathComponent("patterns.txt").path,
                 "--phrases", dir.appendingPathComponent("phrases.txt").path]
    }
    let r = try run("bash", args, env: ["TAIPO_PYTHON": python])
    #expect(r.status == 0, "\(r.all)")
    #expect(r.out.contains("gate: ok"))
}

// MARK: Follow-up cases (verifier review of bff194f)

@Test("G1: a comment line in .public-exclude is ignored even when it names a real path")
func g1CommentLine() throws {
    var files = Fixture.baseFiles
    files[".public-exclude"] = "#notes.md\n# guide/\n" + requiredExcludes + fixturePublic
    files["#notes.md"] = "kept\n"
    files["guide/x.md"] = "kept\n"
    let f = try Fixture(files: files)
    let r = try f.sync(dryRun: true)
    #expect(r.status == 0, "\(r.all)")
    let tree = try #require(treeDir(r))
    #expect(exists(tree, "#notes.md"))
    #expect(exists(tree, "guide/x.md"))
    #expect(!exists(tree, "private"))   // positive control: the real patterns still apply
    let g = try gate(["#notes.md": "kept\n", "guide/x.md": "kept\n"], exclude: "#notes.md\n# guide/\n" + exclusions(public: ["#notes.md", "guide/x.md"]))
    #expect(g.status == 0, "\(g.all)")
}

@Test("G1: dir/ is anchored at the repo root; a nested directory with the same name is kept")
func g1AnchoredDir() throws {
    var files = Fixture.baseFiles
    files["guide/private/x.md"] = "kept\n"
    let f = try Fixture(files: files)
    let r = try f.sync(dryRun: true)
    #expect(r.status == 0, "\(r.all)")
    let tree = try #require(treeDir(r))
    #expect(exists(tree, "guide/private/x.md"))
    #expect(!exists(tree, "private"))
    let g = try gate(["guide/private/x.md": "kept\n"])
    #expect(g.status == 0, "\(g.all)")
    let hit = try gate(["private/x.md": "x\n"])
    #expect(hit.out.contains(finding("private/x.md", "0 excluded-path")), "\(hit.all)")
}

@Test("G9: a fragment that is the last window of the line and of the sentence fails")
func g9LastWindow() throws {
    // "三本cookbook" is the last 10-character window of fixture sentence 1 and ends the line.
    let r = try gate(["guide/f.md": "note: 三本cookbook\n"])
    #expect(r.status != 0)
    #expect(r.out.contains(finding("guide/f.md", "1 private-fragment")), "\(r.all)")
    #expect(try gate(["guide/f.md": "note: 本cookbook\n"]).status == 0)   // 9 characters
}

@Test("G11: an ftyp header fails; a file inside a directory with a media extension fails")
func g11FtypAndPackage() throws {
    var ftyp = Data([0, 0, 0, 0x18]); ftyp.append(Data("ftypM4A ".utf8)); ftyp.append(Data(repeating: 1, count: 8))
    let header = try gate([:], data: ["Data/clip.dat": ftyp])
    #expect(header.out.contains(finding("Data/clip.dat", "0 media")), "\(header.all)")
    let package = try gate(["Models/x.mlpackage/Manifest.json": "{}\n"])
    #expect(package.out.contains(finding("Models/x.mlpackage/Manifest.json", "0 private-asset")), "\(package.all)")
    #expect(try gate(["Models/x/Manifest.json": "{}\n"]).status == 0)   // positive control
}

@Test("G14: AKIA right after a letter or digit is not a key")
func g14AkiaBoundary() throws {
    let tail = "AK" + "IA" + String(repeating: "X", count: 16)
    for prefix in ["X", "x", "7"] {
        let r = try gate(["guide/k.md": "id \(prefix)\(tail)\n"])
        #expect(r.status == 0, "\(prefix): \(r.all)")
    }
    #expect(try gate(["guide/k.md": "id=\(tail)\n"]).status != 0)   // positive control
}

/// A finding whose path was redacted: `redacted-<12 hex>:<line> <rule>`.
func redacted(_ r: Run, _ suffix: String) -> String? {
    let re = try! NSRegularExpression(pattern: #"^redacted-[0-9a-f]{12}:"# + NSRegularExpression.escapedPattern(for: suffix) + "$", options: .anchorsMatchLines)
    let ns = r.out as NSString
    return re.firstMatch(in: r.out, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
}

@Test("G22: a private sentence, home path or key in a file path fails as a redacted path; the path is never printed")
func g22PathNames() throws {
    let sentencePath = "guide/企鵝在 Zorbletonia 圖書館借了三本 cookbook.md"
    let home = "/Us" + "ers/" + "alice/"
    let key = "gh" + "p_" + String(repeating: "x", count: 36)
    let cases: [(String, String)] = [
        (sentencePath, "private-sentence"),
        ("guide/n" + "鵝在zorbleto.md", "private-fragment"),
        ("guide" + home + "notes.md", "home-path"),
        ("guide/someone@example.com.md", "private-identity"),
        ("guide/\(key).md", "secret"),
    ]
    for (path, rule) in cases {
        let r = try gate([path: "intro\nsee \(home)x\n"])
        #expect(r.status != 0, "\(rule)")
        #expect(redacted(r, "0 \(rule)") != nil, "\(rule): \(r.all)")
        // Other findings in the same file use the same placeholder, never the raw path.
        let line = try #require(redacted(r, "0 \(rule)")).split(separator: ":").first.map(String.init)
        #expect(r.out.contains("\(line ?? "?"):2 home-path"), "\(rule): \(r.all)")
        for leak in ["Zorbletonia", "zorbleto", "企鵝", "alice", "someone@", key, path] { #expect(!r.all.contains(leak), "\(rule)") }
    }
    // The placeholder is stable across runs.
    let a = try gate([sentencePath: "ok\n"]), b = try gate([sentencePath: "ok\n"])
    #expect(redacted(a, "0 private-sentence") == redacted(b, "0 private-sentence"))
    // An excluded path that also leaks is redacted too.
    let ex = try gate(["private/企鵝在 Zorbletonia 圖書館借了三本 cookbook.md": "x\n"])
    #expect(redacted(ex, "0 excluded-path") != nil, "\(ex.all)")
    #expect(!ex.all.contains("Zorbletonia"))
    // Through the sync script: the changed-file list is not printed when the gate fails.
    let f = try Fixture()
    try f.commitPrivate([sentencePath: "x\n"], "Add notes")
    let s = try f.sync(dryRun: true)
    #expect(s.status != 0)
    #expect(redacted(s, "0 private-sentence") != nil, "\(s.all)")
    #expect(!s.all.contains("Zorbletonia"))
    #expect(try gate(["guide/plain-name.md": "ok\n"]).status == 0)   // positive control
}

@Test("G23: a private sentence in UTF-16 (with or without BOM) or Big5 fails")
func g23Encodings() throws {
    let line = "intro\n河馬喜歡在月亮上烤 marshmallow\n"
    let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
    var bom = Data([0xFF, 0xFE]); bom.append(try #require(line.data(using: .utf16LittleEndian)))
    let cases: [(String, Data)] = [
        ("utf16-bom", bom),
        ("utf16le", try #require(line.data(using: .utf16LittleEndian))),
        ("utf16be", try #require(line.data(using: .utf16BigEndian))),
        ("big5", try #require(line.data(using: big5))),
    ]
    for (name, bytes) in cases {
        let r = try gate([:], data: ["guide/\(name).txt": bytes])
        #expect(r.status != 0, "\(name)")
        #expect(r.out.contains(finding("guide/\(name).txt", "2 private-sentence")), "\(name): \(r.all)")
        #expect(!r.all.contains("河馬"))
    }
    let control = try #require("intro\n長頸鹿在 Quibbleton 公園跳了兩小時 tango\n".data(using: big5))
    #expect(try gate([:], data: ["guide/ok.txt": control]).status == 0)
    let key = "AK" + "IA" + String(repeating: "X", count: 16)
    let utf16Key = try #require("id=\(key)\n".data(using: .utf16LittleEndian))
    #expect(try gate([:], data: ["guide/k.txt": utf16Key]).out.contains(finding("guide/k.txt", "1 secret")))
}

@Test("G24: only a symlink that the list names with exactly this target passes; the target text is scanned")
func g24Symlinks() throws {
    let tree = ["guide/a.md": "a\n"]
    let allowed = try gate(tree, links: ["guide/b.md": "a.md", "c": "guide"])   // the default list allows `links`
    #expect(allowed.status == 0, "\(allowed.all)")
    let links = ["guide/b.md": "a.md", "guide/up": "../../outside.txt", "guide/abs": "/etc/hosts", "guide/dir": "/tmp", "c": "guide"]
    let refused = try gate(tree, links: links, exclude: exclusions(public: ["guide/a.md", "c"], links: ["guide/b.md": "./a.md"]))
    for path in links.keys { #expect(refused.out.contains(finding(path, "0 symlink")), "\(path): \(refused.all)") }
    let leaky = try gate(tree, links: ["guide/l": "企鵝在zorbletonia圖書館借了三本cookbook"])
    #expect(leaky.out.contains(finding("guide/l", "1 private-sentence")), "\(leaky.all)")
    #expect(!leaky.all.contains("zorbletonia"))
}

@Test("G25: --source worktree includes untracked files that are not ignored and leaves out ignored ones")
func g25WorktreeSource() throws {
    let f = try Fixture()
    try f.commitPrivate([".gitignore": "build/\n"], "Ignore build")
    try write(f.priv, ["guide/new.md": "untracked\n", "build/out.txt": "ignored\n"])
    let r = try run("bash", [syncScript, "--repo", f.priv.path, "--dry-run", "--source", "worktree"], env: ["TAIPO_PYTHON": python])
    #expect(r.status == 0, "\(r.all)")
    let tree = try #require(treeDir(r))
    #expect(exists(tree, "guide/new.md"))
    #expect(!exists(tree, "build/out.txt"))
    #expect(exists(tree, "README.md"))
    #expect(try git(f.priv, "status", "--porcelain", "--untracked-files=all").contains("?? guide/new.md"))   // the real index is untouched
}

@Test("G21: a dry run writes the changed files and the gate counts to the job summary, without file content")
func g21DryRunSummary() throws {
    let f = try Fixture()
    try f.commitPrivate(["guide/x.md": "quietly unique body text\n"], "Add docs")
    let summaryFile = f.dir.appendingPathComponent("summary.md")
    let r = try f.sync(dryRun: true, env: ["GITHUB_STEP_SUMMARY": summaryFile.path])
    #expect(r.status == 0, "\(r.all)")
    let text = (try? String(contentsOf: summaryFile, encoding: .utf8)) ?? ""
    #expect(text.contains("guide/x.md"), "\(text)")
    #expect(text.contains("| private-sentence | 0 |"), "\(text)")
    #expect(text.lowercased().contains("dry run"), "\(text)")
    #expect(!text.contains("quietly unique body text"))
}

// Spec 050 Behavior 14: scripts/update-appcast.py unit tests (fake sign_update; no Keychain, no network).
@Test("MB29: scripts/test_update_appcast.py passes (valid feed, all Sparkle fields, escaping, replacement, --output, bad input)")
func updateAppcastUnitTests() throws {
    let result = try pythonSuite("test_update_appcast.py")
    #expect(result.status == 0, "\(result.all)")
    #expect(result.err.contains("OK"))
}

// Spec 050 Behavior 7: scripts/release_model.py unit tests (made-up model files).
@Test("MB38: scripts/test_release_model.py passes (pinned model, whole-folder list, the copy in the app)")
func releaseModelUnitTests() throws {
    let result = try pythonSuite("test_release_model.py")
    #expect(result.status == 0, "\(result.all)")
    #expect(result.err.contains("OK"))
}

// MARK: Export gate hardening (Behaviors 3, 5, 7, 14, 15; revision 2026-12-16)

/// Runs one Python unittest suite (or one class of it) from scripts/ with the uv-managed interpreter, and checks that
/// every listed case ran (Spec 019 G67). On GitHub Actions its record, the only output on stdout, goes to a file that the
/// last step of core prints for `scripts/python_test_manifest.py compare`. `caller` tells two runs of one class apart.
func pythonSuite(_ file: String, _ testClass: String? = nil, caller: String = #function) throws -> Run {
    var args = ["-I", repoRoot.appendingPathComponent("scripts/python_test_manifest.py").path, "run", "scripts/\(file)", "--caller", caller]
    if let testClass { args += ["--class", testClass] }
    let suite = try run(python, args, cwd: repoRoot)
    if let folder = ProcessInfo.processInfo.environment["RUNNER_TEMP"], !folder.isEmpty {
        let log = URL(fileURLWithPath: folder).appendingPathComponent("python-suites.log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(suite.out.utf8))
    }
    return suite
}

@Test("G26: the sync and the gate fail closed when .public-exclude drops a required entry")
func g26RequiredExcludes() throws {
    for entry in requiredEntries {
        var files = Fixture.baseFiles
        files[".public-exclude"] = requiredExcludes.split(separator: "\n").filter { $0 != entry }.joined(separator: "\n") + "\n" + fixturePublic
        let f = try Fixture(files: files)
        try f.commitPrivate(["guide/x.md": "x\n"], "Add docs")
        let before = try f.publicState()
        for dryRun in [true, false] {
            let r = try f.sync(dryRun: dryRun)
            #expect(r.status != 0, "\(entry)")
            #expect(r.out.contains("PB1 FAIL (1)") && r.err.contains("fail closed"), "\(entry): \(r.all)")
        }
        #expect(try f.publicState() == before, "\(entry)")
    }
    let gateSuite = try pythonSuite("test_public_leak_gate.py", "RequiredExcludeTests")
    #expect(gateSuite.status == 0, "\(gateSuite.all)")
}

@Test("G27: a real sync refuses overrides, the pre-push hook, worktree sources, other remotes or branches and commits off private main")
func g27PushGuard() throws {
    let f = try Fixture()
    try f.commitPrivate(["guide/x.md": "x\n"], "Add docs")
    let before = try f.publicState()
    let dir = try tempDir()
    try write(dir, ["exclude": requiredExcludes])
    let real: [(String, [String], [String: String], String)] = [
        ("local remote", [], [:], "not the public repo"),
        ("exclude override", ["--exclude-file", dir.appendingPathComponent("exclude").path], [:], "test overrides are not allowed"),
        ("main-ref override", ["--main-ref", "refs/heads/main"], [:], "test overrides are not allowed"),
        ("pre-push hook", [], ["PUBLIC_SYNC_BEFORE_PUSH": "true"], "PUBLIC_SYNC_BEFORE_PUSH is not allowed"),
        ("gate interpreter", [], ["TAIPO_PYTHON": "/usr/bin/true"], "TAIPO_PYTHON is not allowed"),
    ]
    for (name, extra, env, message) in real {
        let r = try f.sync(extra, env: env, testMode: false)
        #expect(r.status != 0, "\(name)")
        #expect(r.err.contains(message) && r.err.contains("fail closed"), "\(name): \(r.all)")
    }
    let branch = try run("bash", [syncScript, "--repo", f.priv.path, "--public", "https://github.com/unknowntpo/taipo.git", "--branch", "dev"],
                         env: ["TAIPO_PYTHON": ""])
    #expect(branch.status != 0 && branch.err.contains("only to main"), "\(branch.all)")
    let url = try run("bash", [syncScript, "--repo", f.priv.path, "--public", "https://github.com/unknowntpo/taipo.git", "--main-ref", "refs/heads/main"],
                      env: ["TAIPO_PYTHON": python, "PUBLIC_SYNC_TEST_MODE": "1"])
    #expect(url.status != 0 && url.err.contains("local directory"), "\(url.all)")
    let worktree = try f.sync(["--source", "worktree"])
    #expect(worktree.status != 0 && worktree.err.contains("dry runs only"), "\(worktree.all)")
    // A commit that is not on private main (a topic branch) is never pushed.
    try run("git", ["-C", f.priv.path, "checkout", "-q", "-b", "topic"])
    try f.commitPrivate(["guide/t.md": "t\n"], "Topic work")
    let topic = try f.sync()
    #expect(topic.status != 0 && topic.err.contains("not on private main"), "\(topic.all)")
    #expect(try f.publicState() == before)
    // Positive control: the same commit merged into main syncs.
    try run("git", ["-C", f.priv.path, "checkout", "-q", "main"])
    _ = try git(f.priv, "merge", "-q", "--ff-only", "topic")
    let ok = try f.sync()
    #expect(ok.status == 0, "\(ok.all)")
    // No workflow can turn the test switches on.
    let suite = try pythonSuite("test_workflow_policy.py", "TestSwitchTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G28: a change to the scanned commit or tree ids after the gate stops the push; the gate scans raw blobs, not a transcoded checkout")
func g28ObjectCheck() throws {
    let zero = String(repeating: "0", count: 40)
    let hooks = [
        ("commit", "sed -i.bak 's/^commit .*/commit \(zero)/' \"$PUBLIC_SYNC_WORK/verified\"", "scanned commit does not match"),
        ("tree", "sed -i.bak 's/^tree .*/tree \(zero)/' \"$PUBLIC_SYNC_WORK/verified\"", "scanned tree does not match"),
    ]
    for (name, hook, message) in hooks {
        let f = try Fixture()
        try f.commitPrivate(["guide/x.md": "x\n"], "Add docs")
        let before = try f.publicState()
        let r = try f.sync(env: ["PUBLIC_SYNC_BEFORE_PUSH": hook])
        #expect(r.status != 0, "\(name)")
        #expect(r.err.contains(message), "\(name): \(r.all)")
        #expect(try f.publicState() == before, "\(name)")
    }
    let f = try Fixture()
    try f.commitPrivate(["guide/x.md": "x\n"], "Add docs")
    let ok = try f.sync(dryRun: true)
    #expect(ok.status == 0 && ok.out.contains("verified: commit "), "\(ok.all)")
}

@Test("G28: a working-tree-encoding attribute cannot hide a private phrase from the gate (Astra reproduction A)")
func g28WorkingTreeEncoding() throws {
    // The working tree holds Latin-1 (e9); Git stores UTF-8 (c3 a9). The gate must see the stored bytes.
    let phrases = fixturePhrases + "CaféCanary\n"
    var files = Fixture.baseFiles
    files["private/leak-phrases.txt"] = phrases
    let f = try Fixture(files: files)
    try write(f.priv, [".gitattributes": "data.txt working-tree-encoding=ISO-8859-1\n"])
    try Data([0x43, 0x61, 0x66, 0xE9, 0x43, 0x61, 0x6E, 0x61, 0x72, 0x79, 0x0A]).write(to: f.priv.appendingPathComponent("data.txt"))
    _ = try git(f.priv, "add", "-A")
    _ = try git(f.priv, "commit", "-q", "-m", "Encoded file")
    let before = try f.publicState()
    for dryRun in [true, false] {
        let r = try f.sync(dryRun: dryRun)
        #expect(r.status != 0, "dry run \(dryRun): \(r.all)")
        #expect(r.out.contains(finding("data.txt", "1 private-phrase", phrases: phrases)), "\(r.all)")
        #expect(!r.all.contains("data.txt") && !r.all.lowercased().contains("canary"), "\(r.all)")
        #expect(try f.publicState() == before)
    }
}

@Test("G29: a public commit counts as a sync only when noreply, single-parent and Synced-From names a private ancestor; Ported-From needs the full SHA")
func g29SyncedFrom() throws {
    // Another author's commit with a Synced-From line is foreign.
    let a = try Fixture()
    let root = try git(a.priv, "rev-parse", "HEAD")
    _ = try git(a.seed, "pull", "-q", a.pub.path, "main")
    try write(a.seed, ["CONTRIBUTING.md": "hi\n"])
    _ = try git(a.seed, "add", "-A")
    try commitAs(a.seed, "someone@example.org", "Looks like a sync\n\nSynced-From: \(root)")
    _ = try git(a.seed, "push", "-q", a.pub.path, "main")
    let fake = try git(a.seed, "rev-parse", "HEAD")
    let r1 = try a.sync(dryRun: true)
    #expect(r1.status != 0 && r1.err.contains(fake), "\(r1.all)")
    // A Synced-From that is not in private history is foreign.
    let b = try Fixture()
    let unknown = try b.commitPublic(["README.md": "hello again\n"], "Sync from private main\n\nSynced-From: \(fakeSyncedFrom)")
    let r2 = try b.sync(dryRun: true)
    #expect(r2.status != 0 && r2.err.contains(unknown), "\(r2.all)")
    // A 7-character Ported-From no longer matches; the full SHA does.
    let c = try Fixture()
    let foreign = try c.commitPublic(["CONTRIBUTING.md": "be nice\n"], "Add contributing guide")
    try c.commitPrivate(["CONTRIBUTING.md": "be nice\n"], "Add contributing guide\n\nPorted-From: unknowntpo/taipo@\(foreign.prefix(7))")
    let r3 = try c.sync(dryRun: true)
    #expect(r3.status != 0 && r3.err.contains(foreign), "\(r3.all)")
    try c.commitPrivate(["guide/x.md": "x\n"], "Port again\n\nPorted-From: unknowntpo/taipo@\(foreign)")
    let ok = try c.sync()
    #expect(ok.status == 0, "\(ok.all)")
    // Astra reproduction C: a commit with a full, ancestral Synced-From does not count as a sync unless it has the
    // fixed title and exactly the public tree of that private commit, so it cannot hide unported commits.
    let d = try Fixture()
    try d.commitPrivate(["guide/x.md": "x\n"], "Add docs")
    #expect(try d.sync().status == 0)
    let synced = try git(d.priv, "rev-parse", "HEAD")
    let unported = try d.commitPublic(["unported": "x\n"], "Unported change")
    for (n, message) in ["untrusted\n\nSynced-From: \(synced)", "Sync from private main\n\nSynced-From: \(synced)"].enumerated() {
        _ = try d.commitPublic(["unported": String(repeating: "x\n", count: n + 2)], message)
        let r = try d.sync(dryRun: true)
        #expect(r.status != 0 && r.err.contains(unported), "\(n): \(r.all)")
    }
}

@Test("G30: the workflow policy parses workflows and rejects unknown workflows, secrets, privileged events, runners, actions and uploads")
func g30WorkflowPolicy() throws {
    let suite = try pythonSuite("test_workflow_policy.py")
    #expect(suite.status == 0, "\(suite.all)")
    let gateSuite = try pythonSuite("test_public_leak_gate.py", "WorkflowGateTests")
    #expect(gateSuite.status == 0, "\(gateSuite.all)")
}

@Test("G31: model, tokenizer, TPK1, key and certificate files fail whatever their size; unknown binaries and archives fail")
func g31PrivateAssets() throws {
    let suite = try pythonSuite("test_public_leak_gate.py", "PrivateAssetTests")
    #expect(suite.status == 0, "\(suite.all)")
    // Through the sync: a 200-byte tokenizer under site/ stops the dry run and nothing of it is printed.
    let f = try Fixture()
    try f.commitPrivate(["site/debug/key_tokenizer.json": "{\"zorbvocab\": {}}\n" + String(repeating: " ", count: 180)], "Add debug file")
    let r = try f.sync(dryRun: true)
    #expect(r.status != 0)
    #expect(r.out.contains(finding("site/debug/key_tokenizer.json", "0 private-asset")), "\(r.all)")
    #expect(!r.all.contains("zorbvocab"))
}

@Test("G32: private phrases match every path, line and comment, also split across lines, and are never printed")
func g32PrivatePhrases() throws {
    let suite = try pythonSuite("test_public_leak_gate.py", "PrivatePhraseTests")
    #expect(suite.status == 0, "\(suite.all)")
    let f = try Fixture()
    try f.commitPrivate(["Sources/a.swift": "let x = 1\n// trained on Quorvex\n// Lattice Set\n"], "Add a")
    let r = try f.sync(dryRun: true)
    #expect(r.status != 0)
    #expect(r.out.contains(finding("Sources/a.swift", "2 private-phrase")), "\(r.all)")
    #expect(!r.all.contains("Quorvex"))
}

@Test("G33: a private-only commit title never reaches the public message, output or summary; co-authors need a noreply email")
func g33FixedMessage() throws {
    let marker = "Zentrapod" + "Marker"
    let f = try Fixture()
    try f.commitPrivate(["private/notes.md": "n\n"], "Tune \(marker) weights")
    try f.commitPrivate(["guide/x.md": "x\n"], "Add docs")
    let privateHead = try git(f.priv, "rev-parse", "HEAD")
    let summaryFile = f.dir.appendingPathComponent("summary.md")
    let r = try f.sync(env: ["GITHUB_STEP_SUMMARY": summaryFile.path])
    #expect(r.status == 0, "\(r.all)")
    let message = try git(f.pub, "log", "-1", "--format=%B", "main")
    #expect(message == "Sync from private main\n\nSynced-From: \(privateHead)")
    let summary = (try? String(contentsOf: summaryFile, encoding: .utf8)) ?? ""
    for text in [message, r.out, r.err, summary] { #expect(!text.contains(marker)) }

    // External authors: a GitHub noreply email is credited, another email is left out (counted, not printed).
    let g = try Fixture()
    let p1 = try g.commitPublic(["A.md": "a\n"], "Add A")
    let p2 = try g.commitPublic(["B.md": "b\n"], "Add B")
    try write(g.priv, ["A.md": "a\n"])
    _ = try git(g.priv, "add", "-A")
    try run("git", ["-C", g.priv.path, "commit", "-q", "-m", "Add A\n\nPorted-From: unknowntpo/taipo@\(p1)"],
            env: ["GIT_AUTHOR_NAME": "Ada", "GIT_AUTHOR_EMAIL": "123+ada-dev@users.noreply.github.com"])
    try write(g.priv, ["B.md": "b\n"])
    _ = try git(g.priv, "add", "-A")
    try run("git", ["-C", g.priv.path, "commit", "-q", "-m", "Add B\n\nPorted-From: unknowntpo/taipo@\(p2)"],
            env: ["GIT_AUTHOR_NAME": "Bob", "GIT_AUTHOR_EMAIL": "bob@corp.example"])
    try g.commitPrivate(["guide/x.md": "x\n"], "Add docs")
    let s = try g.sync()
    #expect(s.status == 0, "\(s.all)")
    let credited = try git(g.pub, "log", "-1", "--format=%B", "main")
    #expect(credited.contains("Co-authored-by: Ada <123+ada-dev@users.noreply.github.com>"), "\(credited)")
    #expect(!credited.contains("corp.example") && !s.all.contains("corp.example"), "\(credited)")
    #expect(s.out.contains("2 external author(s)"), "\(s.all)")   // Bob and the fixture's own port commit
    let gateSuite = try pythonSuite("test_public_leak_gate.py", "CommitMessageTests")
    #expect(gateSuite.status == 0, "\(gateSuite.all)")
}

@Test("G34: in a private checkout, check-release-consistency.py fails without a non-empty private phrase list")
func g34ReleasePhraseList() throws {
    let suite = try pythonSuite("test_check_release_consistency.py")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G35: git diagnostics and leaking file names never reach stdout, stderr or the job summary (Astra reproduction E)")
func g35NoDiagnostics() throws {
    let f = try Fixture()
    try write(f.priv, ["CustomerName.md": "Quorvex Lattice Set\n", ".gitattributes": "a Quorvex-Lattice-Set!bad\n"])
    _ = try git(f.priv, "add", "-A")
    _ = try git(f.priv, "commit", "-q", "-m", "warning")
    for source in ["HEAD", "worktree"] {
        let summaryFile = f.dir.appendingPathComponent("summary-\(source).md")
        let r = try f.sync(dryRun: true, ["--source", source], env: ["GITHUB_STEP_SUMMARY": summaryFile.path])
        let summary = (try? String(contentsOf: summaryFile, encoding: .utf8)) ?? ""
        #expect(r.status != 0, "\(source): \(r.all)")
        #expect(r.out.contains(finding("CustomerName.md", "1 private-phrase")), "\(source): \(r.all)")
        for text in [r.out, r.err, summary] {
            #expect(!text.contains("CustomerName") && !text.lowercased().contains("quorvex"), "\(source): \(text)")
        }
    }
}

@Test("G36: the public matrix jobs, runners and conditions are exact; the Linux jobs wait for has_linux")
func g36PublicMatrixJobs() throws {
    for (file, testClass) in [("test_ci_matrix.py", "HasLinuxTests"), ("test_ci_matrix.py", "WorkflowAlignmentTests"),
                              ("test_workflow_policy.py", "PublicMatrixPolicyTests")] {
        let suite = try pythonSuite(file, testClass)
        #expect(suite.status == 0, "\(testClass): \(suite.all)")
    }
}

@Test("G37: artifacts hold only listed files with an exact SHA-256 list, from the public repo, for one day")
func g37Artifacts() throws {
    for (file, testClass) in [("test_ci_matrix.py", "ArtifactTests"), ("test_workflow_policy.py", "PublicMatrixPolicyTests")] {
        let suite = try pythonSuite(file, testClass)
        #expect(suite.status == 0, "\(testClass): \(suite.all)")
    }
}

@Test("G38: the macOS 26 CLI targets macOS 14 and links only system or relative dylibs")
func g38MacosCompat() throws {
    let suite = try pythonSuite("test_ci_matrix.py", "MacosCompatTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G39: Linux packages need at most GLIBC_2.35, load cleanly and report the expected doctor checks")
func g39LinuxPackages() throws {
    for testClass in ["ElfTests", "DoctorTests"] {
        let suite = try pythonSuite("test_ci_matrix.py", testClass)
        #expect(suite.status == 0, "\(testClass): \(suite.all)")
    }
}

@Test("G40: the three SIMD processes get exactly their variables and must run both kernel tests")
func g40SimdProcesses() throws {
    let suite = try pythonSuite("test_ci_matrix.py", "SimdTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G42: ios-sim picks an available iPhone, passes only with real passing tests and model-only skips, and stays public")
func g42IosSimulator() throws {
    for (file, testClass) in [("test_ci_matrix.py", "IosSimulatorTests"), ("test_ci_matrix.py", "IosResultsTests"),
                              ("test_ci_matrix.py", "IosOverlayTests"), ("test_ci_matrix.py", "WorkflowAlignmentTests"),
                              ("test_workflow_policy.py", "PublicMatrixPolicyTests")] {
        let suite = try pythonSuite(file, testClass)
        #expect(suite.status == 0, "\(testClass): \(suite.all)")
    }
}

// MARK: Behavior 18 (scripts/public-test-branch.sh; the cases are in scripts/test_public_test_branch.py)

@Test("G44: the public test branch script pushes only to ci/ios-test and refuses main, other branches and tags")
func g44TestBranchTarget() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "TargetTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G45: the test branch gets only content that passes the gate, with the scripts and lists of private main")
func g45TestBranchContent() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "ContentTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G46: the test branch holds one verified commit on public main; a dry run or a moved branch pushes nothing")
func g46TestBranchPush() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "PushTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G47: the sync ignores the test branch; a test commit on public main stops it unless its source is on private main")
func g47TestBranchAndSync() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "SyncTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G49: git variables, config and hooks of the caller change neither the destination nor the refs")
func g49TestBranchGitSettings() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "SettingsTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G50: the checked commit is what lands, whatever moves during the run")
func g50TestBranchRaces() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "RaceTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G51: the test commit names no outside author")
func g51TestBranchAuthors() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "AuthorTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G58: only the copy of the test branch script that is on private main runs")
func g58TestBranchVersion() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "VersionTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G59: a scan of other bytes or another tree stops the push")
func g59TestBranchObject() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "ObjectTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G60: a ref whose name only ends with the wanted one is ignored")
func g60TestBranchRefName() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "RefNameTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G61: --run fails unless the CI run is for the checked commit")
func g61TestBranchRun() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "RunTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G62: no push to the test branch without a valid approval record for exactly the source commit")
func g62TestBranchApproval() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "ApprovalTests")
    #expect(suite.status == 0, "\(suite.all)")
}

@Test("G63: the test branch is deleted after CI, only while it holds the pushed commit and no CI runs on it")
func g63TestBranchDeletion() throws {
    let suite = try pythonSuite("test_public_test_branch.py", "DeleteTests")
    #expect(suite.status == 0, "\(suite.all)")
}
