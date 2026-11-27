import CryptoKit
import Foundation
import TaipoIME

public enum EvalTier: String, Codable, Sendable, Equatable {
    case publicTier1 = "public_tier1"
    case privateHoldoutTier2 = "private_holdout_tier2"
}

public enum EvalVerdict: String, Codable, Sendable, Equatable {
    case synthSmokeOnly = "SYNTH_SMOKE_ONLY"
    case earlyEliminated = "EARLY_ELIMINATED"
    case underpoweredInconclusive = "UNDERPOWERED_INCONCLUSIVE"
    case passPromote = "PASS_PROMOTE"
    case holdReview = "HOLD_REVIEW"
    case failStopLoss = "FAIL_STOP_LOSS"
}

public enum EvalError: Error, CustomStringConvertible, Equatable {
    case emptyInputs
    case idMismatch(missingInCandidate: [String], extraInCandidate: [String])
    case tierMismatch(champion: EvalTier, candidate: EvalTier)
    case manifestMismatch(String)
    case privacyViolation(String)

    public var description: String {
        switch self {
        case .emptyInputs: "no scored sentences"
        case let .idMismatch(missing, extra):
            "id-mismatch missing=\(missing.count) extra=\(extra.count)"
        case let .tierMismatch(champion, candidate):
            "tier-mismatch champion=\(champion.rawValue) candidate=\(candidate.rawValue)"
        case let .manifestMismatch(detail):
            "manifest-mismatch: \(detail)"
        case let .privacyViolation(detail):
            "privacy-violation: \(detail)"
        }
    }
}

/// Canonical SplitMix64 PRNG matching Spec 026 Behavior 4 / Spec 029 Y3.
public struct SplitMix64: Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        self.state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    public mutating func nextInt(upperBound n: Int) -> Int {
        precondition(n > 0, "upperBound must be positive")
        let bound = UInt64(n)
        let threshold = (0 &- bound) % bound
        while true {
            let r = next()
            if r >= threshold {
                return Int(r % bound)
            }
        }
    }
}

public struct SentenceTokenScore: Sendable, Equatable {
    public let id: String
    public let errors: Int
    public let tokens: Int

    public init(id: String, errors: Int, tokens: Int) {
        self.id = id
        self.errors = errors
        self.tokens = tokens
    }
}

public struct SingleBootstrapCI: Codable, Sendable, Equatable {
    public let mer: Double
    public let ci95Lower: Double
    public let ci95Upper: Double

    enum CodingKeys: String, CodingKey {
        case mer
        case ci95Lower = "ci95_lower"
        case ci95Upper = "ci95_upper"
    }

    public init(mer: Double, ci95Lower: Double, ci95Upper: Double) {
        self.mer = mer
        self.ci95Lower = ci95Lower
        self.ci95Upper = ci95Upper
    }
}

public struct BootstrapComparison: Codable, Sendable, Equatable {
    public let scoredCount: Int
    public let championMER: Double
    public let candidateMER: Double
    public let deltaMER: Double
    public let deltaCI95Lower: Double
    public let deltaCI95Upper: Double
    public let probCandidateBetter: Double
    public let improvedCount: Int
    public let tiedCount: Int
    public let regressedCount: Int

    enum CodingKeys: String, CodingKey {
        case scoredCount = "scored_count"
        case championMER = "champion_mer"
        case candidateMER = "candidate_mer"
        case deltaMER = "delta_mer"
        case deltaCI95Lower = "delta_ci95_lower"
        case deltaCI95Upper = "delta_ci95_upper"
        case probCandidateBetter = "p_candidate_better"
        case improvedCount = "improved_count"
        case tiedCount = "tied_count"
        case regressedCount = "regressed_count"
    }

    public init(
        scoredCount: Int,
        championMER: Double,
        candidateMER: Double,
        deltaMER: Double,
        deltaCI95Lower: Double,
        deltaCI95Upper: Double,
        probCandidateBetter: Double,
        improvedCount: Int,
        tiedCount: Int,
        regressedCount: Int
    ) {
        self.scoredCount = scoredCount
        self.championMER = championMER
        self.candidateMER = candidateMER
        self.deltaMER = deltaMER
        self.deltaCI95Lower = deltaCI95Lower
        self.deltaCI95Upper = deltaCI95Upper
        self.probCandidateBetter = probCandidateBetter
        self.improvedCount = improvedCount
        self.tiedCount = tiedCount
        self.regressedCount = regressedCount
    }
}

