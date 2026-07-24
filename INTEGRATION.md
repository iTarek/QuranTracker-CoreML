# Integrating QuranTrackerKit

## Installation

1. Add the QuranTracker repository through Xcode package dependencies.
2. Add only the `QuranTrackerKit` library product to the app target.
3. Ensure Git LFS has downloaded the model weights.
4. Set the app deployment target to iOS 17 or later.
5. Add `NSMicrophoneUsageDescription`.
6. Review the bundled NPL-1.0 model license. It forbids profit-generating use
   without separate rights from the model owner.

Recognition requires a physical iPhone or iPad with Apple Neural Engine.
Simulator builds are useful for UI work, but `prepare()` and `start()` report
that recognition is unavailable there.

## Starting a session

```swift
import QuranTrackerKit

let tracker = QuranTracker()

let events = try await tracker.start(
    surah: 2,
    ayahs: 1...5,             // nil means the whole surah
    alertOnMistake: .normal,  // .off, .easy, .normal, .strict
    source: .microphone
)
```

`QuranTracker` is an actor. Keep one instance for the recitation screen and
call `await tracker.stop()` during teardown.

`prepare()` optionally loads the Quran data and model before the user taps
record. `surahs()` supplies picker data, and `verseInfo(surah:ayah:)` supplies
one render-ready ayah.

For tests or imported recordings, pass `.samples(AsyncStream<[Float]>)`.
Samples must be 16 kHz, mono `Float` values. When a finite stream finishes,
the tracker resolves every remaining word as grey and emits
`.rangeCompleted`.

## Events

- `.verseStarted(VerseInfo)` — render `words` or `uthmaniWords`.
- `.wordActive(...)` — optional pending-word cursor. It is a low-latency
  provisional highlight and may move forward or backward as the incomplete
  model window is revised. Clear the previous active highlight, but never
  overwrite a committed green/grey/red word.
- `.wordResult(..., verdict, heard)` — apply the final word state. `heard` is
  readable Arabic.
- `.rewound(...)` — reset that word and later words to pending; the reciter
  repeated or restarted a passage.
- `.verseCompleted(...)` and `.rangeCompleted` — progress/completion.
- `.failed(String)` — surface an engine failure.
- `.debug(String)` — development diagnostics; ignore in production.

During a cross-ayah relocation, `.verseStarted` arrives before `.rewound`, so
the host already has the target word list. Still guard every array access with
`words.indices.contains(wordIndex)`.

## Rendering verdicts

```swift
switch verdict {
case .correct:
    wordState = .green

case .unheard:
    wordState = .grey
    // No alert. This is uncertainty, not an error.

case .mistake(_, let reason, let detail):
    wordState = .red
    playMistakeAlert()
    explain(reason: reason, detail: detail, heard: heard)
}
```

`MistakeReason` can be:

- `.wrongWord`
- `.wrongHaraka`
- `.wrongShadda`
- `.skipped`

`MistakeDetail` identifies the expected and heard Arabic unit when the engine
can pinpoint it.

A word can later receive `.correct` after a rewind. Recolor it green; this is
the reciter correcting the earlier result.

## Alert modes

| Mode | Behavior |
|---|---|
| `.off` | Follow-along only; uncertain/error verdicts are reported as passed |
| `.easy` | Forgiving green threshold; only strong contradictory word evidence is red |
| `.normal` | Safe default; missing output and model vowel uncertainty stay grey |
| `.strict` | Higher green threshold and opt-in haraka, shadda, and trace-less skip grading |

Grey is silent in every mode. Even strict mode must not turn a fragment or an
unknown model token into an accusation.

## Host recommendations

- Load the whole surah when the reciter may move outside a small range. Global
  relocation only searches the requested passage.
- Prepare the alert player once and play it away from the main thread.
- Use `VerseInfo` as the word bar source instead of maintaining a second Quran
  lookup.
- Do not transform `heard`; it is already normalized readable Arabic.
- Reuse the tracker actor so the compiled model remains warm.
- Keep `TrackerConfiguration.lowLatencyPreview` enabled (the default) for a
  responsive word cursor. Disable it only when minimizing extra ANE inference
  is more important than the preview that starts after 320 ms of context and
  refreshes every 160 ms.
