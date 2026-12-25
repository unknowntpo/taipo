import Foundation

/// One candidate next-token choice returned by a beam-capable decoder step (Spec 046 Behavior 3).
public struct Key2TextTokenScore: Equatable, Sendable {
    public let id: Int
    public let logProb: Double

    public init(id: Int, logProb: Double) {
        self.id = id
        self.logProb = logProb
    }
}

/// One decoded sentence candidate with its length-normalized beam score (Spec 046 Behavior 4).
public struct Key2TextCandidate: Equatable, Sendable {
    public let text: String
    public let score: Float
    /// Top-two score gaps aligned to the non-whitespace characters in `text`. Empty when unavailable.
    public let characterMargins: [Float]

    public init(text: String, score: Float, characterMargins: [Float] = []) {
        self.text = text
        self.score = score
        self.characterMargins = characterMargins
    }
}

/// Pure-Swift decoding configuration for `Key2TextConverter.convertTopK` (Spec 046 Behavior 4).
public struct Key2TextBeamOptions: Equatable, Sendable {
    /// Wu et al. GNMT length-penalty exponent: `score / ((5 + len) / 6)^alpha`.
    /// Tuned to `1.2` for short mixed-language clauses (avg ~13.5 BPE tokens) so English-preserving
    /// hypotheses are not under-compensated relative to shorter truncated beams.
    public static let defaultLengthPenaltyAlpha: Double = 1.2
    /// Spec 046: gentle log-prob bonus per preserved non-Zhuyin ASCII word typed in `keys`.
    /// Pure Chinese outputs always receive 0; prevents truncated/English-dropping beams from beating
    /// faithful mixed-language hypotheses.
    public static let defaultKeystrokeWordBonus: Double = 0.8

    public var beamSize: Int
    public var maxCandidates: Int
    public var lengthPenaltyAlpha: Double
    public var restoreASCIISpaces: Bool
    public var keystrokeWordBonus: Double
    public var collectsCharacterMargins: Bool

    public init(
        beamSize: Int = 4,
        maxCandidates: Int? = nil,
        lengthPenaltyAlpha: Double = Key2TextBeamOptions.defaultLengthPenaltyAlpha,
        restoreASCIISpaces: Bool = true,
        keystrokeWordBonus: Double = Key2TextBeamOptions.defaultKeystrokeWordBonus,
        collectsCharacterMargins: Bool = false
    ) {
        let clampedBeam = min(max(beamSize, 1), Int(Key2TextFrame.maxCandidates))
        self.beamSize = clampedBeam
        self.maxCandidates = min(max(maxCandidates ?? clampedBeam, 1), clampedBeam)
        self.lengthPenaltyAlpha = lengthPenaltyAlpha
        self.restoreASCIISpaces = restoreASCIISpaces
        self.keystrokeWordBonus = keystrokeWordBonus
        self.collectsCharacterMargins = collectsCharacterMargins
    }
}

/// One decoder pass over one encoded key sequence. The CoreML implementation lives in
/// `TaipoKey2TextCoreML`, so this target (and the IME) never links CoreML (Spec 043 Behavior 1).
///
/// Conforming types used with Beam search (`beamSize > 1`) must have value-copy semantics on their
/// KV-cache handle (e.g. a `struct` holding immutable per-step output tensors) so branching one
/// parent beam into multiple children never aliases mutable state across beams.
public protocol Key2TextDecoding {
    /// Feeds `token` at `position` and returns the best next id, never one of `Key2TextTokens.banned`.
    mutating func next(token: Int, position: Int) throws -> Int
    /// Spec 046 Behavior 3–4: feeds `token` at `position`, advances this decoder state, and returns
    /// the top `topK` non-banned `(id, logProb)` pairs sorted by descending `logProb` (ties keep lowest id).
    mutating func nextTopK(token: Int, position: Int, topK: Int) throws -> [Key2TextTokenScore]
    /// Spec 068 NR3: feeds `token` of a fixed prefix at `position`; what would come next is not read.
    /// Throws when the output has another format than `nextLogProbabilities` reads.
    mutating func feed(token: Int, position: Int) throws
    /// Spec 068 NR3: feeds `token` at `position` and returns the log probability of every output id
    /// (`-.infinity` for banned ids). Throws when the network has no such output.
    mutating func nextLogProbabilities(token: Int, position: Int) throws -> [Float]
}

public extension Key2TextDecoding {
    mutating func nextTopK(token: Int, position: Int, topK: Int) throws -> [Key2TextTokenScore] {
        guard topK > 0 else { return [] }
        let id = try next(token: token, position: position)
        return [Key2TextTokenScore(id: id, logProb: 0)]
    }
    mutating func feed(token: Int, position: Int) throws { _ = try next(token: token, position: position) }
    mutating func nextLogProbabilities(token: Int, position: Int) throws -> [Float] {
        throw Key2TextError.inferenceFailed
    }
}

/// Spec 046: optional batched decoder pass (`batchSize == 4`) that advances up to `batchSize`
/// active beams in a single CoreML prediction call. When unavailable, `Key2TextConverter` falls
/// back seamlessly to sequential `Key2TextDecoding` steps.
public protocol Key2TextBatchedDecoding {
    var batchSize: Int { get }
    /// Advances `tokens.count` active lanes (`1 ... batchSize`) at `position`.
    /// `parentIndices[i]` selects which previous-step lane provides the KV cache for lane `i`
    /// (ignored at `position == 0`, where the KV cache starts empty).
    mutating func stepBatch(
        tokens: [Int],
        parentIndices: [Int],
        position: Int,
        topK: Int
    ) throws -> [[Key2TextTokenScore]]
}

