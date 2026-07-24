# QuranTracker CoreML

### Experimental word-by-word Quran recitation tracking for Apple devices

![Swift Package](https://img.shields.io/badge/Swift-Package-F05138?logo=swift&logoColor=white)
![iOS 17+](https://img.shields.io/badge/iOS-17%2B-000000?logo=apple)
![Core ML](https://img.shields.io/badge/Core%20ML-Apple%20Neural%20Engine-147EFB)
![Code license](https://img.shields.io/badge/code-MIT-green)
![Model license](https://img.shields.io/badge/model-NPL--1.0-orange)
![Status](https://img.shields.io/badge/status-experimental-orange)

QuranTracker CoreML is an open-development experiment built around one
practical question:

> Can a Quran-specific, on-device Core ML speech model follow a person’s
> recitation word by word—quickly enough for a real Quran app, while avoiding
> unfairly marking correct recitation as wrong?

The project packages that experiment as reusable Swift software. An iOS app
chooses a surah and ayah range, starts a `QuranTracker` session, and receives a
stream of word-level events for highlighting, progress, rewinds, uncertainty,
and mistakes.

The public Swift product is **`QuranTrackerKit`**.

> [!IMPORTANT]
> The Quran ASR model was created by
> **[Mostafa Mahdi (`Muno459`)](https://huggingface.co/Muno459)**, maintainer at
> **Quran-Lab**. This repository does not claim authorship of the model. It is
> an independent Swift integration, matching engine, test harness, and example
> app built around Quran-Lab’s
> **[FastConformer-Quran streaming Core ML model](https://huggingface.co/Muno459/fastconformer-quran-coreml-streaming)**.

<p align="center">
  <img src="Screenshot.png" alt="QuranTracker example app following Surah Al-Fatiha word by word" width="430">
</p>

## What this project is trying to solve

Generic speech recognition tries to answer: **“What did the user say?”**

QuranTracker takes advantage of information a Quran app already has—the
selected passage—and asks a smaller, more useful question:
**“Did the reciter say the word expected here, and where did they continue?”**

That changes the job of the engine:

- Compare the model’s Arabic output only with the expected word and a small
  look-ahead window.
- Ignore unrelated noise instead of allowing it to move the reading cursor.
- Keep following after a skipped or uncertain word.
- Detect repetitions and ayah restarts.
- Search the selected passage again when the local cursor loses the reciter.
- Prefer a neutral **unheard** result over falsely accusing a correct reciter.

The intended outcome is a portable engine that Quran apps can integrate
without rebuilding the recognizer, matcher, Quran reference, and microphone
pipeline themselves.

## How it works

```mermaid
flowchart LR
    A["Microphone or recorded audio<br/>16 kHz mono"] --> B["Swift log-mel frontend"]
    B --> C["FastConformer-Quran<br/>Core ML + Apple Neural Engine"]
    C --> D["Diacritized Arabic<br/>CTC token stream"]
    D --> E["Expectation-driven<br/>word matcher"]
    E --> F["Active · Correct · Unheard<br/>Mistake · Rewind · Resync"]
```

The recognizer consumes fixed 1.12-second model windows. For a more responsive
interface, incomplete windows are evaluated as safe previews after 320 ms and
refreshed every 160 ms. Preview output may move only the blue/current-word
highlight; it cannot finalize a green, grey, or red verdict.

## Highlights

- Fully on-device recognition—microphone audio is not uploaded by this
  package.
- Quran-specific Arabic output with tashkeel.
- Hafs recitation tracking across all 6,236 ayahs.
- Word-by-word progress events suitable for a Quran reading interface.
- Rewind and redemption when the reciter repeats a word or phrase.
- Passage-wide relocation when the reciter jumps forward or backward.
- Three-state safety model: **correct**, **unheard**, and **mistake**.
- Pure Swift matching core with fast macOS tests.
- Support for a private, external studio and real-microphone regression corpus.
- Bundled model, tokenizer, mel filterbank, and Unicode Quran reference.

## Project status

This is an **experimental reference implementation**, not a claim of perfect
recitation grading.

| Area | Current status |
|---|---|
| Platform | iOS/iPadOS 17 or later |
| Hardware | Physical Apple Neural Engine device required |
| Recitation | Hafs only |
| Recognition | Streaming FastConformer-Quran Core ML |
| Tracking | Word cursor, look-ahead, rewind, and global relocation |
| Feedback | Correct, uncertain/unheard, and mistake |
| Tajweed | Not a complete tajweed grader |
| General Arabic | Not supported; the model is Quran-specific |

Simulator builds are useful for developing the interface, but recognition
intentionally reports an unsupported-device error there.

## Known limitations of the current model

The bundled model is useful for experimentation, but it is **not accurate or
responsive enough to act as the sole judge of a person’s recitation**. The
matching engine exists partly to reduce the impact of these limitations.

| Limitation | User-visible effect | Current mitigation |
|---|---|---|
| Fixed 1.12-second input windows | Tracking can feel delayed even though the Core ML inference itself is fast. A final verdict normally cannot arrive until a complete window has been collected, and may wait longer when a word crosses a window boundary or needs evidence from the following word. | Safe `.wordActive` previews begin after 320 ms and refresh every 160 ms, but previews cannot commit a verdict. |
| Letter and word deletions | On real microphone and fast continuous recitation, the model can lose a soft onset, omit a letter, or occasionally emit no useful evidence for an entire word. | The expectation-driven matcher uses the known passage, looks ahead, and can relocate globally when the cursor stalls. Unrecoverable words stay grey rather than becoming false mistakes. |
| Unstable tashkeel | A correctly recited vowel or shadda may be missing or changed in the model output, especially with live room audio. | Normal mode is conservative. Strict haraka and shadda grading is explicit opt-in behavior. |
| Limited scope | The model supports Hafs Quran recitation, not general Arabic, every recitation tradition, or complete tajweed assessment. | Host apps should communicate that scope clearly and avoid presenting the result as a scholarly ruling. |
| Large device asset | The model contributes roughly 203 MB and requires a physical Apple device with Neural Engine support. | Git LFS keeps the repository manageable; apps should prepare the model before the user starts recording. |

The zero-false-red corpus result reported below measures the **combined model
and tracking engine on a limited private corpus**. It does not mean the raw
model is perfectly accurate, and it must not be interpreted as validation for
every reciter, microphone, room, pace, or ayah.

## Recommendations

For apps integrating this package:

- Use `.normal` as the default and reserve `.strict` for users who knowingly
  opt into more sensitive grading.
- Treat `.unheard` as uncertainty: show it in grey and never play an error
  alert. Missing model output is not proof that the reciter made a mistake.
- Use `.wordActive` for immediate visual movement, but treat only
  `.wordResult` as authoritative.
- Call `prepare()` before recording and keep the tracker instance warm between
  sessions to avoid adding model-loading time to the first word.
- Test with real target users and phone microphones. Studio recitation files
  alone do not expose onset drops, room noise, fast flow, or natural pauses.
- Avoid aggressive voice gating, noise suppression, or silence trimming unless
  corpus measurements prove that it helps; these can erase the same quiet
  Arabic onsets the model already tends to miss.
- Request a sufficiently large ayah range when users may jump or repeat, so the
  passage locator has somewhere valid to relocate.

For future model development:

- Export a genuinely low-latency streaming model with approximately 160–320 ms
  update chunks while retaining cached left context. Reducing matrix execution
  time alone will not fix the current 1.12-second collection delay.
- Fine-tune and evaluate on diverse real phone-microphone recordings:
  continuous and paused recitation, fast and slow pace, children and adults,
  different rooms, weak onsets, and realistic background noise.
- Optimize deletion rate explicitly. In this product, dropping a word is often
  more damaging than substituting one letter because it can stall the cursor.
- Expose calibrated per-token confidence, stable-prefix information, and
  reliable timestamps so the matcher can distinguish “not heard” from
  contradictory evidence.
- Measure user-facing false-red, false-green, unheard, cursor-latency, and
  recovery rates in addition to ordinary WER/CER.
- Preserve Apple Neural Engine compatibility while exploring smaller models or
  compressed weights to reduce download size and memory pressure.

## Requirements

- Xcode with iOS 17 SDK or later.
- A physical iPhone or iPad with an Apple Neural Engine.
- Git LFS on developer and CI machines.
- `NSMicrophoneUsageDescription` in the host app.
- Acceptance of the bundled model’s NPL-1.0 license.

The model weights are approximately 203 MB. Run Git LFS before cloning or
working with a fresh repository:

```bash
git lfs install
```

## Add the Swift package

After this repository is published, add its URL through Xcode:

1. Open **File → Add Package Dependencies**.
2. Enter the QuranTracker repository URL.
3. Add the **`QuranTrackerKit`** product to the app target.
4. Import the package:

```swift
import QuranTrackerKit
```

## Basic use

```swift
let tracker = QuranTracker()

// Optional: load the Quran reference and Core ML model before recording.
try await tracker.prepare()

let events = try await tracker.start(
    surah: 18,
    ayahs: 1...10,
    alertOnMistake: .normal
)

for await event in events {
    switch event {
    case .verseStarted(let info):
        showWords(info.words)

    case let .wordActive(_, _, index, similarity):
        highlightCurrentWord(index, confidence: similarity)

    case let .wordResult(_, _, index, verdict, heard):
        updateWord(index, verdict: verdict, heard: heard)

    case let .rewound(_, _, index):
        resetWordsStarting(at: index)

    case .rangeCompleted:
        showCompletion()

    case .failed(let message):
        showError(message)

    default:
        break
    }
}
```

Call `await tracker.stop()` when the recitation screen closes.

See [INTEGRATION.md](INTEGRATION.md) for the complete host contract and event
ordering rules.

## The three word states

| Verdict | Suggested UI | Meaning |
|---|---|---|
| `.correct` | Green | The expected word had sufficient supporting evidence |
| `.unheard` | Grey, no alert | The engine could not decide safely |
| `.mistake` | Red, optional alert | There was affirmative contradictory evidence |

Uncertainty is not an error. A false red can discourage a person who recited
correctly, so QuranTracker deliberately keeps ambiguous model output grey.

## Validation

The project uses two kinds of checks:

```bash
cd QuranTrackerCore
swift test

cd ..
QURANTRACKER_CORPUS_AUDIO=/absolute/private/corpus Scripts/corpus.sh
```

The public suite contains 60 deterministic matcher tests. The maintainer's
private normal-mode corpus covers 18 studio scenarios and five real-microphone
scenarios and currently produces zero false-red verdicts. Those recordings are
deliberately excluded from the repository: voices are personal data, and
third-party recitations may not permit redistribution.

These corpus results are regression evidence for this tracking engine; they
are **not** a general WER benchmark and do not prove that every reciter,
recording environment, or pronunciation will be handled correctly. Refer to
the upstream model card for the model author’s ASR benchmarks.

## Repository layout

| Path | Purpose |
|---|---|
| `Sources/QuranTrackerKit` | Microphone capture, feature extraction, Core ML recognition, and session actor |
| `QuranTrackerCore` | Pure Swift Arabic matching, events, tests, and Quran reference |
| `Example` | Development app and file-driven harness |
| `Scripts/corpus.sh` | End-to-end runner for an external private corpus |
| `Tools/CorpusModelProbe` | Apple-silicon Core ML corpus driver |
| `INTEGRATION.md` | Host-app integration contract |

Host apps depend only on the root package and import `QuranTrackerKit`. The
nested Core package keeps matching logic testable on macOS without compiling
the iOS-only recognition target.

The example Xcode project intentionally contains no Apple developer team,
signing certificate, provisioning profile, or entitlements. Select your own
team locally and replace its placeholder bundle identifier if you want to run
the example on a physical device.

## Privacy

QuranTrackerKit performs recognition on device. The package contains no
analytics, accounts, advertising SDKs, telemetry, or network client, and it
does not upload or retain microphone audio.

Host apps remain responsible for requesting microphone permission, explaining
their own data practices, and deciding whether to persist events or debug
output. Debug events can contain recognized recitation text; do not publish
logs or user recordings without the reciter's informed permission. See
[SECURITY.md](SECURITY.md) for private reporting guidance.

## Model credit and license

QuranTracker CoreML is possible because Mostafa Mahdi (`Muno459`) and
Quran-Lab made their Quran-focused speech-recognition work available to
developers.

- Creator: **[Mostafa Mahdi (`Muno459`)](https://huggingface.co/Muno459)**
- Organization: **Quran-Lab**
- Model family:
  **[FastConformer-Quran](https://huggingface.co/Muno459/fastconformer-quran)**
- Bundled streaming model:
  **[FastConformer-Quran CoreML Streaming](https://huggingface.co/Muno459/fastconformer-quran-coreml-streaming)**
- Required attribution:
  **“Muno459 / Quran-Lab, fastconformer-quran”**

The original Swift source code and documentation are available under the
[MIT License](LICENSE). The bundled model is distributed separately under the
**Quran-Lab No-Profit License 1.0 (NPL-1.0)**. In particular:

- The model and its derivatives cannot be used to make a profit.
- Paid products, subscriptions, and advertising-supported use are prohibited.
- Local use must be free.
- Derivatives must remain under the same model license.
- The model attribution and license notices must be preserved.

Read the complete bundled
[FastConformer model license](Sources/QuranTrackerKit/Resources/FastConformer-LICENSE.txt)
before using or distributing the package. Obtain separate rights from the
model owner for any use not permitted by that license.

The bundled Quran reference is sourced from
[Tilawa](https://github.com/yazinsai/tilawa) under its MIT license. The
required notice is shipped with the Core resource at
[QuranData-LICENSE.txt](QuranTrackerCore/Sources/QuranTrackerCore/Resources/QuranData-LICENSE.txt).
See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for the concise dependency
inventory.

> [!NOTE]
> The MIT code license does not override the bundled model’s NPL-1.0
> restrictions. This is a mixed-license repository: the code is open source,
> while the included model is non-commercial/source-available rather than
> OSI-approved open source.

## Contributing

Issues, measurements, recorded edge cases, matcher tests, and carefully
validated improvements are welcome.

Recognition behavior should not be changed from intuition alone. Run both the
deterministic test suite and the complete private corpus, and report any
scenario whose results move. The most important product rule is simple:

> When evidence is genuinely ambiguous, do not falsely accuse the reciter.