public enum PairedBootstrap {
    private static func percentileInterval(_ sorted: [Double]) -> (Double, Double) {
        guard !sorted.isEmpty else { return (0, 0) }
        func quantile(_ q: Double) -> Double {
            let pos = q * Double(sorted.count - 1)
            let lo = Int(floor(pos))
            let hi = min(sorted.count - 1, Int(ceil(pos)))
            if lo == hi { return sorted[lo] }
            let frac = pos - Double(lo)
            return sorted[lo] + frac * (sorted[hi] - sorted[lo])
        }
        return (quantile(0.025), quantile(0.975))
    }

    public static func singleMER(
        scored: [SentenceTokenScore],
        iterations: Int = 10_000,
        seed: UInt64 = 2026
    ) throws -> SingleBootstrapCI {
        guard !scored.isEmpty else { throw EvalError.emptyInputs }
        let totalErrors = scored.reduce(0) { $0 + $1.errors }
        let totalTokens = scored.reduce(0) { $0 + $1.tokens }
        let point = totalTokens == 0 ? 0.0 : Double(totalErrors) / Double(totalTokens)

        var rng = SplitMix64(seed: seed)
        let n = scored.count
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            var errSum = 0
            var tokSum = 0
            for _ in 0..<n {
                let item = scored[rng.nextInt(upperBound: n)]
                errSum += item.errors
                tokSum += item.tokens
            }
            samples.append(tokSum == 0 ? 0.0 : Double(errSum) / Double(tokSum))
        }
        samples.sort()
        let (lo, hi) = percentileInterval(samples)
        return SingleBootstrapCI(mer: point, ci95Lower: lo, ci95Upper: hi)
    }

    public static func compare(
        champion: [SentenceTokenScore],
        candidate: [SentenceTokenScore],
        iterations: Int = 10_000,
        seed: UInt64 = 2026
    ) throws -> BootstrapComparison {
        guard !champion.isEmpty, !candidate.isEmpty else { throw EvalError.emptyInputs }

        let champByID = Dictionary(uniqueKeysWithValues: champion.map { ($0.id, $0) })
        let candByID = Dictionary(uniqueKeysWithValues: candidate.map { ($0.id, $0) })
        let champIDs = Set(champByID.keys)
        let candIDs = Set(candByID.keys)
        let missing = Array(champIDs.subtracting(candIDs)).sorted()
        let extra = Array(candIDs.subtracting(champIDs)).sorted()
        if !missing.isEmpty || !extra.isEmpty {
            throw EvalError.idMismatch(missingInCandidate: missing, extraInCandidate: extra)
        }

        let orderedIDs = champion.map(\.id)
        var alignedChamp: [SentenceTokenScore] = []
        var alignedCand: [SentenceTokenScore] = []
        alignedChamp.reserveCapacity(orderedIDs.count)
        alignedCand.reserveCapacity(orderedIDs.count)

        var champErrTotal = 0, champTokTotal = 0
        var candErrTotal = 0, candTokTotal = 0
        var improved = 0, tied = 0, regressed = 0

        for id in orderedIDs {
            let ch = champByID[id]!
            let ca = candByID[id]!
            alignedChamp.append(ch)
            alignedCand.append(ca)
            champErrTotal += ch.errors
            champTokTotal += ch.tokens
            candErrTotal += ca.errors
            candTokTotal += ca.tokens
            if ca.errors < ch.errors { improved += 1 }
            else if ca.errors > ch.errors { regressed += 1 }
            else { tied += 1 }
        }

        let champMER = champTokTotal == 0 ? 0.0 : Double(champErrTotal) / Double(champTokTotal)
        let candMER = candTokTotal == 0 ? 0.0 : Double(candErrTotal) / Double(candTokTotal)
        let delta = champMER - candMER

        var rng = SplitMix64(seed: seed)
        let n = orderedIDs.count
        var deltas: [Double] = []
        deltas.reserveCapacity(iterations)
        var betterRuns = 0

        for _ in 0..<iterations {
            var chE = 0, chT = 0, caE = 0, caT = 0
            for _ in 0..<n {
                let idx = rng.nextInt(upperBound: n)
                let ch = alignedChamp[idx]
                let ca = alignedCand[idx]
                chE += ch.errors
                chT += ch.tokens
                caE += ca.errors
                caT += ca.tokens
            }
            let rCh = chT == 0 ? 0.0 : Double(chE) / Double(chT)
            let rCa = caT == 0 ? 0.0 : Double(caE) / Double(caT)
            let d = rCh - rCa
            if d > 0 { betterRuns += 1 }
            deltas.append(d)
        }
        deltas.sort()
        let (lo, hi) = percentileInterval(deltas)
        return BootstrapComparison(
            scoredCount: n,
            championMER: champMER,
            candidateMER: candMER,
            deltaMER: delta,
            deltaCI95Lower: lo,
            deltaCI95Upper: hi,
            probCandidateBetter: Double(betterRuns) / Double(max(1, iterations)),
            improvedCount: improved,
            tiedCount: tied,
            regressedCount: regressed
        )
    }
}

