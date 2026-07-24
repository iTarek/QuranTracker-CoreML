import Foundation

/// Graded substitution costs between Arabic letters.
///
/// Instead of a binary same/different verdict, substitutions carry a
/// fractional cost:
/// - **0.0** — identical letters
/// - **0.1** — hamza family (ء أ إ آ ا ؤ ئ) — the ASR mixes these constantly
/// - **0.25** — acoustic neighbours the model routinely confuses (س/ص، ك/ق…)
/// - **1.0** — unrelated sounds
///
/// ه/ع/ح/غ/خ are deliberately NOT in the hamza family (lumping all as free let
/// بِهِ falsely match inside آبائهم). Tashkīl participates: a haraka difference
/// costs 0.1 and a shadda mismatch 0.25. Long-vowel (madd) length differences
/// are handled at the alignment level (cheap insert/delete), not here.
public enum ArabicCost {
    public static let harakaPenalty = 0.1
    public static let shaddaPenalty = 0.25
    public static let hamzaCost = 0.1
    public static let neighborCost = 0.25

    /// Residual letter variants treated as free (normalization catches most).
    private static let canonicalMap: [Unicode.Scalar: Unicode.Scalar] = [
        "ى": "ي", "ٱ": "ا", "آ": "ا", "ة": "ه",
    ]

    private static let hamzaFamily = Set("ءأإآاؤئ".unicodeScalars)

    /// Cliques: every pair inside a string costs 0.25.
    private static let neighborGroups = ["ذدضتط", "ظزذصسث", "جزش", "ةهت", "قكغ", "فبم"]

    /// Extra field-tuned neighbour pairs.
    private static let neighborPairs: [(Unicode.Scalar, Unicode.Scalar)] = [
        ("ه", "ح"), ("غ", "خ"), ("ء", "ع"), ("ن", "م"), ("ن", "ل"), ("ظ", "ض"),
    ]

    /// Long vowels — insert/delete of these is madd length, judged cheaply.
    private static let maddLetters = Set("اوي".unicodeScalars)

    private static let neighborKeys: Set<UInt64> = {
        var keys = Set<UInt64>()
        for group in neighborGroups {
            let scalars = Array(group.unicodeScalars)
            for i in 0..<scalars.count {
                for j in (i + 1)..<scalars.count {
                    keys.insert(pairKey(scalars[i], scalars[j]))
                }
            }
        }
        for (a, b) in neighborPairs { keys.insert(pairKey(a, b)) }
        return keys
    }()

    private static func pairKey(_ a: Unicode.Scalar, _ b: Unicode.Scalar) -> UInt64 {
        let lo = min(a.value, b.value)
        let hi = max(a.value, b.value)
        return UInt64(lo) << 32 | UInt64(hi)
    }

    static func canonical(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        canonicalMap[scalar] ?? scalar
    }

    static func isMaddLetter(_ scalar: Unicode.Scalar) -> Bool {
        maddLetters.contains(canonical(scalar))
    }

    /// Cost of hearing base letter `a` where `b` was expected.
    public static func baseCost(_ a: Unicode.Scalar, _ b: Unicode.Scalar) -> Double {
        if a == b { return 0 }
        let ca = canonical(a)
        let cb = canonical(b)
        if ca == cb { return 0 }
        if hamzaFamily.contains(ca), hamzaFamily.contains(cb) { return hamzaCost }
        if neighborKeys.contains(pairKey(ca, cb)) { return neighborCost }
        return 1
    }

    /// True when two sounds are close enough to serve as evidence of each other.
    public static func related(_ a: Unicode.Scalar, _ b: Unicode.Scalar) -> Bool {
        baseCost(a, b) <= neighborCost
    }

    /// Full substitution cost between a heard unit and a reference unit,
    /// including haraka and shadda. `repeatCount` is IGNORED — it is a
    /// streaming artifact here, not a phonetic distinction.
    public static func substitutionCost(heard: ArabicUnit, reference: ArabicUnit) -> Double {
        var cost = baseCost(heard.base, reference.base)
        if cost >= 1 { return 1 }
        if heard.haraka != reference.haraka { cost += harakaPenalty }
        if heard.hasShadda != reference.hasShadda, !isMaddLetter(reference.base) {
            cost += shaddaPenalty
        }
        return min(cost, 1)
    }
}