public protocol Key2TextNetwork {
    var config: Key2TextConfig { get }
    /// True when the encoder accepts Top-3 soft key embedding mixtures (`soft_key_ids` + `soft_key_probs`).
    var supportsSoftKeyMix: Bool { get }
    /// Runs the encoder once for `keyIDs` (`<bos>` … `<eos>`, at most `config.encLen` ids).
    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding
    /// Runs the encoder once for `keyIDs` with optional 1:1 aligned `softKeys` (`keyIDs.count` entries).
    func start(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> any Key2TextDecoding
    /// Optional batched beam pass (e.g. `SharedDecoderStepB4.mlmodelc`). Returns `nil` when absent.
    func startBatched(keyIDs: [Int32]) throws -> (any Key2TextBatchedDecoding)?
    /// Optional batched beam pass with optional 1:1 aligned `softKeys` (`keyIDs.count` entries).
    func startBatched(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> (any Key2TextBatchedDecoding)?
}

public extension Key2TextNetwork {
    var supportsSoftKeyMix: Bool { false }
    func start(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> any Key2TextDecoding {
        try start(keyIDs: keyIDs)
    }
    func startBatched(keyIDs: [Int32]) throws -> (any Key2TextBatchedDecoding)? { nil }
    func startBatched(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> (any Key2TextBatchedDecoding)? {
        try startBatched(keyIDs: keyIDs)
    }
}

/// Spec 043 Behavior 2–4 & Spec 046 Behavior 3–5: keys in, greedy sentence or Beam=4 Top-K out.
public struct Key2TextConverter {
    public let network: any Key2TextNetwork
    public let tokenizer: KeyTokenizer
    public let decoder: ByteLevelDecoder
    /// Key2Text v4.2 platform token sent after `<bos>` on every conversion. A no-op when the
    /// tokenizer does not declare the id (see `KeyTokenizer.domainID(for:)`).
    public var domainPrefix: Key2TextDomainPrefix

    /// Spec 051 Behavior 12: output text encoder for forced prefixes, loaded on first use.
    let outputEncoderSource: Key2TextOutputEncoderSource?
    /// Spec 051 Behavior 12: the last encoder pass of a forced-prefix decode, reused when keys match.
    let prefixPassCache = Key2TextEncoderPassCache()
    /// Spec 068 NR3: output id of every single character, built on first use.
    let characterTable = Key2TextCharacterTable()

    public var supportsSoftKeyMix: Bool { network.supportsSoftKeyMix }

    /// The encoder id actually inserted after `<bos>`, or `nil` when no platform token is sent.
    public var domainTokenID: Int32? { tokenizer.domainID(for: domainPrefix) }

    public init(network: any Key2TextNetwork, tokenizer: KeyTokenizer, decoder: ByteLevelDecoder,
                outputEncoder: ByteLevelBPEEncoder? = nil, domainPrefix: Key2TextDomainPrefix = .none) {
        self.network = network
        self.tokenizer = tokenizer
        self.decoder = decoder
        self.domainPrefix = domainPrefix
        outputEncoderSource = outputEncoder.map(Key2TextOutputEncoderSource.init(encoder:))
    }

    /// Like `init(network:tokenizer:decoder:)`; the output encoder loads from `outputTokenizerURL`
    /// the first time a forced prefix is encoded, so plain typing never pays for its tables.
    public init(network: any Key2TextNetwork, tokenizer: KeyTokenizer, decoder: ByteLevelDecoder,
                outputTokenizerURL: URL, domainPrefix: Key2TextDomainPrefix = .none) {
        self.network = network
        self.tokenizer = tokenizer
        self.decoder = decoder
        self.domainPrefix = domainPrefix
        outputEncoderSource = Key2TextOutputEncoderSource(url: outputTokenizerURL)
    }

    /// A copy of this converter that sends `domainPrefix`.
    public func withDomainPrefix(_ domainPrefix: Key2TextDomainPrefix) -> Key2TextConverter {
        var copy = self
        copy.domainPrefix = domainPrefix
        return copy
    }

    /// Encodes `keys` with optional raw-key-aligned `softKeys` into encoder `keyIDs` and
    /// strictly 1:1 aligned `[BOS] + [domain] + softKeys + [EOS]` tokenized Top-3 entries.
    /// The optional v4.2 domain token (`domainTokenID`) gets a one-hot soft-key row, like `<bos>`.
    ///
    /// Fail-safe alignment: if `softKeys` is non-nil and its length does not match `keys.count`
    /// (or `keys` contains non-ASCII scalars incompatible with byte-level tone-space stripping),
    /// falls back cleanly to `nil` (one-hot) rather than crashing or misaligning indices.
    private func encodeKeysAndSoftKeys(
        _ keys: String,
        softKeys: [Key2TextSoftKey]?
    ) throws -> (keyIDs: [Int32], encodedSoftKeys: [Key2TextEncodedSoftKey]?) {
        let config = network.config
        let validatedSoftKeys: [Key2TextSoftKey]?
        if let rawSoftKeys = softKeys, rawSoftKeys.count == keys.count, keys.utf8.count == keys.count {
            validatedSoftKeys = rawSoftKeys
        } else {
            validatedSoftKeys = nil
        }

        let normalized = Key2TextInputNormalizer.stripRedundantToneSpaces(
            keys,
            softKeys: validatedSoftKeys
        )
        let domainID = domainTokenID
        let keyIDs = try tokenizer.encode(normalized.keys, encLen: config.encLen, domainID: domainID)
        let prefixCount = domainID == nil ? 1 : 2

        guard let strippedSoftKeys = normalized.softKeys,
              strippedSoftKeys.count + prefixCount + 1 == keyIDs.count else {
            return (keyIDs, nil)
        }

        var aligned: [Key2TextEncodedSoftKey] = []
        aligned.reserveCapacity(keyIDs.count)
        aligned.append(.oneHot(id: tokenizer.bos, padID: tokenizer.pad))
        if let domainID {
            aligned.append(.oneHot(id: domainID, padID: tokenizer.pad))
        }
        for i in 0 ..< strippedSoftKeys.count {
            aligned.append(tokenizer.encodeSoftKey(strippedSoftKeys[i], fallbackID: keyIDs[i + prefixCount]))
        }
        aligned.append(.oneHot(id: tokenizer.eos, padID: tokenizer.pad))
        return (keyIDs, aligned)
    }

    /// The raw greedy model output for `keys`, before `Key2TextOutputFilter` (Spec 043 Behavior 2).
    /// Always calls `next(token:position:)` directly with zero log-softmax/beam overhead (Spec 046 KB3).
    /// `shouldCancel` is polled before the encoder pass and before every decoder step; when it returns
    /// `true` the decode stops and throws `Key2TextError.cancelled`.
    public func decodeIDs(
        _ keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        shouldCancel: () -> Bool = { false }
    ) throws -> [Int] {
        try decodeGreedy(keys, softKeys: softKeys, collectsMargins: false, shouldCancel: shouldCancel).ids
    }

    private func decodeGreedy(
        _ keys: String, softKeys: [Key2TextSoftKey]?, forcedPrefixIDs: [Int] = [],
        collectsMargins: Bool, shouldCancel: () -> Bool
    ) throws -> DecodedBeam {
        // Item #157: some CoreML objects are autoreleased outside the per-step pools (the exact
        // objects were not isolated; candidates are the encoder inputs and the zeroed KV cache
        // from `start`). Without this pool, a caller whose
        // thread never drains kept about 0.6 MiB per greedy decode and 17 MiB per Beam=2 decode
        // (`CoreMLKey2TextTests.sustainedDecodeMemoryStability`).
        try autoreleasepool {
            let config = network.config
            let (keyIDs, alignedSoftKeys) = try encodeKeysAndSoftKeys(keys, softKeys: softKeys)
            if shouldCancel() { throw Key2TextError.cancelled }
            var pass = try forcedPrefixIDs.isEmpty
                ? network.start(keyIDs: keyIDs, softKeys: alignedSoftKeys) : cachedPrefixPass(keyIDs: keyIDs, softKeys: alignedSoftKeys)
            var output: [Int] = []
            var margins: [Float] = []
            var token = Key2TextTokens.bos
            // Position 0 holds `<bos>`; each later position holds one generated token.
            for position in 0 ..< config.cacheLen {
                if shouldCancel() { throw Key2TextError.cancelled }
                if position < forcedPrefixIDs.count {
                    _ = try pass.next(token: token, position: position)
                    token = forcedPrefixIDs[position]
                    continue
                }
                let next: Int
                if collectsMargins {
                    let scores = try pass.nextTopK(token: token, position: position, topK: 2)
                    guard let first = scores.first else { throw Key2TextError.inferenceFailed }
                    next = first.id
                    if next != Key2TextTokens.eos { margins.append(Self.stepMargin(scores)) }
                } else {
                    next = try pass.next(token: token, position: position)
                }
                if next == Key2TextTokens.eos { break }
                output.append(next)
                token = next
            }
            return DecodedBeam(ids: output, score: 0, margins: margins)
        }
    }

    // MARK: - Spec 051 Behavior 12: prefix-constrained re-decoding

    /// The model-native form of a shown prefix: spaces next to a CJK character are dropped, because
    /// the model writes `我要meeting` where the panel shows `我要 meeting`. `nil` when the prefix is
    /// empty or still has a space between ASCII words (the model's own spacing there is unknown).
    public static func modelNativePrefix(_ text: String) -> String? {
        let chars = Array(text)
        var out = ""
        for (i, ch) in chars.enumerated() where !ch.isWhitespace {
            if i > 0, chars[i - 1].isWhitespace {
                var j = i - 1
                while j > 0, chars[j - 1].isWhitespace { j -= 1 }
                let before = j > 0 ? chars[j - 1] : nil
                if let before, !Self.isCJKCharacter(before), !Self.isCJKCharacter(ch) { return nil }
            }
            out.append(ch)
        }
        return out.isEmpty ? nil : out
    }

    public static func isCJKCharacter(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3000...0x303F, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2FA1F: true
            default: false
            }
        }
    }

    /// Output token ids of a forced prefix. `nil` when no output encoder is available, the prefix is
    /// empty, a piece has no vocabulary entry, an id is special, the ids do not decode back to the
    /// same text, or the prefix leaves no room to generate.
    public func encodeForcedPrefix(_ text: String) -> [Int]? {
        guard let native = Self.modelNativePrefix(text),
              let encoder = outputEncoderSource?.encoder,
              let ids = encoder.encode(native),
              ids.count < network.config.cacheLen - 1,
              !ids.contains(where: { $0 == Key2TextTokens.eos || Key2TextTokens.banned.contains($0) }),
              decoder.decode(ids) == native else { return nil }
        return ids
    }

    /// Spec 051 Behavior 12: greedy decoding with `forcedPrefixIDs` fed step by step after `<bos>`,
    /// so the KV cache holds the user's chosen prefix. Returns only the generated ids after the
    /// prefix. The encoder pass is reused when `keys` and `softKeys` match the previous call.
    public func decodeContinuationIDs(
        _ keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        forcedPrefixIDs: [Int],
        shouldCancel: () -> Bool = { false }
    ) throws -> [Int] {
        guard !forcedPrefixIDs.isEmpty, forcedPrefixIDs.count < network.config.cacheLen - 1 else { return [] }
        return try decodeGreedy(keys, softKeys: softKeys, forcedPrefixIDs: forcedPrefixIDs,
                                collectsMargins: false, shouldCancel: shouldCancel).ids
    }

    private func cachedPrefixPass(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> any Key2TextDecoding {
        if let cached = prefixPassCache.pass(keyIDs: keyIDs, softKeys: softKeys) { return cached }
        let started = try network.start(keyIDs: keyIDs, softKeys: softKeys)
        prefixPassCache.store(keyIDs: keyIDs, softKeys: softKeys, pass: started)
        return started
    }

    /// Spec 051 Behavior 12: runs the encoder for `keys` now and loads the output encoder, so the
    /// first forced-prefix decode after a panel opens only pays for decoder steps.
    public func prepareForcedPrefix(keys: String, softKeys: [Key2TextSoftKey]? = nil) throws {
        try autoreleasepool {
            guard !keys.isEmpty, outputEncoderSource?.encoder != nil else { return }
            let (keyIDs, alignedSoftKeys) = try encodeKeysAndSoftKeys(keys, softKeys: softKeys)
            _ = try cachedPrefixPass(keyIDs: keyIDs, softKeys: alignedSoftKeys)
        }
    }

    /// Spec 065 Behavior 10: drops the encoder pass of the last keys. The tables hold no text of the user and stay.
    public func forgetLastKeys() { prefixPassCache.clear() }

    /// Spec 051 Behavior 12: drops the cached encoder pass and the lazily loaded output encoder
    /// tables (an encoder passed to `init` stays). Called when the segment panel closes.
    public func releaseForcedPrefixResources() {
        prefixPassCache.clear()
        outputEncoderSource?.unload()
        characterTable.unload()
    }

    /// Spec 051 Behavior 12: the sentence for `keys` that starts with `forcedPrefixText`.
    /// `nil` when the prefix cannot be encoded cleanly or the model adds nothing after it.
    public func convertWithForcedPrefix(
        keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        forcedPrefixText: String,
        shouldCancel: () -> Bool = { false }
    ) throws -> Key2TextPrefixedSentence? {
        try autoreleasepool {
            guard !keys.isEmpty, let prefixIDs = encodeForcedPrefix(forcedPrefixText) else { return nil }
            let ids = try decodeContinuationIDs(keys, softKeys: softKeys, forcedPrefixIDs: prefixIDs,
                                                shouldCancel: shouldCancel)
            var suffix = decoder.decode(ids).trimmingCharacters(in: .whitespacesAndNewlines)
            suffix = Key2TextOutputFilter.restoreASCIISpaces(suffix, keys: keys)
            guard !suffix.isEmpty, !suffix.contains("\u{FFFD}") else { return nil }
            return Key2TextPrefixedSentence(prefix: forcedPrefixText, suffix: suffix)
        }
    }

    // MARK: - Spec 062: prefix-forced re-decoding with Beam=1 or Beam=2

    /// Spec 062: true when `softKeys` survive alignment for `keys` (the model receives the
    /// soft-key mix), false when `encodeKeysAndSoftKeys` would silently fall back to one-hot keys.
    public func softKeysAlign(keys: String, softKeys: [Key2TextSoftKey]) -> Bool {
        guard network.supportsSoftKeyMix, let result = try? encodeKeysAndSoftKeys(keys, softKeys: softKeys) else { return false }
        return result.encodedSoftKeys != nil
    }

    /// Spec 062 Behavior 4: the encoder runs once on the full `keys` (with `softKeys`), the first
    /// decoder steps are forced to `forcedPrefixText`'s output ids, and Key2Text continues freely to
    /// `<eos>`. `beamSize == 1` is the Spec 051 greedy continuation; `beamSize == 2` runs the sequential
    /// beam loop seeded with the forced prefix. Every returned text starts with `forcedPrefixText`.
    /// `nil` when the prefix cannot be encoded (out-of-vocabulary piece, round-trip mismatch, too long)
    /// or no beam adds a valid suffix.
    public func decodeWithForcedPrefix(
        keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        forcedPrefixText: String,
        beamSize: Int = 1,
        lengthPenaltyAlpha: Double = Key2TextBeamOptions().lengthPenaltyAlpha,
        collectsCharacterMargins: Bool = false,
        shouldCancel: () -> Bool = { false }
    ) throws -> Key2TextForcedPrefixResult? {
        let startNs = DispatchTime.now().uptimeNanoseconds
        return try autoreleasepool {
            guard !keys.isEmpty, let prefixIDs = encodeForcedPrefix(forcedPrefixText) else { return nil }
            let beams: [DecodedBeam]
            if beamSize <= 1 {
                beams = [try decodeGreedy(keys, softKeys: softKeys, forcedPrefixIDs: prefixIDs,
                                          collectsMargins: collectsCharacterMargins, shouldCancel: shouldCancel)]
            } else {
                beams = try decodeForcedPrefixBeam(keys, softKeys: softKeys, forcedPrefixIDs: prefixIDs,
                                                   beamSize: min(beamSize, 4), alpha: lengthPenaltyAlpha,
                                                   collectsMargins: collectsCharacterMargins, shouldCancel: shouldCancel)
            }
            var suffixes: [String] = []
            var scoredSuffixes: [Key2TextCandidate] = []
            for beam in beams {
                let raw = decoder.decode(beam.ids)
                let suffix = Self.forcedSuffix(prefix: forcedPrefixText, raw: raw, keys: keys)
                guard !suffix.trimmingCharacters(in: .whitespaces).isEmpty, !suffix.contains("\u{FFFD}"),
                      !suffixes.contains(suffix) else { continue }
                suffixes.append(suffix)
                if collectsCharacterMargins {
                    let margins = decoder.characterMargins(for: beam.ids, margins: beam.margins, raw: raw, shown: suffix)
                    scoredSuffixes.append(Key2TextCandidate(text: suffix, score: Float(beam.score), characterMargins: margins))
                }
            }
            guard !suffixes.isEmpty else { return nil }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000
            return Key2TextForcedPrefixResult(prefix: forcedPrefixText, prefixTokenIDs: prefixIDs,
                                              suffixes: suffixes, elapsedMs: elapsed, scoredSuffixes: scoredSuffixes)
        }
    }

    /// Spec 068 NR3: how likely each character is to come next, after `forcedPrefixText` (empty at the
    /// start of a sentence), for `keys` as typed. One encoder pass (reused when `keys` and `softKeys` did
    /// not change) and one decoder step per prefix token plus one. All characters come from the same pass,
    /// so their numbers are comparable. `nil` when the prefix cannot be encoded.
    public func nextCharacters(
        keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        forcedPrefixText: String,
        shouldCancel: () -> Bool = { false }
    ) throws -> Key2TextNextCharacters? {
        try autoreleasepool {
            let isStart = forcedPrefixText.allSatisfy(\.isWhitespace)
            guard !keys.isEmpty, let prefixIDs = isStart ? [] : encodeForcedPrefix(forcedPrefixText) else { return nil }
            let (keyIDs, alignedSoftKeys) = try encodeKeysAndSoftKeys(keys, softKeys: softKeys)
            if shouldCancel() { throw Key2TextError.cancelled }
            var pass = try cachedPrefixPass(keyIDs: keyIDs, softKeys: alignedSoftKeys)
            var token = Key2TextTokens.bos
            for (position, id) in prefixIDs.enumerated() {
                if shouldCancel() { throw Key2TextError.cancelled }
                try pass.feed(token: token, position: position)
                token = id
            }
            if shouldCancel() { throw Key2TextError.cancelled }
            return Key2TextNextCharacters(
                logProbabilities: try pass.nextLogProbabilities(token: token, position: prefixIDs.count),
                ids: characterTable.ids(decoder: decoder, vocab: network.config.outVocabSize))
        }
    }

    /// Spec 062 SP7: the continuation after `prefix`, with the spaces of the whole sentence kept.
    /// Spaces are restored on `prefix + raw` (the keys are the whole sentence's keys), then the
    /// prefix is cut off. A space between the prefix and the suffix stays as one leading space
    /// (`taipo` + ` 一下`), unless it sits between two CJK characters (Item #188).
    static func forcedSuffix(prefix: String, raw: String, keys: String) -> String {
        let full = Key2TextOutputFilter.collapseInterCJKSpaces(
            Key2TextOutputFilter.restoreASCIISpaces(prefix + raw, keys: keys))
        var suffix: Substring
        if full.hasPrefix(prefix) {
            suffix = full.dropFirst(prefix.count)
        } else {
            suffix = Substring(Key2TextOutputFilter.restoreASCIISpaces(raw, keys: keys))
        }
        while let last = suffix.last, last.isWhitespace { suffix.removeLast() }
        let lead = suffix.prefix(while: \.isWhitespace)
        let body = suffix.dropFirst(lead.count)
        guard !body.isEmpty else { return "" }
        // A leading space after a prefix that already ends with a space, or after a CJK character
        // in front of a CJK character, is dropped.
        let keepSpace = !lead.isEmpty && !(prefix.last?.isWhitespace ?? true)
            && !(prefix.last.map(isCJKCharacter) == true && body.first.map(isCJKCharacter) == true)
        return (keepSpace ? " " : "") + body
    }

    /// Spec 062: one batch=1 pass is fed `<bos>, f[0] … f[N-2]` at positions `0..<N`
    /// (outputs discarded), then the sequential beam loop starts at position `N` from that pass with
    /// the hypothesis seeded as `tokens = forcedPrefixIDs` (so its first input is `f[N-1]`). The
    /// length penalty therefore counts the N prefix tokens too; that is the same for all hypotheses.
    /// Returns the generated ids after the prefix, best first.
    private func decodeForcedPrefixBeam(
        _ keys: String,
        softKeys: [Key2TextSoftKey]?,
        forcedPrefixIDs: [Int],
        beamSize: Int,
        alpha: Double,
        collectsMargins: Bool,
        shouldCancel: () -> Bool
    ) throws -> [DecodedBeam] {
        let config = network.config
        guard !forcedPrefixIDs.isEmpty, forcedPrefixIDs.count < config.cacheLen - 1 else { return [] }
        let (keyIDs, alignedSoftKeys) = try encodeKeysAndSoftKeys(keys, softKeys: softKeys)
        if shouldCancel() { throw Key2TextError.cancelled }
        var pass = try cachedPrefixPass(keyIDs: keyIDs, softKeys: alignedSoftKeys)
        var token = Key2TextTokens.bos
        for position in 0 ..< forcedPrefixIDs.count {
            if shouldCancel() { throw Key2TextError.cancelled }
            _ = try pass.next(token: token, position: position)
            token = forcedPrefixIDs[position]
        }
        let beams = try runSequentialBeam(
            initial: BeamHypothesis(tokens: forcedPrefixIDs, sumLogProb: 0, state: pass),
            startPosition: forcedPrefixIDs.count,
            config: config, beamSize: beamSize, alpha: alpha, collectsMargins: collectsMargins,
            shouldCancel: shouldCancel)
        return beams.map { DecodedBeam(ids: Array($0.ids.dropFirst(forcedPrefixIDs.count)), score: $0.score, margins: $0.margins) }
    }

    /// Spec 046 Behavior 4 & FB3: pure-Swift Beam search (`beamSize` 1...4) with length normalization,
    /// early stopping, optional batched decoding with runtime sequential fallback, and per-step
    /// cooperative cancellation (`shouldCancel`). `beamSize == 1` delegates directly to greedy `decodeIDs`.
    public func decodeBeamIDs(
        _ keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        options: Key2TextBeamOptions = Key2TextBeamOptions(),
        shouldCancel: () -> Bool = { false }
    ) throws -> [(ids: [Int], score: Double)] {
        try decodeBeams(keys, softKeys: softKeys, options: options, shouldCancel: shouldCancel).map { ($0.ids, $0.score) }
    }

    private func decodeBeams(
        _ keys: String, softKeys: [Key2TextSoftKey]?, options: Key2TextBeamOptions, shouldCancel: () -> Bool
    ) throws -> [DecodedBeam] {
        if options.beamSize <= 1 {
            return [try decodeGreedy(keys, softKeys: softKeys, collectsMargins: options.collectsCharacterMargins,
                                     shouldCancel: shouldCancel)]
        }

        if shouldCancel() { throw Key2TextError.cancelled }
        // Item #157: same reason as `decodeIDs`.
        return try autoreleasepool {
            try decodeBeamIDsPooled(keys, softKeys: softKeys, options: options, shouldCancel: shouldCancel)
        }
    }

    private func decodeBeamIDsPooled(
        _ keys: String,
        softKeys: [Key2TextSoftKey]?,
        options: Key2TextBeamOptions,
        shouldCancel: () -> Bool
    ) throws -> [DecodedBeam] {
        let config = network.config
        let (keyIDs, alignedSoftKeys) = try encodeKeysAndSoftKeys(keys, softKeys: softKeys)
        let beamSize = options.beamSize
        let alpha = options.lengthPenaltyAlpha

        // Runtime fallback (Spec 046 KB18): if batched decoding fails with a non-cancellation error,
        // fall back cleanly to sequential `batch=1` decoding instead of failing the conversion.
        do {
            if var batched = try network.startBatched(keyIDs: keyIDs, softKeys: alignedSoftKeys),
               beamSize <= batched.batchSize {
                return try decodeBeamIDsBatched(
                    batched: &batched,
                    config: config,
                    beamSize: beamSize,
                    alpha: alpha,
                    collectsMargins: options.collectsCharacterMargins,
                    shouldCancel: shouldCancel
                )
            }
        } catch Key2TextError.cancelled {
            throw Key2TextError.cancelled
        } catch {
            // Fall through to sequential batch=1 path.
        }

        return try decodeBeamIDsSequential(
            keyIDs: keyIDs,
            softKeys: alignedSoftKeys,
            config: config,
            beamSize: beamSize,
            alpha: alpha,
            collectsMargins: options.collectsCharacterMargins,
            shouldCancel: shouldCancel
        )
    }

    private struct DecodedBeam {
        let ids: [Int]
        let score: Double
        let margins: [Float]
    }

    private struct BeamHypothesis<State> {
        let tokens: [Int]
        let sumLogProb: Double
        let state: State
        var margins: [Float] = []
        var lastToken: Int { tokens.last ?? Key2TextTokens.bos }
    }

    private struct FinishedBeam {
        let tokens: [Int]
        let score: Double
        let margins: [Float]
    }

    private struct BeamExpansion<State> {
        let tokens: [Int]
        let sumLogProb: Double
        let normScore: Double
        let finished: Bool
        let state: State?
        let margins: [Float]
    }

    private static func stepMargin(_ scores: [Key2TextTokenScore]) -> Float {
        guard scores.count >= 2 else { return .infinity }
        return Float(scores[0].logProb - scores[1].logProb)
    }

    private static func normalizedScore(_ sumLogProb: Double, length: Int, alpha: Double) -> Double {
        guard alpha != 0 else { return sumLogProb }
        let penalty = pow((5.0 + Double(max(1, length))) / 6.0, alpha)
        return sumLogProb / penalty
    }

    /// Shared step ranking, `<eos>` admission (`rank < beamSize`), and HF-style length-normalized
    /// early-stopping heuristic used identically by both sequential and batched Beam loops.
    private static func advanceBeamStep<State>(
        expansions: inout [BeamExpansion<State>],
        completed: inout [FinishedBeam],
        beamSize: Int,
        position: Int,
        alpha: Double
    ) -> (nextActive: [BeamHypothesis<State>], shouldStop: Bool) {
        guard !expansions.isEmpty else { return ([], true) }

        // At step `position`, every expansion has summed exactly `position + 1` log-probabilities,
        // so `sumLogProb` is directly comparable across finished and active hypotheses.
        expansions.sort { lhs, rhs in
            if lhs.sumLogProb != rhs.sumLogProb { return lhs.sumLogProb > rhs.sumLogProb }
            if lhs.finished != rhs.finished { return lhs.finished && !rhs.finished }
            return lhs.tokens.lexicographicallyPrecedes(rhs.tokens)
        }

        var nextActive: [BeamHypothesis<State>] = []
        nextActive.reserveCapacity(beamSize)
        for (rank, item) in expansions.prefix(beamSize * 2).enumerated() {
            if item.finished {
                // Only admit `<eos>` hypotheses ranking within the top `beamSize` of this step
                // so low-probability truncations never enter `completed` or trigger early stopping.
                if rank < beamSize {
                    completed.append(FinishedBeam(tokens: item.tokens, score: item.normScore, margins: item.margins))
                }
            } else if nextActive.count < beamSize, let state = item.state {
                nextActive.append(BeamHypothesis(tokens: item.tokens, sumLogProb: item.sumLogProb, state: state, margins: item.margins))
            }
        }

        // Standard HF-style length-normalized early-stopping heuristic: once `beamSize` hypotheses
        // have emitted `<eos>`, stop when the highest-probability active beam evaluated at the next
        // step (`position + 2`) does not beat the `beamSize`-th best completed score.
        if completed.count >= beamSize {
            completed.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.tokens.lexicographicallyPrecedes(rhs.tokens)
            }
            if completed.count > beamSize { completed.removeLast(completed.count - beamSize) }
            if let bestActive = nextActive.first {
                let heuristic = normalizedScore(
                    bestActive.sumLogProb,
                    length: max(bestActive.tokens.count + 1, position + 2),
                    alpha: alpha
                )
                if heuristic <= completed[beamSize - 1].score {
                    return (nextActive, true)
                }
            } else {
                return ([], true)
            }
        }
        return (nextActive, false)
    }

    private static func finalizeBeams<State>(
        active: [BeamHypothesis<State>],
        completed: inout [FinishedBeam],
        beamSize: Int,
        alpha: Double
    ) -> [DecodedBeam] {
        if completed.count < beamSize {
            for beam in active {
                completed.append(FinishedBeam(
                    tokens: beam.tokens,
                    score: normalizedScore(beam.sumLogProb, length: beam.tokens.count, alpha: alpha),
                    margins: beam.margins
                ))
            }
        }
        completed.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.tokens.lexicographicallyPrecedes(rhs.tokens)
        }
        return completed.map { DecodedBeam(ids: $0.tokens, score: $0.score, margins: $0.margins) }
    }

    private func decodeBeamIDsSequential(
        keyIDs: [Int32],
        softKeys: [Key2TextEncodedSoftKey]?,
        config: Key2TextConfig,
        beamSize: Int,
        alpha: Double,
        collectsMargins: Bool = false,
        shouldCancel: () -> Bool
    ) throws -> [DecodedBeam] {
        if shouldCancel() { throw Key2TextError.cancelled }
        let initialPass = try network.start(keyIDs: keyIDs, softKeys: softKeys)
        return try runSequentialBeam(
            initial: BeamHypothesis(tokens: [], sumLogProb: 0.0, state: initialPass),
            startPosition: 0, config: config, beamSize: beamSize, alpha: alpha, collectsMargins: collectsMargins, shouldCancel: shouldCancel)
    }

    /// The sequential batch=1 beam loop from `startPosition`; `initial.lastToken` is the first input.
    private func runSequentialBeam(
        initial: BeamHypothesis<any Key2TextDecoding>,
        startPosition: Int,
        config: Key2TextConfig,
        beamSize: Int,
        alpha: Double,
        collectsMargins: Bool = false,
        shouldCancel: () -> Bool
    ) throws -> [DecodedBeam] {
        var active: [BeamHypothesis<any Key2TextDecoding>] = [initial]
        var completed: [FinishedBeam] = []
        completed.reserveCapacity(beamSize * 2)

        for position in startPosition ..< config.cacheLen {
            if shouldCancel() { throw Key2TextError.cancelled }
            guard !active.isEmpty else { break }

            let expandK = min(config.outVocabSize, beamSize * 2)
            var expansions: [BeamExpansion<any Key2TextDecoding>] = []
            expansions.reserveCapacity(active.count * expandK)

            for beam in active {
                if shouldCancel() { throw Key2TextError.cancelled }
                var nextPass = beam.state
                let topTokens = try nextPass.nextTopK(token: beam.lastToken, position: position, topK: expandK)
                let margins = collectsMargins ? beam.margins + [Self.stepMargin(topTokens)] : []
                for entry in topTokens {
                    let nextSum = beam.sumLogProb + entry.logProb
                    if entry.id == Key2TextTokens.eos {
                        expansions.append(BeamExpansion(
                            tokens: beam.tokens,
                            sumLogProb: nextSum,
                            normScore: Self.normalizedScore(nextSum, length: beam.tokens.count + 1, alpha: alpha),
                            finished: true,
                            state: nil,
                            margins: beam.margins
                        ))
                    } else {
                        var nextTokens = beam.tokens
                        nextTokens.append(entry.id)
                        expansions.append(BeamExpansion(
                            tokens: nextTokens,
                            sumLogProb: nextSum,
                            normScore: Self.normalizedScore(nextSum, length: nextTokens.count, alpha: alpha),
                            finished: false,
                            state: nextPass,
                            margins: margins
                        ))
                    }
                }
            }

            let step = Self.advanceBeamStep(
                expansions: &expansions,
                completed: &completed,
                beamSize: beamSize,
                position: position,
                alpha: alpha
            )
            active = step.nextActive
            if step.shouldStop { break }
        }

        return Self.finalizeBeams(active: active, completed: &completed, beamSize: beamSize, alpha: alpha)
    }

    private func decodeBeamIDsBatched(
        batched: inout any Key2TextBatchedDecoding,
        config: Key2TextConfig,
        beamSize: Int,
        alpha: Double,
        collectsMargins: Bool = false,
        shouldCancel: () -> Bool
    ) throws -> [DecodedBeam] {
        var active: [BeamHypothesis<Int>] = [BeamHypothesis(tokens: [], sumLogProb: 0.0, state: 0)]
        var completed: [FinishedBeam] = []
        completed.reserveCapacity(beamSize * 2)

        for position in 0 ..< config.cacheLen {
            if shouldCancel() { throw Key2TextError.cancelled }
            guard !active.isEmpty else { break }

            let expandK = min(config.outVocabSize, beamSize * 2)
            let batchTopTokens = try batched.stepBatch(
                tokens: active.map(\.lastToken),
                parentIndices: active.map(\.state),
                position: position,
                topK: expandK
            )
            guard batchTopTokens.count == active.count else { throw Key2TextError.inferenceFailed }

            var expansions: [BeamExpansion<Int>] = []
            expansions.reserveCapacity(active.count * expandK)
            for (lane, beam) in active.enumerated() {
                let scores = batchTopTokens[lane]
                let margins = collectsMargins ? beam.margins + [Self.stepMargin(scores)] : []
                for entry in scores {
                    let nextSum = beam.sumLogProb + entry.logProb
                    if entry.id == Key2TextTokens.eos {
                        expansions.append(BeamExpansion(
                            tokens: beam.tokens,
                            sumLogProb: nextSum,
                            normScore: Self.normalizedScore(nextSum, length: beam.tokens.count + 1, alpha: alpha),
                            finished: true,
                            state: nil,
                            margins: beam.margins
                        ))
                    } else {
                        var nextTokens = beam.tokens
                        nextTokens.append(entry.id)
                        expansions.append(BeamExpansion(
                            tokens: nextTokens,
                            sumLogProb: nextSum,
                            normScore: Self.normalizedScore(nextSum, length: nextTokens.count, alpha: alpha),
                            finished: false,
                            state: lane,
                            margins: margins
                        ))
                    }
                }
            }

            let step = Self.advanceBeamStep(
                expansions: &expansions,
                completed: &completed,
                beamSize: beamSize,
                position: position,
                alpha: alpha
            )
            active = step.nextActive
            if step.shouldStop { break }
        }

        return Self.finalizeBeams(active: active, completed: &completed, beamSize: beamSize, alpha: alpha)
    }

    /// The whole sentence runs inside one `autoreleasepool` (Spec 043 Behavior 6); only a Swift string leaves it.
    public func convert(
        _ keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        restoreASCIISpaces: Bool = true
    ) throws -> String {
        try autoreleasepool {
            Key2TextOutputFilter.apply(
                decoder.decode(try decodeIDs(keys, softKeys: softKeys)),
                keys: keys,
                restoreASCIISpaces: restoreASCIISpaces
            )
        }
    }

    /// Spec 046 Behavior 4 & FB3: decodes up to `options.maxCandidates` deduplicated non-empty
    /// candidates inside one `autoreleasepool`, applying `Key2TextOutputFilter` before deduplication
    /// and keystroke-faithful ASCII word reranking.
    public func convertTopK(
        _ keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        options: Key2TextBeamOptions = Key2TextBeamOptions(),
        shouldCancel: () -> Bool = { false }
    ) throws -> [Key2TextCandidate] {
        try autoreleasepool {
            let beams = try decodeBeams(keys, softKeys: softKeys, options: options, shouldCancel: shouldCancel)
            var result: [Key2TextCandidate] = []
            var seen: Set<String> = []
            result.reserveCapacity(beams.count)
            for beam in beams {
                let raw = decoder.decode(beam.ids)
                let text = Key2TextOutputFilter.apply(raw, keys: keys, restoreASCIISpaces: options.restoreASCIISpaces)
                guard !text.isEmpty, seen.insert(text).inserted else { continue }
                let margins = decoder.characterMargins(for: beam.ids, margins: beam.margins, raw: raw, shown: text)
                result.append(Key2TextCandidate(text: text, score: Float(beam.score), characterMargins: margins))
            }
            if options.keystrokeWordBonus > 0, result.count > 1 {
                result = Key2TextOutputFilter.rerankByKeystrokeCoverage(
                    result,
                    keys: keys,
                    bonusPerWord: options.keystrokeWordBonus
                )
            }
            if result.count > options.maxCandidates {
                result.removeLast(result.count - options.maxCandidates)
            }
            return result
        }
    }

    public func convertTopK(
        _ keys: String,
        softKeys: [Key2TextSoftKey]? = nil,
        beamSize: Int,
        lengthPenaltyAlpha: Double = Key2TextBeamOptions.defaultLengthPenaltyAlpha,
        restoreASCIISpaces: Bool = true,
        shouldCancel: () -> Bool = { false }
    ) throws -> [Key2TextCandidate] {
        try convertTopK(
            keys,
            softKeys: softKeys,
            options: Key2TextBeamOptions(
                beamSize: beamSize,
                maxCandidates: beamSize,
                lengthPenaltyAlpha: lengthPenaltyAlpha,
                restoreASCIISpaces: restoreASCIISpaces
            ),
            shouldCancel: shouldCancel
        )
    }
}

/// Spec 043 Behavior 4 + Spec 046 Behavior 5.
public enum Key2TextOutputFilter {
    /// Early weights sometimes start a sentence with a list-marker artifact `- `.
    /// Remove this rule once no shipped weights produce it.
    public static let phase1ListMarker = "- "

