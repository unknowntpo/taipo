#if os(macOS)
import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
@testable import TaipoSettingsApp

/// 2026-12-23 privacy review: system log, microphone wording, and old copies of the personal dictionary.
@MainActor
@Suite struct MacPrivacyFixesTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private static func text(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: System log

    /// Reads of an app identifier other than this bundle's own.
    private static func foreignAppIdentifiers(in source: String) -> Int {
        let own = source.replacingOccurrences(of: "Bundle.main.bundleIdentifier", with: "")
            .replacingOccurrences(of: "bundleIdentifier:", with: "")
        return ["bundleIdentifier", "frontmostApplication"].reduce(0) { $0 + own.components(separatedBy: $1).count - 1 }
    }

    @Test("W27: no source file reads another app's identifier, so the log cannot hold it")
    func logHasNoAppIdentifier() throws {
        #expect(Self.foreignAppIdentifiers(in: #"log.notice("\(client?.bundleIdentifier() ?? "nil")")"#) == 1, "positive control")
        let sources = Self.root.appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(files.contains { $0.path.hasSuffix("TaipoIMEApp/main.swift") })
        for file in files {
            #expect(Self.foreignAppIdentifiers(in: try String(contentsOf: file, encoding: .utf8)) == 0, "\(file.lastPathComponent)")
        }
    }

    // MARK: Microphone wording

    @Test("W28: the microphone purpose names hold, tap and Esc in both languages, and Info.plist equals the Chinese text")
    func microphonePurpose() throws {
        let key = "NSMicrophoneUsageDescription"
        func purpose(_ path: String) throws -> String {
            let data = try Data(contentsOf: Self.root.appendingPathComponent(path))
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            return try #require(plist?[key] as? String)
        }
        let zh = try purpose("Packaging/zh-Hant.lproj/InfoPlist.strings")
        let en = try purpose("Packaging/en.lproj/InfoPlist.strings")
        #expect(try purpose("Packaging/Info.plist") == zh)
        for part in ["按住右 Shift", "輕按一下開始", "再按一下結束", "按 Esc 可取消", "只留在記憶體", "不會存檔或上傳"] {
            #expect(zh.contains(part), "\(part)")
        }
        for part in ["Hold right Shift", "tap it once to start", "again to stop", "Press Esc while recording to cancel",
                     "stays in memory", "never saved or uploaded"] {
            #expect(en.contains(part), "\(part)")
        }
    }

    @Test("W28: Settings, quick start, the download message and README also name the tap; the cap matches the code")
    func voiceWording() throws {
        let voice = try Self.text("Sources/TaipoSettingsApp/VoiceSection.swift")
        for part in ["按住右 Shift 說話，放開後自動轉文字", "輕按一下右 Shift 開始錄音", "再按一下結束並轉成文字",
                     "按 Esc 或其他按鍵會取消", "每次最長約 \(Int(VoiceSession.maximumRecording)) 秒"] {
            #expect(voice.contains(part), "\(part)")
        }
        let quickStart = try #require(try Self.text("Sources/TaipoSettingsApp/TaipoSettingsApp.swift")
            .split(separator: "\n").first { $0.contains(#"("mic", "#) })
        let row = try #require(try Self.text("README.md").split(separator: "\n").first { $0.hasPrefix("| 按住右 Shift") })
        for line in [String(quickStart), String(row), QwenDownloadOutcome.finish(.success(()), enabled: true) { _ in }] {
            #expect(line.contains("輕按一下開始、再按一下結束"), "\(line)")
        }
    }

    // MARK: Old copies of the personal dictionary

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-old-copies-\(UUID().uuidString)")
        var url: URL { directory.appendingPathComponent("user.json") }
        var trashed: [String] = []
        var blocked: String?
        var events: [PersonalMemorySyncEvent] = []
        static let copies = ["user.json.corrupt-100", "user.json.corrupt-200", "user.json.pre-rust.bak"]
        static let unrelated = ["user.json.note", "voice-hotwords.txt"]

        init(copies: [String] = Fixture.copies, words: Bool = true) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in copies + Self.unrelated {
                try Data("舊詞".utf8).write(to: directory.appendingPathComponent(name))
            }
            guard words else { return }
            var dictionary = UserDictionary(url: url)
            _ = try dictionary.addManualEntry(keys: "cats", text: "小貓", language: .zh)
            try dictionary.record(keys: "test", text: "小狗")
            try dictionary.record(keys: "more", text: "更多")
            let auto = try #require(dictionary.listEntries().first { $0.text == "更多" })
            _ = try dictionary.forget(entryID: auto.id, addTombstone: true)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
        func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() }

        @MainActor func model() -> SettingsModel {
            let model = SettingsModel(dictionaryURL: url, notifyMemory: { self.events.append($0) }, removeFile: { file in
                if file.lastPathComponent == self.blocked { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.removeItem(at: file)
                self.trashed.append(file.lastPathComponent)
            }, notifyClear: { self.events.append(.init(opcode: .clearAuto)) }, observeChanges: false, preferences: nil)
            model.refreshPersonalMemory()
            return model
        }
    }

    private static let oldCopyNote = "舊備份與損壞的舊檔也會移到垃圾桶，裡面可能有手動加入的詞和「不再學習」清單，清空垃圾桶前，可以試著從垃圾桶放回。"

    @Test("U6: clear moves the backup and every quarantined file to Trash; manual words and exclusions stay")
    func clearMovesOldCopies() throws {
        let f = try Fixture(); defer { f.cleanUp() }
        let model = f.model()
        model.askToClear(reset: false)
        #expect(model.confirmingClear && !model.confirmingReset)
        #expect(model.clearTitle(reset: false) == "清除 1 筆自動記住的詞彙？")
        #expect(model.clearConfirmation(reset: false) == "手動加入的詞與「不再學習」清單會保留。" + Self.oldCopyNote)
        model.clearLearning()
        #expect(f.trashed == Fixture.copies)
        #expect(try f.names() == ["user.json"] + Fixture.unrelated)
        #expect(model.snapshot?.entries.map(\.text) == ["小貓"])
        #expect(model.snapshot?.tombstones.map(\.text) == ["更多"])
        #expect(f.events.map(\.opcode) == [.clearAuto])
        #expect(model.clearMessage.hasPrefix("已清除"))
        #expect(!model.mayHaveOldCopies)
    }

    @Test("U6: reset moves user.json, the backup and every quarantined file to Trash")
    func resetMovesOldCopies() throws {
        let f = try Fixture(); defer { f.cleanUp() }
        let model = f.model()
        model.askToClear(reset: true)
        #expect(model.confirmingReset && !model.confirmingClear)
        #expect(model.clearTitle(reset: true) == "全部重置（含手動詞條與不再學習清單）？")
        #expect(model.clearConfirmation(reset: true).hasSuffix("清單都會清空。" + Self.oldCopyNote))
        model.resetAllLearning()
        #expect(f.trashed == Fixture.copies + ["user.json"])
        #expect(try f.names() == Fixture.unrelated)
        #expect(f.events.map(\.opcode) == [.resetAll])
        #expect(model.clearMessage == "已全部重置")
    }

    @Test("U6: with no old copies the confirmations do not mention them and nothing extra moves")
    func noOldCopies() throws {
        let f = try Fixture(copies: []); defer { f.cleanUp() }
        let model = f.model()
        #expect(!model.mayHaveOldCopies)
        #expect(model.oldCopyNotice == nil)
        model.askToClear(reset: false)
        #expect(model.clearConfirmation(reset: false) == "手動加入的詞與「不再學習」清單會保留。")
        #expect(model.clearConfirmation(reset: true) == "自動記住的詞彙、手動詞條與「不再學習」清單都會清空。")
        model.clearLearning()
        #expect(f.trashed == [])
        #expect(model.snapshot?.entries.map(\.text) == ["小貓"])
        model.resetAllLearning()
        #expect(f.trashed == ["user.json"])
    }

    @Test("U6: with only old copies left, both buttons stay enabled and every text speaks of moving old files, not of 0 words",
          arguments: [false, true])
    func onlyOldCopies(reset: Bool) throws {
        let f = try Fixture(words: false); defer { f.cleanUp() }
        let model = f.model()
        #expect(model.mayHaveOldCopies)
        model.askToClear(reset: reset)
        #expect(model.clearTitle(reset: reset) == "將 3 個舊檔移到垃圾桶？")
        #expect(model.clearConfirmation(reset: reset)
            == Self.oldCopyNote.replacingOccurrences(of: "舊檔也會", with: "舊檔會"))
        if reset { model.resetAllLearning() } else { model.clearLearning() }
        #expect(try f.names() == Fixture.unrelated)
        #expect(model.clearMessage == "已將 3 個舊檔移到垃圾桶")
        #expect(f.events.isEmpty)
        let source = try Self.text("Sources/TaipoSettingsApp/TaipoSettingsApp.swift")
        #expect(source.contains(".disabled(snapshot.autoCount == 0 && !model.mayHaveOldCopies)"))
        #expect(source.contains(".disabled(snapshot.entryCount == 0 && snapshot.tombstones.isEmpty && !model.mayHaveOldCopies)"))
        for reset in [false, true] { #expect(source.contains("Text(model.clearConfirmation(reset: \(reset)))")) }
    }

    @Test("U7: when any old copy cannot move, the app reports failure and user.json is unchanged; a retry works",
          arguments: Fixture.copies, [false, true])
    func oldCopyFailure(blocked: String, reset: Bool) throws {
        let f = try Fixture(); defer { f.cleanUp() }
        let before = try Data(contentsOf: f.url)
        let model = f.model()
        f.blocked = blocked
        model.askToClear(reset: reset)
        if reset { model.resetAllLearning() } else { model.clearLearning() }
        #expect(model.clearMessage == (reset ? "重置失敗，請再試一次。" : "清除失敗，請再試一次。"))
        #expect(try Data(contentsOf: f.url) == before)
        #expect(f.events.isEmpty)
        #expect(try f.names().contains(blocked))
        f.blocked = nil
        model.askToClear(reset: reset)
        if reset { model.resetAllLearning() } else { model.clearLearning() }
        #expect(model.clearMessage.hasPrefix("已"))
        #expect(!model.mayHaveOldCopies)
        #expect(f.events.count == 1)
    }

    @Test("U7: when user.json itself cannot move, reset reports failure and keeps it")
    func dictionaryFailure() throws {
        let f = try Fixture(); defer { f.cleanUp() }
        let before = try Data(contentsOf: f.url)
        let model = f.model()
        f.blocked = "user.json"
        model.askToClear(reset: true)
        model.resetAllLearning()
        #expect(model.clearMessage == "重置失敗，請再試一次。")
        #expect(try Data(contentsOf: f.url) == before)
        #expect(f.events.isEmpty)
    }

    @Test("U8: a folder or a link with an old copy's name never moves, and the user is told", arguments: [false, true])
    func onlyRegularFilesMove(reset: Bool) throws {
        let f = try Fixture(copies: ["user.json.corrupt-100"]); defer { f.cleanUp() }
        let files = FileManager.default
        let folder = f.directory.appendingPathComponent("user.json.corrupt-folder")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("別的東西".utf8).write(to: folder.appendingPathComponent("keep"))
        try files.createSymbolicLink(at: f.directory.appendingPathComponent("user.json.corrupt-link"),
                                     withDestinationURL: f.directory.appendingPathComponent("user.json.note"))
        try files.createSymbolicLink(at: f.directory.appendingPathComponent("user.json.pre-rust.bak"),
                                     withDestinationURL: f.directory.appendingPathComponent("missing"))
        let model = f.model()
        #expect(model.oldCopyNotice?.hasPrefix("有 3 個項目和舊檔同名") == true)
        model.askToClear(reset: reset)
        #expect(model.clearConfirmation(reset: reset).contains("有 3 個項目和舊檔同名，但不是一般檔案，Taipo 不會移動"))
        if reset { model.resetAllLearning() } else { model.clearLearning() }
        #expect(f.trashed == ["user.json.corrupt-100"] + (reset ? ["user.json"] : []))
        #expect(try Set(f.names()).isSuperset(of: ["user.json.corrupt-folder", "user.json.corrupt-link", "user.json.pre-rust.bak"]))
        #expect(files.fileExists(atPath: folder.appendingPathComponent("keep").path))
        #expect(model.clearMessage.hasPrefix("已") && model.clearMessage.contains("有 3 個項目和舊檔同名"))
    }

    @Test("U9: a folder that cannot be listed is an error, not \"no old copies\": it shows, nothing is asked or cleared",
          arguments: [false, true])
    func scanFailure(reset: Bool) throws {
        let f = try Fixture(); defer { f.cleanUp() }
        let before = try Data(contentsOf: f.url)
        // Search but no read permission: user.json opens, the listing fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: f.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.directory.path) }
        let model = f.model()
        #expect(model.snapshot != nil)
        #expect(model.mayHaveOldCopies)
        #expect(model.oldCopyNotice == "無法檢查有沒有舊備份或損壞的舊檔。")
        model.askToClear(reset: reset)
        #expect(!model.confirmingClear && !model.confirmingReset)
        #expect(model.clearMessage.hasPrefix("無法檢查有沒有舊備份或損壞的舊檔，還沒有清除任何東西"))
        #expect(try Data(contentsOf: f.url) == before)
        #expect(f.trashed == [] && f.events.isEmpty)
    }

    @Test("U9: an old copy that appears while the confirmation is open stops the clear and asks again with it named",
          arguments: [[], ["user.json.corrupt-100"]], [false, true])
    func newOldCopyAsksAgain(listed: [String], reset: Bool) async throws {
        let f = try Fixture(copies: listed); defer { f.cleanUp() }
        let before = try Data(contentsOf: f.url)
        let model = f.model()
        model.askToClear(reset: reset)
        #expect(model.clearConfirmation(reset: reset).contains(Self.oldCopyNote) == !listed.isEmpty)
        try Data("舊詞".utf8).write(to: f.directory.appendingPathComponent("user.json.corrupt-900"))
        model.refreshPersonalMemory() // a sync event behind the dialog must not count as telling the user
        (model.confirmingClear, model.confirmingReset) = (false, false) // SwiftUI closes the dialog
        if reset { model.resetAllLearning() } else { model.clearLearning() }
        #expect(f.trashed == [] && f.events.isEmpty)
        #expect(try Data(contentsOf: f.url) == before)
        #expect(model.clearMessage == "剛剛出現新的舊檔，還沒有清除任何東西，請再確認一次。")
        for _ in 0..<1000 where !(model.confirmingClear || model.confirmingReset) { await Task.yield() }
        #expect(model.confirmingClear == !reset && model.confirmingReset == reset)
        #expect(model.clearConfirmation(reset: reset).contains(Self.oldCopyNote))
        if reset { model.resetAllLearning() } else { model.clearLearning() }
        #expect(f.trashed == listed + ["user.json.corrupt-900"] + (reset ? ["user.json"] : []))
        #expect(f.events.count == 1)
    }

    @Test("U10: when the confirmation only asked to move old files, a word learned while it was open stays and no event is sent",
          arguments: [false, true])
    func wordLearnedBehindOldCopyDialog(reset: Bool) throws {
        let f = try Fixture(words: false); defer { f.cleanUp() }
        var writer = UserDictionary(url: f.url)
        if !reset { _ = try writer.addManualEntry(keys: "cats", text: "小貓", language: .zh) }
        let model = f.model()
        model.askToClear(reset: reset)
        #expect(model.clearTitle(reset: reset) == "將 3 個舊檔移到垃圾桶？")
        try writer.record(keys: "test", text: "小狗") // the user types in another app, then comes back
        let learned = try Data(contentsOf: f.url)
        if reset { model.resetAllLearning() } else { model.clearLearning() }
        #expect(try Data(contentsOf: f.url) == learned)
        #expect(model.snapshot?.entries.map(\.text).sorted() == (reset ? ["小狗"] : ["小狗", "小貓"]))
        #expect(f.trashed == Fixture.copies)
        #expect(f.events.isEmpty)
        #expect(model.clearMessage == "已將 3 個舊檔移到垃圾桶")
    }
}
#endif
