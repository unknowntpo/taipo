import Foundation
import TaipoIME

public enum OpenCCError: Error, CustomStringConvertible, Equatable {
    case missingDictionary(String)

    public var description: String {
        switch self {
        case let .missingDictionary(name):
            return "missing bundled OpenCC dictionary: \(name).tsv"
        }
    }
}

/// Pure-Swift two-stage longest-match OpenCC `s2twp` converter using bundled Apache-2.0 TSV dictionaries (Spec 030 OD1).
public struct OpenCCConverter: Sendable {
    public struct ConversionTable: Sendable {
        public let entries: [String: String]
        private let firstScalarMaxLen: [Unicode.Scalar: Int]

        public init(entries: [String: String]) {
            self.entries = entries
            var maxLens: [Unicode.Scalar: Int] = [:]
            maxLens.reserveCapacity(entries.count / 2)
            for key in entries.keys {
                guard let first = key.unicodeScalars.first else { continue }
                let len = key.unicodeScalars.count
                if let current = maxLens[first] {
                    if len > current { maxLens[first] = len }
                } else {
                    maxLens[first] = len
                }
            }
            self.firstScalarMaxLen = maxLens
        }

        public mutating func merge(tsv: String) {
            var updated = entries
            var maxLens = firstScalarMaxLen
            for lineSub in tsv.split(whereSeparator: \.isNewline) {
                let parts = lineSub.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let key = String(parts[0])
                guard !key.isEmpty else { continue }
                let valField = parts[1]
                let firstVal = valField.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? String(valField)
                updated[key] = firstVal
                if let first = key.unicodeScalars.first {
                    let len = key.unicodeScalars.count
                    if let current = maxLens[first] {
                        if len > current { maxLens[first] = len }
                    } else {
                        maxLens[first] = len
                    }
                }
            }
            self = ConversionTable(entries: updated, firstScalarMaxLen: maxLens)
        }

        private init(entries: [String: String], firstScalarMaxLen: [Unicode.Scalar: Int]) {
            self.entries = entries
            self.firstScalarMaxLen = firstScalarMaxLen
        }

        public func convert(_ text: String) -> String {
            guard !entries.isEmpty, !text.isEmpty else { return text }
            let scalars = Array(text.unicodeScalars)
            var out = String.UnicodeScalarView()
            out.reserveCapacity(scalars.count)
            var i = 0
            while i < scalars.count {
                let s = scalars[i]
                if let maxLen = firstScalarMaxLen[s] {
                    let limit = min(maxLen, scalars.count - i)
                    var matchedValue: String?
                    var matchedLen = 0
                    for len in stride(from: limit, through: 1, by: -1) {
                        let key = String(String.UnicodeScalarView(scalars[i..<(i + len)]))
                        if let mapped = entries[key] {
                            matchedValue = mapped
                            matchedLen = len
                            break
                        }
                    }
                    if let matchedValue {
                        out.append(contentsOf: matchedValue.unicodeScalars)
                        i += matchedLen
                        continue
                    }
                }
                out.append(s)
                i += 1
            }
            return String(out)
        }
    }

    public static let stage1DictionaryNames = [
        "STCharacters",
        "STPhrases_GeneratedFromRegionalPhrases",
        "STPhrases",
    ]
    public static let stage2DictionaryNames = [
        "TWVariants",
        "TWVariantsPhrases",
        "TWPhrases",
    ]

    private let stage1: ConversionTable
    private let stage2: ConversionTable

    public init(stage1: ConversionTable, stage2: ConversionTable) {
        self.stage1 = stage1
        self.stage2 = stage2
    }

    public static let empty = OpenCCConverter(
        stage1: ConversionTable(entries: [:]),
        stage2: ConversionTable(entries: [:])
    )

    /// Loaded once. A load failure is kept, not replaced by `.empty`: zh-TW output fails closed (Spec 030 Z13).
    private static let bundledResult = Result { try loadBundled() }

    public static func bundled() throws -> OpenCCConverter {
        try bundledResult.get()
    }

    public static func loadBundled(bundle: Bundle? = nil) throws -> OpenCCConverter {
        let targetBundle = bundle ?? Bundle.module
        func loadStage(_ names: [String]) throws -> ConversionTable {
            var merged: [String: String] = [:]
            for name in names {
                let url = targetBundle.url(forResource: name, withExtension: "tsv", subdirectory: "opencc")
                    ?? targetBundle.url(forResource: name, withExtension: "tsv")
                    ?? Bundle.main.url(forResource: name, withExtension: "tsv", subdirectory: "opencc")
                guard let url else {
                    throw OpenCCError.missingDictionary(name)
                }
                let text = try String(contentsOf: url, encoding: .utf8)
                for lineSub in text.split(whereSeparator: \.isNewline) {
                    let parts = lineSub.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                    guard parts.count == 2 else { continue }
                    let key = String(parts[0])
                    guard !key.isEmpty else { continue }
                    let valField = parts[1]
                    let firstVal = valField.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? String(valField)
                    merged[key] = firstVal
                }
            }
            return ConversionTable(entries: merged)
        }

        let s1 = try loadStage(stage1DictionaryNames)
        let s2 = try loadStage(stage2DictionaryNames)
        return OpenCCConverter(stage1: s1, stage2: s2)
    }

    public func convert(_ text: String, script: VoiceOutputScript) -> String {
        switch script {
        case .simplifiedCN:
            return text
        case .traditionalTW:
            guard !text.isEmpty else { return text }
            return stage2.convert(stage1.convert(text))
        }
    }
}