    public static func apply(_ text: String, keys: String, restoreASCIISpaces: Bool = true) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keys.hasPrefix("-"), out.hasPrefix(phase1ListMarker) {
            out = String(out.dropFirst(phase1ListMarker.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if restoreASCIISpaces {
            out = Self.restoreASCIISpaces(out, keys: keys)
        }
        return Self.collapseInterCJKSpaces(out)
    }

    /// Item #188: removes ASCII space runs that sit directly between two CJK Unified Ideographs
    /// (U+4E00–U+9FFF), so `我 覺得` becomes `我覺得`. A Dachen Space is a tone key, never a
    /// typed gap between two characters. Spaces next to ASCII, digits or punctuation stay
    /// (`我用 npm 裝套件`, `- 測試`, `2. 測試`).
    public static func collapseInterCJKSpaces(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.contains(" ") else { return text }
        func isCJK(_ s: Unicode.Scalar) -> Bool { (0x4E00 ... 0x9FFF).contains(s.value) }
        var out = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            if scalars[i] == " ", let last = out.last, isCJK(last) {
                var j = i
                while j < scalars.count, scalars[j] == " " { j += 1 }
                if j < scalars.count, isCJK(scalars[j]) {
                    i = j
                    continue
                }
            }
            out.append(scalars[i])
            i += 1
        }
        return String(out)
    }

    private static func isHan(_ c: Character) -> Bool {
        c.unicodeScalars.count == 1 && (0x4E00 ... 0x9FFF).contains(c.unicodeScalars.first!.value)
    }

    /// Spec 084 Behavior 1: letters, digits and `'` between two letters, with two or more letters, one of them
    /// lowercase (`bug`, `iPhone`, `gpt4`, `don't`). Not `T`, `3C`, `SIM`, `node.js`.
    public static func isEnglishWord(_ run: String) -> Bool {
        let chars = Array(run)
        func isLetter(_ i: Int) -> Bool { chars.indices.contains(i) && chars[i].isASCII && chars[i].isLetter }
        return chars.indices.allSatisfy { i in
            isLetter(i) || chars[i].isASCII && chars[i].isNumber || chars[i] == "'" && isLetter(i - 1) && isLetter(i + 1)
        } && chars.indices.filter(isLetter).count >= 2 && chars.contains(where: \.isLowercase)
    }

    /// Spec 084 Behavior 4: a Space right before `keys[start]` is a gap the user typed when it stands after a tone key or
    /// another Space; else it is the first tone.
    private static func hasGap(before start: Int, in keys: [UInt8]) -> Bool {
        start >= 2 && keys[start - 1] == 0x20 && " 3467".utf8.contains(keys[start - 2])
    }

    /// Spec 084 Behavior 4: `run` stands once in `keys`, with a gap next to it. `before`: the keys typed before `keys`.
    private static func hasTypedGap(_ run: String, in keys: String, before: String) -> Bool {
        func lower(_ byte: UInt8) -> UInt8 { (0x41 ... 0x5A).contains(byte) ? byte + 32 : byte }
        let run = Array(run.utf8), all = Array(before.utf8) + Array(keys.utf8), first = before.utf8.count
        func places(_ same: (UInt8, UInt8) -> Bool) -> [Int] {
            guard all.count - first >= run.count else { return [] }
            return (first ... all.count - run.count).filter { all[$0 ..< $0 + run.count].elementsEqual(run, by: same) }
        }
        var found = places(==)
        if found.isEmpty { found = places { lower($0) == lower($1) } }
        guard found.count == 1, let start = found.first else { return false }
        let end = start + run.count
        return end < all.count && all[end] == 0x20 || hasGap(before: start, in: all)
    }

    /// Spec 084 Behavior 2-6, the one rule for a run inside a model text and at its start after a picked word. True: a
    /// space stands between it and a Chinese character. Nil: the rule does not say. `endsText`: nothing stands after the run.
    private static func isSpaced(_ run: String, keys: String, before: String, endsText: Bool, isSyllable: (String) -> Bool) -> Bool? {
        if hasTypedGap(run, in: keys, before: before) { return true }
        if endsText, keys.hasSuffix(run), isSyllable(run) { return nil }
        return isEnglishWord(run) ? true : nil
    }

    /// Spec 084 Behavior 2-4 (the caller decides whether to): one space between a Chinese character and an English
    /// word, or another ASCII run next to which the user typed a Space. Any other run keeps the model's spacing.
    /// So does the last typed run when `isSyllable` says that it is a syllable without its tone (`vu`, Behavior 6).
    /// `before`: the keys typed before `keys`, at least two when there are any.
    public static func spaceMixedText(_ text: String, keys: String, before: String = "",
                                      isSyllable: (String) -> Bool = { _ in false }) -> String {
        let chars = Array(text)
        guard chars.contains(where: isHan), chars.contains(where: { $0.isASCII && $0 != " " }) else { return text }
        var out = ""
        var i = 0
        while i < chars.count {
            guard chars[i].isASCII else {
                out.append(chars[i])
                i += 1
                continue
            }
            // Spaces, one run, spaces. Between two runs the second one finds no spaces before it: they are English text.
            let from = i
            while i < chars.count, chars[i] == " " { i += 1 }
            let start = i
            while i < chars.count, chars[i].isASCII, chars[i] != " " { i += 1 }
            let run = String(chars[start ..< i])
            guard !run.isEmpty else {
                out += String(chars[from ..< i])
                continue
            }
            let spaced = isSpaced(run, keys: keys, before: before, endsText: i == chars.count, isSyllable: isSyllable) == true
            out += spaced && from > 0 && isHan(chars[from - 1]) ? " " : String(chars[from ..< start])
            out += run
            var next = i
            while next < chars.count, chars[next] == " " { next += 1 }
            if next < chars.count, isHan(chars[next]) {
                out += spaced ? " " : String(chars[i ..< next])
                i = next
            }
        }
        return out
    }

    /// Spec 084 Behavior 7: whether a space stands between a Chinese word and `text`, the text of the `keys` typed after
    /// it. `before`: the keys typed before `keys`. No model text says what stands there, so false when the run may be
    /// Zhuyin still being typed (`vu` at the end of the draft), or is glued to the text after it (`T恤`). Nil: one run
    /// alone (`CPU`, `5`), or no letter or digit first; then it is as without this rule.
    public static func spaceBefore(_ text: String, keys: String, before: String, endsDraft: Bool, isSyllable: (String) -> Bool) -> Bool? {
        guard let first = text.first, first.isASCII, first.isLetter || first.isNumber else { return nil }
        let run = String(text.prefix { $0.isASCII && $0 != " " })
        let isAlone = run.count == text.count, isLast = isAlone && endsDraft
        let all = Array(before.utf8) + Array(keys.utf8)
        let start = before.utf8.count + keys.utf8.prefix { $0 == 0x20 }.count
        if hasGap(before: start, in: all) || text.dropFirst(run.count).first == " "
            || isSpaced(run, keys: keys, before: before, endsText: isLast, isSyllable: isSyllable) == true { return true }
        return isAlone && !(isLast && isSyllable(run) && run.contains(where: \.isLetter)) ? nil : false
    }

    /// Spec 084 Behavior 9: `text` without the spaces between Chinese characters and ASCII runs. Two texts with the
    /// same result are one candidate.
    public static func withoutMixedSpaces(_ text: String) -> String {
        guard text.contains(" ") else { return text }
        let chars = Array(text)
        var out = ""
        var i = 0
        while i < chars.count {
            var next = i
            while next < chars.count, chars[next] == " " { next += 1 }
            if next > i, i > 0, next < chars.count, isHan(chars[i - 1]) != isHan(chars[next]),
               chars[i - 1].isASCII || chars[next].isASCII {
                i = next
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    /// Spec 046 Behavior 5 (OD2=A): deterministic keystroke-guided ASCII space restoration.
    /// Splits unbroken ASCII runs in `text` back into space-separated words ONLY when the user
    /// explicitly typed those exact words separated by spaces in `keys` (length >= 4, every word
    /// contains at least one ASCII letter, the glued form does not appear unspaced in `keys`, and
    /// the split is unambiguous). Preserves `text`'s exact casing and never alters Chinese or
    /// intentionally unspaced identifiers (`Key2Text`, `int4_mixed`, `camelCase`).
    public static func restoreASCIISpaces(_ text: String, keys: String) -> String {
        guard !text.isEmpty, keys.utf8.contains(0x20) else { return text }

        let keyBytes = Array(keys.utf8)
        var runs: [[String]] = []
        var currentRun: [String] = []
        var unspacedTokens: Set<String> = []

        var i = 0
        while i < keyBytes.count {
            let b = keyBytes[i]
            if isASCIIAlnum(b) {
                let end = scanTokenEnd(keyBytes, from: i)
                let token = lowercasedASCII(keyBytes, i ..< end)
                unspacedTokens.insert(token)
                currentRun.append(token)
                i = end
            } else if b == 0x20 {
                while i < keyBytes.count, keyBytes[i] == 0x20 { i += 1 }
            } else {
                if currentRun.count >= 2 { runs.append(currentRun) }
                currentRun.removeAll(keepingCapacity: true)
                i += 1
            }
        }
        if currentRun.count >= 2 { runs.append(currentRun) }
        guard !runs.isEmpty else { return text }

        // Map lowercased glued string -> split byte lengths (`nil` marks ambiguity).
        var splits: [String: [Int]?] = [:]
        var validCount = 0
        let maxWordsPerSpan = 6

        for run in runs {
            let hasLetter = run.map { $0.utf8.contains(where: isASCIILetter) }
            for start in 0 ..< run.count {
                guard hasLetter[start] else { continue }
                var joined = run[start]
                var lengths = [run[start].utf8.count]
                let limit = min(run.count, start + maxWordsPerSpan)
                for end in (start + 1) ..< limit {
                    guard hasLetter[end] else { break }
                    joined += run[end]
                    lengths.append(run[end].utf8.count)
                    guard joined.utf8.count >= 4, !unspacedTokens.contains(joined) else { continue }
                    if let existing = splits[joined] {
                        if let existingLengths = existing, existingLengths != lengths {
                            splits[joined] = .some(nil)
                            validCount -= 1
                        }
                    } else {
                        splits[joined] = .some(lengths)
                        validCount += 1
                    }
                }
            }
        }
        guard validCount > 0 else { return text }

        let textBytes = Array(text.utf8)
        var outBytes: [UInt8] = []
        var changed = false
        i = 0
        while i < textBytes.count {
            if isASCIIAlnum(textBytes[i]) {
                let end = scanTokenEnd(textBytes, from: i)
                let lower = lowercasedASCII(textBytes, i ..< end)
                if let entry = splits[lower], let lengths = entry {
                    if !changed {
                        outBytes.reserveCapacity(textBytes.count + 8)
                        outBytes.append(contentsOf: textBytes[..<i])
                        changed = true
                    }
                    var cursor = i
                    for (partIndex, len) in lengths.enumerated() {
                        if partIndex > 0 { outBytes.append(0x20) }
                        outBytes.append(contentsOf: textBytes[cursor ..< (cursor + len)])
                        cursor += len
                    }
                } else if changed {
                    outBytes.append(contentsOf: textBytes[i ..< end])
                }
                i = end
            } else {
                if changed { outBytes.append(textBytes[i]) }
                i += 1
            }
        }
        return changed ? String(decoding: outBytes, as: UTF8.self) : text
    }

    /// Spec 046: deterministic keystroke-faithful ASCII word reranking (0 MB, <0.05 ms).
    /// Counts how many non-Zhuyin ASCII words from `keys` (length >= 2, containing >= 1 ASCII letter,
    /// not a valid Daqian tone-1 Zhuyin syllable) appear verbatim (case-insensitive, multiset-capped)
    /// as ASCII word tokens in each candidate, and adds `bonusPerWord` to its beam score.
    /// Pure Chinese outputs have 0 matching ASCII words so their relative beam order is unchanged.
    public static func rerankByKeystrokeCoverage(
        _ candidates: [Key2TextCandidate],
        keys: String,
        bonusPerWord: Double = Key2TextBeamOptions.defaultKeystrokeWordBonus
    ) -> [Key2TextCandidate] {
        guard candidates.count > 1, bonusPerWord > 0 else { return candidates }
        let keyWords = extractNonZhuyinASCIIWordCounts(keys)
        guard !keyWords.isEmpty else { return candidates }

        let ranked = candidates.enumerated().map { index, candidate -> (index: Int, candidate: Key2TextCandidate, adjusted: Double) in
            let matched = matchedWordCount(in: candidate.text, targetCounts: keyWords)
            let adjusted = Double(candidate.score) + bonusPerWord * Double(matched)
            return (index, candidate, adjusted)
        }
        return ranked.sorted { lhs, rhs in
            if lhs.adjusted != rhs.adjusted { return lhs.adjusted > rhs.adjusted }
            return lhs.index < rhs.index
        }.map { Key2TextCandidate(text: $0.candidate.text, score: Float($0.adjusted),
                                  characterMargins: $0.candidate.characterMargins) }
    }

    private static func extractNonZhuyinASCIIWordCounts(_ keys: String) -> [String: Int] {
        let bytes = Array(keys.utf8)
        var counts: [String: Int] = [:]
        var i = 0
        while i < bytes.count {
            if isASCIIAlnum(bytes[i]) {
                let end = scanTokenEnd(bytes, from: i)
                let len = end - i
                if len >= 2 {
                    var hasLetter = false
                    for idx in i ..< end where isASCIILetter(bytes[idx]) {
                        hasLetter = true
                        break
                    }
                    if hasLetter {
                        let lower = lowercasedASCII(bytes, i ..< end)
                        if !isValidDaqianTone1Syllable(lower) {
                            counts[lower, default: 0] += 1
                        }
                    }
                }
                i = end
            } else {
                i += 1
            }
        }
        return counts
    }

    private static func matchedWordCount(in text: String, targetCounts: [String: Int]) -> Int {
        var remaining = targetCounts
        let bytes = Array(text.utf8)
        var matched = 0
        var i = 0
        while i < bytes.count {
            if isASCIIAlnum(bytes[i]) {
                let end = scanTokenEnd(bytes, from: i)
                let lower = lowercasedASCII(bytes, i ..< end)
                if let left = remaining[lower], left > 0 {
                    remaining[lower] = left - 1
                    matched += 1
                }
                i = end
            } else {
                i += 1
            }
        }
        return matched
    }

    /// True if `lower` (all lowercase ASCII) could be a single Daqian Zhuyin tone-1 syllable
    /// (`[initial]?[medial]?[final]?`, length 1...3). Excludes ambiguous 2-3 letter Zhuyin keys
    /// such as `su`, `wo`, `ji`, `go`, `do`, `to`, `no`, `so`, `up`, `rul` from English word bonuses.
    static func isValidDaqianTone1Syllable(_ lower: String) -> Bool {
        let bytes = Array(lower.utf8)
        guard (1 ... 3).contains(bytes.count) else { return false }
        var idx = 0
        // Daqian initials: 1 q a z 2 w s x e d c r f v 5 t g b y h n
        if idx < bytes.count, isDaqianInitial(bytes[idx]) { idx += 1 }
        // Daqian medials: u j m
        if idx < bytes.count, isDaqianMedial(bytes[idx]) { idx += 1 }
        // Daqian finals (alnum/joiner subset that can appear in ASCII tokens): 8 i k 9 o l 0 p -
        if idx < bytes.count, isDaqianFinal(bytes[idx]) { idx += 1 }
        return idx == bytes.count
    }

    private static func isDaqianInitial(_ b: UInt8) -> Bool {
        switch b {
        case 0x31, 0x32, 0x35, // 1, 2, 5
             0x71, 0x61, 0x7A, 0x77, 0x73, 0x78, 0x65, 0x64, 0x63, // q a z w s x e d c
             0x72, 0x66, 0x76, 0x74, 0x67, 0x62, 0x79, 0x68, 0x6E: // r f v t g b y h n
            return true
        default:
            return false
        }
    }

    private static func isDaqianMedial(_ b: UInt8) -> Bool {
        b == 0x75 || b == 0x6A || b == 0x6D // u, j, m
    }

    private static func isDaqianFinal(_ b: UInt8) -> Bool {
        switch b {
        case 0x38, 0x39, 0x30, // 8, 9, 0
             0x69, 0x6B, 0x6F, 0x6C, 0x70, 0x2D: // i, k, o, l, p, -
            return true
        default:
            return false
        }
    }

    private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        (0x30 ... 0x39).contains(b) || (0x41 ... 0x5A).contains(b) || (0x61 ... 0x7A).contains(b)
    }

    private static func isASCIILetter(_ b: UInt8) -> Bool {
        (0x41 ... 0x5A).contains(b) || (0x61 ... 0x7A).contains(b)
    }

    private static func isASCIIJoiner(_ b: UInt8) -> Bool {
        b == 0x2D || b == 0x2E || b == 0x5F  // '-', '.', '_'
    }

    private static func scanTokenEnd(_ bytes: [UInt8], from start: Int) -> Int {
        var end = start + 1
        while end < bytes.count {
            if isASCIIAlnum(bytes[end]) {
                end += 1
            } else if isASCIIJoiner(bytes[end]), end + 1 < bytes.count, isASCIIAlnum(bytes[end + 1]) {
                end += 2
            } else {
                break
            }
        }
        return end
    }

    private static func lowercasedASCII(_ bytes: [UInt8], _ range: Range<Int>) -> String {
        var lower: [UInt8] = []
        lower.reserveCapacity(range.count)
        for idx in range {
            let b = bytes[idx]
            lower.append((0x41 ... 0x5A).contains(b) ? (b &+ 32) : b)
        }
        return String(decoding: lower, as: UTF8.self)
    }
}

/// Strips redundant spaces immediately following an explicit Daqian Zhuyin tone key (`3`/`4`/`6`/`7`)
/// before a following ASCII letter or digit (e.g. `g;4 rate` -> `g;4rate`, `2k7 memory` -> `2k7memory`,
/// `j06 conflict` -> `j06conflict`, `ej/4 100` -> `ej/4100`).
///
/// The model expects explicit-tone Zhuyin syllables to be followed directly by English words /
/// numbers without an intervening space; keeping that space causes the model to emit BOTH the
/// Chinese character and a leaked literal `3`/`4`/`6`/`7` digit.
/// Pure English tokens with digits (`v4 test`, `HTTP 404`, `2026 100`, `gpt4 model`, `mp3 player`,
/// `S3 bucket`, `504 gateway`) are untouched.
public enum Key2TextInputNormalizer {
    private static let excludedStandaloneASCII: Set<String> = ["mp3", "mp4"]

    public static func stripRedundantToneSpaces(_ keys: String) -> String {
        stripRedundantToneSpaces(keys, softKeys: nil).keys
    }

    /// Strips redundant spaces immediately following an explicit Daqian tone key (`3`/`4`/`6`/`7`)
    /// before an ASCII letter/digit while preserving exact 1:1 alignment of optional `softKeys`.
    public static func stripRedundantToneSpaces(
        _ keys: String,
        softKeys: [Key2TextSoftKey]?
    ) -> (keys: String, softKeys: [Key2TextSoftKey]?) {
        let bytes = Array(keys.utf8)
        let alignedInput: [Key2TextSoftKey]? =
            (softKeys != nil && softKeys!.count == bytes.count) ? softKeys : nil
        guard bytes.count >= 3, bytes.contains(0x20) else {
            return (keys, alignedInput)
        }

        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var outSoft: [Key2TextSoftKey] = []
        if alignedInput != nil {
            outSoft.reserveCapacity(bytes.count)
        }
        var i = 0
        var changed = false

        while i < bytes.count {
            let b = bytes[i]
            if b == 0x20, !out.isEmpty, isExplicitTone(out[out.count - 1]) {
                var nextIdx = i + 1
                while nextIdx < bytes.count, bytes[nextIdx] == 0x20 { nextIdx += 1 }
                if nextIdx < bytes.count, isASCIIAlnum(bytes[nextIdx]),
                   endsWithValidDaqianToneToken(out) {
                    changed = true
                    i = nextIdx
                    continue
                }
            }
            out.append(b)
            if let alignedInput {
                outSoft.append(alignedInput[i])
            }
            i += 1
        }
        if !changed {
            return (keys, alignedInput)
        }
        return (String(decoding: out, as: UTF8.self), alignedInput != nil ? outSoft : nil)
    }

    private static func endsWithValidDaqianToneToken(_ bytes: [UInt8]) -> Bool {
        let end = bytes.count
        var start = end
        while start > 0 && bytes[start - 1] != 0x20 {
            start -= 1
        }
        let token = bytes[start..<end]
        guard token.count >= 2 else { return false }
        // Pure-digit tokens (e.g. "283", "504", "404", "2026") are numbers, never Zhuyin.
        guard token.contains(where: { !(0x30...0x39).contains($0) }) else { return false }
        // Daqian Zhuyin keys are strictly lowercase; any uppercase letter means ASCII (e.g. "S3", "V4", "HTTP").
        guard !token.contains(where: { (0x41...0x5A).contains($0) }) else { return false }
        if token.count <= 4,
           excludedStandaloneASCII.contains(String(decoding: token, as: UTF8.self)) {
            return false
        }
        // Every explicit-tone-delimited chunk inside the non-space token must be a phonotactically
        // valid Daqian Zhuyin syllable.
        var segStart = start
        var idx = start
        while idx < end {
            if isExplicitTone(bytes[idx]) {
                guard isValidDaqianSyllableBody(bytes[segStart..<idx]) else { return false }
                segStart = idx + 1
            }
            idx += 1
        }
        return segStart == end
    }

    private static func isValidDaqianSyllableBody(_ body: ArraySlice<UInt8>) -> Bool {
        guard (1...3).contains(body.count) else { return false }
        var idx = body.startIndex
        var initial: UInt8?
        var medial: UInt8?
        var finalKey: UInt8?

        if idx < body.endIndex, isDaqianInitial(body[idx]) {
            initial = body[idx]
            idx = body.index(after: idx)
        }
        if idx < body.endIndex, isDaqianMedial(body[idx]) {
            medial = body[idx]
            idx = body.index(after: idx)
        }
        if idx < body.endIndex, isDaqianFinal(body[idx]) {
            finalKey = body[idx]
            idx = body.index(after: idx)
        }
        guard idx == body.endIndex else { return false }

        // Apical-vowel rule: a bare initial without medial/final is valid only for ㄓㄔㄕㄖㄗㄘㄙ.
        if let ini = initial, medial == nil, finalKey == nil {
            switch ini {
            case 0x35, 0x74, 0x67, 0x62, 0x79, 0x68, 0x6E: // 5 t g b y h n
                return true
            default:
                return false
            }
        }
        // Palatal rule: ㄐㄑㄒ (r f v) require medial ㄧ (u) or ㄩ (m) when the final is an ASCII
        // letter (preventing English-like tokens such as `vi4`, `ro4`, `fl4`); non-letter Zhuyin
        // finals (`,`, `.`, `;`, `/`, `8`, `9`, `0`) are allowed so dropped-medial typos like `r,3`
        // still normalize cleanly.
        if let ini = initial, (ini == 0x72 || ini == 0x66 || ini == 0x76) {
            let isNonLetterFinal = finalKey.map { !(0x61...0x7A).contains($0) } ?? false
            if !isNonLetterFinal {
                guard medial == 0x75 || medial == 0x6D else { return false }
            }
        }
        // Retroflex ㄦ ('-') takes no initial or medial.
        if finalKey == 0x2D {
            guard initial == nil && medial == nil else { return false }
        }
        return true
    }

    private static func isExplicitTone(_ b: UInt8) -> Bool {
        b == 0x33 || b == 0x34 || b == 0x36 || b == 0x37 // '3', '4', '6', '7'
    }

    private static func isASCIIAlnum(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b)
    }

    private static func isDaqianInitial(_ b: UInt8) -> Bool {
        switch b {
        case 0x31, 0x32, 0x35, // 1 2 5
             0x71, 0x61, 0x7A, 0x77, 0x73, 0x78, 0x65, 0x64, 0x63, // q a z w s x e d c
             0x72, 0x66, 0x76, 0x74, 0x67, 0x62, 0x79, 0x68, 0x6E: // r f v t g b y h n
            return true
        default:
            return false
        }
    }

    private static func isDaqianMedial(_ b: UInt8) -> Bool {
        b == 0x75 || b == 0x6A || b == 0x6D // u j m
    }

    private static func isDaqianFinal(_ b: UInt8) -> Bool {
        switch b {
        case 0x38, 0x39, 0x30, // 8 9 0
             0x69, 0x6B, 0x2C, 0x6F, 0x6C, 0x2E, 0x70, 0x3B, 0x2F, 0x2D: // i k , o l . p ; / -
            return true
        default:
            return false
        }
    }
}

/// Spec 043 Behavior 2 & Spec 046 Behavior 3: argmax and log-softmax top-K over logits,
/// skipping banned ids. Ties keep the lowest id.
public enum Key2TextArgmax {
    public static func best<T: BinaryFloatingPoint>(_ logits: UnsafeBufferPointer<T>,
                                                    banned: Set<Int> = Key2TextTokens.banned) -> Int {
        let useDefaultBan = (banned == Key2TextTokens.banned)
        var bestID = Key2TextTokens.eos
        var bestValue = -Double.infinity
        for i in 0 ..< logits.count {
            if useDefaultBan {
                if i <= 4 && i != 2 { continue }
            } else if banned.contains(i) {
                continue
            }
            let value = Double(logits[i])
            if value > bestValue {
                bestValue = value
                bestID = i
            }
        }
        return bestID
    }

    /// Spec 068 NR3: log-softmax over the non-banned ids; banned ids are `-.infinity`.
    public static func logSoftmax<T: BinaryFloatingPoint>(
        _ logits: UnsafeBufferPointer<T>,
        banned: Set<Int> = Key2TextTokens.banned
    ) -> [Float] {
        var row = logits.map { $0.isNaN ? -Float.infinity : Float($0) }
        for id in banned where row.indices.contains(id) { row[id] = -.infinity }
        guard let top = row.max(), top.isFinite else { return row }
        let logZ = top + Float(log(row.reduce(0.0) { $0 + exp(Double($1 - top)) }))
        for i in row.indices { row[i] -= logZ }
        return row
    }

    /// Spec 046 Behavior 3: returns the top `k` non-banned tokens with exact log-softmax
    /// probabilities normalized over non-banned tokens. Ties keep the lowest id.
    public static func topK<T: BinaryFloatingPoint>(
        _ logits: UnsafeBufferPointer<T>,
        k: Int,
        banned: Set<Int> = Key2TextTokens.banned
    ) -> [Key2TextTokenScore] {
        guard k > 0, !logits.isEmpty else { return [] }
        let useDefaultBan = (banned == Key2TextTokens.banned)
        var top: [(id: Int, value: Double)] = []
        top.reserveCapacity(k + 1)
        var maxValue = -Double.infinity

        for i in 0 ..< logits.count {
            if useDefaultBan {
                if i <= 4 && i != 2 { continue }
            } else if banned.contains(i) {
                continue
            }
            let value = Double(logits[i])
            guard !value.isNaN else { continue }
            if value > maxValue { maxValue = value }
            if top.count < k || value > top[top.count - 1].value {
                var insertAt = top.count
                while insertAt > 0 && value > top[insertAt - 1].value {
                    insertAt -= 1
                }
                top.insert((i, value), at: insertAt)
                if top.count > k { top.removeLast() }
            }
        }
        guard !top.isEmpty, maxValue.isFinite else { return [] }

        let cutoff = maxValue - 20.0
        var sumExp = 0.0
        for i in 0 ..< logits.count {
            if useDefaultBan {
                if i <= 4 && i != 2 { continue }
            } else if banned.contains(i) {
                continue
            }
            let value = Double(logits[i])
            guard value >= cutoff else { continue }
            sumExp += exp(value - maxValue)
        }
        let logZ = maxValue + log(sumExp)
        return top.map { Key2TextTokenScore(id: $0.id, logProb: $0.value - logZ) }
    }
}

/// Spec 051 Behavior 12: a sentence decoded after a forced prefix.
public struct Key2TextPrefixedSentence: Equatable, Sendable {
    /// The prefix exactly as the caller passed it.
    public let prefix: String
    /// The text the model generated after the prefix (trimmed, ASCII spaces restored from the keys).
    public let suffix: String

    public init(prefix: String, suffix: String) {
        self.prefix = prefix
        self.suffix = suffix
    }
}

/// Spec 062: prefix-forced decode output. Each sentence is `prefix + suffixes[i]` (best first).
public struct Key2TextForcedPrefixResult: Equatable, Sendable {
    public let prefix: String
    /// The forced output token ids, in the order they were fed after `<bos>`.
    public let prefixTokenIDs: [Int]
    /// Distinct non-empty suffixes, best first (one for Beam=1, up to `beamSize` for Beam=2).
    public let suffixes: [String]
    /// Wall time of the whole call, prefix encoding and encoder pass included (milliseconds).
    public let elapsedMs: Double
    public let scoredSuffixes: [Key2TextCandidate]

    public var suffix: String { suffixes[0] }
    /// Best full sentence; always starts with `prefix`.
    public var text: String { prefix + suffixes[0] }
    public var texts: [String] { suffixes.map { prefix + $0 } }

    public init(prefix: String, prefixTokenIDs: [Int], suffixes: [String], elapsedMs: Double,
                scoredSuffixes: [Key2TextCandidate] = []) {
        self.prefix = prefix
        self.prefixTokenIDs = prefixTokenIDs
        self.suffixes = suffixes
        self.elapsedMs = elapsedMs
        self.scoredSuffixes = scoredSuffixes
    }
}

/// Loads `ByteLevelBPEEncoder` once, on first use; thread-safe.
final class Key2TextOutputEncoderSource: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL?
    private var loaded: ByteLevelBPEEncoder?
    private var failed = false

    init(encoder: ByteLevelBPEEncoder) {
        url = nil
        loaded = encoder
    }

    init(url: URL) {
        self.url = url
    }

    var encoder: ByteLevelBPEEncoder? {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        guard !failed, let url else { return nil }
        loaded = try? autoreleasepool { try ByteLevelBPEEncoder.load(url) }
        failed = loaded == nil
        return loaded
    }

    /// Frees tables loaded from `url`; they load again on the next use.
    func unload() {
        lock.lock()
        defer { lock.unlock() }
        if url != nil { loaded = nil }
    }
}

/// Spec 068 NR3: the next character after a fixed prefix, from one model pass.
public struct Key2TextNextCharacters: Sendable {
    let logProbabilities: [Float]
    let ids: [Character: Int]

