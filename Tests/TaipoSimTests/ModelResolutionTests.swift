// Spec 055 SM32–SM35: which model folder `taipo` picks and how it says so. Every place to look in is a temporary folder
// and the model is a stand-in, so nothing here reads an installed Taipo.app or the user's files.
import Foundation
import TaipoKey2Text
import Testing
@testable import taipo

private let account = "secret-owner-fixture"

/// `<temp>/Users/secret-owner-fixture` as the home folder and `<temp>/Applications` as `/Applications`.
private final class Machine {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-model-\(UUID().uuidString)", isDirectory: true)
    var home: URL { root.appendingPathComponent("Users/\(account)", isDirectory: true) }
    var app: URL { root.appendingPathComponent("Applications/Taipo.app", isDirectory: true) }
    var user: URL { home.appendingPathComponent("Library/Application Support/Taipo/models/key2text-int4", isDirectory: true) }
    /// Written out here, not taken from the code: the path that the released v0.1.3 and v0.1.4 have.
    var released: URL { inReleasedApp(app) }
    var search: ModelSearch { ModelSearch(home: home, applications: root.appendingPathComponent("Applications", isDirectory: true)) }

    init() throws { try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }
}

private func inReleasedApp(_ app: URL) -> URL {
    app.appendingPathComponent("Contents/Resources/TaipoIME.app/Contents/Resources/models/key2text-int4", isDirectory: true)
}

private func inInputMethod(_ app: URL) -> URL {
    app.appendingPathComponent("Contents/Resources/models/key2text-int4", isDirectory: true)
}

private func write(_ text: String, _ url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private let modelFiles = ["KeyEncoder.mlmodelc/weights/weight.bin", "SharedDecoderStep.mlmodelc/weights/weight.bin",
                          "coreml_config.json", "key_tokenizer.json", "output_tokenizer.json"]

private func makeModel(_ directory: URL, content: String = "x", files: [String] = modelFiles) throws {
    for file in files { try write(content, directory.appendingPathComponent(file)) }
}

/// A model that answers nothing. The case below is digits only, so the simulator does not ask it.
private struct SilentNetwork: Key2TextNetwork {
    struct Pass: Key2TextDecoding {
        mutating func next(token: Int, position: Int) throws -> Int { Key2TextTokens.eos }
    }
    let config = Key2TextConfig(encLen: 160, cacheLen: 16, decLayers: 1, nHeads: 1, dModel: 4, outVocabSize: 64, variant: "test")
    /// Thrown for every question, when there is one.
    var failure: LoadFailure?
    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
        if let failure { throw failure }
        return Pass()
    }
}

private func silentModel(failure: LoadFailure? = nil) -> Key2TextConverter {
    let characters = Dictionary(uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) })
    return Key2TextConverter(network: SilentNetwork(failure: failure), tokenizer: KeyTokenizer(charToID: characters, bos: 1, eos: 2),
                             decoder: ByteLevelDecoder(tokens: Array(repeating: nil, count: 64)))
}

private struct LoadFailure: Error, CustomStringConvertible { let description: String }

/// Runs the command in this process. `loaded` is every folder the loader was given.
@MainActor private func run(_ arguments: [String], _ search: ModelSearch, failLoad: Bool = false, failAnswers: Bool = false,
                            loadError: String? = nil)
    -> (status: Int32, out: String, err: [String], loaded: [String]) {
    var out = "", err: [String] = [], loaded: [String] = []
    let status = TaipoSubcommand.run(arguments, runtime: .init(
        search: search,
        load: { directory, _, _ in
            loaded.append(directory.path)
            if let loadError { throw LoadFailure(description: loadError) }
            if failLoad { throw LoadFailure(description: "cannot open \"\(directory.path)/coreml_config.json\"") }
            return silentModel(failure: failAnswers ? LoadFailure(description: "cannot run \"\(directory.path)/weights\"") : nil)
        },
        out: { out += $0 + "\n" },
        err: { err.append($0) }))
    return (status, out, err, loaded)
}

