# QuranTracker contributor notes

The authoritative engineering rules are in [AGENTS.md](AGENTS.md). Read that
file before changing recognition, matching, event ordering, or verdict
semantics.

Quick checks:

```bash
cd QuranTrackerCore && swift test
cd .. && QURANTRACKER_CORPUS_AUDIO=/absolute/private/corpus Scripts/corpus.sh
```

Host integration is documented in [INTEGRATION.md](INTEGRATION.md).