public struct ErrorBreakdown: Codable, Sendable, Equatable {
    public var simplifiedResidual: Int
    public var zhHomophoneOrNear: Int
    public var enTermOovOrSplit: Int
    public var omissionOrTruncation: Int
    public var insertionOrFillerMiss: Int

    enum CodingKeys: String, CodingKey {
        case simplifiedResidual = "simplified_residual"
        case zhHomophoneOrNear = "zh_homophone_or_near"
        case enTermOovOrSplit = "en_term_oov_or_split"
        case omissionOrTruncation = "omission_or_truncation"
        case insertionOrFillerMiss = "insertion_or_filler_miss"
    }

    public init(
        simplifiedResidual: Int = 0,
        zhHomophoneOrNear: Int = 0,
        enTermOovOrSplit: Int = 0,
        omissionOrTruncation: Int = 0,
        insertionOrFillerMiss: Int = 0
    ) {
        self.simplifiedResidual = simplifiedResidual
        self.zhHomophoneOrNear = zhHomophoneOrNear
        self.enTermOovOrSplit = enTermOovOrSplit
        self.omissionOrTruncation = omissionOrTruncation
        self.insertionOrFillerMiss = insertionOrFillerMiss
    }

    public static func sum(_ items: [ErrorBreakdown]) -> ErrorBreakdown {
        var acc = ErrorBreakdown()
        for item in items {
            acc.simplifiedResidual += item.simplifiedResidual
            acc.zhHomophoneOrNear += item.zhHomophoneOrNear
            acc.enTermOovOrSplit += item.enTermOovOrSplit
            acc.omissionOrTruncation += item.omissionOrTruncation
            acc.insertionOrFillerMiss += item.insertionOrFillerMiss
        }
        return acc
    }

    private static func isLatinAlnumToken(_ token: String) -> Bool {
        !token.isEmpty && token.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil) }
    }

    public static func classify(
        reference: String,
        rawHypothesis: String,
        s2twpHypothesis: String?,
        s2twpFillerHypothesis: String?
    ) -> ErrorBreakdown {
        let rawErr = MER.errors(reference: reference, hypothesis: rawHypothesis).errors
        let s2twpText = s2twpHypothesis ?? rawHypothesis
        let s2twpErr = MER.errors(reference: reference, hypothesis: s2twpText).errors
        let finalText = s2twpFillerHypothesis ?? FillerFilter.clean(s2twpText)
        let finalErr = MER.errors(reference: reference, hypothesis: finalText).errors

        var breakdown = ErrorBreakdown()
        breakdown.simplifiedResidual = max(0, rawErr - s2twpErr)
        let fillerRemoved = max(0, s2twpErr - finalErr)
        breakdown.insertionOrFillerMiss += fillerRemoved

        let a = MER.tokenize(reference)
        let b = MER.tokenize(finalText)
        let m = a.count, n = b.count
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 0...m { dp[i][0] = i }
        for j in 0...n { dp[0][j] = j }
        if m > 0 && n > 0 {
            for i in 1...m {
                for j in 1...n {
                    let cost = a[i - 1] == b[j - 1] ? 0 : 1
                    dp[i][j] = min(dp[i - 1][j] + 1, dp[i][j - 1] + 1, dp[i - 1][j - 1] + cost)
                }
            }
        }

        var i = m, j = n
        while i > 0 || j > 0 {
            if i > 0 && j > 0 {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                if dp[i][j] == dp[i - 1][j - 1] + cost {
                    if cost == 1 {
                        if isLatinAlnumToken(a[i - 1]) || isLatinAlnumToken(b[j - 1]) {
                            breakdown.enTermOovOrSplit += 1
                        } else {
                            breakdown.zhHomophoneOrNear += 1
                        }
                    }
                    i -= 1
                    j -= 1
                    continue
                }
            }
            if i > 0 && dp[i][j] == dp[i - 1][j] + 1 {
                breakdown.omissionOrTruncation += 1
                i -= 1
            } else {
                breakdown.insertionOrFillerMiss += 1
                j -= 1
            }
        }
        return breakdown
    }
}

