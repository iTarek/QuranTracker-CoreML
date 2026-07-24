import Foundation

/// WHY a word was judged a mistake — the semantic contract for host UIs.
///
/// A host app should never have to parse
/// debug strings to explain a red word: this enum says what went wrong, the
/// event's `heard` field says what the engine heard, and the host owns the
/// wording/localization of the message it shows.
public enum MistakeReason: String, Sendable, Equatable {
    /// The letters themselves differed — a different word (or a badly
    /// mispronounced one) was recited in this word's place.
    case wrongWord
    /// Letters all matched but a vowel mark differed — لحن (e.g. بِسمُ
    /// recited for بِسمِ). Flagged in `strict` only.
    case wrongHaraka
    /// Letters all matched but consonant doubling (shadda) differed
    /// (e.g. رَبِ recited for رَبِّ). Flagged in `strict` only.
    case wrongShadda
    /// The word was passed over — recitation moved on and this MID-VERSE word
    /// left no trace at all (`flagSkippedWords`, `strict` only). A verse OPENING
    /// left empty stays `.unheard` (the model drops soft onsets there), and a
    /// word that arrived only as a fragment stays `.unheard` too — silence and
    /// fragments are never graded as mistakes, in any mode.
    case skipped
}

/// Pinpoints the exact sound that went wrong, ready to display.
///
/// A whole-word message ("wrong haraka") leaves the reciter guessing WHICH
/// letter they slipped on. This narrows it to the single sound, so a host
/// can show `طَ ← طُ` — expected on one side, what was actually recited on
/// the other. Both strings are already converted to plain Arabic
/// (`ArabicText.readable`), so hosts never see model notation.
public struct MistakeDetail: Sendable, Equatable {
    /// The sound the reciter should have made, e.g. `طَ`.
    public let expected: String
    /// The sound actually recited in its place, e.g. `طُ`.
    public let heard: String
    /// Which sound of the word it was (0-based), for hosts that want to
    /// highlight the letter in place.
    public let position: Int

    public init(expected: String, heard: String, position: Int) {
        self.expected = expected
        self.heard = heard
        self.position = position
    }
}

/// Verdict for one expected word after the matcher commits it.
///
/// Three states, because the engine genuinely cannot always tell "the
/// reciter said it wrong" from "the model didn't hear it". Accusing a
/// reciter of a mistake they did not make is worse than staying silent, so
/// uncertainty gets its own state instead of being forced into `mistake`.
public enum WordVerdict: Sendable, Equatable {
    /// Heard and matched — green.
    case correct(similarity: Double)
    /// Could not make it out: nothing arrived, only a fragment did, or what
    /// arrived was too close to call. Show neutral/grey — NOT an error.
    case unheard(similarity: Double)
    /// Enough was heard, and it was clearly something else — red. `reason`
    /// says what kind of error it was; `detail` pinpoints the exact sound
    /// when the engine can (always for tashkeel errors), for display.
    case mistake(similarity: Double, reason: MistakeReason, detail: MistakeDetail?)

    public var isMistake: Bool {
        if case .mistake = self { return true }
        return false
    }

    public var isUnheard: Bool {
        if case .unheard = self { return true }
        return false
    }

    public var similarity: Double {
        switch self {
        case let .correct(value), let .unheard(value), let .mistake(value, _, _): value
        }
    }

    /// The mistake's reason, when this verdict is a mistake.
    public var mistakeReason: MistakeReason? {
        if case let .mistake(_, reason, _) = self { return reason }
        return nil
    }

    /// The exact sound that differed, when the engine could pinpoint it.
    public var mistakeDetail: MistakeDetail? {
        if case let .mistake(_, _, detail) = self { return detail }
        return nil
    }
}

/// How a verse's last word settled.
public enum VerseCompletion: Sendable, Equatable {
    /// A final pause/endpoint settled it.
    case endpoint
    /// The next verse's onset was already heard — the reciter flowed
    /// straight on. Buffer holds that onset and must carry forward.
    case continuation
    /// A near-perfect last word at the very end of the audio, nothing after
    /// yet.
    case optimistic

    /// Whether the buffer/flow should carry into the next verse (everything
    /// except a settled pause). Continuation holds the next onset;
    /// optimistic leaves an empty buffer but is still mid-flow.
    public var preservesCarryover: Bool { self != .endpoint }
}

/// Events produced by `WordMatcher.feed`.
public enum MatcherEvent: Sendable, Equatable {
    /// A word decision is final: the cursor moved past `wordIndex`.
    case committed(wordIndex: Int, verdict: WordVerdict, heard: String, timestamps: [Double])
    /// The expected word is not decided yet. `bestSimilarity` is the best
    /// score seen for it so far — UI can show it as live progress.
    case waiting(wordIndex: Int, bestSimilarity: Double, hasEnoughAudio: Bool)
    /// All words of the verse are committed. The reason says how the last
    /// word settled, which tells the session whether the reciter is still
    /// flowing (don't reset the recognizer — it would swallow the next
    /// onset) or there is a gap (safe to reset for a clean ayah start).
    case verseCompleted(VerseCompletion)
    /// The reciter went back and re-anchored at an earlier word of the
    /// verse (repeating a phrase or restarting the ayah). Words at
    /// `toWordIndex` and after are pending again; a fresh commit for
    /// `toWordIndex` follows immediately.
    case rewound(toWordIndex: Int)
    /// The audio unmistakably restarts the PREVIOUS verse. The matcher does
    /// not consume it — the session re-verses backward and replays the
    /// buffer against that verse.
    case rewoundToPreviousVerse
}

