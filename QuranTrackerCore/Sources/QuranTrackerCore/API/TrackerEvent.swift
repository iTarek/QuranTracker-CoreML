import Foundation

/// Verse payload delivered to the UI when tracking enters a verse.
/// Carries everything a word bar needs, so the host does not have to look up
/// Quran data of its own.
public struct VerseInfo: Sendable, Equatable {
    public let surah: Int
    public let ayah: Int
    public let surahNameAr: String
    public let words: [String]
    public let uthmaniWords: [String]

    public init(verse: QuranVerse) {
        surah = verse.surah
        ayah = verse.ayah
        surahNameAr = verse.surahNameAr
        words = verse.displayWords
        uthmaniWords = verse.uthmaniWords
    }
}

/// Everything the tracker reports while a session runs.
public enum TrackerEvent: Sendable {
    case verseStarted(VerseInfo)
    /// Live progress on the not-yet-decided word.
    case wordActive(surah: Int, ayah: Int, wordIndex: Int, bestSimilarity: Double)
    /// Decision for a word. `.mistake` is the host's cue to colour the word
    /// red and play its alert sound; `.unheard` means the engine could not
    /// make the word out and should be shown neutral/grey with NO sound —
    /// it is uncertainty, not an accusation. The same `wordIndex` may arrive
    /// again later with a correct verdict — the reciter repeated the word and
    /// fixed it (redemption); recolour it green.
    case wordResult(surah: Int, ayah: Int, wordIndex: Int, verdict: WordVerdict, heard: String)
    case verseCompleted(surah: Int, ayah: Int)
    /// The reciter repeated/restarted part of the verse: every word at
    /// `wordIndex` and after is pending again — hosts reset them to the
    /// unspoken state. A fresh `wordResult` for `wordIndex` follows.
    case rewound(surah: Int, ayah: Int, wordIndex: Int)
    /// The whole requested range was recited.
    case rangeCompleted
    /// Raw engine/matcher diagnostics for the debug panel.
    case debug(String)
    case failed(String)
}

/// How forgiving the tracker is (maps to matcher threshold presets).
/// Beginner learners want `easy`; a hafiz reviewing wants `strict`.
public enum TrackingStrictness: String, CaseIterable, Sendable {
    case easy
    case normal
    case strict
}

/// The one mistake-handling control a host exposes to users.
/// `off` = silent follow-along tracker: red never appears, mistakes are
/// reported as passed. The other cases alert (red + host sound) with that
/// strictness — the mode owns the matcher thresholds.
public enum MistakeAlert: String, CaseIterable, Sendable {
    case off
    case easy
    case normal
    case strict

    /// Threshold preset used while tracking. `off` tracks at `easy` —
    /// grading is disabled, so optimize for smooth following.
    public var strictness: TrackingStrictness {
        switch self {
        case .off, .easy: .easy
        case .normal: .normal
        case .strict: .strict
        }
    }

    public var alertsEnabled: Bool { self != .off }
}

/// Session-wide tuning knobs.
public struct TrackerConfiguration: Sendable {
    public var matcher = MatcherConfig()
    /// Run safe, non-committing recognition snapshots between the model's
    /// fixed 1.12-second streaming chunks. After an initial 320 ms of context,
    /// the microphone refreshes the blue `.wordActive` candidate every
    /// 160 ms; only a full chunk may emit a green/grey/red `wordResult`.
    public var lowLatencyPreview = true
    /// Consecutive fixed-size inference chunks whose Arabic output is
    /// unchanged before a pause settles the current word. The FastConformer
    /// chunk is 1.12 seconds, so one cycle is already conservative.
    public var stableEndpointCycles = 1
    /// Minimum similarity for a global relocate ("never lose the user").
    /// A jump to a different ayah/word is a strong claim, so the recent
    /// buffer must match the target span this well. High by design — the
    /// full-passage search sees enough context that a true position clears
    /// it, while noise does not.
    public var resyncMinSimilarity = 0.78
    /// Emit `.debug` events (raw Arabic model output and match decisions).
    public var emitDebugEvents = true
    public init() {}
}