    /// Nil for a character the model has no single output id for.
    public func logProbability(of character: Character) -> Double? {
        guard let id = ids[character], logProbabilities.indices.contains(id), logProbabilities[id].isFinite else { return nil }
        return Double(logProbabilities[id])
    }
}

/// Output id of every CJK character that is one token. Thread-safe, built on first use.
final class Key2TextCharacterTable: @unchecked Sendable {
    private let lock = NSLock()
    private var loaded: [Character: Int]?

    func ids(decoder: ByteLevelDecoder, vocab: Int) -> [Character: Int] {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        var table: [Character: Int] = [:]
        for id in 0 ..< vocab where id != Key2TextTokens.eos && !Key2TextTokens.banned.contains(id) {
            let text = decoder.decode([id])
            guard text.unicodeScalars.count == 1, let ch = text.first,
                  (0x4E00 ... 0x9FFF).contains(text.unicodeScalars.first!.value), table[ch] == nil else { continue }
            table[ch] = id
        }
        loaded = table
        return table
    }

    func unload() {
        lock.lock()
        defer { lock.unlock() }
        loaded = nil
    }
}

/// The last encoder pass of a forced-prefix decode. Decoder states have value semantics, so a
/// cached pass can start any number of decodes. Thread-safe.
final class Key2TextEncoderPassCache: @unchecked Sendable {
    private let lock = NSLock()
    private var keyIDs: [Int32] = []
    private var softKeys: [Key2TextEncodedSoftKey]?
    private var cached: (any Key2TextDecoding)?

    func pass(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) -> (any Key2TextDecoding)? {
        lock.lock()
        defer { lock.unlock() }
        guard let cached, self.keyIDs == keyIDs, self.softKeys == softKeys else { return nil }
        return cached
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        keyIDs = []
        softKeys = nil
        cached = nil
    }

    func store(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?, pass: any Key2TextDecoding) {
        lock.lock()
        defer { lock.unlock() }
        self.keyIDs = keyIDs
        self.softKeys = softKeys
        cached = pass
    }
}
