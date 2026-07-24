# Changelog

QuranTracker follows semantic versioning. Public API breaks require a new
major version so host apps can upgrade independently.

## Unreleased

### New recognition package

- Replaced the experimental runtime with a streaming FastConformer Core ML
  model that emits native, fully marked Arabic.
- Added the exact 16 kHz log-mel frontend, SentencePiece CTC decoder, and
  bounded streaming cache management in Swift.
- Bundled the model, tokenizer, filterbank, Unicode Quran reference, and model
  license inside the package.
- Raised the deployment target to iOS 17 and made the physical Apple Neural
  Engine requirement explicit.

### Tracking and safety

- Rebuilt similarity and matching around normalized Arabic letters and marks.
- Added non-committing low-latency recognition previews between the model's
  fixed chunks: the live word candidate starts after 320 ms of context and
  refreshes every 160 ms while all verdicts stay authoritative.
- Preserved expectation-driven local matching, rewind/redemption, previous
  ayah restart, and global passage relocation.
- Added relocation recovery when the model clips the first sound of a word.
- Made unknown tokens and mixed carryover after relocation unconditionally
  grey.
- Normal mode now keeps missing output and model vowel uncertainty grey.
  Strict mode remains the explicit opt-in for haraka, shadda, and silent-gap
  grading.
- Finite sample streams now resolve all pending words grey and emit consistent
  ayah/range completion events.
- Validated 18 studio scenarios and 5 real-microphone scenarios from the
  maintainer's private corpus with zero false-red verdicts in normal mode.

### Public-release hygiene

- Removed all persisted signing-team settings and renamed the old example
  target to `QuranTrackerExample` with the neutral bundle ID
  `org.example.QuranTrackerExample`.
- Removed personal and third-party audio from the repository; corpus tests now
  require an explicit external directory.
- Replaced inherited private-glyph Quran/font assets with an attributed,
  MIT-licensed Unicode Quran reference.
- Removed the example's bundled alert recording in favor of system haptics.
- Stripped screenshot metadata and documented privacy and third-party notices.

### Public API

- The host imports one product: `QuranTrackerKit`.
- Session start is
  `start(surah:ayahs:alertOnMistake:source:)`.
- Events use three word states: correct, unheard, and mistake.