public struct OptionABudgetReport: Codable, Sendable, Equatable {
    public static let pureAcousticLimitMB = 430.0
    public static let postConcurrentLimitMB = 450.0
    public static let processPeakLimitMB = 1050.0

    public let pureAcousticMB: Double
    public let postConcurrentMB: Double
    public let processPeakMB: Double
    public let pureAcousticOk: Bool
    public let postConcurrentOk: Bool
    public let processPeakOk: Bool
    public let budgetOk: Bool

    enum CodingKeys: String, CodingKey {
        case pureAcousticMB = "pure_acoustic_mb"
        case postConcurrentMB = "post_concurrent_mb"
        case processPeakMB = "process_peak_mb"
        case pureAcousticOk = "pure_acoustic_ok"
        case postConcurrentOk = "post_concurrent_ok"
        case processPeakOk = "process_peak_ok"
        case budgetOk = "budget_ok"
    }

    public static func evaluate(
        pureAcousticMB: Double,
        postConcurrentMB: Double,
        processPeakMB: Double
    ) -> OptionABudgetReport {
        let aOk = pureAcousticMB <= pureAcousticLimitMB
        let cOk = postConcurrentMB <= postConcurrentLimitMB
        let pOk = processPeakMB <= processPeakLimitMB
        return OptionABudgetReport(
            pureAcousticMB: pureAcousticMB,
            postConcurrentMB: postConcurrentMB,
            processPeakMB: processPeakMB,
            pureAcousticOk: aOk,
            postConcurrentOk: cOk,
            processPeakOk: pOk,
            budgetOk: aOk && cOk && pOk
        )
    }
}

public enum EvalScoring {
    public static func s2twpFillerText(_ rawText: String, s2twp: ((String) -> String?)? = nil) -> String {
        let converted = s2twp?(rawText) ?? rawText
        return FillerFilter.clean(converted)
    }

    public static func resolveS2twpBatch(_ texts: [String], converter: ([String]) -> [String]?) -> [String]? {
        guard let converted = converter(texts), converted.count == texts.count else { return nil }
        return converted
    }

    public static func nearestRankPercentile(_ values: [Double], percentile p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let rawIndex = Int(ceil((p / 100.0) * Double(sorted.count))) - 1
        let clamped = min(sorted.count - 1, max(0, rawIndex))
        return sorted[clamped]
    }
}

public enum EvalGate {
    public static let promoteMaxMER = 0.08
    public static let stopLossMinMER = 0.12
    public static let relativeMarginPP = -0.04
    public static let maxEndpointP50Ms = 300.0
    public static let maxEndpointP95Ms = 500.0

    public static func evaluate(
        tier: EvalTier,
        isSynthetic: Bool,
        scoredCount: Int,
        candidateCI: SingleBootstrapCI,
        comparison: BootstrapComparison?,
        endpointP50Ms: Double? = nil,
        endpointP95Ms: Double? = nil
    ) -> EvalVerdict {
        _ = tier
        if isSynthetic { return .synthSmokeOnly }
        if scoredCount < 300 {
            if scoredCount >= 50 && candidateCI.ci95Lower > stopLossMinMER {
                return .earlyEliminated
            }
            return .underpoweredInconclusive
        }
        if candidateCI.mer > stopLossMinMER {
            return .failStopLoss
        }
        let relativeOk = comparison.map { $0.deltaCI95Lower >= relativeMarginPP } ?? false
        let latencyOk = (endpointP50Ms.map { $0 <= maxEndpointP50Ms } ?? true)
            && (endpointP95Ms.map { $0 <= maxEndpointP95Ms } ?? true)
        if (candidateCI.mer <= promoteMaxMER || relativeOk) && latencyOk {
            return .passPromote
        }
        return .holdReview
    }

