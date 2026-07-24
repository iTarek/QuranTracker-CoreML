import Foundation

/// One Arabic unit of recognizer output or reference text: a base letter with
/// its trailing tashkīl (harakāt, shadda, sukūn, tanwīn).
///
/// The FastConformer model emits standard Arabic with full tashkīl. A unit
/// collapses `base + any immediately-repeated base + trailing marks` into one
/// token; matching compares `base` and `marks`, while `range` keeps the scalar
/// span so the heard text can be recovered.
///
/// `repeatCount` counts immediately-adjacent identical base letters. It is NOT
/// shadda (which is the `ّ` mark, see `hasShadda`) — it captures the model's
/// streaming chunk-boundary doubling (بِسْمِْمِ, الرَّححِيمِ) and true written
/// gemination (الله's لل), which the boundary-merge logic keys off.
public struct ArabicUnit: Sendable, Equatable {
    public let text: String
    public let base: Unicode.Scalar
    public let repeatCount: Int
    /// Trailing marks after the base repeats (normalized to the core set
    /// ً ٌ ٍ َ ُ ِ ّ ْ).
    public let marks: String
    public let range: Range<Int>

    public init(text: String, base: Unicode.Scalar, repeatCount: Int,
                marks: String, range: Range<Int>) {
        self.text = text
        self.base = base
        self.repeatCount = repeatCount
        self.marks = marks
        self.range = range
    }

    /// The `ّ` (shadda) is written; consonant doubling / idghām.
    public var hasShadda: Bool { marks.unicodeScalars.contains(ArabicText.shadda) }
    /// The recognizer emitted `<unk>` for this span. It is evidence that audio
    /// existed, but never evidence that the reciter said a wrong word.
    public var isUnknown: Bool { base == ArabicText.unknown }

    /// The vowel identity — trailing marks WITHOUT shadda. Two units differ in
    /// haraka (لحن) when their `haraka` differs even though `base` matches.
    public var haraka: String {
        String(String.UnicodeScalarView(marks.unicodeScalars.filter { $0 != ArabicText.shadda }))
    }
}

/// Normalization + chunking of Quranic Arabic into `ArabicUnit`s.
///
/// The same normalizer runs over BOTH the model's output and the reference
/// (Uthmani `aya_text`), so they land in one canonical space: hamzat-waṣl and
/// dagger-alef become plain alef, alef-maqṣūra becomes yāʾ, tatweel and the
/// small Quranic annotation marks are dropped, and only the eight core tashkīl
/// marks survive. This is the model's native alphabet.
public enum ArabicText {
    static let shadda: Unicode.Scalar = "\u{0651}"
    static let unknown: Unicode.Scalar = "\u{FFFD}"

    /// The eight core tashkīl marks kept as a unit's `marks`.
    private static let markScalars = Set<Unicode.Scalar>([
        "\u{064B}", "\u{064C}", "\u{064D}",           // tanwīn: fatḥatān ḍammatān kasratān
        "\u{064E}", "\u{064F}", "\u{0650}",           // fatḥa ḍamma kasra
        "\u{0651}", "\u{0652}",                       // shadda, sukūn
    ])

    /// Letter substitutions that make reference and model output agree.
    private static let letterMap: [Unicode.Scalar: Unicode.Scalar] = [
        "\u{0671}": "\u{0627}",  // hamzat waṣl ٱ → ا
        "\u{0670}": "\u{0627}",  // dagger/superscript alef ـٰ → ا (written madd)
        "\u{0622}": "\u{0627}",  // alef madda آ → ا
        "\u{0649}": "\u{064A}",  // alef maqṣūra ى → ي
    ]

    /// Scalars removed outright: tatweel and the small high Quranic annotation
    /// marks the model never emits. Everything not a letter, a kept mark, or a
    /// mapped scalar is dropped by `isDroppable`.
    private static func isDroppable(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        if v == 0x0640 { return true }                       // tatweel
        if (0x0610...0x061A).contains(v) { return true }     // small high signs
        if (0x06D6...0x06ED).contains(v) { return true }     // Quranic annotation marks
        if (0x0653...0x065F).contains(v) { return true }     // maddah/hamza-above region marks
        if (0x08D3...0x08FF).contains(v) { return true }     // extended tashkīl block
        if v == 0x200F || v == 0x200E { return true }        // bidi marks
        return false
    }

    private static func isMark(_ s: Unicode.Scalar) -> Bool { markScalars.contains(s) }

    /// Maps one raw scalar to its canonical form, or nil to drop it.
    private static func canonicalScalar(_ s: Unicode.Scalar) -> Unicode.Scalar? {
        if s == unknown { return s }
        if let mapped = letterMap[s] { return mapped }
        if isMark(s) { return s }
        if isDroppable(s) { return nil }
        if CharacterSet.whitespacesAndNewlines.contains(s) { return nil }
        return s
    }

    /// Canonicalizes a string into the comparison alphabet (letters + core
    /// marks only). Used for display cleanup and search keys.
    public static func normalize(_ text: String) -> String {
        var out: [Unicode.Scalar] = []
        for s in text.unicodeScalars {
            if let c = canonicalScalar(s) { out.append(c) }
        }
        return String(String.UnicodeScalarView(out))
    }

    /// Splits a scalar array into units. Leading marks with no base are
    /// dropped. Normalization is applied per scalar as it is consumed, and
    /// `range` refers to the ORIGINAL (pre-normalized) scalar indices so the
    /// caller's timestamps and buffer slicing stay aligned.
    public static func chunk(_ scalars: [Unicode.Scalar]) -> [ArabicUnit] {
        var output: [ArabicUnit] = []
        var index = 0
        while index < scalars.count {
            guard let base = canonicalScalar(scalars[index]) else { index += 1; continue }
            if isMark(base) { index += 1; continue }   // stray mark, no base
            let start = index
            var text = String(base)
            var repeatCount = 1
            index += 1
            while index < scalars.count, let c = canonicalScalar(scalars[index]), c == base {
                text.unicodeScalars.append(c)
                repeatCount += 1
                index += 1
            }
            var marks = ""
            while index < scalars.count {
                guard let c = canonicalScalar(scalars[index]) else { index += 1; continue }
                guard isMark(c) else { break }
                text.unicodeScalars.append(c)
                marks.unicodeScalars.append(c)
                index += 1
            }
            output.append(ArabicUnit(text: text, base: base, repeatCount: repeatCount,
                                     marks: marks, range: start..<index))
        }
        return output
    }

    public static func chunk(_ value: String) -> [ArabicUnit] {
        chunk(Array(value.unicodeScalars))
    }

    /// Plain Arabic fit to show a reciter. The model already emits readable
    /// Arabic, so this only canonicalizes (drops tatweel / annotation marks,
    /// maps hamzat-waṣl and dagger-alef). Harakāt are deliberately KEPT —
    /// telling someone they read طُ instead of طَ is the point of a haraka error.
    public static func readable(_ input: String) -> String {
        normalize(input)
    }
}