public struct MatcherConfig: Sendable {
    /// How many words past the cursor may match (mistake/skip detection).
    /// 2 catches a reciter dropping a two-word opening like الحمد لله.
    /// Safe because skips always demand external evidence and carry a
    /// heavy per-word score penalty.
    public var lookahead = 2
    /// Minimum body similarity to accept a word.
    public var acceptThreshold = 0.70
    /// Relaxed threshold for short words (≤3 chunks) and the verse anchor word 0.
    public var shortWordAcceptThreshold = 0.60
    /// At or above this similarity a word commits immediately, without
    /// waiting for the next word's first sound as evidence.
    public var instantCommitThreshold = 0.85
    /// Unexpected chunks kept in the buffer (beyond what candidates need)
    /// after a failed scan — bounds memory without losing recent audio.
    public var maxNoiseChunks = 6
    /// Score penalty per skipped noise chunk (prefers earlier, cleaner matches).
    public var noisePenaltyPerChunk = 0.02
    /// Score penalty per skipped expected word. Deliberately heavy: a word
    /// that clears its threshold, even marginally, must win over a perfect
    /// match on the word after it — otherwise batch processing (endpoint
    /// flushes, carryover) would mark slightly-imperfect words as mistakes.
    public var skipPenaltyPerWord = 0.25
    /// "Optimistic green": commit a verse's last word immediately when it
    /// matches near-perfectly (instant threshold + tail anchor) and sits at
    /// the very end of the audio — no waiting for silence or the next verse.
    /// A late hypothesis rewrite lands as noise and is absorbed by the scan.
    public var optimisticLastWordCommit = true
    /// Normalization floor for short words (the Flutter author's rule):
    /// distance is divided by max(refLength, this). 1 = off (our strict
    /// math); 4 = his forgiving behavior. Default off pending harness A/B.
    public var minNormalizationLength = 1
    /// A missed word is only called a MISTAKE when its best similarity fell
    /// below this. Above it, the reciter probably said the right word and the
    /// model garbled it, so the word is reported `.unheard` (grey) instead of
    /// accusing them. Raising this makes the tracker quicker to call a
    /// mistake; lowering it makes it more forgiving.
    public var mistakeCeiling = 0.45
    /// Whether a word that left **no trace at all** counts as forgotten.
    ///
    /// This is the honest middle ground between "never accuse" and "accuse
    /// on silence". A word the model merely garbled still produces SOMETHING
    /// (Al-Fatiha field case: يوم came through as a bare `مِ`, نعبد as `ع`) —
    /// that stays `.unheard`, since we cannot tell a mumble from a
    /// mishearing. But a word with zero units between two cleanly matched
    /// neighbours was never uttered: the reciter went straight from الحمد to
    /// رب, and the model output shows no gap to blame. Reciters want to be
    /// told when they drop a word, but the streaming model can also erase
    /// several correctly recited words. Without timing evidence those cases
    /// are indistinguishable, so this is `strict`-only; normal/easy keep the
    /// gap grey.
    public var flagSkippedWords = false
    /// Shortest word (in chunks) that may be a REWIND target. Very short
    /// words are not distinctive enough to prove "the reciter went back":
    /// وَلَ (2 chunks) matched the ۥۥل the model produced inside a garbled
    /// الضالين, and مَاا (2) matched بَاااا inside لِآبَائِهِم — both stole the
    /// cursor backwards and cascaded false mistakes. Forward matching still
    /// handles short words normally; only backwards moves need this.
    public var minRewindChunks = 3
    /// Judge HARAKA errors: a word whose letters all match but whose vowel
    /// marks differ commits as a mistake — لحن with correct letters (e.g.
    /// بِسمُ for بِسمِ). The streaming Arabic model occasionally invents or
    /// drops a vowel/sukun even for professional reciters, so this is
    /// `strict`-only. Normal mode leaves such uncertainty green rather than
    /// falsely accusing a correct reciter.
    public var flagTashkeelErrors = false
    /// Judge SHADDA/consonant-doubling errors separately from haraka: real
    /// idgham (assimilation across word boundaries, e.g. بِٱلْقِسْطِ) reads as
    /// a doubled consonant even in correct recitation, so this check has a
    /// real false-positive rate the haraka check does not. Measured on
    /// studio audio: 2 false positives (بِلقِسطِ→بِللقِسطِ, كَللَاا→ككَللَاا),
    /// both idgham-shaped. `strict` only.
    public var flagShaddaErrors = false
    public init() {}

    /// Threshold presets for the strictness dial.
    public static func preset(_ strictness: TrackingStrictness) -> MatcherConfig {
        var config = MatcherConfig()
        switch strictness {
        case .easy:
            // Most forgiving — for children and beginners. Red appears only
            // when the reciter clearly said something else entirely.
            config.acceptThreshold = 0.65
            config.shortWordAcceptThreshold = 0.55
            config.instantCommitThreshold = 0.82
            config.mistakeCeiling = 0.25
        case .normal:
            // The safe standard (mistakeCeiling 0.45). It reports words
            // with strong contradictory evidence, but does not grade silent
            // gaps, haraka, or shadda: the streaming model can erase words and
            // distort vowels, making those unsafe outside the explicitly
            // demanding strict mode.
            break
        case .strict:
            // Tuned against real audio: the ASR drops whole letters even for
            // professional reciters (Alafasy's اهدنا heard as ءِدِنَ = 0.75),
            // so strict must sit at that noise floor, not above it.
            config.acceptThreshold = 0.75
            config.shortWordAcceptThreshold = 0.70
            config.instantCommitThreshold = 0.90
            // Strict tries hardest to catch errors: it judges haraka AND
            // shadda, and is quicker to call a miss a mistake. But an UNCLEAR
            // word stays grey even here — with this model, "unclear" is
            // usually the model dropping letters (ع، خ، ه vanish even for
            // professional reciters), and red on model noise is a false
            // accusation. A `flagUnheardAsMistake` knob that promoted unheard
            // to red in strict was removed 2026-07-24 for exactly that: a live
            // professional recitation took 5 false reds from it in one run
            // (على→لاا، ختم→قتم، هدى→دڇ…). Do not bring it back.
            config.flagTashkeelErrors = true
            config.flagShaddaErrors = true
            config.flagSkippedWords = true
            config.mistakeCeiling = 0.60
        }
        return config
    }
}

/// The expectation-driven word tracker.
///
/// The matcher never asks "what was said?" — it asks "was the expected word
/// said?". It holds a cursor into the verse's reference words and scores the
/// incoming Arabic stream only against a tiny window: the cursor word plus
/// `lookahead` words. Anything that matches nothing in the window is noise
/// and is ignored; it can never move the cursor.
///
/// Commit rules — a word commits on either kind of certainty:
/// - **Internal**: a near-perfect match (`instantCommitThreshold`) whose
///   final sound aligned exactly (tail anchor) commits instantly.
/// - **External**: an acceptable body similarity plus evidence that
///   recitation moved on — the next word's first sound was heard, or a
///   final endpoint settled the hypothesis. No tail anchor here: models
///   routinely mishear a word's final consonant, and the evidence itself
///   proves the reciter finished the word.
/// - The verse's last word only commits on a final endpoint or when the next
///   verse's first word is proven in the remaining audio — a streaming
///   hypothesis may still rewrite its ending before that.
/// - Adjacent identical sounds merge across word boundaries in the model
///   output (…الرحيمِ **م**َالِكِ…). When a matched word's final chunk holds
///   repeats of the next word's first sound, the repeat is left in the
///   buffer so the next word keeps its onset.
/// - Skipping a word (match found ahead of the cursor) commits the skipped
///   word as a mistake — including at the verse opening (a reciter who
///   drops الحمد لله and starts at رب العالمين is followed, with both
///   skipped words red). The matcher never stops on a mistake — it keeps
///   following the reciter.
/// - **Rewind**: reciters repeat phrases and restart ayahs. While the verse
///   is current, an unmistakable match (`instantCommitThreshold` + tail
///   anchor) of an earlier committed word re-anchors the cursor there: the
///   word re-commits (a red word turns green — redemption), everything
///   after it becomes pending again and is re-tracked as re-recited.
///
/// Pure logic, no audio: fully testable by feeding Arabic strings.
public struct WordMatcher: Sendable {
    public private(set) var config: MatcherConfig
    public var isTracing = false

