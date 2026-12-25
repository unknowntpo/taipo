/// Segmented commit candidate rail: reuse the current model answer's per-character confidence
/// margins to offer a cut before the least certain grain (not spacebar flick; Spec 072 flick was
/// withdrawn on 2026-12-22, and this scoring remains shared with Spec 062 segmented commit).
public enum SpacebarConfidence {
    public struct GrainScore: Equatable, Sendable {
        public let index: Int
        public let margin: Float

        public init(index: Int, margin: Float) {
            self.index = index
            self.margin = margin
        }
    }

    public static func rankedGrains(in draft: InlineDraft, tailMargins: [Float]) -> [GrainScore] {
        let width = draft.grains.reduce(0) { $0 + $1.text.count(where: { !$0.isWhitespace }) }
        guard !tailMargins.isEmpty, tailMargins.count <= width else { return [] }
        var offset = tailMargins.count - width
        var scores: [GrainScore] = []
        for (index, grain) in draft.grains.enumerated() {
            let end = offset + grain.text.count(where: { !$0.isWhitespace })
            defer { offset = end }
            guard grain.isPickable, !grain.isChosen, offset >= 0, end <= tailMargins.count,
                  let margin = tailMargins[offset..<end].filter(\.isFinite).min() else { continue }
            scores.append(GrainScore(index: index, margin: margin))
        }
        return scores.sorted {
            $0.margin == $1.margin ? $0.index > $1.index : $0.margin < $1.margin
        }
    }
}
