// Spec 055 SM16 / SM17: the real `taipo` binary, without a model: `sim --help` and the shipped example file.
import Foundation
import Testing
@testable import taipo

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The `taipo` binary built next to the test bundle.
private var taipoBinary: URL {
    var url = Bundle.module.bundleURL
    while url.pathComponents.count > 1, !FileManager.default.isExecutableFile(atPath: url.appendingPathComponent("taipo").path)
        || url.appendingPathComponent("taipo").hasDirectoryPath { url.deleteLastPathComponent() }
    return url.appendingPathComponent("taipo")
}

/// Runs a shell script from the repository root with an empty home folder and no model, so nothing of the user is read.
private func shell(_ script: String) throws -> (status: Int32, out: String, err: String) {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-sim-cli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    let errors = home.appendingPathComponent("stderr")
    FileManager.default.createFile(atPath: errors.path, contents: nil)
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", script]
    p.currentDirectoryURL = repoRoot
    p.environment = ["PATH": "/usr/bin:/bin", "HOME": home.path, "CFFIXED_USER_HOME": home.path, "TMPDIR": home.path,
                     "TAIPO": taipoBinary.path, "TAIPO_KEY2TEXT_MODEL": "/nonexistent/model"]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = out
    p.standardError = try FileHandle(forWritingTo: errors)
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self), try String(contentsOf: errors, encoding: .utf8))
}

/// Option name → its entry in the help: the `  --name …` line and the indented lines below it.
private func helpEntries(_ help: String) -> [String: String] {
    var entries: [String: String] = [:]
    var current: String?
    for line in help.components(separatedBy: "\n") {
        if line.hasPrefix("  --") {
            current = line.split(separator: " ").first.map(String.init)
            entries[current!] = line
        } else if let name = current, line.hasPrefix("      ") {
            entries[name]! += "\n" + line
        } else { current = nil }
    }
    return entries
}

@MainActor @Suite struct SimCommandTests {
    @Test("SM16: sim --help and -h exit 0 and explain every option the parser accepts, with its default")
    func sm16Help() throws {
        let help = try shell(#""$TAIPO" sim --help"#)
        #expect(help.status == 0)
        #expect(help.err == "")
        #expect(help.out.hasPrefix("usage: taipo sim <cases.json|cases.tsv> [options]\n"))
        let short = try shell(#""$TAIPO" sim -h"#)
        #expect(short.status == 0 && short.out == help.out)
        #expect(try shell(#""$TAIPO" sim cases.json --domain mac --help"#).status == 0)

        // Every option name the parser source mentions has an entry; every entry parses.
        let source = try String(contentsOf: repoRoot.appendingPathComponent("Sources/taipo/Subcommands.swift"), encoding: .utf8)
        let handled = source.matches(of: #/(?:a == |values\[|name: )"(--[a-z-]+)"/#).map { String($0.1) }
        let entries = helpEntries(help.out)
        #expect(Set(entries.keys) == Set(handled))
        #expect(entries.count == 15)
        for (name, entry) in entries {
            #expect(entry.contains("(default: ") && entry.contains("\n      "), "\(name) lacks a default or a meaning")
            #expect(throws: Never.self) { try TaipoSubcommand.parse(name == "--no-model" ? [name] : [name, "su3cl3=你好"]) }
        }

        // Written out here, not read from the parser: a changed default or a changed help text must fail.
        let defaults: [String: String] = entries.mapValues { entry in
            String((entry.components(separatedBy: "\n")[0].components(separatedBy: "  (default: ").last ?? "").dropLast())
        }
        let expectedDefaults: [String: String] = [
            "--model": "$TAIPO_KEY2TEXT_MODEL, else the installed Taipo's model", "--domain": "none", "--profile": "mac",
            "--mode": "pause", "--beam": "4 for profile mac, 2 for ios", "--learning": "on for profile mac, off for ios",
            "--user-dict": "an empty temporary dictionary", "--dirty-memory": "none", "--format": "table", "--actions": "none",
            "--confirmed-draft-rail": "on", "--punctuation-stays": "off", "--compute-units": "cpuOnly", "--seed": "none", "--no-model": "off",
        ]
        #expect(defaults == expectedDefaults)
        #expect(entries["--domain"]?.contains("To test the Mac version, pass --domain mac.") == true)
        for text in ["your user folder, else the copy inside Taipo.app", "modelSource (explicit, env, user-folder, app-bundle)",
                     "modelSha256", "A notice on stderr"] {
            #expect(entries["--model"]?.contains(text) == true, "--model does not say: \(text)")
        }
        // The same rule as `SimConfig.beam(for:)`; SM29 runs it.
        for text in ["With --confirmed-draft-rail on (the default), profile ios never uses more than 2,",
                     "With it off, profile ios uses the size given here, or 4 when none is given."] {
            #expect(entries["--beam"]?.contains(text) == true, "--beam does not say: \(text)")
        }
        #expect(!help.out.contains("/Users/") && !help.out.contains("Application Support"))

        // Unchanged: a wrong option still fails, and `-h` is still a key sequence for trace.
        let wrong = try shell(#""$TAIPO" sim cases.json --nope"#)
        #expect(wrong.status == 2 && wrong.err.contains("unknown option --nope"))
        #expect(try TaipoSubcommand.parse(["-h"]).positional == ["-h"])
    }

    @Test("SM29: the JSON header names the beam that was used, as scripts/k2t_snapshot_bench.py reads it")
    func sm29BeamHeader() throws {
        for (options, beam) in [("--profile mac --beam 4", "4"), ("--profile mac", "4"), ("--profile ios", "2"), ("--profile ios --beam 4", "2"),
                                ("--profile ios --beam 4 --confirmed-draft-rail off", "4"), ("--profile ios --confirmed-draft-rail off", "4")] {
            let run = try shell("\"$TAIPO\" sim \(TaipoSubcommand.simExample) --no-model --format json --user-dict \"$HOME/none.json\" \(options)")
            #expect(run.out.contains("\"pause beam\" : \"\(beam)\""), "\(options): \(run.err)")
        }
    }

    @Test("SM17: the help's example command passes on the shipped file; a wrong expectation exits 1")
    func sm17Example() throws {
        let lines = TaipoSubcommand.simHelp.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let dict = try #require(lines.first { $0.hasPrefix("dict=") })
        let command = try #require(lines.first { $0.hasPrefix(".build/release/taipo sim ") })
        #expect(command.contains(TaipoSubcommand.simExample) && command.contains("--domain mac"))
        let script = dict + "\n" + command.replacingOccurrences(of: ".build/release/taipo", with: #""$TAIPO""#) + " --no-model"

        let run = try shell(script)
        #expect(run.status == 0, "\(run.out)\(run.err)")
        #expect(run.out.contains("\nPASS: 9/9 passed, 0 failed"))
        #expect(run.out.contains("→ 中午吃␣burger␣好不好"))

        let broken = try shell("sed 's/今天要加班/今天不加班/' \(TaipoSubcommand.simExample) > \"$TMPDIR/broken.json\"\n"
            + script.replacingOccurrences(of: TaipoSubcommand.simExample, with: #""$TMPDIR/broken.json""#))
        #expect(broken.status == 1)
        #expect(broken.out.contains("FAIL: 8/9 passed, 1 failed"))
    }
}