    private var reference: [[ArabicUnit]] = []
    private var continuationWords: [[ArabicUnit]] = []
    private var previousWords: [[ArabicUnit]] = []
    private var preambleWords: [ArabicUnit] = []
    /// True once the preamble has been consumed, rejected, or was never
    /// offered — guards a single attempt right at verse start.
    private var preambleSettled = true
    private var cursor = 0
    private var scalars: [Unicode.Scalar] = []
    private var times: [Double] = []
    private var bestWaitingSimilarity = 0.0
    private var completion: VerseCompletion = .endpoint
    private var completionEmitted = false
    private var mistakenWords: Set<Int> = []
    /// True when the evidence continuum was broken since the last commit — by
    /// clearing audio, trimming noise, or relocating with a mixed carry
    /// buffer. While set, neither an empty gap nor leftover mismatched audio
    /// may be blamed on the reciter; both stay unheard until a clean commit
    /// re-establishes ownership.
    private var audioDiscarded = true
    /// Grows while the matcher is stuck (waiting with enough audio and no
    /// match): each stuck cycle widens the lookahead by one word, so the
    /// tracker finds the reciter again after any length of dropped audio.
    /// Resets on every commit.
    private var stuckEscalation = 0
    private var trace: [String] = []

    private var effectiveLookahead: Int {
        config.lookahead + stuckEscalation
    }

    public init(config: MatcherConfig = MatcherConfig()) {
        self.config = config
    }

    public var currentWordIndex: Int { cursor }
    public var wordCount: Int { reference.count }

    /// The session calls this whenever the ownership of carried audio becomes
    /// uncertain, such as after a global relocation. The next gap or leftover
    /// prefix must not be blamed on the reciter.
    public mutating func markAudioDiscarded() { audioDiscarded = true }
    public var bufferText: String {
        String(String.UnicodeScalarView(scalars))
    }
    /// The uncommitted Arabic buffer as units — the session feeds this to
    /// `PassageLocator` when the matcher is stuck, to find the reciter's
    /// true position across the whole passage.
    public var bufferChunks: [ArabicUnit] {
        ArabicText.chunk(scalars)
    }

    /// Points the matcher at a verse. `continuation` is the next verse's
    /// Arabic words, used to prove that recitation flowed past this verse.
    /// `previous` is the previous verse's Arabic words, used to detect the
    /// reciter going back and restarting it. `preamble` is optional filler
    /// text (the basmala) the reciter may say before this verse's very first
    /// word — offered ONLY at a true fresh start (`startWord == 0`); tried
    /// once, then never again for this verse, so it can never be confused
    /// with the reciter later repeating word 0 on purpose. `keepBuffer`
    /// carries over audio that already belongs to this verse.
    public mutating func setVerse(_ referenceWords: [String], continuation: [String] = [],
                                  previous: [String] = [], preamble: [String] = [],
                                  startWord: Int = 0, keepBuffer: Bool = false) {
        let cleaned = referenceWords.map { $0.replacingOccurrences(of: " ", with: "") }
        reference = cleaned.map { ArabicText.chunk($0) }
        continuationWords = continuation.prefix(2).map {
            ArabicText.chunk($0.replacingOccurrences(of: " ", with: ""))
        }
        previousWords = previous.prefix(2).map {
            ArabicText.chunk($0.replacingOccurrences(of: " ", with: ""))
        }
        preambleWords = preamble.flatMap {
            ArabicText.chunk($0.replacingOccurrences(of: " ", with: ""))
        }
        cursor = min(max(0, startWord), reference.count)
        if !keepBuffer {
            scalars.removeAll(keepingCapacity: true)
            times.removeAll(keepingCapacity: true)
        }
        bestWaitingSimilarity = 0
        completion = .endpoint
        completionEmitted = false
        mistakenWords.removeAll()
        stuckEscalation = 0
        // Carried-over audio keeps the listening continuum intact; a cleared
        // buffer breaks it, so the first gap after it is not the reciter's.
        if !keepBuffer { audioDiscarded = true }
        preambleSettled = preambleWords.isEmpty || cursor != 0
        if isTracing {
            trace.append("setVerse words=\(reference.count) start=\(cursor) keepBuffer=\(keepBuffer) carried=\(scalars.count) preamble=\(preambleWords.count)")
        }
    }

    /// Appends newly recognized Arabic text. `timestamps` are per-scalar
    /// times in seconds (may be shorter; missing entries become NaN).
    public mutating func feed(_ text: String, timestamps: [Double] = [],
                              isFinal: Bool = false) -> [MatcherEvent] {
        let added = Array(text.unicodeScalars)
        scalars.append(contentsOf: added)
        times.append(contentsOf: timestamps.prefix(added.count))
        if timestamps.count < added.count {
            times.append(contentsOf: repeatElement(.nan, count: added.count - timestamps.count))
        }
        return process(isFinal: isFinal)
    }

    /// A streaming hypothesis rewrote its ending: drop `backtrack` scalars
    /// from the uncommitted buffer tail, then append the corrected text.
    public mutating func replaceTail(backtrack: Int, with text: String,
                                     timestamps: [Double] = [],
                                     isFinal: Bool = false) -> [MatcherEvent] {
        let removable = min(max(0, backtrack), scalars.count)
        scalars.removeLast(removable)
        times.removeLast(min(removable, times.count))
        return feed(text, timestamps: timestamps, isFinal: isFinal)
    }

    public mutating func drainTrace() -> [String] {
        let drained = trace
        trace.removeAll(keepingCapacity: true)
        return drained
    }

    // MARK: - Core loop

