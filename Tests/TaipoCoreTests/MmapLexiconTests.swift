import CryptoKit
import Foundation
@testable import TaipoCore
import XCTest

/// Verifies read-only `mmap` binary lexicons (`zh.tlex` + `en.tlex`):
/// - 100% equivalence with TSV-parsed `Lexicon` across all Chinese/English entries, scores,
///   ordering, prefix queries, single-syllable priors, character readings, and `Decoder` output.
/// - Freshness SHA-256 guard against `zh.tsv` + `en.tsv`.
/// - Releasable `sharedCharacterReadings()` cache for memory warnings.
final class MmapLexiconTests: XCTestCase {
    private static func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testFreshnessHashGuardMatchesSourceTSVs() throws {
        let lexicon = try Lexicon.bundled()
        XCTAssertTrue(lexicon.isMemoryMapped, "Lexicon.bundled() must load mmap binary .tlex files")

        let urls = try XCTUnwrap(Lexicon.bundledTSVURLs)
        let zhTSV = urls.zh
        let enTSV = urls.en

        XCTAssertEqual(
            lexicon.zhSourceSHA256Hex,
            try Self.sha256Hex(of: zhTSV),
            "zh.tlex is stale relative to zh.tsv — re-run `uv run python scripts/compile_lexicon.py`"
        )
        XCTAssertEqual(
            lexicon.enSourceSHA256Hex,
            try Self.sha256Hex(of: enTSV),
            "en.tlex is stale relative to en.tsv — re-run `uv run python scripts/compile_lexicon.py`"
        )
    }

    func testFullEquivalenceBetweenMmapAndTSV() throws {
        let mmapLex = try Lexicon.bundled()
        let tsvLex = try Lexicon.bundledFromTSV()
        XCTAssertTrue(mmapLex.isMemoryMapped)
        XCTAssertFalse(tsvLex.isMemoryMapped)

        // 1. Exhaustive Chinese key + entry + ordering + Float32 logp equivalence (all 96,889 keys).
        let urls = try XCTUnwrap(Lexicon.bundledTSVURLs)
        let zhTSV = urls.zh
        let zhData = try Data(contentsOf: zhTSV)
        var checkedZhKeys = 0
        var lastZhKey: Substring?
        for line in String(decoding: zhData, as: UTF8.self).split(separator: "\n") {
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let key = line[..<tab]
            if key == lastZhKey { continue }
            lastZhKey = key
            checkedZhKeys += 1

            let mNode = try XCTUnwrap(mmapLex.zh.node(for: key.utf8), "missing zh key in mmap: \(key)")
            let tNode = try XCTUnwrap(tsvLex.zh.node(for: key.utf8), "missing zh key in tsv: \(key)")
            XCTAssertTrue(mmapLex.zh.hasEntries(mNode))
            let mEntries = mmapLex.zh.entries(at: mNode)
            let tEntries = tsvLex.zh.entries(at: tNode)
            XCTAssertEqual(mEntries.count, tEntries.count, "entry count mismatch for zh key \(key)")
            for (m, t) in zip(mEntries, tEntries) {
                XCTAssertEqual(m.text, t.text, "text/order mismatch for zh key \(key)")
                XCTAssertEqual(m.logp, t.logp, accuracy: 1e-6, "logp mismatch for zh key \(key) text \(m.text)")
            }
        }
        XCTAssertGreaterThan(checkedZhKeys, 90_000)

        // 2. Exhaustive English word + logp equivalence (all 97,227 words).
        let enTSV = urls.en
        let enData = try Data(contentsOf: enTSV)
        var checkedEnWords = 0
        for line in String(decoding: enData, as: UTF8.self).split(separator: "\n") {
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let word = String(line[..<tab])
            checkedEnWords += 1
            XCTAssertTrue(mmapLex.containsEnglish(word), "missing en word: \(word)")
            let mNode = try XCTUnwrap(mmapLex.en.node(for: word.utf8))
            let tNode = try XCTUnwrap(tsvLex.en.node(for: word.utf8))
            let mEntry = try XCTUnwrap(mmapLex.en.firstEntry(at: mNode))
            let tEntry = try XCTUnwrap(tsvLex.en.firstEntry(at: tNode))
            XCTAssertEqual(mEntry.text, tEntry.text)
            XCTAssertEqual(mEntry.logp, tEntry.logp, accuracy: 1e-6, "logp mismatch for en word \(word)")
        }
        XCTAssertGreaterThan(checkedEnWords, 90_000)

        // Non-existent edge cases
        for absent in ["", "zzzzzz", "notaword123", "a'b'c"] {
            XCTAssertEqual(mmapLex.containsEnglish(absent), tsvLex.containsEnglish(absent))
        }
        XCTAssertFalse(mmapLex.containsChinese("不存在的詞", keys: "ji3"))
        XCTAssertTrue(mmapLex.containsChinese("我", keys: "ji3"))

        // 3. EnglishPrefixIndex equivalence across single-char, multi-char, full-word, and absent prefixes.
        let mEnIdx = mmapLex.makeEnglishPrefixIndex()
        let tEnIdx = tsvLex.makeEnglishPrefixIndex()
        XCTAssertEqual(mEnIdx.minWordLogp, tEnIdx.minWordLogp, accuracy: 1e-6)
        XCTAssertEqual(mEnIdx.maxWordLogp, tEnIdx.maxWordLogp, accuracy: 1e-6)

        let prefixes = [
            "a", "b", "c", "e", "q", "x", "z",
            "th", "he", "pr", "co", "en", "qu", "xy", "zz",
            "the", "hel", "hello", "pract", "practice", "consu", "consumer",
            "encyclop", "encyclopedia", "zzzz", "qqq", "aah", "zyz",
        ]
        for prefix in prefixes {
            let mVal = mEnIdx.maxLogp(forPrefix: prefix)
            let tVal = tEnIdx.maxLogp(forPrefix: prefix)
            if let tVal {
                let mUnwrapped = try XCTUnwrap(mVal, "missing prefix \(prefix) in mmap EnglishPrefixIndex")
                XCTAssertEqual(mUnwrapped, tVal, accuracy: 1e-6, "prefix \(prefix) maxLogp mismatch")
            } else {
                XCTAssertNil(mVal, "unexpected prefix \(prefix) in mmap EnglishPrefixIndex")
            }

            // Step-by-step byte traversal equivalence.
            var mCur: Lexicon.EnglishPrefixIndex.PrefixNode? = mEnIdx.rootNode
            var tCur: Lexicon.EnglishPrefixIndex.PrefixNode? = tEnIdx.rootNode
            for b in prefix.utf8 {
                let mStep = mCur.flatMap { mEnIdx.maxLogp(extendingNode: $0, withASCIIByte: b) }
                let tStep = tCur.flatMap { tEnIdx.maxLogp(extendingNode: $0, withASCIIByte: b) }
                if let tStep {
                    XCTAssertEqual(try XCTUnwrap(mStep), tStep, accuracy: 1e-6)
                } else {
                    XCTAssertNil(mStep)
                }
                mCur = mCur.flatMap { mEnIdx.child(of: $0, asciiByte: b) }
                tCur = tCur.flatMap { tEnIdx.child(of: $0, asciiByte: b) }
            }
        }

        // 4. Single-syllable Zhuyin prior map & single-character readings equivalence.
        let mSyllables = mmapLex.singleSyllableZhuyinMaxLogP()
        let tSyllables = tsvLex.singleSyllableZhuyinMaxLogP()
        XCTAssertEqual(mSyllables.count, tSyllables.count)
        for (k, tv) in tSyllables {
            XCTAssertEqual(try XCTUnwrap(mSyllables[k]), tv, accuracy: 1e-6, "syllable \(k)")
        }

        let mReadings = mmapLex.singleCharacterReadings()
        let tReadings = tsvLex.singleCharacterReadings()
        XCTAssertEqual(mReadings, tReadings)

        // 5. Decoder end-to-end equivalence across zh, en, mixed, fuzzy, and partial inputs.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-mmap-eq-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let mDec = try Decoder(lexicon: mmapLex, userDictionaryURL: tmpDir.appendingPathComponent("m.json"))
        let tDec = try Decoder(lexicon: tsvLex, userDictionaryURL: tmpDir.appendingPathComponent("t.json"))

        let samples = [
            "ji3",
            "su3cl3",
            "rup wu0 wu0 fu4",
            "hello",
            "helo",
            "practoce",
            "ji3su3hello",
            "5k4ek7 is",
            "su3cl3ji",
            "ji3u3ru/ ru4tj ",
        ]
        for sample in samples {
            for prev: Language? in [.zh, .en, nil] {
                let mRes = mDec.decode(sample, previousLanguage: prev, deep: true)
                let tRes = tDec.decode(sample, previousLanguage: prev, deep: true)
                XCTAssertEqual(mRes.candidates.map(\.text), tRes.candidates.map(\.text), "candidates mismatch for \(sample)")
                XCTAssertEqual(mRes.candidates.map(\.source), tRes.candidates.map(\.source), "sources mismatch for \(sample)")
                for (mc, tc) in zip(mRes.candidates, tRes.candidates) {
                    if tc.score.isFinite {
                        XCTAssertEqual(mc.score, tc.score, accuracy: 1e-4, "score mismatch for \(sample) -> \(mc.text)")
                    }
                }
            }
        }
    }

