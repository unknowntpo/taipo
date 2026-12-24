#if os(macOS)
import Foundation
import TaipoIME
import TaipoKey2Text
@testable import TaipoSettingsApp
import Testing

@Suite struct Key2TextModelSelectionTests {
    private struct Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-selection-\(UUID())")
        var app: URL { home.appendingPathComponent("Taipo.app") }
        var user: URL { Key2TextModelFiles.defaultDirectory(home: home) }
        var bundled: URL { Key2TextModelFiles.bundledDirectory(appBundle: app) }
        var models: URL { user.deletingLastPathComponent() }

        func makeModel(
            _ directory: URL,
            files: [String] = Key2TextModelFiles.all,
            configJSON: String? = nil,
            configModifiedAt: Date? = nil,
            folderModifiedAt: Date? = nil
        ) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in files {
                let data: Data
                if name == Key2TextModelFiles.config, let configJSON {
                    data = Data(configJSON.utf8)
                } else {
                    data = Data()
                }
                try data.write(to: directory.appendingPathComponent(name))
            }
            if let configModifiedAt, files.contains(Key2TextModelFiles.config) {
                try FileManager.default.setAttributes(
                    [.modificationDate: configModifiedAt],
                    ofItemAtPath: directory.appendingPathComponent(Key2TextModelFiles.config).path
                )
            }
            if let folderModifiedAt {
                try FileManager.default.setAttributes(
                    [.modificationDate: folderModifiedAt],
                    ofItemAtPath: directory.path
                )
            }
        }

        func resolve(_ selection: Key2TextModelSelection) -> (directory: URL, fellBack: Bool) {
            selection.resolve(home: home, appBundles: [app])
        }
    }

    private static let utc = TimeZone(secondsFromGMT: 0)!

    private static func utcDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12, minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    @Test func scansCompleteTypingModelsOnly() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        #expect(Key2TextModelSelection.availableFolders(home: fixture.home).isEmpty)
        try fixture.makeModel(fixture.models.appendingPathComponent("key2text-v5"))
        try fixture.makeModel(fixture.models.appendingPathComponent("key2text-l2c"),
                              files: Key2TextModelFiles.all + [Key2TextModelFiles.decoderB4])
        try fixture.makeModel(fixture.models.appendingPathComponent("draft"),
                              files: Array(Key2TextModelFiles.all.dropLast()))
        try fixture.makeModel(fixture.models.appendingPathComponent("sensevoice"), files: ["model.int8.onnx"])
        let external = fixture.home.appendingPathComponent("external")
        try fixture.makeModel(external)
        try FileManager.default.createSymbolicLink(at: fixture.models.appendingPathComponent("link"),
                                                   withDestinationURL: external)
        #expect(Set(Key2TextModelSelection.availableFolders(home: fixture.home).map(\.lastPathComponent))
                == ["key2text-v5", "key2text-l2c"])
        #expect(fixture.resolve(.folder("link")).fellBack)
    }

    @Test func resolvesStoredSelections() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let downloaded = fixture.models.appendingPathComponent("Key2Text L2C", isDirectory: true)
        let auto = Key2TextModelSelection(storedValue: "auto")
        let bundled = Key2TextModelSelection(storedValue: "bundled")
        let folder = Key2TextModelSelection(storedValue: "folder:Key2Text L2C")
        #expect(Key2TextModelSelection(storedValue: nil) == auto)
        #expect(fixture.resolve(bundled).directory == fixture.bundled)
        try fixture.makeModel(fixture.bundled)
        #expect(fixture.resolve(auto).directory == fixture.bundled)
        try fixture.makeModel(fixture.user)
        try fixture.makeModel(downloaded)
        #expect(fixture.resolve(auto).directory == fixture.user)
        #expect(fixture.resolve(bundled).directory == fixture.bundled)
        #expect(fixture.resolve(folder).directory == downloaded)
        #expect(!fixture.resolve(folder).fellBack)
        #expect([auto.storedValue, bundled.storedValue, folder.storedValue] == ["auto", "bundled", "folder:Key2Text L2C"])
    }

    @Test func rejectsTraversalAndFallsBackAfterFilesDisappear() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        try fixture.makeModel(fixture.bundled)
        // These paths have all five files, so a completeness check alone would accept them.
        try fixture.makeModel(fixture.models.deletingLastPathComponent().appendingPathComponent("foo"))
        try fixture.makeModel(fixture.models.appendingPathComponent("a/b"))
        let slashWithCombiningMark = "../\u{301}foo"
        try fixture.makeModel(fixture.models.deletingLastPathComponent().appendingPathComponent("\u{301}foo"))
        for name in ["../foo", "a/b", slashWithCombiningMark, ".", "..", "", "a\0b"] {
            let result = fixture.resolve(.folder(name))
            #expect(result.fellBack)
            #expect(result.directory == fixture.bundled)
        }

        let selected = fixture.models.appendingPathComponent("selected", isDirectory: true)
        try fixture.makeModel(selected)
        #expect(fixture.resolve(.folder("selected")).directory == selected)
        let moved = fixture.home.appendingPathComponent("moved-model")
        try FileManager.default.moveItem(at: selected, to: moved)
        let deleted = fixture.resolve(.folder("selected"))
        #expect(deleted.fellBack)
        #expect(deleted.directory == fixture.bundled)

        try fixture.makeModel(fixture.user)
        try fixture.makeModel(selected, files: Array(Key2TextModelFiles.all.dropLast()))
        let incomplete = fixture.resolve(.folder("selected"))
        #expect(incomplete.fellBack)
        #expect(incomplete.directory == fixture.user)
    }

    @Test func sortsAvailableFoldersNewestFirstByConfigModificationDate() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }

        // Choose folder names whose alphabetical order differs from chronological order.
        try fixture.makeModel(
            fixture.models.appendingPathComponent("key2text-alpha"),
            configModifiedAt: Self.utcDate(2026, 12, 10),
            folderModifiedAt: Self.utcDate(2026, 12, 25) // touching folder (e.g. .DS_Store) must not override config mtime
        )
        try fixture.makeModel(
            fixture.models.appendingPathComponent("key2text-int4"),
            configModifiedAt: Self.utcDate(2026, 12, 16)
        )
        try fixture.makeModel(
            fixture.models.appendingPathComponent("key2text-l2c"),
            configModifiedAt: Self.utcDate(2026, 12, 21)
        )
        try fixture.makeModel(
            fixture.models.appendingPathComponent("key2text-v2p4-30k"),
            configModifiedAt: Self.utcDate(2026, 12, 22)
        )

        let ordered = Key2TextModelSelection.availableFolders(home: fixture.home).map(\.lastPathComponent)
        #expect(ordered == [
            "key2text-v2p4-30k",
            "key2text-l2c",
            "key2text-int4",
            "key2text-alpha",
        ])

        // Fallback: when coreml_config.json is absent, modificationDate(for:) falls back to folder mtime.
        let fallbackDir = fixture.home.appendingPathComponent("folder-only", isDirectory: true)
        let folderDate = Self.utcDate(2026, 12, 18)
        try fixture.makeModel(fallbackDir, files: [], folderModifiedAt: folderDate)
        #expect(Key2TextModelSelection.modificationDate(for: fallbackDir) == folderDate)
    }

    @Test func breaksEqualModificationDateTiesAlphabetically() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }

        let sameTime = Self.utcDate(2026, 12, 20, hour: 9)
        for name in ["key2text-b", "key2text-10", "key2text-a", "key2text-2"] {
            try fixture.makeModel(
                fixture.models.appendingPathComponent(name),
                configModifiedAt: sameTime
            )
        }

        let ordered = Key2TextModelSelection.availableFolders(home: fixture.home).map(\.lastPathComponent)
        #expect(ordered == ["key2text-2", "key2text-10", "key2text-a", "key2text-b"])
    }

    @Test func formatsPickerLabelsWithShortDateAndOptionalDisplayName() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }

        let newestJSON = """
        {
          "enc_len": 160, "cache_len": 96, "dec_layers": 6, "n_heads": 6,
          "d_model": 384, "out_vocab_size": 30000, "variant": "int4_mixed",
          "display_name": "v2.4 30K 實驗版"
        }
        """
        let middleJSON = """
        {
          "enc_len": 160, "cache_len": 96, "dec_layers": 6, "n_heads": 6,
          "d_model": 384, "out_vocab_size": 12288, "variant": "int4_mixed",
          "soft_key_input": true,
          "display_name": "   "
        }
        """
        let oldestJSON = """
        {
          "enc_len": 160, "cache_len": 96, "dec_layers": 6, "n_heads": 6,
          "d_model": 384, "out_vocab_size": 12288, "variant": "int4_mixed"
        }
        """

        try fixture.makeModel(
            fixture.models.appendingPathComponent("key2text-v2p4-30k"),
            configJSON: newestJSON,
            configModifiedAt: Self.utcDate(2026, 12, 22)
        )
        try fixture.makeModel(
            fixture.models.appendingPathComponent("key2text-l2c"),
            configJSON: middleJSON,
            configModifiedAt: Self.utcDate(2026, 12, 21)
        )
        try fixture.makeModel(
            fixture.models.appendingPathComponent("key2text-int4"),
            configJSON: oldestJSON,
            configModifiedAt: Self.utcDate(2026, 12, 16)
        )
        try fixture.makeModel(
            fixture.models.appendingPathComponent("key2text-corrupt"),
            configJSON: "{ invalid json",
            configModifiedAt: Self.utcDate(2026, 12, 12)
        )

        let items = SettingsModel.loadKey2TextModels(home: fixture.home, timeZone: Self.utc)
        #expect(items.map(\.name) == [
            "key2text-v2p4-30k",
            "key2text-l2c",
            "key2text-int4",
            "key2text-corrupt",
        ])
        let vocab30k = 30_000.formatted()
        let vocab12k = 12_288.formatted()
        #expect(items.map(\.label) == [
            "2026-12-22 · v2.4 30K 實驗版（詞表 \(vocab30k)）",
            "2026-12-21 · key2text-l2c（詞表 \(vocab12k)，支援軟鍵）",
            "2026-12-16 · key2text-int4（詞表 \(vocab12k)）",
            "2026-12-12 · key2text-corrupt",
        ])

        // Direct unit check when modifiedAt is nil.
        let noDate = SettingsModel.formatKey2TextModelLabel(
            folderName: "key2text-nodate",
            config: nil,
            modifiedAt: nil,
            timeZone: Self.utc
        )
        #expect(noDate == "key2text-nodate")
    }

    @Test func toleratesNonStringDisplayNameInConfigLoadAndPickerLabels() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }

        let cases: [(folder: String, literal: String, day: Int)] = [
            ("key2text-num", "42", 22),
            ("key2text-arr", #"["a", "b"]"#, 21),
            ("key2text-bool", "true", 20),
            ("key2text-obj", #"{"zh": "實驗"}"#, 19),
            ("key2text-null", "null", 18),
        ]

        for entry in cases {
            let dir = fixture.models.appendingPathComponent(entry.folder, isDirectory: true)
            let json = """
            {
              "enc_len": 160, "cache_len": 96, "dec_layers": 6, "n_heads": 6,
              "d_model": 384, "out_vocab_size": 12288, "variant": "int4_mixed",
              "soft_key_input": true,
              "soft_key_k": 3,
              "display_name": \(entry.literal)
            }
            """
            try fixture.makeModel(
                dir,
                configJSON: json,
                configModifiedAt: Self.utcDate(2026, 12, entry.day)
            )
            let loaded = try Key2TextConfig.load(dir.appendingPathComponent(Key2TextModelFiles.config))
            #expect(loaded.outVocabSize == 12_288)
            #expect(loaded.softKeyInput == true)
            #expect(loaded.softKeyK == 3)
            #expect(loaded.displayName == nil)
        }

        let items = SettingsModel.loadKey2TextModels(home: fixture.home, timeZone: Self.utc)
        let vocab12k = 12_288.formatted()
        #expect(items.map(\.name) == cases.map(\.folder))
        #expect(items.map(\.label) == cases.map {
            "2026-12-\($0.day) · \($0.folder)（詞表 \(vocab12k)，支援軟鍵）"
        })
    }

    @Test func sanitizesDisplayNameTrimsWhitespaceAndRejectsControlCharactersOrOverlongNames() {
        let baseDate = Self.utcDate(2026, 12, 22)
        let vocab = 12_288.formatted()

        func makeConfig(_ displayName: String?) -> Key2TextConfig {
            Key2TextConfig(
                encLen: 160,
                cacheLen: 96,
                decLayers: 6,
                nHeads: 6,
                dModel: 384,
                outVocabSize: 12_288,
                variant: "int4_mixed",
                displayName: displayName
            )
        }

        // Normal name with surrounding whitespace is trimmed and adopted.
        let trimmedLabel = SettingsModel.formatKey2TextModelLabel(
            folderName: "key2text-l2c",
            config: makeConfig("  v2.4 實驗版  "),
            modifiedAt: baseDate,
            timeZone: Self.utc
        )
        #expect(trimmedLabel == "2026-12-22 · v2.4 實驗版（詞表 \(vocab)）")

        // Exactly 64 Swift Characters is accepted (even with outer spaces trimmed away).
        let exact64 = String(repeating: "a", count: 64)
        let exact64Label = SettingsModel.formatKey2TextModelLabel(
            folderName: "key2text-64",
            config: makeConfig("  \(exact64)  "),
            modifiedAt: baseDate,
            timeZone: Self.utc
        )
        #expect(exact64Label == "2026-12-22 · \(exact64)（詞表 \(vocab)）")

        // 65 Swift Characters exceeds the cap and falls back to the folder name.
        let over65 = String(repeating: "a", count: 65)
        let over65Label = SettingsModel.formatKey2TextModelLabel(
            folderName: "key2text-65",
            config: makeConfig(over65),
            modifiedAt: baseDate,
            timeZone: Self.utc
        )
        #expect(over65Label == "2026-12-22 · key2text-65（詞表 \(vocab)）")

        // Embedded newlines, tabs, and control characters fall back to the folder name.
        for bad in ["line1\nline2", "line1\rline2", "col1\tcol2", "bell\u{0007}name", "sep\u{2028}name"] {
            let label = SettingsModel.formatKey2TextModelLabel(
                folderName: "key2text-safe",
                config: makeConfig(bad),
                modifiedAt: baseDate,
                timeZone: Self.utc
            )
            #expect(label == "2026-12-22 · key2text-safe（詞表 \(vocab)）")
        }
    }

    @Test func formatsCrossYearAndTimeZoneDatesWithoutWeekOfYearDrift() {
        // 2019-12-30 UTC would become 2020-12-30 if week-of-year (YYYY) were used by mistake.
        let dec30 = Self.utcDate(2019, 12, 30)
        #expect(SettingsModel.formatShortDate(dec30, timeZone: Self.utc) == "2019-12-30")
        #expect(
            SettingsModel.formatKey2TextModelLabel(
                folderName: "key2text-2019",
                config: nil,
                modifiedAt: dec30,
                timeZone: Self.utc
            ) == "2019-12-30 · key2text-2019"
        )

        // 2020-12-31 16:30 UTC is 2020-12-31 in UTC and 2021-01-01 in UTC+8.
        let yearBoundary = Self.utcDate(2020, 12, 31, hour: 16, minute: 30)
        let utcPlus8 = TimeZone(secondsFromGMT: 8 * 3600)!
        #expect(SettingsModel.formatShortDate(yearBoundary, timeZone: Self.utc) == "2020-12-31")
        #expect(SettingsModel.formatShortDate(yearBoundary, timeZone: utcPlus8) == "2021-01-01")
        #expect(
            SettingsModel.formatKey2TextModelLabel(
                folderName: "key2text-boundary",
                config: nil,
                modifiedAt: yearBoundary,
                timeZone: Self.utc
            ) == "2020-12-31 · key2text-boundary"
        )
        #expect(
            SettingsModel.formatKey2TextModelLabel(
                folderName: "key2text-boundary",
                config: nil,
                modifiedAt: yearBoundary,
                timeZone: utcPlus8
            ) == "2021-01-01 · key2text-boundary"
        )
    }

    @MainActor
    @Test func preservesSelectionTagStoredKeyAndResolvedPathWhenDisplayNameChanges() throws {
        let fixture = Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.home) }
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }

        let folderName = "key2text-l2c"
        let modelDir = fixture.models.appendingPathComponent(folderName, isDirectory: true)
        let originalDate = Self.utcDate(2026, 12, 21)
        try fixture.makeModel(
            modelDir,
            configJSON: """
            {
              "enc_len": 160, "cache_len": 96, "dec_layers": 6, "n_heads": 6,
              "d_model": 384, "out_vocab_size": 12288, "variant": "int4_mixed",
              "display_name": "舊標籤名稱"
            }
            """,
            configModifiedAt: originalDate
        )

        let beforeOption = try #require(SettingsModel.loadKey2TextModels(home: fixture.home, timeZone: Self.utc).first)
        #expect(beforeOption.name == folderName)
        #expect(beforeOption.selection == .folder(folderName))
        #expect(beforeOption.label.contains("舊標籤名稱"))

        let model = SettingsModel(observeChanges: false, preferences: defaults)
        model.key2textModelSelection = beforeOption.selection
        #expect(defaults.string(forKey: Key2TextSettings.modelSelectionKey) == "folder:\(folderName)")
        let beforeResolved = fixture.resolve(Key2TextSettings.modelSelection(in: defaults))
        #expect(!beforeResolved.fellBack)
        #expect(beforeResolved.directory == modelDir)

        try fixture.makeModel(
            modelDir,
            configJSON: """
            {
              "enc_len": 160, "cache_len": 96, "dec_layers": 6, "n_heads": 6,
              "d_model": 384, "out_vocab_size": 12288, "variant": "int4_mixed",
              "display_name": "全新顯示名稱"
            }
            """,
            configModifiedAt: originalDate
        )

        let afterOption = try #require(SettingsModel.loadKey2TextModels(home: fixture.home, timeZone: Self.utc).first)
        #expect(afterOption.name == folderName)
        #expect(afterOption.selection == beforeOption.selection)
        #expect(afterOption.label.contains("全新顯示名稱"))

        let reopened = SettingsModel(observeChanges: false, preferences: defaults)
        #expect(reopened.key2textModelSelection == afterOption.selection)
        #expect(defaults.string(forKey: Key2TextSettings.modelSelectionKey) == "folder:\(folderName)")
        let afterResolved = fixture.resolve(reopened.key2textModelSelection)
        #expect(!afterResolved.fellBack)
        #expect(afterResolved.directory == modelDir)
    }

    @Test func comparatorOrdersNilDatesAfterKnownDatesAndNaturallyBetweenNilDates() {
        let older = Self.utcDate(2026, 12, 10)
        let newer = Self.utcDate(2026, 12, 22)

        // Known date always sorts before nil (even when the nil-date name sorts earlier alphabetically).
        #expect(Key2TextModelSelection.isOrderedBefore(
            lhs: (name: "z-known", modifiedAt: older),
            rhs: (name: "a-missing", modifiedAt: nil)
        ))
        #expect(!Key2TextModelSelection.isOrderedBefore(
            lhs: (name: "a-missing", modifiedAt: nil),
            rhs: (name: "z-known", modifiedAt: older)
        ))
        #expect(Key2TextModelSelection.isOrderedBefore(
            lhs: (name: "z-distant", modifiedAt: .distantPast),
            rhs: (name: "a-missing", modifiedAt: nil)
        ))

        // Both nil: deterministic natural ascending order and strict irreflexivity.
        #expect(Key2TextModelSelection.isOrderedBefore(
            lhs: (name: "key2text-2", modifiedAt: nil),
            rhs: (name: "key2text-10", modifiedAt: nil)
        ))
        #expect(!Key2TextModelSelection.isOrderedBefore(
            lhs: (name: "key2text-10", modifiedAt: nil),
            rhs: (name: "key2text-2", modifiedAt: nil)
        ))
        #expect(!Key2TextModelSelection.isOrderedBefore(
            lhs: (name: "key2text-a", modifiedAt: nil),
            rhs: (name: "key2text-a", modifiedAt: nil)
        ))

        // Full sort of mixed known and missing dates.
        let candidates: [(name: String, modifiedAt: Date?)] = [
            ("key2text-nil-b", nil),
            ("key2text-old", older),
            ("key2text-nil-10", nil),
            ("key2text-new", newer),
            ("key2text-nil-2", nil),
            ("key2text-nil-a", nil),
        ]
        let sortedNames = candidates.sorted { Key2TextModelSelection.isOrderedBefore(lhs: $0, rhs: $1) }.map(\.name)
        #expect(sortedNames == [
            "key2text-new",
            "key2text-old",
            "key2text-nil-2",
            "key2text-nil-10",
            "key2text-nil-a",
            "key2text-nil-b",
        ])
    }
}
#endif