    private mutating func process(isFinal: Bool) -> [MatcherEvent] {
        var events: [MatcherEvent] = []
        var chunks = ArabicText.chunk(scalars)
        while !chunks.isEmpty {
            // Tried BEFORE normal matching, while unsettled: a real verse can
            // share a word with the basmala (e.g. الله is both the basmala's
            // own word 2 and Al-Ikhlas's word 2). If bestMatch ran every
            // cycle regardless, it would grab that shared word straight out
            // of the STILL-INCOMPLETE basmala before the preamble is ever
            // recognized as a whole. So while the buffer's prefix still
            // plausibly could be the basmala, bestMatch is held off entirely
            // and we just wait for more audio; the moment it clearly is NOT
            // (the reciter went straight into the real text), give up
            // immediately and fall through to bestMatch the SAME cycle — no
            // added delay for the (overwhelmingly common) no-preamble case.
            if !preambleSettled, cursor == 0 {
                if let consumed = preambleMatch(in: chunks) {
                    preambleSettled = true
                    stuckEscalation = 0
                    bestWaitingSimilarity = 0
                    scalars.removeFirst(min(consumed, scalars.count))
                    times.removeFirst(min(consumed, times.count))
                    if isTracing {
                        trace.append("preamble consumed (\(consumed) scalars)")
                    }
                    chunks = ArabicText.chunk(scalars)
                    continue
                }
                // Bounded: if the buffer has grown well past the preamble's
                // own length without ever landing a full match, stop waiting
                // regardless of prefix plausibility — a loose partial
                // resemblance must never stall real recognition indefinitely.
                let withinBound = chunks.count <= preambleWords.count + config.maxNoiseChunks + 4
                if withinBound, preamblePrefixPlausible(chunks) {
                    break
                }
                preambleSettled = true
                if isTracing {
                    trace.append("preamble abandoned — buffer prefix does not match")
                }
            }
            if cursor < reference.count, let match = bestMatch(in: chunks, isFinal: isFinal) {
                // When several words appear to vanish and the eventual anchor
                // itself is padded with garbled audio, the model most likely
                // collapsed the whole phrase into that anchor. Empty slots in
                // that span are not proven reciter skips. A genuinely skipped
                // phrase followed by a clean anchor still keeps skip grading.
                let uncertainCollapsedSpan = match.word - cursor > 1
                    && (match.similarity < config.instantCommitThreshold
                        || match.used > reference[match.word].count + 1)
                for skipped in cursor..<match.word {
                    // Audio flows in order, so whatever sits just before the
                    // matched word belongs to the word immediately before it
                    // (the LAST skipped word) — not the earlier ones, which
                    // have no audio between them and are clean skips. Lumping
                    // the whole blob onto every skipped word is what made a
                    // truly-skipped أنعمت get عليهم's audio and read as a
                    // "wrong word" (live Al-Fatiha 1:7).
                    let isLastSkipped = skipped == match.word - 1
                    let noiseChunks = isLastSkipped ? Array(chunks[..<match.start]) : []
                    let noise = noiseChunks.map(\.text).joined()
                    let verdict = uncertainCollapsedSpan
                        ? WordVerdict.unheard(similarity: bestWaitingSimilarity)
                        : skipVerdict(reference: reference[skipped],
                                      heardChunks: noiseChunks,
                                      wordIndex: skipped,
                                      fallbackSimilarity: bestWaitingSimilarity)
                    mistakenWords.insert(skipped)
                    events.append(.committed(wordIndex: skipped, verdict: verdict,
                                             heard: noise, timestamps: []))
                    if isTracing {
                        let kind = verdict.isMistake ? "MISTAKE" : "UNHEARD"
                        trace.append("\(kind) word[\(skipped)] ref=\(referenceText(skipped)) heard=\(noise) best=\(format(bestWaitingSimilarity))")
                    }
                }
                let window = Array(chunks[match.start..<(match.start + match.used)])
                let startScalar = window[0].range.lowerBound
                var endScalar = window[match.used - 1].range.upperBound
                // Boundary merge: leave repeats of the next word's onset behind.
                if match.splitsBoundary {
                    endScalar = window[match.used - 1].range.lowerBound + 1
                }
                let spoken = String(String.UnicodeScalarView(scalars[startScalar..<endScalar]))
                let spokenTimes = Array(times[min(startScalar, times.count)..<min(endScalar, times.count)])
                // Exclude the word's FINAL chunk from tashkeel judgment when
                // the reciter has flowed on (more audio follows) — the model
                // mishears the final vowel through coarticulation with the
                // next word, causing false haraka reds on correct recitation
                // (fatiha.m4a: الرحمٰنِ→نُ, مالكِ→ك, عليهمْ→م — all final,
                // all flowing). A word judged in isolation (nothing after it
                // yet — the reciter paused, or is reciting word-by-word) IS
                // judged fully, so a deliberate بِسْمُ still commits red. A
                // boundary-split window already carries the next onset in its
                // last chunk, so it is excluded the same way.
                // A boundary-split window's last chunk is the next word's
                // onset merged in — exclude it; otherwise judge the whole word.
                let judged = match.splitsBoundary ? Array(window.dropLast()) : window
                let verdict: WordVerdict
                if let (reason, detail) = tashkeelError(
                    window: judged, reference: reference[match.word],
                    fullReference: !match.splitsBoundary,
                    isLastWord: match.word == reference.count - 1) {
                    verdict = .mistake(similarity: match.similarity,
                                       reason: reason, detail: detail)
                    mistakenWords.insert(match.word)
                } else {
                    verdict = .correct(similarity: match.similarity)
                }
                events.append(.committed(wordIndex: match.word,
                                         verdict: verdict,
                                         heard: spoken, timestamps: spokenTimes))
                if isTracing {
                    let kind = verdict.isMistake ? "COMMIT-TASHKEEL-MISTAKE" : "COMMIT"
                    trace.append("\(kind) word[\(match.word)] ref=\(referenceText(match.word)) heard=\(spoken) sim=\(format(match.similarity)) noise=\(match.start)")
                }
                scalars.removeFirst(min(endScalar, scalars.count))
                times.removeFirst(min(endScalar, times.count))
                cursor = match.word + 1
                bestWaitingSimilarity = 0
                stuckEscalation = 0
                // A word just committed from real audio — the evidence
                // continuum is intact again, so a later gap can be trusted
                // as a genuine skip.
                audioDiscarded = false
                if match.word == reference.count - 1 {
                    completion = match.completion
                }
                chunks = ArabicText.chunk(scalars)
                continue
            }
            // No expected word matches — the reciter may have gone back:
            // repeating a phrase, restarting the ayah, or fixing a red word.
            if let rewind = rewindMatch(in: chunks) {
                let window = Array(chunks[rewind.start..<(rewind.start + rewind.used)])
                let startScalar = window[0].range.lowerBound
                let endScalar = window[rewind.used - 1].range.upperBound
                let spoken = String(String.UnicodeScalarView(scalars[startScalar..<endScalar]))
                let spokenTimes = Array(times[min(startScalar, times.count)..<min(endScalar, times.count)])
                // Everything from the re-anchored word onward is live again.
                mistakenWords = mistakenWords.filter { $0 < rewind.word }
                stuckEscalation = 0
                bestWaitingSimilarity = 0
                let verdict: WordVerdict
                if let (reason, detail) = tashkeelError(
                    window: window, reference: reference[rewind.word],
                    fullReference: true,
                    isLastWord: rewind.word == reference.count - 1) {
                    // Repeated it, but the tashkeel is still wrong.
                    verdict = .mistake(similarity: rewind.similarity,
                                       reason: reason, detail: detail)
                    mistakenWords.insert(rewind.word)
                } else {
                    verdict = .correct(similarity: rewind.similarity)
                }
                events.append(.rewound(toWordIndex: rewind.word))
                events.append(.committed(wordIndex: rewind.word,
                                         verdict: verdict,
                                         heard: spoken, timestamps: spokenTimes))
                if isTracing {
                    trace.append("REWIND to word[\(rewind.word)] ref=\(referenceText(rewind.word)) heard=\(spoken) sim=\(format(rewind.similarity)) verdict=\(verdict.isMistake ? "mistake" : "correct") (cursor was \(cursor))")
                }
                cursor = rewind.word + 1
                scalars.removeFirst(min(endScalar, scalars.count))
                times.removeFirst(min(endScalar, times.count))
                chunks = ArabicText.chunk(scalars)
                continue
            }
            // The reciter may have jumped back to re-recite the PREVIOUS
            // verse. Detect only — the session re-verses and replays.
            if detectsPreviousVerseRestart(in: chunks) {
                events.append(.rewoundToPreviousVerse)
                if isTracing {
                    trace.append("PREVIOUS-VERSE restart detected (cursor was \(cursor))")
                }
                break
            }
            if cursor < reference.count {
                // Nothing in the whole buffer anchors a candidate word —
                // now the old prefix is proven noise and can be dropped.
                trimUnexpectedNoise(chunks)
                let enough = chunks.count >= reference[cursor].count
                if enough {
                    // Stuck with audio that matches nothing in reach — the
                    // reciter (or the model) may have dropped several words.
                    // Widen the search window for the next cycle.
                    stuckEscalation += 1
                    if isTracing {
                        trace.append("stuck: lookahead widened to \(effectiveLookahead)")
                    }
                }
                events.append(.waiting(wordIndex: cursor,
                                       bestSimilarity: bestWaitingSimilarity,
                                       hasEnoughAudio: enough))
                if isTracing {
                    trace.append("waiting word[\(cursor)] ref=\(referenceText(cursor)) best=\(format(bestWaitingSimilarity)) buffer=\(chunkText(chunks))")
                }
            }
            break
        }
        if cursor == reference.count, !reference.isEmpty, !completionEmitted {
            completionEmitted = true
            events.append(.verseCompleted(completion))
            if isTracing {
                trace.append("verseCompleted \(completion) leftover=\(scalars.count)")
            }
        }
        return events
    }