/// Alignment scoring between expected and heard Arabic unit sequences.
///
/// Weighted Levenshtein over units: substitutions use `ArabicCost` (graded).
/// Insertions and deletions cost 1.0 EXCEPT two model-specific cheap cases:
/// - a long-vowel (madd) insert/delete costs `maddGapCost` — العالمين vs
///   العلمين is a length variance, not a wrong word;
/// - inserting a predicted unit that duplicates its neighbour costs
///   `duplicateCost` — the model doubles chunk-boundary sounds (بِسْمِْمِ).
/// Distance is normalized by the reference length. The tail anchor is strict:
/// a word only proves its ending when the final reference letter aligns as an
/// exact (canonical) match on the optimal path.
public enum ArabicSimilarity {
    public static let maddGapCost = 0.25
    public static let duplicateCost = 0.1

    public struct Metrics: Sendable, Equatable {
        public let similarity: Double
        public let tailMatched: Bool
    }

    private static func deletionCost(_ ref: ArabicUnit) -> Double {
        ArabicCost.isMaddLetter(ref.base) ? maddGapCost : 1
    }

    private static func insertionCost(_ predicted: [ArabicUnit], _ j: Int) -> Double {
        let unit = predicted[j - 1]
        // Streaming chunk-boundary doubling: an inserted unit repeating the one
        // before it is the model re-emitting a sound across the seam.
        if j >= 2, ArabicCost.canonical(predicted[j - 2].base) == ArabicCost.canonical(unit.base) {
            return duplicateCost
        }
        if ArabicCost.isMaddLetter(unit.base) { return maddGapCost }
        return 1
    }

    public static func metrics(reference: [ArabicUnit],
                               predicted: [ArabicUnit],
                               minNormalizationLength: Int = 1) -> Metrics {
        guard !reference.isEmpty else {
            return Metrics(similarity: predicted.isEmpty ? 1 : 0, tailMatched: predicted.isEmpty)
        }
        guard !predicted.isEmpty else {
            return Metrics(similarity: 0, tailMatched: false)
        }

        var previous = [Double](repeating: 0, count: predicted.count + 1)
        for j in 0...predicted.count {
            // Cost of a fully-inserted predicted prefix (row 0).
            previous[j] = j == 0 ? 0 : previous[j - 1] + insertionCost(predicted, j)
        }
        var matrix = [previous]
        matrix.reserveCapacity(reference.count + 1)
        for i in 1...reference.count {
            var current = [Double](repeating: 0, count: predicted.count + 1)
            current[0] = previous[0] + deletionCost(reference[i - 1])
            for j in 1...predicted.count {
                let substitution = ArabicCost.substitutionCost(heard: predicted[j - 1],
                                                               reference: reference[i - 1])
                current[j] = Swift.min(previous[j] + deletionCost(reference[i - 1]),
                                       current[j - 1] + insertionCost(predicted, j),
                                       previous[j - 1] + substitution)
            }
            previous = current
            matrix.append(current)
        }

        // Walk the optimal path backwards for the tail anchor: the final
        // reference letter must align as an exact match — a merely similar
        // trailing sound must not prove a word's ending.
        var i = reference.count
        var j = predicted.count
        var tailMatched = false
        while i > 0 || j > 0 {
            if i > 0, j > 0 {
                let cost = ArabicCost.substitutionCost(heard: predicted[j - 1],
                                                       reference: reference[i - 1])
                if matrix[i][j] == matrix[i - 1][j - 1] + cost {
                    if i == reference.count,
                       ArabicCost.canonical(reference[i - 1].base)
                           == ArabicCost.canonical(predicted[j - 1].base) {
                        tailMatched = true
                    }
                    i -= 1
                    j -= 1
                    continue
                }
            }
            if i > 0, matrix[i][j] == matrix[i - 1][j] + deletionCost(reference[i - 1]) {
                i -= 1
            } else if j > 0 {
                j -= 1
            }
        }

        let distance = previous[predicted.count]
        let denominator = Double(max(reference.count, max(minNormalizationLength, 1)))
        return Metrics(similarity: 1 - distance / denominator, tailMatched: tailMatched)
    }
}
