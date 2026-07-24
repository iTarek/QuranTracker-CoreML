import Testing
@testable import QuranTrackerCore

// Shared store — loading the reference JSON once for the whole suite.
private let store = try! QuranStore.load()

private func fatiha(_ ayah: Int) -> QuranVerse { store.verse(surah: 1, ayah: ayah)! }

private extension WordMatcher {
    /// Collects events from feeding the full Arabic text of `words` at once.
    mutating func feedWords(_ words: [String], isFinal: Bool = false) -> [MatcherEvent] {
        feed(words.joined(), isFinal: isFinal)
    }
}

private func committedIndices(_ events: [MatcherEvent]) -> [(index: Int, verdict: WordVerdict)] {
    events.compactMap {
        if case let .committed(wordIndex, verdict, _, _) = $0 { return (wordIndex, verdict) }
        return nil
    }
}

private func isCompleted(_ events: [MatcherEvent]) -> Bool {
    events.contains { if case .verseCompleted = $0 { return true } else { return false } }
}

private func rewindIndices(_ events: [MatcherEvent]) -> [Int] {
    events.compactMap {
        if case let .rewound(toWordIndex) = $0 { return toWordIndex }
        return nil
    }
}

@Suite struct ArabicTextTests {
    @Test func chunkingMergesRepeatsAndAttachesMarks() {
        // اللَّهِ → ا · للَّ · هِ  (adjacent لل merged with repeatCount 2, shadda
        // and fatha attached, then هِ).
        let units = ArabicText.chunk("اللَّهِ")
        #expect(units.map(\.base) == ["ا", "ل", "ه"])
        #expect(units.map(\.repeatCount) == [1, 2, 1])
        #expect(units[1].hasShadda)
        #expect(units[1].haraka == "\u{064E}")   // fatha, shadda excluded
    }

    @Test func chunkRangesCoverSourceScalars() {
        let source = "الْحَمْدُ"
        let units = ArabicText.chunk(source)
        #expect(units.last!.range.upperBound == source.unicodeScalars.count)
        #expect(units.map(\.base) == ["ا", "ل", "ح", "م", "د"])
    }

    @Test func normalizationMapsWaslAndDaggerAlefToPlainAlef() {
        // ٱلرَّحْمَـٰنِ → الرَّحْمَانِ (hamzat-waṣl and dagger-alef → ا).
        let n = ArabicText.normalize("ٱلرَّحْمَـٰنِ")
        #expect(n.unicodeScalars.contains("ا"))
        #expect(!n.unicodeScalars.contains("\u{0671}"))   // no hamzat waṣl
        #expect(!n.unicodeScalars.contains("\u{0670}"))   // no dagger alef
    }

    @Test func normalizationDropsTatweelAndAnnotationMarks() {
        #expect(ArabicText.normalize("رَبـِّ") == ArabicText.normalize("رَبِّ")) // tatweel gone
    }

    @Test func shaddaIsAMarkNotADoubledLetter() {
        let unit = ArabicText.chunk("رَبِّ").last!  // بِّ
        #expect(unit.base == "ب")
        #expect(unit.hasShadda)
        #expect(unit.repeatCount == 1)             // NOT doubled at the base level
    }
}

@Suite struct ArabicCostTests {
    @Test func alefAndHaAreNotFree() {
        // The pair behind the old آبائهم/به false green.
        #expect(ArabicCost.baseCost("ا", "ه") == 1.0)
        #expect(ArabicCost.baseCost("ا", "ح") == 1.0)
    }

    @Test func hamzaFamilyIsNearlyFree() {
        #expect(ArabicCost.baseCost("ء", "ا") == 0.1)
        #expect(ArabicCost.baseCost("أ", "إ") == 0.1)
    }

    @Test func acousticNeighborsCostQuarter() {
        #expect(ArabicCost.baseCost("ك", "ق") == 0.25)
        #expect(ArabicCost.baseCost("ت", "ط") == 0.25)
        #expect(ArabicCost.baseCost("ن", "م") == 0.25)
    }

    @Test func residualLetterVariantsAreFree() {
        #expect(ArabicCost.baseCost("ى", "ي") == 0.0)
        #expect(ArabicCost.baseCost("ة", "ه") == 0.0)
    }

    @Test func harakaMismatchCostsTenth() {
        let heard = ArabicText.chunk("بِ")[0]
        let reference = ArabicText.chunk("بَ")[0]
        #expect(ArabicCost.substitutionCost(heard: heard, reference: reference) == 0.1)
    }

    @Test func shaddaMismatchCostsQuarter() {
        // A missing shadda on a consonant is a real reading difference.
        let doubled = ArabicText.chunk("بِّ")[0]
        let single = ArabicText.chunk("بِ")[0]
        #expect(ArabicCost.substitutionCost(heard: single, reference: doubled) == 0.25)
    }
}