    private struct Match {
        let word: Int
        let start: Int
        let used: Int
        let similarity: Double
        let score: Double
        let continuationProved: Bool
        /// How the last word settled (only meaningful when this is the last
        /// word of the verse).
        let completion: VerseCompletion
        /// The window's last chunk holds merged repeats of the next word's
        /// first sound — consume only the first scalar of it.
        let splitsBoundary: Bool
    }

    private mutating func bestMatch(in chunks: [ArabicUnit], isFinal: Bool) -> Match? {
        var best: Match?
        let lastWord = reference.count - 1
        // Lookahead applies from word 0 too: a reciter who skips the verse
        // opening must still be followed. Stuck cycles widen the reach
        // further.
        let maxWord = min(lastWord, cursor + effectiveLookahead)
        for word in cursor...maxWord {
            let ref = reference[word]
            guard !ref.isEmpty else { continue }
            // Length-based discount only. Word 0 used to get the discount as
            // the verse anchor; without the anchor a lenient word 0 lets
            // junk claim the verse opening (رب العالمين audio scored 0.68
            // against ءَلحَمدُ and stole a green the reciter never earned).
            let threshold = ref.count <= 3
                ? config.shortWordAcceptThreshold : config.acceptThreshold
            let minWindow = max(1, ref.count - 2)
            guard chunks.count >= minWindow else { continue }
            // Scan every possible start: noise before a match is tolerated
            // (with a small penalty), it must never hide a real word.
            let maxStart = chunks.count - minWindow
            for start in 0...maxStart {
                let available = chunks.count - start
                let maxWindow = min(available, ref.count + 3)
                guard maxWindow >= minWindow else { continue }
                for used in minWindow...maxWindow {
                    let predicted = Array(chunks[start..<(start + used)])
                    let metrics = ArabicSimilarity.metrics(
                        reference: ref, predicted: predicted,
                        minNormalizationLength: config.minNormalizationLength)
                    if word == cursor {
                        bestWaitingSimilarity = max(bestWaitingSimilarity, metrics.similarity)
                    }
                    guard metrics.similarity >= threshold else { continue }

                    let after = chunks[(start + used)...]
                    let lastChunk = chunks[start + used - 1]
                    // A repeated final sound may be a cross-word merge — the
                    // next word's onset hiding inside this window's tail.
                    let mergedBoundaryBase: Unicode.Scalar? =
                        lastChunk.repeatCount >= 2 ? lastChunk.base : nil
                    let isInstant = metrics.similarity >= config.instantCommitThreshold
                        && metrics.tailMatched

                    var continuationProved = false
                    var completion: VerseCompletion = .endpoint
                    var splitsBoundary = false
                    if word == lastWord {
                        // A merge only physically happens between identical
                        // model sounds — boundary evidence must be exact,
                        // never merely "related" (م~ن would fake evidence).
                        let boundary: Unicode.Scalar? = {
                            guard let base = mergedBoundaryBase,
                                  let continuationFirst = continuationWords.first?.first?.base,
                                  ArabicCost.canonical(base) == ArabicCost.canonical(continuationFirst)
                            else { return nil }
                            return base
                        }()
                        if isFinal {
                            completion = .endpoint
                        } else if provesContinuation(after: after, boundary: boundary) {
                            continuationProved = true
                            completion = .continuation
                            splitsBoundary = boundary != nil
                        } else if config.optimisticLastWordCommit, isInstant, after.isEmpty,
                                  word == cursor {
                            // Optimistic green: the word's final sound just
                            // landed as the newest audio with a near-perfect
                            // match — commit now for instant ayah switching.
                            // Cursor word only: reaching the last word by
                            // skipping marks mistakes, which needs evidence.
                            continuationProved = true
                            completion = .optimistic
                        } else {
                            continue
                        }
                    } else if !isInstant || word > cursor, !isFinal {
                        // Matching ahead of the cursor resolves the words
                        // between as grey or, in strict mode with proof, a
                        // skip. Advancing always needs external evidence,
                        // however strong the local match:
                        // idgham sequences (…مِن مَّارِجٍ مِّن نَّارٍ…) produce
                        // م-dominated words where the START of the current
                        // word perfectly impersonates the word after it.
                        // Acceptable but not certain: require the next word's
                        // first sound as proof that recitation moved on. The
                        // sound may sit in the remaining audio or be merged
                        // into this window's repeated tail.
                        guard let nextBase = reference[word + 1].first?.base else { continue }
                        let mergedEvidence = mergedBoundaryBase.map {
                            ArabicCost.canonical($0) == ArabicCost.canonical(nextBase)
                        } ?? false
                        let heardEvidence = after.contains {
                            ArabicCost.related($0.base, nextBase)
                        }
                        guard heardEvidence || mergedEvidence else { continue }
                        splitsBoundary = mergedEvidence && !heardEvidence
                    } else if let nextBase = reference[safe: word + 1]?.first?.base,
                              let merged = mergedBoundaryBase,
                              ArabicCost.canonical(merged) == ArabicCost.canonical(nextBase),
                              !after.contains(where: { ArabicCost.related($0.base, nextBase) }) {
                        splitsBoundary = true
                    }

                    let noisePenalty = min(0.15, Double(start) * config.noisePenaltyPerChunk)
                    let skipPenalty = Double(word - cursor) * config.skipPenaltyPerWord
                    let score = metrics.similarity - noisePenalty - skipPenalty
                    if best == nil || score > best!.score {
                        best = Match(word: word, start: start, used: used,
                                     similarity: metrics.similarity, score: score,
                                     continuationProved: continuationProved,
                                     completion: completion,
                                     splitsBoundary: splitsBoundary)
                    }
                }
            }
        }
        return best
    }

