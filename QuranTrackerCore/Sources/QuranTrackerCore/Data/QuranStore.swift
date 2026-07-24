import Foundation

/// One ayah with its display text and per-word reference the matcher listens
/// for. The reference is the ayah's Uthmani Arabic, normalized into the
/// model's native Arabic output space.
public struct QuranVerse: Identifiable, Sendable, Equatable {
    public var id: String { "\(surah):\(ayah)" }
    public let surah: Int
    public let ayah: Int
    public let surahNameAr: String
    public let surahNameEn: String
    /// Standard Unicode Uthmani words, suitable for any Arabic-capable font.
    public let uthmaniWords: [String]
    /// Standard readable Arabic words.
    public let readableWords: [String]
    public let ayahMarker: String
    /// Per-word reference — what the matcher expects to hear, normalized into
    /// the model's Arabic space (`ArabicText.normalize`).
    public let referenceWords: [String]

    /// Words for UI display, aligned to `referenceWords` when possible.
    public var displayWords: [String] {
        if readableWords.count == referenceWords.count { return readableWords }
        if uthmaniWords.count == referenceWords.count { return uthmaniWords }
        return readableWords.isEmpty ? uthmaniWords : readableWords
    }
}

public struct SurahInfo: Identifiable, Sendable, Equatable {
    public var id: Int { number }
    public let number: Int
    public let nameAr: String
    public let nameEn: String
    public let ayahCount: Int
}

/// Immutable store of the whole Quran's reference text, loaded once from the
/// bundled JSON (`text_uthmani` per ayah).
public struct QuranStore: Sendable {
    private let bySurah: [Int: [QuranVerse]]
    public let surahs: [SurahInfo]

    public enum DataError: Error {
        case missingResource
        case invalidJSON
    }

    public static func load() throws -> QuranStore {
        guard let url = Bundle.module.url(forResource: "quran_reference",
                                          withExtension: "json") else {
            throw DataError.missingResource
        }
        return try QuranStore(jsonData: try Data(contentsOf: url, options: .mappedIfSafe))
    }

    public init(jsonData: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]] else {
            throw DataError.invalidJSON
        }
        var parsed: [QuranVerse] = []
        parsed.reserveCapacity(root.count)
        let basmala = ["بِسْمِ", "ٱللَّهِ", "ٱلرَّحْمَٰنِ", "ٱلرَّحِيمِ"]
            .map { ArabicText.chunk($0).map(\.base) }
        for json in root {
            guard let surah = json["surah"] as? Int,
                  let ayah = json["ayah"] as? Int else { continue }
            let uthmaniText = (json["text_uthmani"] as? String ?? "")
                .replacingOccurrences(of: "\u{FEFF}", with: "")
            var uthmaniWords = uthmaniText
                .split(whereSeparator: { $0.isWhitespace }).map(String.init)
            // This source includes the traditional, unnumbered basmala before
            // each surah's first ayah. Keep Al-Fatiha 1:1, where the basmala is
            // the numbered ayah, and remove the prefix everywhere else so
            // tracking stays aligned to standard surah/ayah coordinates.
            if surah != 1, ayah == 1,
               uthmaniWords.prefix(basmala.count)
                   .map({ ArabicText.chunk($0).map(\.base) }) == basmala {
                uthmaniWords.removeFirst(basmala.count)
            }
            let readableWords = uthmaniWords
            // The matcher reference is the ayah's own Arabic, canonicalized into
            // the model's output space (hamzat-waṣl/dagger-alef → alef, etc.).
            let referenceWords = readableWords
                .map { ArabicText.normalize($0) }
                .filter { !$0.isEmpty }
            parsed.append(QuranVerse(
                surah: surah, ayah: ayah,
                surahNameAr: json["surah_name"] as? String ?? "",
                surahNameEn: json["surah_name_en"] as? String ?? "",
                uthmaniWords: uthmaniWords,
                readableWords: readableWords,
                ayahMarker: "",
                referenceWords: referenceWords
            ))
        }
        parsed.sort { ($0.surah, $0.ayah) < ($1.surah, $1.ayah) }
        let grouped = Dictionary(grouping: parsed, by: \.surah)
        bySurah = grouped
        surahs = (1...114).compactMap { number in
            guard let verses = grouped[number], let first = verses.first else { return nil }
            return SurahInfo(number: number, nameAr: first.surahNameAr,
                             nameEn: first.surahNameEn, ayahCount: verses.count)
        }
    }

    public func verse(surah: Int, ayah: Int) -> QuranVerse? {
        bySurah[surah]?.first { $0.ayah == ayah }
    }

    public func verses(surah: Int, ayahs: ClosedRange<Int>) -> [QuranVerse] {
        (bySurah[surah] ?? []).filter { ayahs.contains($0.ayah) }
    }

    public func ayahCount(surah: Int) -> Int {
        bySurah[surah]?.count ?? 0
    }

    /// The verse that follows in recitation order (crosses surah boundaries).
    public func nextVerse(after verse: QuranVerse) -> QuranVerse? {
        if let next = bySurah[verse.surah]?.first(where: { $0.ayah == verse.ayah + 1 }) {
            return next
        }
        return bySurah[verse.surah + 1]?.first
    }
}