    public static func compareRuns(
        championTier: EvalTier,
        candidateTier: EvalTier,
        championScores: [SentenceTokenScore],
        candidateScores: [SentenceTokenScore],
        iterations: Int = 10_000,
        seed: UInt64 = 2026
    ) throws -> BootstrapComparison {
        guard championTier == candidateTier else {
            throw EvalError.tierMismatch(champion: championTier, candidate: candidateTier)
        }
        return try PairedBootstrap.compare(
            champion: championScores,
            candidate: candidateScores,
            iterations: iterations,
            seed: seed
        )
    }
}

public struct CorpusManifest: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let tier: EvalTier
    public let sentenceCount: Int
    public let sentencesSha256: String
    public let wavSha256: [String: String]
    public let corpusSha256: String

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case tier
        case sentenceCount = "sentence_count"
        case sentencesSha256 = "sentences_sha256"
        case wavSha256 = "wav_sha256"
        case corpusSha256 = "corpus_sha256"
    }

    private static func sha256Hex(url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return sha256Hex(data: data)
    }

    private static func sha256Hex(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func combinedHash(sentencesSha256: String, wavSha256: [String: String]) -> String {
        var canonical = "sentences:\(sentencesSha256)\n"
        for id in wavSha256.keys.sorted() {
            canonical += "\(id):\(wavSha256[id]!)\n"
        }
        return sha256Hex(data: Data(canonical.utf8))
    }

    public static func build(tier: EvalTier, sentencesURL: URL, wavURLs: [String: URL]) throws -> CorpusManifest {
        let sentHash = try sha256Hex(url: sentencesURL)
        var wavHashes: [String: String] = [:]
        for (id, url) in wavURLs {
            wavHashes[id] = try sha256Hex(url: url)
        }
        let corpusHash = combinedHash(sentencesSha256: sentHash, wavSha256: wavHashes)
        return CorpusManifest(
            schemaVersion: 1,
            tier: tier,
            sentenceCount: wavHashes.count,
            sentencesSha256: sentHash,
            wavSha256: wavHashes,
            corpusSha256: corpusHash
        )
    }

    public func verify(sentencesURL: URL, wavURLs: [String: URL]) throws {
        guard let currentSentHash = try? Self.sha256Hex(url: sentencesURL) else {
            throw EvalError.manifestMismatch("missing sentences.tsv")
        }
        guard currentSentHash == sentencesSha256 else {
            throw EvalError.manifestMismatch("sentences.tsv sha256 mismatch")
        }
        guard Set(wavURLs.keys) == Set(wavSha256.keys) else {
            throw EvalError.manifestMismatch("wav ID set differs from manifest")
        }
        for (id, expectedHash) in wavSha256 {
            guard let url = wavURLs[id], let actualHash = try? Self.sha256Hex(url: url) else {
                throw EvalError.manifestMismatch("missing wav for \(id)")
            }
            guard actualHash == expectedHash else {
                throw EvalError.manifestMismatch("wav sha256 mismatch for \(id)")
            }
        }
        let expectedCorpus = Self.combinedHash(sentencesSha256: sentencesSha256, wavSha256: wavSha256)
        guard corpusSha256 == expectedCorpus else {
            throw EvalError.manifestMismatch("corpus_sha256 mismatch")
        }
    }
}

public struct PublicEvalSummary: Codable, Sendable, Equatable {
    public let gitCommit: String
    public let gitDirty: Bool
    public let hwModel: String
    public let osVersion: String
    public let corpusSha256: String
    public let tier: EvalTier
    public let engine: String
    public let scoredCount: Int
    public let rule2Seconds: Double
    public let verdict: EvalVerdict
    public let merRaw: Double?
    public let merS2twpFiller: Double?
    public let candidateCI95: [Double]?
    public let deltaCI95: [Double]?
    public let deltaMer: Double?
    public let probCandidateBetter: Double?
    public let improvedCount: Int?
    public let tiedCount: Int?
    public let regressedCount: Int?
    public let rtf: Double?
    public let firstTokenP50Ms: Double?
    public let endpointP50Ms: Double?
    public let endpointP95Ms: Double?
    public let optionABudget: OptionABudgetReport?
    public let errorBreakdown: ErrorBreakdown