    private struct Rewind {
        let word: Int
        let start: Int
        let used: Int
        let similarity: Double
        let score: Double
    }

    /// Pure-tashkīl divergence: same letters, different harakāt or shadda
    /// (لحن with correct letters). Judged only when the alignment is
    /// unambiguous — equal unit counts and every base letter canonically
    /// equal. `fullReference` is false for boundary-split windows, whose final
    /// unit was excluded.
    private func tashkeelError(window: [ArabicUnit], reference ref: [ArabicUnit],
                               fullReference: Bool,
                               isLastWord: Bool) -> (MistakeReason, MistakeDetail)? {
        guard config.flagTashkeelErrors || config.flagShaddaErrors else { return nil }
        let judgedRef = fullReference ? ref : Array(ref.dropLast())
        guard !window.isEmpty, window.count == judgedRef.count else { return nil }
        for (heard, expected) in zip(window, judgedRef) {
            guard ArabicCost.canonical(heard.base) == ArabicCost.canonical(expected.base) else {
                return nil
            }
        }
        // In strict mode every unit's tashkeel is judged, final vowels
        // included — the
        // reciter wants a wrong final haraka caught (بِٱلْغَيْبِ read بالغيبُ)
        // even mid-flow.
        for (position, (heard, expected)) in zip(window, judgedRef).enumerated() {
            // Waqf: on the LAST word of the verse the reciter stops, so the
            // terminal case vowel becomes a sukun and must not be graded as a
            // haraka error (الرحيمِ read الرحيمْ at the pause is correct). Only
            // the final unit's HARAKA is exempt; a wrong shadda (missing/added
            // gemination) there is still real, so it is still judged.
            let isFinalChunk = position == judgedRef.count - 1
            let harakaExempt = isLastWord && isFinalChunk
            let reason: MistakeReason?
            // Haraka = the vowel mark(s) WITHOUT shadda; shadda is judged
            // separately (the model writes it as the ّ mark, not doubling).
            if config.flagTashkeelErrors, !harakaExempt, heard.haraka != expected.haraka {
                reason = .wrongHaraka
            } else if config.flagShaddaErrors, heard.hasShadda != expected.hasShadda,
                      !ArabicCost.isMaddLetter(expected.base) {
                reason = .wrongShadda
            } else {
                reason = nil
            }
            if let reason {
                return (reason, MistakeDetail(
                    expected: ArabicText.readable(expected.text),
                    heard: ArabicText.readable(heard.text),
                    position: position))
            }
        }
        return nil
    }

