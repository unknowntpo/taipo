// Spec 055 Behavior 8 / SM32–SM35: which Key2Text model folder `taipo sim | trace | model` loads, and how the run says so.
// Command line only: the input method keeps its own lookup (`Key2TextModelSelection`).
import CryptoKit
import Foundation
import TaipoIME
import TaipoKey2Text

/// Where the model folder came from. The raw values are printed as `modelSource` and are part of the output contract.
enum ModelSource: String, CaseIterable {
    /// `--model DIR`
    case explicit
    /// `$TAIPO_KEY2TEXT_MODEL`
    case env
    /// `~/Library/Application Support/Taipo/models/key2text-int4`
    case userFolder = "user-folder"
    /// The copy inside an installed Taipo.app
    case appBundle = "app-bundle"
}

struct ResolvedModel: Equatable {
    var directory: URL
    var source: ModelSource
    /// The user folder was used by default although an installed Taipo.app has a complete model too.
    var overridesAppBundle = false
}

/// The places to look in. All of them are values, so a test can point every one at a temporary folder.
struct ModelSearch {
    var home: URL
    var applications = URL(fileURLWithPath: "/Applications", isDirectory: true)
    /// The running `taipo`. When it is inside an app, that app is looked at first.
    var executable: URL?
    var environment: [String: String] = [:]

    static var live: ModelSearch {
        ModelSearch(home: FileManager.default.homeDirectoryForCurrentUser,
                    executable: Bundle.main.executableURL?.resolvingSymlinksInPath(),
                    environment: ProcessInfo.processInfo.environment)
    }

    /// Installed apps, in the order they are looked at.
    var appBundles: [URL] {
        var enclosing: [URL] = []
        var url = executable?.deletingLastPathComponent() ?? URL(fileURLWithPath: "/")
        while url.pathComponents.count > 1 {
            if url.pathExtension == "app" { enclosing.append(url) }
            url.deleteLastPathComponent()
        }
        return enclosing + [applications.appendingPathComponent("Taipo.app"),
                            home.appendingPathComponent("Applications/Taipo.app"),
                            home.appendingPathComponent("Library/Input Methods/Taipo.app")]
    }

    /// The release puts the model in the input method that Taipo.app carries (`scripts/release-macos-dmg.sh`). The input
    /// method itself, installed as `~/Library/Input Methods/Taipo.app`, has it directly in its own Resources.
    static func bundledDirectories(in app: URL) -> [URL] {
        let embedded = app.appendingPathComponent("Contents/Resources").appendingPathComponent(IMEBundleInstaller.embeddedName)
        return [embedded, app].map(Key2TextModelFiles.bundledDirectory(appBundle:))
    }

    /// `--model`, else `$TAIPO_KEY2TEXT_MODEL`, else the user folder, else the installed apps. The first two are taken as
    /// they are; the others only when complete. Nil when nothing is found.
    func resolve(explicit: String?) -> ResolvedModel? {
        func expand(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
        if let explicit { return ResolvedModel(directory: expand(explicit), source: .explicit) }
        if let path = environment["TAIPO_KEY2TEXT_MODEL"], !path.isEmpty {
            return ResolvedModel(directory: expand(path), source: .env)
        }
        func isComplete(_ directory: URL) -> Bool { Key2TextModelFiles.missing(in: directory).isEmpty }
        let bundled = appBundles.flatMap(Self.bundledDirectories(in:)).first(where: isComplete)
        let user = Key2TextModelFiles.defaultDirectory(home: home)
        if isComplete(user) {
            return ResolvedModel(directory: user, source: .userFolder, overridesAppBundle: bundled != nil)
        }
        return bundled.map { ResolvedModel(directory: $0, source: .appBundle) }
    }

    /// The name of the model folder, as reports print it.
    func name(of model: ResolvedModel) -> String {
        hidingAccount(model.directory.standardizedFileURL.lastPathComponent, of: model.directory)
    }

    /// A path component that is exactly one of these is never hidden: an account `taipo` must not garble the usual paths.
    private static let publicNames = ["Taipo.app", IMEBundleInstaller.embeddedName, "key2text-int4"]

    /// The folder above the accounts. The disk takes `/users/` for the same folder, so the letter case does not count;
    /// nor do `//` and `/./`.
    private static let usersFolder = #"(?i:/Users/)(?:\.?/)*"#

    /// A name in free text, spaces included. Before a `/` only a quote, a colon or a new line ends it; otherwise any
    /// punctuation does. Too much is hidden rather than too little: in `/Users/<name> is gone` the rest goes too.
    private static let nameInText = #"(?:[^/"“”:\n\r\t]+(?=/)|(?:[^/"“”'’(),:;\n\r\t\{\}\[\]<>]|['’](?=\w))+|[^/\s]+)"#

    /// `text` without account names: the home folder becomes `~`, any other `/Users/<name>` becomes `/Users/…`, and the
    /// name itself becomes `…` wherever else it is, also inside a longer name and in another letter case. The accounts
    /// are the one of `home` and those of the `/Users/<name>` paths in `text` and `directory`, links in it followed.
    func hidingAccount(_ text: String, of directory: URL? = nil) -> String {
        let homes = Set([home.path, home.resolvingSymlinksInPath().path])
        var found = Self.accounts(in: text, name: Self.nameInText).flatMap(Self.beginnings)
        if let directory {
            for path in [directory.standardizedFileURL.path, directory.resolvingSymlinksInPath().path] {
                found += Self.accounts(in: path, name: "[^/]+")
            }
        }
        // `/Users/Shared` belongs to the system, unless it is the home folder.
        var accounts = Set(found.filter { $0.lowercased() != "shared" })
        accounts.formUnion(homes.map { ($0 as NSString).lastPathComponent })
        // As in `file://` addresses.
        accounts.formUnion(accounts.compactMap { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) })
        accounts.formUnion(accounts.compactMap(\.removingPercentEncoding))
        accounts.subtract(["", "/", ".", ".."])

        var result = text
        for path in homes.sorted(by: { $0.count > $1.count }) where path.count > 1 {
            result = result.replacingOccurrences(of: path + "/", with: "~/", options: .caseInsensitive)
        }
        // Only a whole path component can be a public name: `key2text-int4dev` is not one, so an account `int4dev` is hidden in it.
        result = result.components(separatedBy: "/")
            .map { Self.publicNames.contains($0) ? $0 : Self.masking(accounts, in: $0) }
            .joined(separator: "/")
        return result.replacingOccurrences(of: Self.usersFolder + Self.nameInText, with: "/Users/…", options: .regularExpression)
    }