@Suite struct ArabicSimilarityTests {
    private func units(_ text: String) -> [ArabicUnit] { ArabicText.chunk(text) }

    @Test func identicalIsPerfect() {
        let m = ArabicSimilarity.metrics(reference: units("الْحَمْدُ"), predicted: units("الْحَمْدُ"))
        #expect(m.similarity == 1.0)
        #expect(m.tailMatched)
    }

    @Test func neighborSubstitutionIsGraded() {
        // ت heard as ط: forgivable (0.25) but not free.
        let m = ArabicSimilarity.metrics(reference: units("تب"), predicted: units("طب"))
        #expect(abs(m.similarity - 0.875) < 0.001)
    }

    @Test func neighborTailDoesNotAnchor() {
        // م for a final ن is cheap in the body but must NOT prove the ending.
        let m = ArabicSimilarity.metrics(reference: units("سن"), predicted: units("سم"))
        #expect(m.similarity > 0.8)
        #expect(!m.tailMatched)
    }

    @Test func unrelatedTextScoresLow() {
        let m = ArabicSimilarity.metrics(reference: units("الْحَمْدُ"), predicted: units("ششش"))
        #expect(m.similarity < 0.4)
    }

    @Test func maddLengthDifferenceIsCheap() {
        // العالمين (madd alef written) vs العلمين (dagger-alef normalized away
        // to no alef, if a reference ever lacks it) — a single long-vowel gap
        // must stay cheap, not a wrong word.
        let withAlef = units("الْعَالَمِين")
        let withoutAlef = units("الْعَلَمِين")
        let m = ArabicSimilarity.metrics(reference: withAlef, predicted: withoutAlef)
        #expect(m.similarity > 0.9)
    }

    @Test func streamingBoundaryDoublingIsCheap() {
        // The model doubles chunk-boundary sounds: بِسْمِ heard as بِسْمِمِ. The
        // duplicated final unit must be nearly free, not a wrong word.
        let m = ArabicSimilarity.metrics(reference: units("بِسْمِ"), predicted: units("بِسْمِمِ"))
        #expect(m.similarity > 0.9)
    }

    @Test func minNormalizationLengthProtectsShortWords() {
        let reference = units("بِهِ")
        let heard = units("بِسِ")
        let strict = ArabicSimilarity.metrics(reference: reference, predicted: heard)
        #expect(abs(strict.similarity - 0.5) < 0.001)
        let floored = ArabicSimilarity.metrics(reference: reference, predicted: heard,
                                               minNormalizationLength: 4)
        #expect(abs(floored.similarity - 0.75) < 0.001)
    }
}

@Suite struct QuranStoreTests {
    @Test func storeLoadsWholeQuran() {
        #expect(store.surahs.count == 114)
        #expect(store.ayahCount(surah: 1) == 7)
        #expect(store.ayahCount(surah: 2) == 286)
    }

    @Test func verseWordsAlignWithReference() {
        let verse = fatiha(2)
        #expect(verse.referenceWords.count == 4)
        #expect(verse.displayWords.count == 4)
    }

    @Test func referenceIsNormalizedArabic() {
        // No hamzat-waṣl or dagger-alef survives into the matcher reference.
        for word in fatiha(1).referenceWords {
            #expect(!word.unicodeScalars.contains("\u{0671}"))
            #expect(!word.unicodeScalars.contains("\u{0670}"))
        }
    }

    @Test func nextVerseCrossesSurahBoundary() {
        let last = fatiha(7)
        let next = store.nextVerse(after: last)
        #expect(next?.surah == 2 && next?.ayah == 1)
    }
}

@Suite struct PassageLocatorTests {
    // Al-Fatiha 1:1–1:7 as the tracked passage.
    private let locator = PassageLocator(verses: (1...7).map { fatiha($0).referenceWords })

    private func units(_ words: [String]) -> [ArabicUnit] {
        ArabicText.chunk(words.joined())
    }

    @Test func locatesAJumpForwardToADistantAyah() {
        // Reciter jumped to 1:5 (إياك نعبد). The locator must find it.
        let hit = locator.locate(buffer: units(fatiha(5).referenceWords), minSimilarity: 0.78)
        #expect(hit?.verseIndex == 4) // 0-based → ayah 5
        #expect(hit?.wordIndex == 0)
    }

    @Test func locatesAJumpBackToAnEarlierAyah() {
        let hit = locator.locate(buffer: units(Array(fatiha(2).referenceWords.prefix(2))),
                                 minSimilarity: 0.78)
        #expect(hit?.verseIndex == 1) // ayah 2
        #expect(hit?.wordIndex == 0)
    }