    /// Classifies a word the reciter appears to have missed. Only calls it a
    /// MISTAKE when there is real evidence of one: enough audio arrived to
    /// judge, and it scored clearly below the word. Nothing heard, a mere
    /// fragment, or a near-miss (the model garbling the right word) reports
    /// `.unheard` — uncertainty, not an accusation.
    private func skipVerdict(reference ref: [ArabicUnit],
                             heardChunks: [ArabicUnit],
                             wordIndex: Int,
                             fallbackSimilarity: Double) -> WordVerdict {
        // After a global relocation the carried prefix can belong to the
        // previous ayah. It is useful for finding the new anchor but cannot be
        // treated as evidence that the reciter said the intervening word
        // incorrectly.
        if audioDiscarded {
            return .unheard(similarity: fallbackSimilarity)
        }
        // Nothing whatsoever reached this word: recitation ran straight from
        // the previous word into the next one. A garbled word still leaves a
        // trace; a forgotten one leaves none — so this is a real skip, and
        // reciters want to hear about it. BUT word 0 of a verse is exactly
        // where the model drops soft ayah-INITIAL onsets (اهدنا's ء, الحمد's
        // ء) on continuous flow — the word WAS recited, the model just heard
        // nothing. That is the model's known blind spot, not a skip, so an
        // ayah-opening word left empty stays `.unheard`. A genuine skip is a
        // mid-verse word (لله inside الحمد لله رب), where the model is
        // reliable and an empty buffer really means "not said".
        if heardChunks.isEmpty, config.flagSkippedWords, wordIndex > 0 {
            return .mistake(similarity: fallbackSimilarity, reason: .skipped, detail: nil)
        }
        // `<unk>` means the model heard audio but could not identify it. Even a
        // long blob containing that marker is uncertain evidence, never enough
        // to accuse the reciter of saying a different word.
        if heardChunks.contains(where: \.isUnknown) {
            return .unheard(similarity: fallbackSimilarity)
        }
        // Too little arrived to judge at all — never an accusation. The
        // audio credited to a skipped word is leftover material that often
        // belongs to its NEIGHBOUR (Shuraym's اهدنا was "heard" as ااطَ, a
        // piece of the following الصراط), so demand most of the word's worth
        // of audio before calling anything a mistake.
        if heardChunks.count * 4 < ref.count * 3 {
            return .unheard(similarity: fallbackSimilarity)
        }
        // Score the audio actually attributed to this word, not the best
        // score seen anywhere in the buffer (which flatters the reciter).
        var similarity = ArabicSimilarity.metrics(
            reference: ref, predicted: heardChunks,
            minNormalizationLength: config.minNormalizationLength).similarity
        // A garbled EARLIER word can bleed its audio into the FRONT of this
        // word's blob: عَبْدِهِ collapsed to ببِهِم and glued itself ahead of
        // الْكِتَابَ's own كِنَاابَ, so the last-skipped word inherited BOTH
        // words' audio. Audio flows in order, so this word's real sound is the
        // TAIL; scoring the whole blob buries a good ending under the leading
        // garble (كِنَاابَ vs الكتاب ≈ 0.79 alone, but 0.41 with ببِهِم in
        // front) and reads a correctly-recited word as a wrong-word RED — the
        // worst thing this engine can do (a correct reciter accused). Take the
        // best tail window instead. Only widen when the blob is genuinely
        // longer than the word (something bled in); equal/shorter audio is
        // judged as-is, so a real wrong word is never flattered by a lucky
        // suffix. Bounded to a few window sizes around the word length.
        if heardChunks.count > ref.count {
            let lo = Swift.max(1, ref.count - 1)
            let hi = Swift.min(heardChunks.count, ref.count + 2)
            if lo <= hi {
                for take in lo...hi {
                    let tail = Array(heardChunks.suffix(take))
                    similarity = Swift.max(similarity, ArabicSimilarity.metrics(
                        reference: ref, predicted: tail,
                        minNormalizationLength: config.minNormalizationLength).similarity)
                }
            }
        }
        guard similarity >= config.mistakeCeiling else {
            // Substantial audio, clearly different letters — a wrong word.
            return .mistake(similarity: similarity, reason: .wrongWord, detail: nil)
        }
        // Close, but not close enough to accept — most likely the right word
        // with the model garbling it. Grey in EVERY mode: unclear is usually
        // the model's failure, and red on it is a false accusation.
        return .unheard(similarity: similarity)
    }

    /// Letter-for-letter identity (canonical bases), ignoring tashkeel and
    /// madd length. Gate for backwards moves, where "similar" is not enough.
    private func sameLetters(_ heard: [ArabicUnit], _ reference: [ArabicUnit]) -> Bool {
        guard heard.count == reference.count else { return false }
        for (a, b) in zip(heard, reference)
        where ArabicCost.canonical(a.base) != ArabicCost.canonical(b.base) {
            return false
        }
        return true
    }

    /// The reciter re-anchoring at an earlier committed word (repeating a
    /// phrase, restarting the ayah, or fixing a red word). Must be
    /// unmistakable — near-perfect similarity with an exact tail — so that
    /// ordinary audio can never accidentally rewind. On equal scores the
    /// latest word wins (minimal rewind loses the least progress).
    private func rewindMatch(in chunks: [ArabicUnit]) -> Rewind? {
        guard cursor > 0 else { return nil }
        var best: Rewind?
        for word in 0..<cursor {
            let ref = reference[word]
            guard ref.count >= config.minRewindChunks else { continue }
            let minWindow = max(1, ref.count - 2)
            guard chunks.count >= minWindow else { continue }
            for start in 0...(chunks.count - minWindow) {
                let available = chunks.count - start
                let maxWindow = min(available, ref.count + 3)
                guard maxWindow >= minWindow else { continue }
                for used in minWindow...maxWindow {
                    let predicted = Array(chunks[start..<(start + used)])
                    let metrics = ArabicSimilarity.metrics(
                        reference: ref, predicted: predicted,
                        minNormalizationLength: config.minNormalizationLength)
                    guard metrics.similarity >= config.instantCommitThreshold,
                          metrics.tailMatched else { continue }
                    // A rewind claims "the reciter repeated THIS word", which
                    // is a strong claim that moves the cursor backwards — so
                    // it demands the SAME LETTERS, not merely similar ones.
                    // Acoustic-neighbour credit is what let لِآبَائِهِم's
                    // بَاااا masquerade as the two-letter word مَا (0.88) and
                    // cascade six words into false mistakes. Tashkeel and madd
                    // length may still differ; letters may not.
                    guard sameLetters(predicted, ref) else { continue }
                    // What came NEXT must be consistent with resuming from
                    // this word. A word repeated in a LATER ayah (الذين is in
                    // both 18:2 and 18:4) matches perfectly here and would
                    // drag the cursor backwards; but the audio after it
                    // (قالوا) is not this verse's following word (يعملون).
                    // Trailing audio that contradicts the rewind vetoes it;
                    // no trailing audio yet means nothing contradicts it.
                    let after = chunks[(start + used)...]
                    if !after.isEmpty, word + 1 < reference.count,
                       let nextBase = reference[word + 1].first?.base {
                        let resumes = after.prefix(3).contains {
                            ArabicCost.related($0.base, nextBase)
                        }
                        guard resumes else { continue }
                    }
                    let score = metrics.similarity
                        - min(0.15, Double(start) * config.noisePenaltyPerChunk)
                    // >= : ascending word order means ties go to the latest
                    // word — the minimal rewind.
                    if best == nil || score >= best!.score {
                        best = Rewind(word: word, start: start, used: used,
                                      similarity: metrics.similarity, score: score)
                    }
                }
            }
        }
        return best
    }

    /// Detects an optional preamble (the basmala) sitting at the very FRONT
    /// of the buffer, said before this verse's real word 0. Unlike a rewind
    /// or previous-verse restart, a preamble is not searched for anywhere —
    /// it must start at scalar 0, since by definition it precedes everything
    /// else. Requires the same unmistakable bar (instant threshold + exact
    /// tail on its last chunk) so ordinary audio can never be swallowed as
    /// "preamble". Returns the scalar count to drop, or nil if not (yet)
    /// matched.
    private func preambleMatch(in chunks: [ArabicUnit]) -> Int? {
        guard !preambleWords.isEmpty else { return nil }
        let ref = preambleWords
        let minWindow = max(1, ref.count - 2)
        guard chunks.count >= minWindow else { return nil }
        let maxWindow = min(chunks.count, ref.count + 3)
        guard maxWindow >= minWindow else { return nil }
        var best: (upperBound: Int, score: Double)?
        for used in minWindow...maxWindow {
            let predicted = Array(chunks[0..<used])
            let metrics = ArabicSimilarity.metrics(
                reference: ref, predicted: predicted,
                minNormalizationLength: config.minNormalizationLength)
            guard metrics.similarity >= config.instantCommitThreshold,
                  metrics.tailMatched else { continue }
            if best == nil || metrics.similarity > best!.score {
                best = (chunks[used - 1].range.upperBound, metrics.similarity)
            }
        }
        return best?.upperBound
    }

