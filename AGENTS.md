# QuranTracker engineering contract

## Mission

QuranTracker must make an imperfect local recognizer useful for real Quran
recitation. A recognition failure is where engine work begins, not a reason to
stop investigating.

The user-facing priority is firm:

**false red is much worse than false green or grey.**

When evidence is ambiguous, report `.unheard`. Red requires affirmative,
contradictory Arabic evidence, except for the extra checks a user explicitly
chooses in strict mode. The engine never stops following after a mistake.

Matcher behavior changes require the deterministic unit suite and the full
private corpus. Reasoning without measurements is not sufficient.

## Package contract

- Root product: `QuranTrackerKit`.
- Minimum iOS version: 17.
- Recognition runs on a physical Apple-Neural-Engine device.
- All runtime resources live in this repository.
- Model weights use Git LFS.
- Recorded recitations stay outside the repository and are supplied to the
  corpus runner through `QURANTRACKER_CORPUS_AUDIO`.
- The nested `QuranTrackerCore` package remains pure Swift 6 logic.
- The iOS target remains Swift language mode 5 for framework interop.

Do not introduce a second recognition runtime or an adapter layer. The engine
compares the model’s native Arabic output directly with normalized Quranic
Arabic.

## Architecture

```text
Sources/QuranTrackerKit/
  Audio/       microphone and file/sample input
  Engine/      log-mel frontend, Core ML recognizer, CTC decoder
  Session/     QuranTracker actor and cumulative-hypothesis differ

QuranTrackerCore/
  Data/        6,236-ayah bundled reference
  Matching/    Arabic similarity, local matcher, global locator
  Support/     Arabic normalization and units
  API/         events, verdicts, configuration
```

The Core ML recognizer consumes fixed 17,920-sample chunks at 16 kHz, keeps
its streaming caches across ayah boundaries, and emits fully marked Arabic.
Microphone capture yields 2,560-sample (160 ms) batches so seven batches align
exactly with one model chunk. Once 320 ms is buffered, incomplete windows run
as low-latency previews. A preview may emit only the revisable `.wordActive`
cursor: it must use copied hypothesis/matcher state and must never commit a
verdict, endpoint, rewind, or relocation. Only a complete model chunk advances
the recognizer caches and authoritative tracking state.
The local matcher scores only the expected cursor window. The global locator
searches the requested passage after the local matcher becomes stuck.

## Safety rules

- `.correct` is green.
- `.unheard` is grey and silent.
- `.mistake` is red and may alert.
- An unknown token is always grey.
- Carried audio after relocation is not owned by the new word until a clean
  match re-establishes continuity.
- A finite sample stream resolves pending words grey and completes its range.
- Normal mode does not grade silent gaps or vowel-mark uncertainty: the
  current model can erase words and alter marks in professional recitation.
- Strict mode opts into haraka, shadda, and trace-less skip grading.

## Required checks

```bash
cd QuranTrackerCore && swift test
cd .. && QURANTRACKER_CORPUS_AUDIO=/absolute/private/corpus Scripts/corpus.sh
```

Also compile the Example app for simulator and build it for a generic physical
iOS device. Simulator recognition is intentionally unsupported; simulator
compilation still guards the host integration.

Normal-mode private-corpus evidence for the 2026-07-24 migration:

- 18 studio/professional scenarios: zero false-red verdicts.
- 5 real-microphone scenarios: zero false-red verdicts.
- Includes fast, missing-word, onset-clipped, and multi-ayah recordings.

The recordings are deliberately excluded from the public tree because voices
are personal data and third-party recitations may carry redistribution terms.

The bundled model is under Quran-Lab NPL-1.0. It cannot be used in a paid,
advertising-supported, or otherwise profit-generating app without separate
rights. Preserve its license and required attribution.