    func testReleaseCharacterReadingsCacheAllowsLazyRebuild() throws {
        let lexicon = try Lexicon.bundled()
        XCTAssertFalse(lexicon.isCharacterReadingsLoaded)
        XCTAssertEqual(lexicon.characterReadingsBuildCount, 0)

        let first = lexicon.sharedCharacterReadings()
        XCTAssertTrue(lexicon.isCharacterReadingsLoaded)
        XCTAssertEqual(lexicon.characterReadingsBuildCount, 1)
        XCTAssertFalse(first["我"]?.isEmpty ?? true)

        lexicon.releaseCharacterReadingsCache()
        XCTAssertFalse(lexicon.isCharacterReadingsLoaded)
        XCTAssertEqual(lexicon.characterReadingsBuildCount, 1)

        let second = lexicon.sharedCharacterReadings()
        XCTAssertTrue(lexicon.isCharacterReadingsLoaded)
        XCTAssertEqual(lexicon.characterReadingsBuildCount, 2)
        XCTAssertEqual(second["我"], first["我"])
    }

    func testMalformedBinaryLexiconFailsClosed() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-mmap-bad-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let bad = tmpDir.appendingPathComponent("bad.tlex")
        try Data("NOT_A_LEXICON".utf8).write(to: bad)
        let missing = tmpDir.appendingPathComponent("missing.tlex")

        XCTAssertThrowsError(try Lexicon(zhBinaryURL: bad, enBinaryURL: bad)) { err in
            XCTAssertEqual(err as? LexiconError, .malformed(bad, line: 0))
        }
        XCTAssertThrowsError(try Lexicon(zhBinaryURL: missing, enBinaryURL: missing)) { err in
            XCTAssertEqual(err as? LexiconError, .unreadable(missing))
        }
    }
}
