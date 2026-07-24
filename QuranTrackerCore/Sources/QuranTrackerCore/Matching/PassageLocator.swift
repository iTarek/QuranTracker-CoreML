import Foundation

/// Global "where is the reciter?" search over the whole tracked passage.
///
/// The `WordMatcher` is deliberately local — it only scores the incoming
/// Arabic against the cursor word and a small lookahead, which is what
/// makes it reject noise so well. Its blind spot is global position: if the
/// reciter jumps to a different ayah (before or after) or a distant word,
/// the local window matches nothing and the cursor stalls.
///
/// The locator fills that blind spot. Given the recent Arabic buffer, it
/// aligns it against every word-start position in the passage and returns
/// the single best-matching location. A local window can't tell duplicate
/// words apart (Al-Fatiha's repeated الله/الرحمن); a phrase aligned against
/// the whole passage can, because the surrounding context is unique. This
/// is what lets the session relocate the cursor and never stay lost.
///
/// It is invoked only when the matcher is stuck (never on the happy path),
/// and a relocation requires high confidence — jumping is a strong claim.
public struct PassageLocator: Sendable {
    public struct Location: Sendable, Equatable {
        public let verseIndex: Int
        public let wordIndex: Int
        public let similarity: Double
    }

    private struct Word {
        let verseIndex: Int
        let wordIndex: Int
        let chunks: [ArabicUnit]
    }

    private let words: [Word]

    /// `verses` is the session range: per verse, its per-word Arabic strings.
    public init(verses: [[String]]) {
        var flattened: [Word] = []
        for (verseIndex, verse) in verses.enumerated() {
            for (wordIndex, word) in verse.enumerated() {
                let chunks = ArabicText.chunk(word.replacingOccurrences(of: " ", with: ""))
                guard !chunks.isEmpty else { continue }
                flattened.append(Word(verseIndex: verseIndex, wordIndex: wordIndex, chunks: chunks))
            }
        }
        words = flattened
    }

    public var isEmpty: Bool { words.isEmpty }

    /// Finds where the buffer's content best begins in the passage. Aligns
    /// the buffer (as "heard") against a span of consecutive passage words
    /// starting at each word, and returns the start of the best-scoring span
    /// when it clears `minSimilarity`. The session relocates the cursor
    /// there and re-tracks forward through the buffered audio.
    public func locate(buffer: [ArabicUnit], minSimilarity: Double) -> Location? {
        guard buffer.count >= 2, !words.isEmpty else {
            return nil
        }
        var best: Location?
        var bestSimilarity = minSimilarity
        for start in words.indices {
            var reference: [ArabicUnit] = []
            var index = start
            while index < words.count, reference.count < buffer.count {
                reference.append(contentsOf: words[index].chunks)
                index += 1
            }
            // Trim to the query length: metrics normalizes by reference size,
            // so a reference longer than the buffer would penalize a perfect
            // prefix match. Matching lengths lets a true location score ~1.0.
            if reference.count > buffer.count {
                reference = Array(reference.prefix(buffer.count))
            }
            let metrics = ArabicSimilarity.metrics(reference: reference, predicted: buffer)
            if metrics.similarity > bestSimilarity {
                bestSimilarity = metrics.similarity
                best = Location(verseIndex: words[start].verseIndex,
                                wordIndex: words[start].wordIndex,
                                similarity: metrics.similarity)
            }
        }
        return best
    }
}