    @Test func locatesAMidAyahWord() {
        // Reciter is at رب العالمين — mid-ayah words of 1:2.
        let hit = locator.locate(buffer: units(Array(fatiha(2).referenceWords.suffix(2))),
                                 minSimilarity: 0.78)
        #expect(hit?.verseIndex == 1)
        #expect(hit?.wordIndex == 2) // رب is word index 2
    }

    @Test func locatesWhenTheModelDropsTheBeginningOfTheFirstWord() {
        // A real-mic stream began الدِّينِ at دِينِ, then continued cleanly
        // into إِيَّاكَ نَعْبُدُ. Global context must still relocate; requiring
        // the first heard sound to equal the reference onset leaves the
        // tracker permanently stuck.
        let clipped = "دِينِ" + fatiha(5).referenceWords.joined()
        let hit = locator.locate(buffer: ArabicText.chunk(clipped),
                                 minSimilarity: 0.78)
        #expect(hit?.verseIndex == 3) // ayah 4
        #expect(hit?.wordIndex == 2) // الدين
    }

    @Test func noiseDoesNotLocateAnywhere() {
        let hit = locator.locate(buffer: ArabicText.chunk("شقرصشقرص"), minSimilarity: 0.78)
        #expect(hit == nil)
    }
}

@Suite struct WordMatcherTests {
    private func matcher(for verse: QuranVerse, continuation: QuranVerse? = nil,
                         config: MatcherConfig = MatcherConfig()) -> WordMatcher {
        var m = WordMatcher(config: config)
        m.setVerse(verse.referenceWords, continuation: continuation?.referenceWords ?? [])
        return m
    }

    @Test func perfectRecitationCommitsEveryWordCorrect() {
        let verse = fatiha(2)
        var m = matcher(for: verse)
        let events = m.feedWords(verse.referenceWords)
        let commits = committedIndices(events)
        #expect(commits.map(\.index) == Array(0..<verse.referenceWords.count))
        #expect(commits.allSatisfy { !$0.verdict.isMistake })
        #expect(isCompleted(events))
    }

    @Test func lastWordWaitsForEndpointWhenOptimisticDisabled() {
        let verse = fatiha(2)
        var config = MatcherConfig()
        config.optimisticLastWordCommit = false
        var m = matcher(for: verse, config: config)
        var events = m.feedWords(verse.referenceWords)
        var commits = committedIndices(events)
        #expect(commits.map(\.index) == Array(0..<(verse.referenceWords.count - 1)))
        #expect(!isCompleted(events))

        events = m.feed("", isFinal: true)
        commits = committedIndices(events)
        #expect(commits.map(\.index) == [verse.referenceWords.count - 1])
        #expect(isCompleted(events))
    }

    @Test func partialWordWaitsInsteadOfCommitting() {
        let verse = fatiha(2)
        var m = matcher(for: verse)
        let firstWord = verse.referenceWords[0]
        let half = String(String.UnicodeScalarView(Array(firstWord.unicodeScalars).prefix(3)))
        let events = m.feed(half)
        #expect(committedIndices(events).isEmpty)
        #expect(m.currentWordIndex == 0)
    }

    @Test func continuationIntoNextVerseCompletesWithoutEndpoint() {
        let verse = fatiha(2)
        let next = fatiha(3)
        var m = matcher(for: verse, continuation: next)
        let stream = verse.referenceWords.joined() + next.referenceWords[0] + next.referenceWords[1]
        let events = m.feed(stream)
        #expect(isCompleted(events))
        let last = committedIndices(events).last
        #expect(last?.index == verse.referenceWords.count - 1)
        #expect(last.map { !$0.verdict.isMistake } == true)
        #expect(!m.bufferText.isEmpty)
    }

    @Test func wrongWordIsCommittedAsMistake() {
        let verse = fatiha(2)
        var m = matcher(for: verse)
        _ = m.feed(verse.referenceWords[0]) // word 0 correct
        var events = m.feed("شَقَرَو")       // word 1 replaced by unrelated sounds
        #expect(committedIndices(events).isEmpty) // noise alone decides nothing
        events = m.feed(verse.referenceWords[2] + verse.referenceWords[3], isFinal: true)
        let commits = committedIndices(events)
        #expect(commits.first?.index == 1)
        #expect(commits.first?.verdict.isMistake == true)
        #expect(commits.map(\.index).contains(2))
        #expect(isCompleted(events))
    }

    @Test func noiseBeforeVerseStartIsIgnored() {
        let verse = fatiha(2)
        var m = matcher(for: verse)
        var events = m.feed("طَرِيق") // pre-recitation chatter
        #expect(committedIndices(events).isEmpty)
        events = m.feedWords(Array(verse.referenceWords[0...1]))
        let commits = committedIndices(events)
        #expect(commits.first?.index == 0)
        #expect(commits.first?.verdict.isMistake == false)
    }