    /// Cheap, loose check: could the buffer's current prefix still plausibly
    /// grow into the preamble? Compares only the overlapping length against
    /// the preamble's own prefix, with no tail requirement (it may well be
    /// incomplete) and a low bar — just enough to keep waiting through a
    /// still-forming basmala while giving up in ~1 chunk on unrelated real
    /// text (e.g. a target word starting with a totally different sound).
    private func preamblePrefixPlausible(_ chunks: [ArabicUnit]) -> Bool {
        let n = min(chunks.count, preambleWords.count)
        guard n > 0 else { return true }
        let metrics = ArabicSimilarity.metrics(
            reference: Array(preambleWords.prefix(n)), predicted: Array(chunks.prefix(n)),
            minNormalizationLength: config.minNormalizationLength)
        return metrics.similarity >= 0.5
    }

    /// The reciter restarting the previous verse: its first word must match
    /// unmistakably (instant threshold + exact tail), with its second word's
    /// onset heard after — a back-jump is a big claim and needs evidence.
    private func detectsPreviousVerseRestart(in chunks: [ArabicUnit]) -> Bool {
        guard let first = previousWords.first, !first.isEmpty else { return false }
        let minWindow = max(1, first.count - 2)
        guard chunks.count >= minWindow else { return false }
        for start in 0...(chunks.count - minWindow) {
            let available = chunks.count - start
            let maxWindow = min(available, first.count + 3)
            guard maxWindow >= minWindow else { continue }
            for used in minWindow...maxWindow {
                let predicted = Array(chunks[start..<(start + used)])
                let metrics = ArabicSimilarity.metrics(
                    reference: first, predicted: predicted,
                    minNormalizationLength: config.minNormalizationLength)
                guard metrics.similarity >= config.instantCommitThreshold,
                      metrics.tailMatched else { continue }
                if previousWords.count > 1, let secondFirst = previousWords[1].first?.base {
                    let provesSecond = chunks[(start + used)...].contains {
                        ArabicCost.related($0.base, secondFirst)
                    }
                    guard provesSecond else { continue }
                }
                return true
            }
        }
        return false
    }

    /// True when the next verse's first word appears in the trailing audio —
    /// proof that the reciter flowed past this verse without pausing.
    /// `boundary` is the next word's first sound recovered from a cross-word
    /// merge in the committed window's tail. Similarity-only (no tail
    /// anchor): this is evidence of continuation, not a word verdict.
    private func provesContinuation(after: ArraySlice<ArabicUnit>,
                                    boundary: Unicode.Scalar? = nil) -> Bool {
        guard let first = continuationWords.first, !first.isEmpty else { return false }
        var chunks = Array(after)
        if let boundary {
            // Reconstructed onset from a cross-word merge; marks unknown, so
            // score it as the expected first chunk's shape to stay neutral.
            chunks.insert(ArabicUnit(text: String(boundary), base: boundary,
                                       repeatCount: first[0].repeatCount,
                                       marks: first[0].marks, range: 0..<0),
                          at: 0)
        }
        let minWindow = max(1, first.count - 2)
        guard chunks.count >= minWindow else { return false }
        // Continuation proof is engine mechanics (did recitation flow on?),
        // not a word grade — it always uses the default thresholds so a
        // strict session can still follow the reciter across verses.
        let proofDefaults = MatcherConfig()
        let threshold = first.count <= 3
            ? proofDefaults.shortWordAcceptThreshold : proofDefaults.acceptThreshold
        let maxStart = min(2, chunks.count - minWindow)
        for start in 0...maxStart {
            let available = chunks.count - start
            let maxWindow = min(available, first.count + 3)
            guard maxWindow >= minWindow else { continue }
            for used in minWindow...maxWindow {
                let predicted = Array(chunks[start..<(start + used)])
                let metrics = ArabicSimilarity.metrics(
                    reference: first, predicted: predicted,
                    minNormalizationLength: config.minNormalizationLength)
                guard metrics.similarity >= threshold else { continue }
                if continuationWords.count > 1, let secondFirst = continuationWords[1].first?.base {
                    let provesSecond = chunks[(start + used)...].contains {
                        ArabicCost.related($0.base, secondFirst)
                    }
                    guard provesSecond else { continue }
                }
                return true
            }
        }
        return false
    }

    /// "Ignore the unexpected": called only after a full-buffer scan matched
    /// nothing. The prefix beyond what any candidate could still need is
    /// proven noise and is dropped, keeping the recent tail.
    private mutating func trimUnexpectedNoise(_ chunks: [ArabicUnit]) {
        guard cursor < reference.count else { return }
        let lastWord = reference.count - 1
        let maxWord = min(lastWord, cursor + effectiveLookahead)
        var needed = 0
        for word in cursor...maxWord {
            needed = max(needed, reference[word].count)
        }
        // Continuation proof scans trailing audio too — keep room for it.
        needed += (continuationWords.first?.count ?? 0)
        // An unsettled preamble sits at the FRONT of the buffer and needs
        // its own room, or it could be trimmed away before fully arriving.
        if !preambleSettled { needed += preambleWords.count }
        let keep = needed + config.maxNoiseChunks + 4
        guard chunks.count > keep else { return }
        let cut = chunks[chunks.count - keep].range.lowerBound
        scalars.removeFirst(cut)
        times.removeFirst(min(cut, times.count))
        // The old high-water mark referred to trimmed audio — start fresh.
        bestWaitingSimilarity = 0
        // Trimming throws audio away: a following gap is not proof of a skip.
        audioDiscarded = true
        if isTracing {
            trace.append("trimmed \(cut) noise scalars (buffer had \(chunks.count) chunks, kept \(keep))")
        }
    }

    // MARK: - Trace helpers

    private func referenceText(_ word: Int) -> String {
        reference.indices.contains(word) ? reference[word].map(\.text).joined() : "?"
    }

    private func chunkText(_ chunks: [ArabicUnit]) -> String {
        chunks.map(\.text).joined(separator: "·")
    }

    private func format(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
