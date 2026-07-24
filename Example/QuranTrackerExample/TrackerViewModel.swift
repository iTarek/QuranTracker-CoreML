import QuranTrackerKit
import SwiftUI
import UIKit

@MainActor
@Observable
final class TrackerViewModel {
    enum WordState: Equatable {
        case pending
        case active
        case correct
        /// The engine could not make this word out — shown neutral, never
        /// as an error, and never with a sound.
        case notHeard
        case mistake
    }

    struct WordCell: Identifiable, Equatable {
        let id: Int
        let text: String
        var state: WordState
    }

    /// One entry in the running issues log under the word bar. Entries are
    /// only ever APPENDED during a session (a redemption marks the entry
    /// instead of deleting it); the log resets when a new session starts.
    /// Built from the engine's semantic result, never debug text.
    struct MistakeEntry: Identifiable, Equatable {
        let id: Int
        let surah: Int
        let ayah: Int
        let wordIndex: Int
        /// The expected word, as displayed in the mushaf.
        let word: String
        let reason: MistakeReason
        let detail: MistakeDetail?
        let heard: String
        /// The reciter repeated the word correctly afterwards.
        var redeemed = false

        var reasonText: String {
            switch reason {
            case .wrongWord: "قُرئت كلمة مختلفة"
            case .wrongHaraka: "خطأ في الحركة (لحن)"
            case .wrongShadda: "خطأ في الشدّة"
            case .skipped: "تم تجاوز الكلمة"
            }
        }

        /// Readable heard word for the wrong-word case (no single sound to blame).
        var heardReadable: String {
            ArabicText.readable(heard)
        }
    }

    var surahs: [SurahInfo] = []
    var selectedSurah = 1 {
        didSet {
            fromAyah = 1
            toAyah = maxAyah
        }
    }
    var fromAyah = 1
    var toAyah = 7
    /// The one mistake-handling control: off = silent follow-along;
    /// easy/normal/strict = red + sound at that grading strictness.
    var alertOnMistake: MistakeAlert = .normal
    /// Shows the in-app debug panel AND mirrors every debug line to the
    /// Xcode console (prefix `TQDebug|`) so logs are easy to copy and share.
    var showDebug = false {
        didSet {
            if showDebug, !oldValue {
                dumpDebugToConsole()
            }
        }
    }

    private(set) var isReady = false
    private(set) var isRunning = false
    private(set) var isFinished = false
    private(set) var verseLabel = ""
    private(set) var words: [WordCell] = []
    private(set) var mistakes: [MistakeEntry] = []
    private var nextMistakeID = 0
    private(set) var debugLines: [String] = []
    var errorMessage: String?

    private let tracker = QuranTracker()
    private var sessionTask: Task<Void, Never>?

    var maxAyah: Int {
        surahs.first { $0.number == selectedSurah }?.ayahCount ?? 1
    }

    func load() async {
        do {
            surahs = try await tracker.surahs()
            try await tracker.prepare()
            isReady = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleTracking() {
        print("TQApp| mic tapped (isRunning=\(isRunning), sessionTask=\(sessionTask == nil ? "nil" : "active"))")
        if isRunning {
            stopSession()
        } else {
            startSession()
        }
    }

    func startSession() {
        guard sessionTask == nil else {
            print("TQApp| startSession ignored — a session task is still active")
            return
        }
        isFinished = false
        errorMessage = nil
        debugLines.removeAll()
        words.removeAll()
        mistakes.removeAll()
        nextMistakeID = 0
        verseLabel = ""
        let surah = selectedSurah
        let range = min(fromAyah, toAyah)...max(fromAyah, toAyah)
        sessionTask = Task {
            do {
                let stream = try await tracker.start(surah: surah, ayahs: range,
                                                     alertOnMistake: alertOnMistake)
                print("TQApp| session started — listening")
                isRunning = true
                for await event in stream {
                    apply(event)
                }
                print("TQApp| session stream ended")
            } catch {
                print("TQApp| session FAILED to start: \(error.localizedDescription)")
                errorMessage = error.localizedDescription
            }
            isRunning = false
            sessionTask = nil
        }
    }

    func stopSession() {
        let task = sessionTask
        sessionTask = nil
        Task {
            await tracker.stop()
            task?.cancel()
        }
        isRunning = false
    }

    private func apply(_ event: TrackerEvent) {
        switch event {
        case .verseStarted(let info):
            verseLabel = "\(info.surahNameAr) — آية \(info.ayah)"
            words = info.words.enumerated().map {
                WordCell(id: $0.offset, text: $0.element, state: .pending)
            }

        case let .wordActive(_, _, wordIndex, _):
            // Preview highlights can be revised on the next 160 ms snapshot.
            // Clear only a previous blue/provisional cell; committed
            // green/grey/red results remain untouched.
            for index in words.indices
            where index != wordIndex && words[index].state == .active {
                words[index].state = .pending
            }
            setState(.active, at: wordIndex, onlyIfPending: true)

        case let .wordResult(surah, ayah, wordIndex, verdict, heard):
            let state: WordState = verdict.isMistake ? .mistake
                : (verdict.isUnheard ? .notHeard : .correct)
            setState(state, at: wordIndex)
            // Only a real mistake produces an alert — never uncertainty.
            if let reason = verdict.mistakeReason {
                signalMistake()
                mistakes.insert(MistakeEntry(
                    id: nextMistakeID, surah: surah, ayah: ayah,
                    wordIndex: wordIndex,
                    word: words.indices.contains(wordIndex) ? words[wordIndex].text : "؟",
                    reason: reason, detail: verdict.mistakeDetail,
                    heard: heard), at: 0)
                nextMistakeID += 1
            } else if !verdict.isUnheard {
                // The word came back green — if it is in the log, mark it
                // redeemed (never delete; the history stays honest).
                for index in mistakes.indices
                where mistakes[index].surah == surah
                    && mistakes[index].ayah == ayah
                    && mistakes[index].wordIndex == wordIndex
                    && !mistakes[index].redeemed {
                    mistakes[index].redeemed = true
                }
            }

        case let .rewound(_, _, wordIndex):
            // Reciter repeated/restarted — words from here are unspoken again.
            // Clamp: a cross-verse relocate can name an index beyond the
            // list this view is currently holding.
            guard wordIndex < words.count else { break }
            for index in wordIndex..<words.count {
                words[index].state = .pending
            }

        case .verseCompleted:
            break

        case .rangeCompleted:
            isFinished = true

        case .debug(let line):
            debugLines.append(line)
            if debugLines.count > 400 {
                debugLines.removeFirst(debugLines.count - 400)
            }
            if showDebug {
                print("TQDebug| \(line)")
            }

        case .failed(let message):
            errorMessage = message
        }
    }

    private func setState(_ state: WordState, at index: Int, onlyIfPending: Bool = false) {
        guard words.indices.contains(index) else { return }
        if onlyIfPending, words[index].state != .pending { return }
        words[index].state = state
    }

    /// Prints everything currently in the debug panel — called when the
    /// Debug toggle turns on, so a full log can be copied even after the fact.
    private func dumpDebugToConsole() {
        print("TQDebug| ===== debug dump (\(debugLines.count) lines) =====")
        for line in debugLines {
            print("TQDebug| \(line)")
        }
        print("TQDebug| ===== end of dump =====")
    }

    private func signalMistake() {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }
}