    enum CodingKeys: String, CodingKey {
        case gitCommit = "git_commit"
        case gitDirty = "git_dirty"
        case hwModel = "hw_model"
        case osVersion = "os_version"
        case corpusSha256 = "corpus_sha256"
        case tier
        case engine
        case scoredCount = "scored_count"
        case rule2Seconds = "rule2_s"
        case verdict
        case merRaw = "mer_raw"
        case merS2twpFiller = "mer_s2twp_filler"
        case candidateCI95 = "candidate_ci95"
        case deltaCI95 = "delta_ci95"
        case deltaMer = "delta_mer"
        case probCandidateBetter = "p_candidate_better"
        case improvedCount = "improved_count"
        case tiedCount = "tied_count"
        case regressedCount = "regressed_count"
        case rtf
        case firstTokenP50Ms = "first_token_p50_ms"
        case endpointP50Ms = "endpoint_p50_ms"
        case endpointP95Ms = "endpoint_p95_ms"
        case optionABudget = "option_a_budget"
        case errorBreakdown = "error_breakdown"
    }

    public init(
        gitCommit: String,
        gitDirty: Bool,
        hwModel: String,
        osVersion: String,
        corpusSha256: String,
        tier: EvalTier,
        engine: String,
        scoredCount: Int,
        rule2Seconds: Double,
        verdict: EvalVerdict,
        merRaw: Double?,
        merS2twpFiller: Double?,
        candidateCI95: [Double]?,
        deltaCI95: [Double]?,
        rtf: Double?,
        firstTokenP50Ms: Double?,
        endpointP50Ms: Double?,
        endpointP95Ms: Double?,
        optionABudget: OptionABudgetReport?,
        errorBreakdown: ErrorBreakdown,
        deltaMer: Double? = nil,
        probCandidateBetter: Double? = nil,
        improvedCount: Int? = nil,
        tiedCount: Int? = nil,
        regressedCount: Int? = nil
    ) {
        self.gitCommit = gitCommit
        self.gitDirty = gitDirty
        self.hwModel = hwModel
        self.osVersion = osVersion
        self.corpusSha256 = corpusSha256
        self.tier = tier
        self.engine = engine
        self.scoredCount = scoredCount
        self.rule2Seconds = rule2Seconds
        self.verdict = verdict
        self.merRaw = merRaw
        self.merS2twpFiller = merS2twpFiller
        self.candidateCI95 = candidateCI95
        self.deltaCI95 = deltaCI95
        self.deltaMer = deltaMer
        self.probCandidateBetter = probCandidateBetter
        self.improvedCount = improvedCount
        self.tiedCount = tiedCount
        self.regressedCount = regressedCount
        self.rtf = rtf
        self.firstTokenP50Ms = firstTokenP50Ms
        self.endpointP50Ms = endpointP50Ms
        self.endpointP95Ms = endpointP95Ms
        self.optionABudget = optionABudget
        self.errorBreakdown = errorBreakdown
    }
}

public enum PrivacyScanner {
    private static let absUserRegex = try! NSRegularExpression(pattern: #"/Users/[A-Za-z0-9._-]+/"#)

    public static func redactHomePath(_ text: String) -> String {
        var result = text
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if !home.isEmpty && home != "/" {
            result = result.replacingOccurrences(of: home, with: "~")
        }
        let ns = result as NSString
        return absUserRegex.stringByReplacingMatches(
            in: result,
            range: NSRange(location: 0, length: ns.length),
            withTemplate: "~/"
        )
    }

    public static func scan(_ content: String, forbiddenSnippets: [String] = []) throws {
        let range = NSRange(location: 0, length: (content as NSString).length)
        if absUserRegex.firstMatch(in: content, range: range) != nil {
            throw EvalError.privacyViolation("contains forbidden /Users/<name>/ absolute path (Spec 019 G19)")
        }
        for raw in forbiddenSnippets {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 4 else { continue }
            if content.contains(trimmed) {
                throw EvalError.privacyViolation("contains private text snippet (length \(trimmed.count))")
            }
        }
    }
}