@MainActor private func runSim(_ machine: Machine, _ search: ModelSearch? = nil, _ options: [String] = ["--format", "json"],
                               failLoad: Bool = false) throws -> (status: Int32, out: String, err: [String], loaded: [String]) {
    let cases = machine.root.appendingPathComponent("cases.json"), dictionary = machine.root.appendingPathComponent("dictionary.json")
    try write(#"[{"id": "digits", "keys": "482910", "expectCommit": "482910"}]"#, cases)
    try write("{}", dictionary)
    return run(["sim", cases.path, "--user-dict", dictionary.path] + options, search ?? machine.search, failLoad: failLoad)
}

private func header(_ json: String) throws -> [String: String] {
    let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    let summary = try #require(object["summary"] as? [String: Any])
    return try #require(summary["header"] as? [String: String])
}

@MainActor @Suite struct ModelResolutionTests {
    @Test("SM32: without --model, the model inside the released Taipo.app is found and named")
    func sm32ReleasedApp() throws {
        let machine = try Machine()
        try makeModel(machine.released)
        let result = try runSim(machine)
        #expect(result.status == 0, "\(result.err)")
        #expect(result.loaded == [machine.released.path])
        #expect(result.err == [])
        let fields = try header(result.out), hash = try ModelDigest.sha256(of: machine.released)
        #expect(fields["modelSource"] == "app-bundle")
        #expect(fields["modelName"] == "key2text-int4")
        #expect(fields["modelSha256"] == hash)
        #expect(fields["modelOverrides"] == nil)
    }

    @Test("SM32: the order is --model, the variable, the user folder, the app around taipo, then the installed apps")
    func sm32Order() throws {
        let machine = try Machine()
        let tools = machine.root.appendingPathComponent("Tools/Taipo.app")
        var search = machine.search
        search.executable = tools.appendingPathComponent("Contents/MacOS/taipo")
        #expect(search.resolve(explicit: nil) == nil)

        // From the last place to the first: each new model wins over all the earlier ones.
        let homeApp = machine.home.appendingPathComponent("Applications/Taipo.app")
        let inputMethod = machine.home.appendingPathComponent("Library/Input Methods/Taipo.app")
        for folder in [inInputMethod(inputMethod), inInputMethod(homeApp), inReleasedApp(homeApp), inInputMethod(machine.app),
                       machine.released, inInputMethod(tools), inReleasedApp(tools)] {
            // Incomplete: not taken.
            try makeModel(folder, files: Array(modelFiles.dropLast()))
            #expect(search.resolve(explicit: nil)?.directory.path != folder.path)
            try makeModel(folder)
            let found = try #require(search.resolve(explicit: nil))
            #expect(found.directory.path == folder.path && found.source == .appBundle && !found.overridesAppBundle)
        }

        // `taipo` inside the input method that the app carries.
        var inner = machine.search
        inner.executable = tools.appendingPathComponent("Contents/Resources/TaipoIME.app/Contents/MacOS/taipo")
        #expect(inner.resolve(explicit: nil)?.directory.path == inReleasedApp(tools).path)

        try makeModel(machine.user, files: Array(modelFiles.dropLast()))
        #expect(search.resolve(explicit: nil)?.source == .appBundle)
        try makeModel(machine.user)
        let user = try #require(search.resolve(explicit: nil))
        #expect(user.directory.path == machine.user.path && user.source == .userFolder && user.overridesAppBundle)

        search.environment["TAIPO_KEY2TEXT_MODEL"] = ""
        #expect(search.resolve(explicit: nil)?.source == .userFolder)
        search.environment["TAIPO_KEY2TEXT_MODEL"] = "/models/from-env"
        let env = try #require(search.resolve(explicit: nil)), named = try #require(search.resolve(explicit: "/models/named/"))
        #expect(env.directory.path == "/models/from-env" && env.source == .env && !env.overridesAppBundle)
        #expect(named.directory.path == "/models/named" && named.source == .explicit && search.name(of: named) == "named")
    }

    @Test("SM32: with no model anywhere, sim exits 2 and prints no report")
    func sm32None() throws {
        let result = try runSim(Machine())
        #expect(result.status == 2 && result.out == "" && result.loaded == [])
        #expect(result.err.first?.hasPrefix("no complete Key2Text model folder found; pass --model DIR") == true)
    }

    @Test("SM33: a user-folder model used by default is announced on stderr, and stdout stays JSON")
    func sm33Notice() throws {
        let machine = try Machine()
        try makeModel(machine.user, content: "mine")
        let hash = try ModelDigest.sha256(of: machine.user)

        let alone = try runSim(machine)
        #expect(alone.err == ["notice: using the model in your user folder (no model was found inside Taipo.app): "
            + "key2text-int4 sha256 \(hash). Pass --model DIR to choose a model."])
        #expect(try header(alone.out)["modelOverrides"] == nil)

        try makeModel(machine.released)
        #expect(try ModelDigest.sha256(of: machine.released) != hash)
        let over = try runSim(machine)
        #expect(over.status == 0 && over.loaded == [machine.user.path])
        #expect(over.err == ["notice: using the model in your user folder (it overrides the model inside Taipo.app): "
            + "key2text-int4 sha256 \(hash). Pass --model DIR to choose a model."])
        let named = try header(over.out)
        #expect(named["modelSource"] == "user-folder" && named["modelOverrides"] == "app-bundle" && named["modelSha256"] == hash)
    }

    @Test("SM33: a model that was asked for is not announced, even when it is the one in the user folder")
    func sm33NoNotice() throws {
        let machine = try Machine()
        try makeModel(machine.user)
        try makeModel(machine.released)
        let explicit = try runSim(machine, nil, ["--format", "json", "--model", machine.user.path])
        #expect(explicit.err == [])
        #expect(try header(explicit.out)["modelSource"] == "explicit")
        var search = machine.search
        search.environment["TAIPO_KEY2TEXT_MODEL"] = machine.released.path
        let env = try runSim(machine, search)
        #expect(env.err == [])
        #expect(try header(env.out)["modelSource"] == "env")
    }

    @Test("SM33: table, md, trace and model name the source and the hash too; model keeps stdout for candidates")
    func sm33EveryCommand() throws {
        let machine = try Machine()
        try makeModel(machine.released)
        let hash = try ModelDigest.sha256(of: machine.released)
        let table = try runSim(machine, nil, []), md = try runSim(machine, nil, ["--format", "md"])
        let trace = run(["trace", "482910"], machine.search), model = run(["model", "482910"], machine.search)
        for (text, mark) in [(table.out, "# "), (md.out, "- "), (trace.out, "# ")] {
            #expect(text.contains("\(mark)modelSource: app-bundle\n"))
            #expect(text.contains("\(mark)modelName: key2text-int4\n"))
            #expect(text.contains("\(mark)modelSha256: \(hash)\n"))
        }
        #expect(model.status == 0 && model.out == "")
        #expect(model.err == ["model: app-bundle key2text-int4 sha256 \(hash)"])
    }

    @Test("SM33: with --no-model no model is loaded, named or announced")
    func sm33NoModel() throws {
        let machine = try Machine()
        try makeModel(machine.user)
        let result = try runSim(machine, nil, ["--format", "json", "--no-model"])
        #expect(result.status == 0 && result.loaded == [] && result.err == [])
        let fields = try header(result.out)
        #expect(fields["model"] == "none (rule engine only)")
        for key in ["modelSource", "modelName", "modelSha256", "modelOverrides"] { #expect(fields[key] == nil, "\(key)") }
    }

    @Test("SM34: the digest is the one of Spec 076: every file, sorted by the bytes of its path")
    func sm34Digest() throws {
        let machine = try Machine()
        // The value was computed with Python (hashlib, os.walk) from the text of Spec 076, not with this code.
        // The names put byte order against folder order (a.txt, a/b.txt) and against text order (e + accent, f).
        let files = ["a/b.txt": "hi", "a.txt": "", "B": "B", "e\u{301}.txt": "accent", "f.txt": "f", ".hidden": "h"]
        let expected = "6b3773f592646a1e13a78d7e487a882cab9403d3515e406ae563cbf883078a63"
        let first = machine.root.appendingPathComponent("first"), second = machine.root.appendingPathComponent("elsewhere/second")
        for name in files.keys.sorted() { try write(files[name]!, first.appendingPathComponent(name)) }
        for name in files.keys.sorted().reversed() {
            let file = second.appendingPathComponent(name)
            try write(files[name]!, file)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: file.path)
        }
        #expect(try ModelDigest.sha256(of: first) == expected)
        #expect(try ModelDigest.sha256(of: second) == expected)

        // Any one file: another byte, another name, gone. And one more file.
        for name in files.keys {
            let file = first.appendingPathComponent(name), renamed = first.appendingPathComponent(name + "2")
            try write(files[name]! + "!", file)
            #expect(try ModelDigest.sha256(of: first) != expected, "content of \(name)")
            try write(files[name]!, file)
            try FileManager.default.moveItem(at: file, to: renamed)
            #expect(try ModelDigest.sha256(of: first) != expected, "name of \(name)")
            try FileManager.default.removeItem(at: renamed)
            #expect(try ModelDigest.sha256(of: first) != expected, "removal of \(name)")
            try write(files[name]!, file)
            #expect(try ModelDigest.sha256(of: first) == expected)
        }
        try write("", first.appendingPathComponent("a/.DS_Store"))
        #expect(try ModelDigest.sha256(of: first) != expected)
    }

    @Test("SM34: links are followed; a broken link or a loop is an error, not a file that is left out")
    func sm34Links() throws {
        let machine = try Machine()
        let model = machine.root.appendingPathComponent("model"), link = machine.root.appendingPathComponent("link")
        try makeModel(model)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: model)
        #expect(try ModelDigest.sha256(of: link) == ModelDigest.sha256(of: model))

        let inside = model.appendingPathComponent("extra")
        try FileManager.default.createSymbolicLink(at: inside, withDestinationURL: machine.root.appendingPathComponent("missing"))
        #expect(throws: ModelDigest.Unreadable.self) { try ModelDigest.sha256(of: model) }
        try FileManager.default.removeItem(at: inside)
        try FileManager.default.createSymbolicLink(at: inside, withDestinationURL: model)
        #expect(throws: ModelDigest.Unreadable.self) { try ModelDigest.sha256(of: model) }
    }

    @Test("SM34: valid links inside the folder count as the files they lead to")
    func sm34InnerLinks() throws {
        let machine = try Machine()
        let model = machine.root.appendingPathComponent("model"), copy = machine.root.appendingPathComponent("copy")
        try write("config", model.appendingPathComponent("config.json"))
        try write("w", model.appendingPathComponent("weights/w.bin"))
        try write("deep", machine.root.appendingPathComponent("store/nested/deep.bin"))
        // A file and a folder in the model, and a file and a folder outside it.
        for (link, target) in [("alias.json", "config.json"), ("again", "weights"),
                               ("weights/outside.bin", "../../store/nested/deep.bin"), ("store", "../store")] {
            try FileManager.default.createSymbolicLink(atPath: model.appendingPathComponent(link).path, withDestinationPath: target)
        }
        #expect(throws: Never.self, "a valid link is refused") { try ModelDigest.sha256(of: model) }
        // Computed with Python (hashlib, os.walk with followlinks) on the same folder, not with this code.
        #expect(try ModelDigest.sha256(of: model) == "3f06f8b5c123fe0ece6298323c49b97546201eadea1275c6062758d65368db8d")

        for (file, text) in [("config.json", "config"), ("alias.json", "config"), ("weights/w.bin", "w"), ("weights/outside.bin", "deep"),
                             ("again/w.bin", "w"), ("again/outside.bin", "deep"), ("store/nested/deep.bin", "deep")] {
            try write(text, copy.appendingPathComponent(file))
        }
        #expect(try ModelDigest.sha256(of: copy) == ModelDigest.sha256(of: model))
    }

    @Test("SM35: neither the new fields nor the text reports show the account; the JSON model path is unchanged")
    func sm35Account() throws {
        let machine = try Machine()
        try makeModel(machine.user)
        try makeModel(machine.released)

        let json = try runSim(machine)
        var fields = try header(json.out)
        let path = fields.removeValue(forKey: "model")
        #expect(path == machine.user.path)
        #expect(!fields.description.contains(account) && !fields.description.contains("/Users/"))
        #expect(json.err.count == 1 && !json.err.joined().contains(account))

        let shown = "model: ~/Library/Application Support/Taipo/models/key2text-int4\n"
        for result in [try runSim(machine, nil, []), try runSim(machine, nil, ["--format", "md"]), run(["trace", "482910"], machine.search)] {
            #expect(result.out.contains(shown))
            #expect(!result.out.contains(account) && !result.err.joined().contains(account))
        }
        let model = run(["model", "482910"], machine.search)
        #expect(model.err.count == 2 && !(model.out + model.err.joined()).contains(account))

        let failed = try runSim(machine, nil, [], failLoad: true)
        #expect(failed.status == 2)
        #expect(failed.err.first?.hasPrefix("model load failed (user-folder ~/Library/Application Support/Taipo/models/key2text-int4)") == true)
        #expect(failed.err.first?.contains(account) == false)
    }

    @Test("SM35: a model folder named after the account does not show the account")
    func sm35FolderNamedAfterAccount() throws {
        let machine = try Machine()
        for (folder, shown) in [(account, "…"), ("key2text-\(account)-v2", "key2text-…-v2"), (account.uppercased(), "…")] {
            // In the home folder, and in a folder that has nothing to do with it.
            let parents: [(URL, String?)] = [(machine.home, "~"), (machine.root.appendingPathComponent("elsewhere"), nil)]
            for (parent, shownParent) in parents {
                let directory = parent.appendingPathComponent(folder)
                try makeModel(directory)
                let hash = try ModelDigest.sha256(of: directory)

                let json = try runSim(machine, nil, ["--format", "json", "--model", directory.path])
                var fields = try header(json.out)
                let path = fields.removeValue(forKey: "model")
                #expect(path == directory.path)
                #expect(fields["modelName"] == shown && fields["modelSha256"] == hash)
                #expect(!fields.description.lowercased().contains(account))

                for format in ["table", "md"] {
                    let result = try runSim(machine, nil, ["--format", format, "--model", directory.path])
                    #expect(result.status == 0 && !(result.out + result.err.joined()).lowercased().contains(account))
                    if let shownParent { #expect(result.out.contains("model: \(shownParent)/\(shown)\n")) }
                }
                let model = run(["model", "482910", "--model", directory.path], machine.search)
                #expect(model.err == ["model: explicit \(shown) sha256 \(hash)"])

                let failed = try runSim(machine, nil, ["--model", directory.path], failLoad: true)
                #expect(failed.status == 2 && failed.err.first?.lowercased().contains(account) == false)
                try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent(account),
                                                           withDestinationURL: machine.root.appendingPathComponent("missing"))
                let unreadable = try runSim(machine, nil, ["--model", directory.path])
                #expect(unreadable.status == 2 && unreadable.err.first?.contains("cannot hash the model folder: …: ") == true)
                // The disk may take the upper-case name for the same folder.
                try FileManager.default.removeItem(at: directory)
            }
        }
    }

    @Test("SM35: a folder name hides this account and the one of its path, and keeps the names Taipo gives")
    func sm35HidingName() {
        let search = ModelSearch(home: URL(fileURLWithPath: "/Users/\(account)")), other = "someone.else"
        func name(_ path: String, _ search: ModelSearch) -> String {
            search.name(of: ResolvedModel(directory: URL(fileURLWithPath: path), source: .userFolder))
        }
        #expect(name("/Users/\(account)/\(account)", search) == "…")
        #expect(name("/Users/\(account)", search) == "…")
        #expect(name("/Users/\(other)/models/\(other)-int4", search) == "…-int4")
        #expect(name("/Volumes/models/\(account)", search) == "…")
        #expect(search.hidingAccount("/Users/\(other)/\(other)/m") == "/Users/…/…/m")
        let report = ModelReport(model: ResolvedModel(directory: URL(fileURLWithPath: "/Users/\(account)/\(account)"), source: .userFolder),
                                 name: name("/Users/\(account)/\(account)", search), sha256: "0a")
        #expect(report.notice?.contains("): … sha256 0a.") == true)

        let brand = "taipo", short = ModelSearch(home: URL(fileURLWithPath: "/Users/\(brand)"))
        let released = "/Applications/Taipo.app/Contents/Resources/TaipoIME.app/Contents/Resources/models/key2text-int4"
        #expect(short.hidingAccount(released) == released && name(released, short) == "key2text-int4")
        #expect(name("/Users/\(brand)/\(brand)-model", short) == "…-model")
    }

    @Test("SM35: an account name that overlaps a public name is hidden; the public name alone is not")
    func sm35OverlappingPublicName() throws {
        let machine = try Machine(), short = "int4dev"
        let search = ModelSearch(home: machine.root.appendingPathComponent("Users/\(short)"),
                                 applications: machine.root.appendingPathComponent("Applications"))
        for parent in [search.home, machine.root.appendingPathComponent("elsewhere")] {
            let directory = parent.appendingPathComponent("key2text-\(short)")
            try makeModel(directory)
            let hash = try ModelDigest.sha256(of: directory)
            let json = try runSim(machine, search, ["--format", "json", "--model", directory.path])
            var fields = try header(json.out)
            fields.removeValue(forKey: "model")
            #expect(json.status == 0 && json.err == [] && fields["modelName"] == "key2text-…")
            #expect(!fields.description.contains(short))
            let table = try runSim(machine, search, ["--model", directory.path])
            #expect(table.status == 0 && !(table.out + table.err.joined()).contains(short))
            let model = run(["model", "482910", "--model", directory.path], search)
            #expect(model.err == ["model: explicit key2text-… sha256 \(hash)"])
            let failed = try runSim(machine, search, ["--model", directory.path], failLoad: true)
            #expect(failed.status == 2 && failed.err.first?.contains(short) == false)
        }

        func report(_ path: String, _ account: String) -> ModelReport {
            let search = ModelSearch(home: URL(fileURLWithPath: "/Users/\(account)"))
            let model = ResolvedModel(directory: URL(fileURLWithPath: path), source: .userFolder)
            return ModelReport(model: model, name: search.name(of: model), sha256: "0a")
        }
        #expect(report("/models/key2text-\(short)", short).notice?.contains("): key2text-… sha256 0a.") == true)
        #expect(report("/models/KEY2TEXT-INT4DEV", short).name == "KEY2TEXT-…")
        #expect(report("/models/my-Taipo.app", "taipo").name == "my-….app")
        // Two accounts that overlap each other: nothing of either is left.
        let first = "key2text-int4"
        #expect(report("/Users/\(first)/key2text-\(short)", short).name == "…")
        // The whole public name stays, also for an account that is a part of it.
        #expect(report("/models/key2text-int4", short).name == "key2text-int4")
        #expect(report("/models/key2text-int4", "int4").name == "key2text-int4")
    }

    /// The home folder of `alice`, and `/<users>/<account>/key2text-<account>` paths where nothing is.
    private static let me = "alice", other = "int4dev"
    private static let real = ModelSearch(home: URL(fileURLWithPath: "/Users/\(me)"))
    private static let users = ["Users", "users", "USERS"]
    private static func missing(_ users: String, _ account: String) -> String { "/\(users)/\(account)/key2text-\(account)" }

    /// The same two accounts below a temporary `Users`, where the model folders are real.
    private func twoAccounts(_ machine: Machine) throws -> ModelSearch {
        let search = ModelSearch(home: machine.root.appendingPathComponent("Users/\(Self.me)"),
                                 applications: machine.root.appendingPathComponent("Applications"))
        try FileManager.default.createDirectory(at: search.home, withIntermediateDirectories: true)
        return search
    }

    private func model(_ machine: Machine, _ users: String, _ account: String) throws -> URL {
        let directory = machine.root.appendingPathComponent("\(users)/\(account)/key2text-\(account)")
        try makeModel(directory)
        return directory
    }

    @Test("SM35: a path is hidden in every letter case of /Users")
    func sm35PathInAnyCase() {
        for users in Self.users + ["Users/", "Users/."] {
            #expect(Self.real.hidingAccount("open \"\(Self.missing(users, Self.other))/a\"") == "open \"/Users/…/key2text-…/a\"", "\(users)")
        }
        #expect(Self.real.hidingAccount("/users/\(Self.other)") == "/Users/…")
        #expect(Self.real.hidingAccount("/USERS/\(Self.me.uppercased())/m") == "~/m")
    }

    @Test("SM35: every report of a run hides the account in every letter case of /Users")
    func sm35ReportsInAnyCase() throws {
        let machine = try Machine(), search = try twoAccounts(machine)
        for users in Self.users {
            for (account, shown) in [(Self.other, "/Users/…/key2text-…"), (Self.me, "~/key2text-…")] {
                let directory = try model(machine, users, account)
                let json = try runSim(machine, search, ["--format", "json", "--model", directory.path])
                var fields = try header(json.out)
                let path = fields.removeValue(forKey: "model")
                #expect(path == directory.path && json.err == [] && fields["modelName"] == "key2text-…")
                #expect(!fields.description.contains(account), "\(users)")
                for result in [try runSim(machine, search, ["--model", directory.path]),
                               try runSim(machine, search, ["--format", "md", "--model", directory.path]),
                               run(["trace", "482910", "--model", directory.path], search)] {
                    #expect(result.status == 0 && result.out.contains("\(shown)\n"), "\(users)")
                    #expect(!(result.out + result.err.joined()).contains(account), "\(users)")
                }
                let answer = run(["model", "482910", "--model", directory.path], search)
                #expect(answer.status == 0 && !(answer.out + answer.err.joined()).contains(account), "\(users)")
            }
        }
    }

    @Test("SM35: a failed load hides the account in the path it names")
    func sm35LoadPath() {
        for users in Self.users {
            for (account, shown) in [(Self.other, "/Users/…"), (Self.me, "~")] {
                let result = run(["model", "482910", "--model", Self.missing(users, account)], Self.real, failLoad: true)
                #expect(result.err.first?.hasPrefix("model load failed (explicit \(shown)/key2text-…): ") == true, "\(users)")
            }
        }
    }

    @Test("SM35: a failed load hides the account in the error of the loader")
    func sm35LoadError() {
        for users in Self.users {
            for (account, shown) in [(Self.other, "/Users/…"), (Self.me, "~")] {
                let result = run(["model", "482910", "--model", Self.missing(users, account)], Self.real, failLoad: true)
                #expect(result.err.first?.contains("): cannot open \"\(shown)/key2text-…/coreml_config.json\"") == true, "\(users)")
            }
        }
    }

    @Test("SM35: a digest that fails hides the account")
    func sm35DigestError() {
        for users in Self.users + ["Users/", "Users/."] {
            for account in [Self.other, Self.me] {
                let result = run(["model", "482910", "--model", Self.missing(users, account)], Self.real)
                #expect(result.status == 2 && result.out == "" && !result.err.joined().contains(account), "\(users)")
            }
        }
    }

    @Test("SM35: taipo model hides the account when the model fails to answer")
    func sm35AnswerError() throws {
        let machine = try Machine(), search = try twoAccounts(machine)
        for account in [Self.other, Self.me] {
            let directory = try model(machine, "users", account)
            let result = run(["model", "482910", "--model", directory.path], search, failAnswers: true)
            #expect(result.status == 2 && result.err.last?.contains("cannot run \"") == true)
            #expect(result.err.last?.contains(account) == false, "the error of taipo model")
        }
    }

    @Test("SM35: the model errors of a sim report hide the account, in every format")
    func sm35SimModelErrors() throws {
        let machine = try Machine(), search = try twoAccounts(machine)
        let cases = machine.root.appendingPathComponent("asked.json"), dictionary = machine.root.appendingPathComponent("empty.json")
        try write(#"[{"id": "hello", "keys": "su3cl3", "expectCommit": "你好"}]"#, cases)
        try write("{}", dictionary)
        for (account, shown) in [(Self.other, "/Users/…/key2text-…"), (Self.me, "~/key2text-…")] {
            let directory = try model(machine, "users", account)
            func sim(_ format: String) -> (status: Int32, out: String, err: [String], loaded: [String]) {
                run(["sim", cases.path, "--user-dict", dictionary.path, "--format", format, "--model", directory.path], search, failAnswers: true)
            }
            let json = sim("json")
            let object = try #require(try JSONSerialization.jsonObject(with: Data(json.out.utf8)) as? [String: Any])
            let errors = try #require((object["summary"] as? [String: Any])?["modelErrors"] as? [String])
            #expect(json.status == 1 && !errors.isEmpty)
            #expect(errors.allSatisfy { $0.contains("\(shown)/weights\"") && !$0.contains(account) }, "the JSON model errors")
            for format in ["table", "md"] {
                let result = sim(format)
                #expect(result.status == 1 && result.out.contains("MODEL ERROR ") && !result.out.contains(account), "\(format)")
            }
        }
    }

    @Test("SM35: an account name with a space is hidden whole, also in a path outside the model folder")
    func sm35NameWithSpace() {
        let spaced = "Ann Lee", encoded = "Ann%20Lee", outside = "/Users/\(spaced)/model"
        for (text, shown) in [("failed to read \"\(outside)\"", "failed to read \"/Users/…/model\""),
                              ("failed to read \(outside): no such file", "failed to read /Users/…/model: no such file"),
                              ("failed to read \"/Users/\(spaced)\", stop", "failed to read \"/Users/…\", stop"),
                              ("failed to read /Users/\(spaced)\nstop", "failed to read /Users/…\nstop"),
                              ("failed to read file:///Users/\(encoded)/model", "failed to read file:///Users/…/model"),
                              ("failed to read \(outside)-\(spaced)/a", "failed to read /Users/…/model-…/a")] {
            #expect(Self.real.hidingAccount(text, of: URL(fileURLWithPath: "/models/a")) == shown)
        }
        // On the way through the command, with the model somewhere else.
        let elsewhere = run(["model", "482910", "--model", "/models/a"], Self.real, loadError: "failed to read \(outside)").err.first ?? ""
        #expect(elsewhere.hasPrefix("model load failed (explicit /models/a): failed to read /Users/…/model\n"))
        #expect(!elsewhere.contains("Ann") && !elsewhere.contains("Lee"))
        // As the owner of the model folder.
        let inside = run(["model", "482910", "--model", "/users/\(spaced)/key2text-\(spaced)"], Self.real, failLoad: true).err.first ?? ""
        #expect(inside.hasPrefix("model load failed (explicit /Users/…/key2text-…): ") && !inside.contains(spaced))
    }

    @Test("SM35: a name with a space is hidden again later in the text, whoever is at home")
    func sm35NameWithSpaceAgain() {
        let spaced = "Ann Lee", owner = ModelSearch(home: URL(fileURLWithPath: "/Users/\(spaced)")), irish = "Pat O'Brien"
        let text = "failed: /Users/\(spaced) and /tmp/key2text-\(spaced)"
        #expect(Self.real.hidingAccount(text) == "failed: /Users/…/tmp/key2text-…", "another account")
        #expect(owner.hidingAccount(text) == "failed: /Users/…/tmp/key2text-…", "the home account")
        for search in [Self.real, owner] {
            let first = run(["model", "482910", "--model", "/models/a"], search, loadError: text).err.first ?? ""
            #expect(first.hasPrefix("model load failed (explicit /models/a): failed: /Users/…/tmp/key2text-…\n"))
            #expect(!first.contains("Ann") && !first.contains("Lee"))
        }
        for (text, shown) in [("failed: '/Users/\(spaced)' and '/tmp/key2text-\(spaced)'", "failed: '/Users/…/tmp/key2text-…"),
                              ("failed: /Users/\(spaced), then key2text-\(spaced)", "failed: /Users/…, then key2text-…"),
                              ("failed: /Users/\(irish): see key2text-\(irish)", "failed: /Users/…: see key2text-…"),
                              ("failed: /Users/\(Self.other) and /tmp/key2text-\(Self.other)", "failed: /Users/…/tmp/key2text-…")] {
            #expect(Self.real.hidingAccount(text) == shown)
        }
    }

    @Test("SM35: an account called Shared is hidden; the /Users/Shared of the system is not an account")
    func sm35SharedHome() {
        let shared = "Shared", search = ModelSearch(home: URL(fileURLWithPath: "/Users/\(shared)"))
        func name(_ path: String, _ search: ModelSearch) -> String {
            search.name(of: ResolvedModel(directory: URL(fileURLWithPath: path), source: .explicit))
        }
        #expect(name("/models/\(shared)-int4", search) == "…-int4")
        #expect(search.hidingAccount("/Users/\(shared)/key2text-shared") == "~/key2text-…")
        #expect(name("/Users/\(shared)/shared-model", Self.real) == "shared-model")
    }

    @Test("SM35: an account that only the target of a link shows is hidden")
    func sm35LinkTarget() throws {
        let machine = try Machine(), link = machine.root.appendingPathComponent("link-\(Self.other)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try model(machine, "users", Self.other))
        let linked = run(["model", "482910", "--model", link.path], Self.real)
        #expect(linked.status == 0 && linked.err.first?.hasPrefix("model: explicit link-… sha256 ") == true)
    }

    @Test("SM35: a real /Users path is hidden for this account and for any other")
    func sm35HidingAccount() {
        let search = ModelSearch(home: URL(fileURLWithPath: "/Users/\(account)")), other = "someone.else"
        #expect(search.hidingAccount("/Users/\(account)/m/key2text-int4") == "~/m/key2text-int4")
        #expect(search.hidingAccount("(/Users/\(account)): open \"/Users/\(other)/m\"") == "(/Users/…): open \"/Users/…/m\"")
        #expect(search.hidingAccount("/Users/\(account)-2/m") == "/Users/…/m")
        #expect(search.hidingAccount("/Applications/Taipo.app") == "/Applications/Taipo.app")
        let report = ModelReport(model: ResolvedModel(directory: URL(fileURLWithPath: "/Users/\(account)/Library/key2text-int4"),
                                                      source: .userFolder, overridesAppBundle: true),
                                 name: "key2text-int4", sha256: "0a")
        #expect(!"\(report.header) \(report.line) \(report.notice ?? "")".contains("/Users/"))
        #expect(report.notice != nil)
    }
}