    /// Every `<name>` of a `/Users/<name>` in `text`; `name` is the pattern of one.
    private static func accounts(in text: String, name: String) -> [String] {
        var found: [String] = [], rest = text[...]
        while let place = rest.range(of: usersFolder + name, options: .regularExpression) {
            found.append((String(rest[place]) as NSString).lastPathComponent.trimmingCharacters(in: .whitespaces))
            rest = rest[rest.index(after: place.lowerBound)...]
        }
        return found
    }

    /// `Ann Lee and` gives `Ann`, `Ann Lee` and `Ann Lee and`: free text does not say where a name with spaces ends, so
    /// each may be the account. Where several match, `masking` hides the longest.
    private static func beginnings(of name: String) -> [String] {
        let words = name.components(separatedBy: " ")
        return words.indices.flatMap { end -> [String] in
            let beginning = words[...end].joined(separator: " ")
            return [beginning, beginning.trimmingCharacters(in: .punctuationCharacters)]
        }
    }

    /// `text` with every place where one of `names` is, in any letter case, as `…`. Places that overlap become one.
    private static func masking(_ names: Set<String>, in text: String) -> String {
        var places: [Range<String.Index>] = []
        for name in names {
            var start = text.startIndex
            while let place = text.range(of: name, options: .caseInsensitive, range: start..<text.endIndex) {
                places.append(place)
                start = text.index(after: place.lowerBound)
            }
        }
        var masked = "", end = text.startIndex
        for place in places.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if place.lowerBound >= end { masked += text[end..<place.lowerBound] + "…" }
            end = max(end, place.upperBound)
        }
        return masked + text[end...]
    }
}

/// What a run says about its model. Prints no path and no account name.
struct ModelReport {
    var model: ResolvedModel
    /// `ModelSearch.name(of:)`, not the folder name as it is: people name folders after themselves.
    var name: String
    var sha256: String

    /// Added to the header of every report. `modelOverrides` is there only when a model was passed over.
    var header: [String: String] {
        var header = ["modelSource": model.source.rawValue, "modelName": name, "modelSha256": sha256]
        if model.overridesAppBundle { header["modelOverrides"] = ModelSource.appBundle.rawValue }
        return header
    }

    var line: String { "model: \(model.source.rawValue) \(name) sha256 \(sha256)" }

    /// One line for stderr when nobody asked for the user folder; nil otherwise.
    var notice: String? {
        guard model.source == .userFolder else { return nil }
        let why = model.overridesAppBundle ? "it overrides the model inside Taipo.app" : "no model was found inside Taipo.app"
        return "notice: using the model in your user folder (\(why)): \(name) sha256 \(sha256). Pass --model DIR to choose a model."
    }
}

/// Spec 076 Behavior 3, `model_sha256`: every file below the folder, hidden ones included. The relative paths, with `/`,
/// are sorted by their UTF-8 bytes; each file adds `<relpath>\n<sha256 in lowercase hex>\n`; the SHA-256 of all of it is the digest.
/// Links are followed, because the model is loaded through them too.
enum ModelDigest {
    struct Unreadable: Error, CustomStringConvertible {
        let relativePath, reason: String
        var description: String { "cannot hash the model folder: \(relativePath): \(reason)" }
    }

    static func sha256(of directory: URL) throws -> String {
        var files: [(path: String, hash: String)] = []
        try collect(directory, prefix: "", parents: [], into: &files)
        // Not `<` on String: that compares normalized text, not bytes.
        files.sort { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        return hex(SHA256.hash(data: Data(files.map { "\($0.path)\n\($0.hash)\n" }.joined(separator: "").utf8)))
    }

    private static func collect(_ directory: URL, prefix: String, parents: [String], into files: inout [(path: String, hash: String)]) throws {
        let real = directory.resolvingSymlinksInPath().path
        guard !parents.contains(real) else { throw Unreadable(relativePath: prefix, reason: "a link points back to a parent folder") }
        for name in try FileManager.default.contentsOfDirectory(atPath: real) {
            let relative = prefix + name
            let target = URL(fileURLWithPath: real).appendingPathComponent(name).resolvingSymlinksInPath()
            let attributes = try? FileManager.default.attributesOfItem(atPath: target.path)
            let type = attributes?[.type] as? FileAttributeType
            if type == .typeDirectory {
                try collect(target, prefix: relative + "/", parents: parents + [real], into: &files)
            } else if type == .typeRegular {
                files.append((path: relative, hash: hex(SHA256.hash(data: try Data(contentsOf: target, options: .mappedIfSafe)))))
            } else {
                throw Unreadable(relativePath: relative, reason: "not a file or a folder")
            }
        }
    }

    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}