    @Test func longNoiseIsTrimmedAndTrackingStillWorks() {
        let verse = fatiha(2)
        var m = matcher(for: verse)
        for _ in 0..<40 { _ = m.feed("شَرِقَظُ") }
        #expect(m.bufferText.unicodeScalars.count < 200)
        let events = m.feedWords(Array(verse.referenceWords[0...1]))
        #expect(committedIndices(events).first?.index == 0)
    }

    @Test func hypothesisRewriteViaReplaceTail() {
        let verse = fatiha(2)
        var m = matcher(for: verse)
        let word0 = Array(verse.referenceWords[0].unicodeScalars)
        // Recognizer first guesses a wrong tail for word 0…
        _ = m.feed(String(String.UnicodeScalarView(word0.dropLast(2))) + "شش")
        #expect(m.currentWordIndex == 0)
        // …then rewrites it to the correct ending and continues into word 1.
        let fixedTail = String(String.UnicodeScalarView(word0.suffix(2)))
        let events = m.replaceTail(backtrack: 2, with: fixedTail + verse.referenceWords[1])
        let commits = committedIndices(events)
        #expect(commits.first?.index == 0)
        #expect(commits.first?.verdict.isMistake == false)
    }

    @Test func repeatedMistakenWordIsRedeemedByRewind() {
        // User misses word 1, continues to word 2, pauses (endpoint settles the
        // mistake), then goes back and repeats word 1 correctly — the tracker
        // rewinds: word 1 turns green, word 2 pending again and re-tracked.
        let verse = fatiha(2)
        var m = matcher(for: verse)
        _ = m.feed(verse.referenceWords[0])
        var events = m.feed("شَقَرَو" + verse.referenceWords[2]) // wrong word, then word 2
        #expect(committedIndices(events).isEmpty)

        events = m.feed("", isFinal: true) // pause: endpoint settles the skip
        var commits = committedIndices(events)
        #expect(commits.contains { $0.index == 1 && $0.verdict.isMistake })
        #expect(commits.contains { $0.index == 2 && !$0.verdict.isMistake })

        // The user goes back and repeats the missed word correctly.
        events = m.feed(verse.referenceWords[1])
        #expect(rewindIndices(events) == [1])
        commits = committedIndices(events)
        #expect(commits.first?.index == 1)
        #expect(commits.first?.verdict.isMistake == false)
        #expect(m.currentWordIndex == 2)

        events = m.feed(verse.referenceWords[2] + verse.referenceWords[3], isFinal: true)
        commits = committedIndices(events)
        #expect(commits.contains { $0.index == 2 && !$0.verdict.isMistake })
        #expect(commits.contains { $0.index == 3 && !$0.verdict.isMistake })
        #expect(isCompleted(events))
    }

