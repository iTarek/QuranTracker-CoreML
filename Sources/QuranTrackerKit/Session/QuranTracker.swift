import Foundation
@_exported import QuranTrackerCore

/// Where the session's audio comes from.
public enum AudioSource {
    /// Live, un-gated microphone audio.
    case microphone
    /// Injected 16 kHz mono sample batches (recorded recitations, tests).
    /// The hypothesis is finalized when the stream ends.
    case samples(AsyncStream<[Float]>)
}

/// The engine facade — the one type host apps use.
///
/// ```swift
/// let tracker = QuranTracker()
/// let events = try await tracker.start(
///     surah: 1,
///     ayahs: 1...7,
///     alertOnMistake: .normal
/// )
/// for await event in events { /* drive the word bar */ }
/// ```
///
/// The engine never stops on a mistake. It keeps following the reciter, can
/// relocate across the requested passage, and lets a repeated word redeem an
/// earlier result. `.unheard` is uncertainty and must stay neutral/grey; only
/// `.mistake` is a host cue for red plus an optional alert sound.
public actor QuranTracker {
    private var configuration: TrackerConfiguration
    private let recognizer = Recognizer()
    private var store: QuranStore?

    private var capture: AudioCapture?
    private var runTask: Task<Void, Never>?
    private var events: AsyncStream<TrackerEvent>.Continuation?

    private var verses: [QuranVerse] = []
    private var verseIndex = 0
    private var matcher = WordMatcher()
    private var hypothesis = HypothesisTracker()
    /// Global position search — consulted only after the local matcher is
    /// demonstrably stuck.
    private var locator = PassageLocator(verses: [])
    private var stuckWaits = 0
    // One cycle is already a full 1.12-second FastConformer inference chunk.
    private static let resyncStuckThreshold = 1
    private var alertOnMistake: MistakeAlert = .normal
    private var lastReportedActive: (word: Int, similarity: Double)?
    private var lastDebugText = ""
    private var lastPreviewDebugText = ""

    /// Consecutive *inference chunks* with an unchanged hypothesis. Calls that
    /// merely add audio to the recognizer's 1.12-second buffer do not count.
    private var stableCycles = 0
    private var settled = true

    public init(configuration: TrackerConfiguration = TrackerConfiguration()) {
        self.configuration = configuration
    }

    /// Loads Quran data and the Core ML model up front. Optional — `start`
    /// performs the same work lazily — but calling it early hides the cost.
    public func prepare() throws {
        _ = try loadedStore()
        try recognizer.initialize()
    }

    public func surahs() throws -> [SurahInfo] {
        try loadedStore().surahs
    }

    public func verseInfo(surah: Int, ayah: Int) throws -> VerseInfo? {
        try loadedStore().verse(surah: surah, ayah: ayah).map(VerseInfo.init)
    }

    /// Starts word-by-word tracking over `ayahs` (`nil` = the whole surah).
    public func start(surah: Int,
                      ayahs: ClosedRange<Int>? = nil,
                      alertOnMistake: MistakeAlert,
                      source: AudioSource = .microphone) async throws -> AsyncStream<TrackerEvent> {
        stop()
        let store = try loadedStore()
        let range = ayahs ?? 1...max(1, store.ayahCount(surah: surah))
        verses = store.verses(surah: surah, ayahs: range)
        guard !verses.isEmpty else {
            throw TrackerError.noSuchVerses(surah: surah, ayahs: range)
        }

        try recognizer.initialize()
        // The compiled model is reused, but audio, CTC collapse state, and all
        // FastConformer caches are session-local.
        recognizer.resetForNewSession()

        self.alertOnMistake = alertOnMistake
        verseIndex = 0
        lastReportedActive = nil
        lastDebugText = ""
        lastPreviewDebugText = ""
        stableCycles = 0
        settled = true
        hypothesis.reset()

        // The alert mode owns grading thresholds. Experimental matcher knobs
        // supplied by the host remain intact.
        var matcherConfig = configuration.matcher
        let preset = MatcherConfig.preset(alertOnMistake.strictness)
        matcherConfig.acceptThreshold = preset.acceptThreshold
        matcherConfig.shortWordAcceptThreshold = preset.shortWordAcceptThreshold
        matcherConfig.instantCommitThreshold = preset.instantCommitThreshold
        matcherConfig.flagTashkeelErrors = preset.flagTashkeelErrors
        matcherConfig.flagShaddaErrors = preset.flagShaddaErrors
        matcherConfig.flagSkippedWords = preset.flagSkippedWords
        matcherConfig.mistakeCeiling = preset.mistakeCeiling
        matcher = WordMatcher(config: matcherConfig)
        matcher.isTracing = configuration.emitDebugEvents
        locator = PassageLocator(verses: verses.map(\.referenceWords))
        stuckWaits = 0

        // Basmala is a silent preamble for surahs where it is commonly recited
        // but is not verse 1. Al-Fatiha contains it; At-Tawbah has none.
        let basmalaPreamble: [String] = (surah != 1 && surah != 9)
            ? (try? loadedStore())?.verse(surah: 1, ayah: 1)?.referenceWords ?? []
            : []
        setMatcherVerse(startWord: 0, keepBuffer: false, preamble: basmalaPreamble)

        let channel = AsyncStream<TrackerEvent>.makeStream()
        events = channel.continuation
        tqLog("session: starting surah \(surah) ayahs \(range) alertOnMistake=\(alertOnMistake)")
        emit(.verseStarted(VerseInfo(verse: verses[0])))
        do {
            try await beginAudio(source: source)
        } catch {
            events?.finish()
            events = nil
            throw error
        }
        tqLog("session: audio flowing, tracking live")
        return channel.stream
    }

    public func stop() {
        runTask?.cancel()
        runTask = nil
        capture?.stop()
        capture = nil
        events?.finish()
        events = nil
    }

    public enum TrackerError: LocalizedError {
        case noSuchVerses(surah: Int, ayahs: ClosedRange<Int>)

        public var errorDescription: String? {
            switch self {
            case let .noSuchVerses(surah, ayahs):
                "No verses found for surah \(surah) ayahs \(ayahs)."
            }
        }
    }

    // MARK: - Audio driving

    private func beginAudio(source: AudioSource) async throws {
        let stream: AsyncStream<[Float]>
        switch source {
        case .microphone:
            let capture = AudioCapture()
            self.capture = capture
            stream = try await capture.start()
        case .samples(let feed):
            stream = feed
        }
        runTask = Task { [weak self] in
            for await batch in stream {
                guard let self, !Task.isCancelled else { return }
                await self.ingest(samples: batch)
            }
            guard let self, !Task.isCancelled else { return }
            await self.finishStream()
        }
    }

    private func ingest(samples: [Float]) {
        guard events != nil else { return }
        do {
            let output = try recognizer.transcribe(
                samples,
                allowPreview: configuration.lowLatencyPreview
            )
            if output.isProvisional {
                processPreview(output)
            } else {
                process(output, isFinal: false)
            }
        } catch {
            tqLog("session: recognizer error — \(error.localizedDescription)")
            emit(.failed(error.localizedDescription))
        }
    }

    /// True stream end (file source exhausted / capture stopped externally).
    private func finishStream() {
        guard events != nil else { return }
        do {
            process(try recognizer.finalizeStream(), isFinal: true)
            // Also lets automated hosts distinguish "all queued audio was
            // consumed" from a temporarily quiet recognizer.
            emit(.debug("audio stream finalized"))
            if events != nil {
                finalizeUnresolvedRange()
            }
        } catch {
            tqLog("session: recognizer error — \(error.localizedDescription)")
            emit(.failed(error.localizedDescription))
        }
    }

    private func process(_ output: Recognizer.Output, isFinal: Bool) {
        if configuration.emitDebugEvents, output.text != lastDebugText {
            lastDebugText = output.text
            emit(.debug("model: \(output.text)\(isFinal ? " [final]" : "")"))
        }

        let delta = hypothesis.update(text: output.text, tokens: output.tokens,
                                      timestamps: output.timestamps)
        if delta.isEmpty, !isFinal {
            // A transcribe call can return unchanged simply because less than
            // 1.12 seconds is buffered. Only a real model inference is valid
            // endpoint evidence.
            guard output.didProcessChunk, !settled, hypothesis.scalarCount > 0 else { return }
            stableCycles += 1
            guard stableCycles >= max(1, configuration.stableEndpointCycles) else { return }
            settled = true
            stableCycles = 0
            emit(.debug("endpoint: Arabic hypothesis stable"))
            let matcherEvents = matcher.feed("", isFinal: true)
            drainMatcherTrace()
            handle(matcherEvents)
            return
        }

        if !delta.isEmpty {
            stableCycles = 0
            settled = false
        }
        let matcherEvents = matcher.replaceTail(backtrack: delta.backtrack,
                                                with: delta.appended,
                                                timestamps: delta.timestamps,
                                                isFinal: isFinal)
        drainMatcherTrace()
        handle(matcherEvents)
    }

    /// Runs the provisional recognizer hypothesis through COPIES of the
    /// hypothesis tracker and matcher. The copies may predict where the
    /// reciter currently is, but cannot commit, rewind, resync, settle an
    /// endpoint, or otherwise alter the authoritative tracking state.
    private func processPreview(_ output: Recognizer.Output) {
        if configuration.emitDebugEvents, output.text != lastPreviewDebugText {
            lastPreviewDebugText = output.text
            emit(.debug("preview: \(output.text)"))
        }

        var previewHypothesis = hypothesis
        let delta = previewHypothesis.update(text: output.text,
                                             tokens: output.tokens,
                                             timestamps: output.timestamps)
        guard !delta.isEmpty else { return }

        var previewMatcher = matcher
        previewMatcher.isTracing = false
        let previewEvents = previewMatcher.replaceTail(
            backtrack: delta.backtrack,
            with: delta.appended,
            timestamps: delta.timestamps
        )

        // A strong preview commit highlights the word just recognized. If the
        // same snapshot also contains a credible onset of the following word,
        // its later waiting event takes over. Weak partial/noise matches do not
        // move the UI.
        var active: (wordIndex: Int, similarity: Double)?
        for event in previewEvents {
            switch event {
            case let .committed(wordIndex, verdict, _, _):
                active = (wordIndex, verdict.similarity)
            case let .waiting(wordIndex, bestSimilarity, _)
                where bestSimilarity >= 0.35:
                active = (wordIndex, bestSimilarity)
            case .rewound, .rewoundToPreviousVerse, .verseCompleted, .waiting:
                break
            }
        }

        guard let active, let verse = currentVerse else { return }
        reportActive(wordIndex: active.wordIndex,
                     similarity: active.similarity,
                     verse: verse)
    }

    // MARK: - Matcher event handling

    private func handle(_ matcherEvents: [MatcherEvent]) {
        var queue = matcherEvents
        while !queue.isEmpty {
            let event = queue.removeFirst()
            guard let verse = currentVerse else { return }
            switch event {
            case let .waiting(wordIndex, bestSimilarity, hasEnoughAudio):
                reportActive(wordIndex: wordIndex,
                             similarity: bestSimilarity,
                             verse: verse)
                if hasEnoughAudio {
                    stuckWaits += 1
                    if stuckWaits >= Self.resyncStuckThreshold, attemptResync() {
                        stuckWaits = 0
                        queue.append(contentsOf: matcher.feed(""))
                        drainMatcherTrace()
                    }
                }

            case let .committed(wordIndex, verdict, heard, _):
                // With alerts off, tracking still follows the reciter but does
                // not surface mistakes or uncertainty.
                var reported = verdict
                if !alertOnMistake.alertsEnabled, verdict.isMistake || verdict.isUnheard {
                    reported = .correct(similarity: verdict.similarity)
                }
                emit(.wordResult(surah: verse.surah, ayah: verse.ayah,
                                 wordIndex: wordIndex, verdict: reported, heard: heard))
                lastReportedActive = nil
                stuckWaits = 0

            case .rewound(let toWordIndex):
                lastReportedActive = nil
                stuckWaits = 0
                emit(.rewound(surah: verse.surah, ayah: verse.ayah,
                              wordIndex: toWordIndex))

            case .rewoundToPreviousVerse:
                guard verseIndex > 0 else { break }
                verseIndex -= 1
                let previous = verses[verseIndex]
                lastReportedActive = nil
                setMatcherVerse(startWord: 0, keepBuffer: true)
                emit(.verseStarted(VerseInfo(verse: previous)))
                emit(.rewound(surah: previous.surah, ayah: previous.ayah, wordIndex: 0))
                queue.append(contentsOf: matcher.feed(""))
                drainMatcherTrace()

            case .verseCompleted(let completion):
                emit(.verseCompleted(surah: verse.surah, ayah: verse.ayah))
                verseIndex += 1
                if verseIndex >= verses.count {
                    emit(.rangeCompleted)
                    finishSession()
                    return
                }

                // FastConformer owns a bounded streaming cache. Preserve it at
                // every ayah boundary; resetting here loses real context and
                // can swallow the next word. Only the matcher's Arabic carry
                // buffer depends on how completion was proven.
                setMatcherVerse(startWord: 0, keepBuffer: completion.preservesCarryover)
                emit(.verseStarted(VerseInfo(verse: verses[verseIndex])))
                if completion.preservesCarryover {
                    queue.append(contentsOf: matcher.feed(""))
                    drainMatcherTrace()
                }
            }
        }
    }

    private func finishSession() {
        capture?.stop()
        capture = nil
        runTask?.cancel()
        runTask = nil
        events?.finish()
        events = nil
    }

    // MARK: - Helpers

    private func reportActive(wordIndex: Int, similarity: Double, verse: QuranVerse) {
        if lastReportedActive?.word != wordIndex
            || abs((lastReportedActive?.similarity ?? -1) - similarity) >= 0.05 {
            lastReportedActive = (wordIndex, similarity)
            emit(.wordActive(surah: verse.surah, ayah: verse.ayah,
                             wordIndex: wordIndex, bestSimilarity: similarity))
        }
    }

    /// Global relocate — search the requested passage when the local matcher
    /// cannot place the recent Arabic hypothesis.
    private func attemptResync() -> Bool {
        guard !locator.isEmpty else { return false }
        let buffer = matcher.bufferChunks
        guard let hit = locator.locate(buffer: buffer,
                                       minSimilarity: configuration.resyncMinSimilarity) else {
            return false
        }
        if hit.verseIndex == verseIndex, hit.wordIndex == matcher.currentWordIndex {
            return false
        }

        let target = verses[hit.verseIndex]
        tqLog("session: RESYNC → \(target.surah):\(target.ayah) word \(hit.wordIndex) "
              + "(sim \(String(format: "%.2f", hit.similarity)))")

        let originVerseIndex = verseIndex
        let movingForward = hit.verseIndex >= originVerseIndex

        // Resolve every forward word and ayah crossed by the relocation as
        // uncertain, never as an accusation. This includes whole intermediate
        // ayahs: omitting them left host UIs with permanently pending words.
        if movingForward {
            for index in originVerseIndex...hit.verseIndex {
                let crossed = verses[index]
                if index > originVerseIndex {
                    emit(.verseStarted(VerseInfo(verse: crossed)))
                }
                let firstWord = index == originVerseIndex
                    ? matcher.currentWordIndex : 0
                let lastWord = index == hit.verseIndex
                    ? min(hit.wordIndex, crossed.referenceWords.count)
                    : crossed.referenceWords.count
                if firstWord < lastWord {
                    for word in firstWord..<lastWord {
                        emit(.wordResult(surah: crossed.surah, ayah: crossed.ayah,
                                         wordIndex: word,
                                         verdict: .unheard(similarity: 0),
                                         heard: ""))
                    }
                }
                if index < hit.verseIndex {
                    emit(.verseCompleted(surah: crossed.surah, ayah: crossed.ayah))
                }
            }
        }

        verseIndex = hit.verseIndex
        lastReportedActive = nil
        setMatcherVerse(startWord: hit.wordIndex, keepBuffer: true)
        matcher.markAudioDiscarded()
        if !movingForward {
            emit(.verseStarted(VerseInfo(verse: target)))
        }
        emit(.rewound(surah: target.surah, ayah: target.ayah, wordIndex: hit.wordIndex))
        emit(.debug("resync → \(target.surah):\(target.ayah) w\(hit.wordIndex) "
                    + "sim=\(String(format: "%.2f", hit.similarity))"))
        return true
    }

    /// A finite sample source has no more evidence to offer. Resolve every
    /// still-pending word as grey so file-driven hosts always receive a
    /// complete, internally consistent range instead of hanging forever on a
    /// final word the model clipped.
    private func finalizeUnresolvedRange() {
        guard events != nil, verses.indices.contains(verseIndex) else { return }
        let firstVerse = verseIndex
        for index in firstVerse..<verses.count {
            let verse = verses[index]
            if index > firstVerse {
                emit(.verseStarted(VerseInfo(verse: verse)))
            }
            let firstWord = index == firstVerse ? matcher.currentWordIndex : 0
            if firstWord < verse.referenceWords.count {
                for word in firstWord..<verse.referenceWords.count {
                    emit(.wordResult(surah: verse.surah, ayah: verse.ayah,
                                     wordIndex: word,
                                     verdict: .unheard(similarity: 0),
                                     heard: ""))
                }
            }
            emit(.verseCompleted(surah: verse.surah, ayah: verse.ayah))
        }
        verseIndex = verses.count
        emit(.rangeCompleted)
        finishSession()
    }

    private var currentVerse: QuranVerse? {
        verses.indices.contains(verseIndex) ? verses[verseIndex] : nil
    }

    /// `preamble` is supplied only at true session start.
    private func setMatcherVerse(startWord: Int, keepBuffer: Bool, preamble: [String] = []) {
        guard let verse = currentVerse else { return }
        let next = verseIndex + 1 < verses.count
            ? verses[verseIndex + 1]
            : (try? loadedStore())?.nextVerse(after: verse)
        let previous = verseIndex > 0 ? verses[verseIndex - 1].referenceWords : []
        matcher.setVerse(verse.referenceWords,
                         continuation: next?.referenceWords ?? [],
                         previous: previous,
                         preamble: preamble,
                         startWord: startWord,
                         keepBuffer: keepBuffer)
    }

    private func drainMatcherTrace() {
        guard configuration.emitDebugEvents else { return }
        for line in matcher.drainTrace() {
            emit(.debug(line))
        }
    }

    private func emit(_ event: TrackerEvent) {
        events?.yield(event)
    }

    private func loadedStore() throws -> QuranStore {
        if let store { return store }
        let loaded = try QuranStore.load()
        store = loaded
        return loaded
    }
}