    @Test func reRecitingFinishedAyahIsDetectedAsPreviousVerseRestart() {
        let verse2 = fatiha(2)
        let verse3 = fatiha(3)
        var m = WordMatcher()
        m.setVerse(verse2.referenceWords, continuation: verse3.referenceWords)
        var events = m.feedWords(verse2.referenceWords, isFinal: true)
        #expect(isCompleted(events))

        m.setVerse(verse3.referenceWords, continuation: fatiha(4).referenceWords,
                   previous: verse2.referenceWords)

        events = m.feed(verse2.referenceWords[0] + verse2.referenceWords[1])
        #expect(events.contains {
            if case .rewoundToPreviousVerse = $0 { return true } else { return false }
        })
        #expect(committedIndices(events).isEmpty) // detect only, no consumption

        m.setVerse(verse2.referenceWords, continuation: verse3.referenceWords,
                   previous: [], keepBuffer: true)
        events = m.feed("")
        let commits = committedIndices(events)
        #expect(commits.contains { $0.index == 0 && !$0.verdict.isMistake })
        #expect(commits.contains { $0.index == 1 && !$0.verdict.isMistake })
    }

    @Test func basmalaPreambleIsConsumedSilentlyBeforeTheRealFirstWord() {
        // Reciting Al-Ikhlas, the reciter says the basmala first (near-universal
        // practice), then قل هو الله أحد. With the basmala offered as a preamble,
        // both commit clean — no false mistake on قل/هو.
        let ikhlas = store.verse(surah: 112, ayah: 1)!.referenceWords
        let basmala = fatiha(1).referenceWords
        var m = WordMatcher()
        m.setVerse(ikhlas, preamble: basmala)
        let events = m.feed(basmala.joined() + ikhlas.joined())
        let commits = committedIndices(events)
        #expect(commits.allSatisfy { !$0.verdict.isMistake && !$0.verdict.isUnheard })
        #expect(commits.map(\.index) == Array(0..<ikhlas.count))
        #expect(isCompleted(events))
    }

    @Test func realWordZeroCommitsImmediatelyWhenNoPreambleIsSaid() {
        let ikhlas = store.verse(surah: 112, ayah: 1)!.referenceWords
        var m = WordMatcher()
        m.setVerse(Array(ikhlas.prefix(2)), preamble: fatiha(1).referenceWords)
        let commits = committedIndices(m.feed(ikhlas[0] + ikhlas[1]))
        #expect(commits.map(\.index) == [0, 1])
        #expect(commits.allSatisfy { !$0.verdict.isMistake })
    }

    @Test func mistakeVerdictsCarryTheirReasonForHostUIs() {
        // Wrong haraka: بِسْمُ for بِسْمِ (strict flags it). The detail pinpoints
        // the exact sound — a host shows "مِ ← مُ".
        var haraka = WordMatcher(config: .preset(.strict))
        haraka.setVerse(fatiha(1).referenceWords)
        let harakaVerdict = committedIndices(haraka.feed("بِسْمُ")).first?.verdict
        #expect(harakaVerdict?.mistakeReason == .wrongHaraka)
        #expect(harakaVerdict?.mistakeDetail?.expected == "مِ")
        #expect(harakaVerdict?.mistakeDetail?.heard == "مُ")

        // Wrong shadda: رَبِ for رَبِّ (strict only).
        var shadda = WordMatcher(config: .preset(.strict))
        shadda.setVerse(["رَبِّ", "الْعَالَمِينَ"])
        let shaddaVerdict = committedIndices(
            shadda.feed("رَبِ" + "الْعَالَمِينَ")).first?.verdict
        #expect(shaddaVerdict?.mistakeReason == .wrongShadda)

        // Wrong word: substantial, clearly different audio in place of هُوَ.
        // (Uses أَحَدٌ/الصَّمَدُ as the following words — neither ends in هُ, so the
        // skipped word cannot hide as a suffix of a neighbour.)
        var wrong = WordMatcher(config: .preset(.normal))
        wrong.setVerse(["قُلْ", "هُوَ", "أَحَدٌ", "الصَّمَدُ"])
        _ = wrong.feed("قُلْ")
        let wrongVerdict = committedIndices(
            wrong.feed("طَخَثَق" + "أَحَدٌ" + "الصَّمَدُ"))
            .first { $0.index == 1 }?.verdict
        #expect(wrongVerdict?.mistakeReason == .wrongWord)

        // Skipped: a MID-verse word dropped without a trace.
        var skip = WordMatcher(config: .preset(.strict))
        skip.setVerse(fatiha(2).referenceWords)
        _ = skip.feed(fatiha(2).referenceWords[0])
        let skipVerdict = committedIndices(
            skip.feed(fatiha(2).referenceWords[2] + fatiha(2).referenceWords[3]))
            .first { $0.index == 1 }?.verdict
        #expect(skipVerdict?.mistakeReason == .skipped)
    }

    @Test func skippingAMidVerseWordAndContinuingFlagsItSkippedNotWrong() {
        // The reciter skips أنعمت and goes straight to عليهم. The engine must
        // mark أنعمت SKIPPED and عليهم CORRECT — not attribute عليهم's audio to
        // أنعمت as a "wrong word".
        let verse = fatiha(7)
        var m = WordMatcher(config: .preset(.strict))
        m.setVerse(verse.referenceWords)
        _ = m.feed(verse.referenceWords[0] + verse.referenceWords[1]) // صراط الذين
        let events = m.feed(verse.referenceWords[3] + verse.referenceWords[4]
                            + verse.referenceWords[5])
        let commits = committedIndices(events)
        let anamt = commits.first { $0.index == 2 }?.verdict
        let alayhim = commits.first { $0.index == 3 }?.verdict
        #expect(anamt?.mistakeReason == .skipped)
        #expect(alayhim?.isMistake == false)
    }

    @Test func aWordDroppedWithoutATraceIsFlaggedSkipped() {
        // The reciter went straight from الحمد to رب — لله was never said and
        // the model produced nothing for it. Strict mode opts into treating
        // this as a skip; normal keeps the same evidence grey because the
        // streaming model can erase correctly recited words too.
        let verse = fatiha(2)
        var m = WordMatcher(config: .preset(.strict))
        m.setVerse(verse.referenceWords)
        let events = m.feed(verse.referenceWords[0])
            + m.feed(verse.referenceWords[2] + verse.referenceWords[3])
        let dropped = committedIndices(events).first { $0.index == 1 }?.verdict
        #expect(dropped?.mistakeReason == .skipped)
    }

    @Test func aGarbledWordStaysUnheardNotSkipped() {
        // The reciter DID say the word; the model garbled it to a fragment.
        // That is uncertainty, not a proven skip — must stay `.unheard`.
        let verse = fatiha(2)
        var m = WordMatcher(config: .preset(.normal))
        m.setVerse(verse.referenceWords)
        let events = m.feed(verse.referenceWords[0])
            + m.feed("لِ" + verse.referenceWords[2] + verse.referenceWords[3])
        let garbled = committedIndices(events).first { $0.index == 1 }?.verdict
        #expect(garbled?.isUnheard == true)
    }

    @Test func aCollapsedMultiwordPhraseBeforeAGarbledAnchorIsNeverFalseRed() {
        // FastConformer can collapse several words after a pause and glue the
        // only surviving fragment onto the next anchor. The fragment proves
        // audio existed across the span; the empty slots are uncertainty, not
        // proven forgotten words.
        let verse = fatiha(2)
        var matcher = WordMatcher(config: .preset(.normal))
        matcher.setVerse(verse.referenceWords)
        let events = matcher.feed("تَِّْ" + verse.referenceWords[2]
                                  + verse.referenceWords[3], isFinal: true)
        let skipped = committedIndices(events).filter { $0.index < 2 }
        #expect(!skipped.isEmpty)
        #expect(skipped.allSatisfy { $0.verdict.isUnheard })
    }

    @Test func carriedAudioAfterRelocationCannotBecomeAFalseWrongWord() {
        // Real Fatiha audio relocated from the clipped tail of المستقيم into
        // ayah 7. That stale tail preceded a clean أنعمت anchor and was
        // initially blamed on الذين. A relocation breaks ownership of the
        // carried prefix, so it must remain grey.
        var matcher = WordMatcher(config: .preset(.normal))
        matcher.setVerse(["صِرَاطَ", "الَّذِينَ", "أَنْعَمْتَ"],
                         startWord: 1, keepBuffer: true)
        matcher.markAudioDiscarded()
        let events = matcher.feed("رِسْتَقِنَأَنْعَمْتَ", isFinal: true)
        let verdict = committedIndices(events).first { $0.index == 1 }?.verdict
        #expect(verdict?.isUnheard == true)
    }

    @Test func skipDetectionIsOffForEasyAndNormal() {
        let verse = fatiha(2)
        for preset in [MatcherConfig.preset(.easy), .preset(.normal)] {
            var matcher = WordMatcher(config: preset)
            matcher.setVerse(verse.referenceWords)
            let events = matcher.feed(verse.referenceWords[0])
                + matcher.feed(verse.referenceWords[2] + verse.referenceWords[3])
            let dropped = committedIndices(events).first { $0.index == 1 }?.verdict
            #expect(dropped?.isUnheard == true)
        }
    }

    @Test func clearlyDifferentWordIsAMistakeAtEveryLevel() {
        for preset in [MatcherConfig.preset(.easy), .preset(.normal), .preset(.strict)] {
            var m = WordMatcher(config: preset)
            m.setVerse(fatiha(2).referenceWords)
            _ = m.feed(fatiha(2).referenceWords[0])
            let commits = committedIndices(
                m.feed("شَقَرَوشَقَرَو" + fatiha(2).referenceWords[2]
                       + fatiha(2).referenceWords[3]))
            #expect(commits.contains { $0.index == 1 && $0.verdict.isMistake })
        }
    }

    @Test func aFragmentIsUnheardAtEveryLevel() {
        // A word the model only caught a fragment of stays `.unheard` (grey) in
        // EVERY mode, strict included — a fragment usually means the MODEL
        // garbled it, not the reciter, and red on it is a false accusation.
        func verdictForFragment(_ preset: MatcherConfig) -> WordVerdict? {
            var m = WordMatcher(config: preset)
            m.setVerse(fatiha(2).referenceWords)
            _ = m.feed(fatiha(2).referenceWords[0])
            let events = m.feed("لِ" + fatiha(2).referenceWords[2] + fatiha(2).referenceWords[3])
            return committedIndices(events).first { $0.index == 1 }?.verdict
        }
        #expect(verdictForFragment(.preset(.easy))?.isUnheard == true)
        #expect(verdictForFragment(.preset(.normal))?.isUnheard == true)
        #expect(verdictForFragment(.preset(.strict))?.isUnheard == true)
    }

    @Test func anUnknownModelTokenCanNeverBecomeAFalseRed() {
        let verse = fatiha(2)
        for preset in [MatcherConfig.preset(.easy), .preset(.normal), .preset(.strict)] {
            var matcher = WordMatcher(config: preset)
            matcher.setVerse(verse.referenceWords)
            _ = matcher.feed(verse.referenceWords[0])
            let events = matcher.feed("����" + verse.referenceWords[2]
                                      + verse.referenceWords[3])
            let verdict = committedIndices(events).first { $0.index == 1 }?.verdict
            #expect(verdict?.isUnheard == true)
        }
    }

    @Test func restartingAyahRewindsToItsBeginning() {
        let verse = fatiha(2)
        var m = matcher(for: verse)
        var events = m.feed(verse.referenceWords[0] + verse.referenceWords[1] + verse.referenceWords[2])
        #expect(committedIndices(events).map(\.index) == [0, 1, 2])

        events = m.feed(verse.referenceWords[0]) // restart: الحمد again
        #expect(rewindIndices(events) == [0])
        let commits = committedIndices(events)
        #expect(commits.first?.index == 0)
        #expect(commits.first?.verdict.isMistake == false)
        #expect(m.currentWordIndex == 1)

        let rest = m.feed(verse.referenceWords[1] + verse.referenceWords[2] + verse.referenceWords[3],
                          isFinal: true)
        let restCommits = committedIndices(rest)
        #expect(restCommits.map(\.index) == [1, 2, 3])
        #expect(restCommits.allSatisfy { !$0.verdict.isMistake })
        #expect(isCompleted(rest))
    }

    @Test func ignoredMistakeStaysRedWhenUserMovesOn() {
        let verse = fatiha(2)
        var m = matcher(for: verse)
        _ = m.feed(verse.referenceWords[0])
        var events = m.feed("شَقَرَو" + verse.referenceWords[2])
        #expect(committedIndices(events).isEmpty)
        events = m.feed(verse.referenceWords[3], isFinal: true)
        let commits = committedIndices(events)
        #expect(commits.contains { $0.index == 1 && $0.verdict.isMistake })
        #expect(commits.contains { $0.index == 2 && !$0.verdict.isMistake })
        #expect(commits.contains { $0.index == 3 && !$0.verdict.isMistake })
        #expect(isCompleted(events))
    }

    @Test func skippedVerseOpeningIsReportedAndTrackingContinues() {
        // Reciter jumps to رب العالمين, dropping الحمد لله. The tracker follows
        // (does not stall). No audio arrived for the dropped words, so they are
        // `.unheard` (grey) — the engine will not accuse.
        let verse = fatiha(2)
        var m = matcher(for: verse)
        let events = m.feed(verse.referenceWords[2] + verse.referenceWords[3])
        let commits = committedIndices(events)
        #expect(commits.contains { $0.index == 0 && $0.verdict.isUnheard })
        #expect(commits.contains { $0.index == 1 && $0.verdict.isUnheard })
        #expect(commits.contains { $0.index == 2 && !$0.verdict.isMistake })
        #expect(commits.contains { $0.index == 3 && !$0.verdict.isMistake })
        #expect(isCompleted(events))

        // Strict: the verse OPENING (word 0) stays grey even here.
        var strict = WordMatcher(config: .preset(.strict))
        strict.setVerse(verse.referenceWords)
        let strictCommits = committedIndices(
            strict.feed(verse.referenceWords[2] + verse.referenceWords[3]))
        #expect(strictCommits.contains { $0.index == 0 && $0.verdict.isUnheard })
    }

    @Test func deepDropIsRecoveredByEscalatingLookahead() {
        // الحمد لله missing and رب mangled — three words effectively gone,
        // deeper than the base lookahead. Stuck cycles must widen the search
        // until العالمين anchors, and flowing into the next verse proves it.
        let verse = fatiha(2)
        var m = matcher(for: verse, continuation: fatiha(3))
        _ = m.feed(verse.referenceWords[3])     // العالمين — 3 words ahead, beyond base lookahead
        _ = m.feed("")                          // stuck cycles widen lookahead
        _ = m.feed("")
        // Recitation flows into the next verse → continuation proves the last word.
        let events = m.feed(fatiha(3).referenceWords.joined())
        let commits = committedIndices(events)
        #expect(commits.contains { $0.index == 3 && !$0.verdict.isMistake })
        #expect(isCompleted(events))
        #expect(!m.bufferText.isEmpty)
    }

    @Test func idghamPrefixCannotSkipCurrentWord() {
        // Ar-Rahman-style idgham (…مِن مَّارِجٍ مِّن نَّارٍ…): the doubled م
        // starting مارج impersonates the following مِن. No skip may happen
        // without external evidence, and م~ن neighborship must not fake it.
        var m = WordMatcher()
        m.setVerse(["مِنْ", "مَّارِجٍ", "مِّنْ", "نَّارٍ"])
        _ = m.feed("مِنْ")
        var events = m.feed("مَّ") // the shadda م — start of مارج
        #expect(committedIndices(events).isEmpty)
        events = m.feed("ارِجٍ" + "مِّنْ" + "نَّارٍ", isFinal: true)
        let commits = committedIndices(events)
        #expect(commits.allSatisfy { !$0.verdict.isMistake })
        #expect(isCompleted(events))
    }

    @Test func lastWordTerminalVowelIsNotGradedAtWaqf() {
        // The reciter STOPS on the last word (waqf), so its case vowel becomes a
        // sukun — الرَّحِيمِ read الرَّحِيمْ is correct. Only the FINAL unit of the
        // LAST word is exempt.
        let verse = fatiha(1)
        var m = WordMatcher(config: .preset(.normal))
        m.setVerse(verse.referenceWords)
        let last = verse.referenceWords[3]
        let lastWaqf = String(last.unicodeScalars.dropLast()) // drop terminal vowel
        let events = m.feed(verse.referenceWords[0] + verse.referenceWords[1]
                            + verse.referenceWords[2])
            + m.feed(lastWaqf, isFinal: true)
        let lastVerdict = committedIndices(events).first { $0.index == 3 }?.verdict
        #expect(lastVerdict?.isMistake == false)

        // A NON-final word's wrong final vowel is still flagged (not waqf).
        var m2 = WordMatcher(config: .preset(.strict))
        m2.setVerse(["بِسْمِ", "اللَّهِ"])
        let commits = committedIndices(m2.feed("بِسْمُ" + "اللَّهِ"))
        #expect(commits.first { $0.index == 0 }?.verdict.mistakeReason == .wrongHaraka)
    }

    @Test func wrongFinalHarakaIsCaughtEvenWhenRecitationFlowsOn() {
        // بِالْغَيْبِ recited بالغيبُ (final kasra→damma), flowing straight into
        // the next word. The wrong FINAL vowel must still be flagged.
        var m = WordMatcher(config: .preset(.strict))
        m.setVerse(["بِالْغَيْبِ", "وَيُقِيمُونَ", "الصَّلَاةَ"])
        let events = m.feed("بِالْغَيْبُ" + "وَيُقِيمُونَ" + "الصَّلَاةَ")
        let verdict = committedIndices(events).first { $0.index == 0 }?.verdict
        #expect(verdict?.mistakeReason == .wrongHaraka)
    }

    @Test func wrongHarakaCommitsAsMistakeInStrictOnly() {
        let verse = fatiha(1)
        var strict = WordMatcher(config: .preset(.strict))
        strict.setVerse(verse.referenceWords)
        let strictCommits = committedIndices(strict.feed("بِسْمُ"))
        #expect(strictCommits.first?.index == 0)
        #expect(strictCommits.first?.verdict.isMistake == true)

        for preset in [MatcherConfig.preset(.normal), .preset(.easy)] {
            var forgiving = WordMatcher(config: preset)
            forgiving.setVerse(verse.referenceWords)
            let commits = committedIndices(forgiving.feed("بِسْمُ"))
            #expect(commits.first?.index == 0)
            #expect(commits.first?.verdict.isMistake == false)
        }
    }

    @Test func missingShaddaCommitsAsMistakeInStrictOnly() {
        // رَبِّ recited without the doubling (رَبِ) — same letters, missing
        // shadda. Flagged in strict only.
        var strict = WordMatcher(config: .preset(.strict))
        strict.setVerse(["رَبِّ", "الْعَالَمِينَ"])
        let strictCommits = committedIndices(strict.feed("رَبِ" + "الْعَالَمِينَ"))
        #expect(strictCommits.contains { $0.index == 0 && $0.verdict.isMistake })
        #expect(strictCommits.contains { $0.index == 1 && !$0.verdict.isMistake })

        var normal = WordMatcher(config: .preset(.normal))
        normal.setVerse(["رَبِّ", "الْعَالَمِينَ"])
        let normalCommits = committedIndices(normal.feed("رَبِ" + "الْعَالَمِينَ"))
        #expect(normalCommits.contains { $0.index == 0 && !$0.verdict.isMistake })
    }

    @Test func shortWordCannotFalseMatchInsideLongerWord() {
        // Expecting بِهِ, the user says آبائهم — the scattered ب…ه inside it
        // must never commit بِهِ, even with the next word's onset present.
        var m = WordMatcher()
        m.setVerse(["بِهِ", "مِنْهُم"])
        let events = m.feed("آبَائِهِم")
        #expect(committedIndices(events).isEmpty)
        #expect(m.currentWordIndex == 0)
    }

    @Test func fullFatihaRunsCleanAcrossAllVerses() {
        // Continuous recitation of 1:1–1:7 with verse advancement, as the
        // session drives the matcher.
        var mistakes = 0
        var m = WordMatcher()
        for ayah in 1...7 {
            let verse = fatiha(ayah)
            let next = store.nextVerse(after: verse)
            m.setVerse(verse.referenceWords, continuation: next?.referenceWords ?? [],
                       keepBuffer: ayah > 1)
            let events = m.feedWords(verse.referenceWords, isFinal: ayah == 7)
            for commit in committedIndices(events) where commit.verdict.isMistake {
                mistakes += 1
            }
        }
        #expect(mistakes == 0)
    }
}
