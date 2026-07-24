#!/bin/bash
# Production-feature corpus runner for Apple-silicon Macs.
#
# It compiles the bundled model in a temporary directory, compiles the exact
# shipping MelFrontend + CTCDecoder into a small driver, and feeds that native
# Arabic stream through QuranTrackerCore. Use ONLY=a,b for a subset.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -z "${QURANTRACKER_CORPUS_AUDIO:-}" ]; then
  echo "Set QURANTRACKER_CORPUS_AUDIO to the private corpus directory." >&2
  echo "Recorded recitations are intentionally not stored in this repository." >&2
  exit 2
fi
AUDIO="$QURANTRACKER_CORPUS_AUDIO"
if [ ! -d "$AUDIO" ]; then
  echo "Corpus directory does not exist: $AUDIO" >&2
  exit 2
fi
MODEL_SOURCE="$ROOT/Sources/QuranTrackerKit/Resources/fastconformer-quran-streaming.mlpackage"
TOKENS="$ROOT/Sources/QuranTrackerKit/Resources/tokens.txt"
FILTERS="$ROOT/Sources/QuranTrackerKit/Resources/mel_filters.bin"
WORK="$(mktemp -d /private/tmp/qurantracker-corpus.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

if [ "$(uname -m)" != "arm64" ]; then
  echo "Corpus requires an Apple-silicon Mac with Apple Neural Engine." >&2
  exit 2
fi

COREML_COMPILER="$(xcrun --find coremlcompiler 2>/dev/null \
  || xcrun --find coremlc)"
SWIFT_COMPILER="$(xcrun --find swiftc)"
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path)"

"$COREML_COMPILER" compile "$MODEL_SOURCE" "$WORK" >/dev/null
COMPILED_MODEL="$(find "$WORK" -maxdepth 2 -type d -name '*.mlmodelc' -print -quit)"
if [ -z "$COMPILED_MODEL" ]; then
  echo "The Core ML compiler did not produce a model." >&2
  exit 2
fi

"$SWIFT_COMPILER" -O \
  -sdk "$MACOS_SDK" -target arm64-apple-macos14.0 \
  -framework AVFoundation -framework CoreML -framework Accelerate \
  "$ROOT/Sources/QuranTrackerKit/Engine/MelFrontend.swift" \
  "$ROOT/Sources/QuranTrackerKit/Engine/CTCDecoder.swift" \
  "$ROOT/Tools/CorpusModelProbe/main.swift" \
  -o "$WORK/CorpusModelProbe"

swift build --package-path "$ROOT/QuranTrackerCore" \
  --product CorpusProbe >/dev/null
CORE_BIN="$(swift build --package-path "$ROOT/QuranTrackerCore" \
  --show-bin-path)/CorpusProbe"

wanted() {
  [ -z "${ONLY:-}" ] && return 0
  case ",$ONLY," in
    *",$1,"*) return 0 ;;
    *) return 1 ;;
  esac
}

FAILURES=0
RAN=0

report() {
  local name="$1"
  local surah="$2"
  local ayahs="$3"
  local stream="$4"
  local result
  result="$("$CORE_BIN" "$surah" "$ayahs" "$stream")"
  local correct unheard mistakes completion
  correct="$(echo "$result" | awk '/^SUMMARY/{print $2}')"
  unheard="$(echo "$result" | awk '/^SUMMARY/{print $3}')"
  mistakes="$(echo "$result" | awk '/^SUMMARY/{print $4}')"
  completion="$(echo "$result" | awk '/^SUMMARY/{print $6}')"
  if [ -z "$mistakes" ]; then
    printf "%-18s %s\n" "$name" "FAIL (no report)"
    FAILURES=$((FAILURES + 1))
  elif [ "$mistakes" -ne 0 ]; then
    printf "%-18s %s/%s/%s  completed %s  FALSE RED\n" \
      "$name" "$correct" "$unheard" "$mistakes" "$completion"
    FAILURES=$((FAILURES + 1))
  else
    printf "%-18s %s/%s/%s  completed %s  PASS\n" \
      "$name" "$correct" "$unheard" "$mistakes" "$completion"
  fi
  RAN=$((RAN + 1))
}

run_directory() {
  local name="$1"
  wanted "$name" || return 0
  local directory="$AUDIO/$name"
  local first last first_code last_code surah first_ayah last_ayah stream
  first="$(find "$directory" -type f -name '[0-9][0-9][0-9][0-9][0-9][0-9].mp3' \
    | sort | head -n 1)"
  last="$(find "$directory" -type f -name '[0-9][0-9][0-9][0-9][0-9][0-9].mp3' \
    | sort | tail -n 1)"
  first_code="$(basename "$first" .mp3)"
  last_code="$(basename "$last" .mp3)"
  surah="$((10#${first_code:0:3}))"
  first_ayah="$((10#${first_code:3:3}))"
  last_ayah="$((10#${last_code:3:3}))"
  stream="$(CORPUS_MODEL="$COMPILED_MODEL" CORPUS_TOKENS="$TOKENS" \
    CORPUS_FILTERS="$FILTERS" CORPUS_AUDIO_DIR="$directory" \
    "$WORK/CorpusModelProbe")"
  report "$name" "$surah" "$first_ayah-$last_ayah" "$stream"
}

run_file() {
  local name="$1"
  local relative="$2"
  local surah="$3"
  local ayahs="$4"
  wanted "$name" || return 0
  local stream
  stream="$(CORPUS_MODEL="$COMPILED_MODEL" CORPUS_TOKENS="$TOKENS" \
    CORPUS_FILTERS="$FILTERS" CORPUS_AUDIO_FILE="$AUDIO/$relative" \
    "$WORK/CorpusModelProbe")"
  report "$name" "$surah" "$ayahs" "$stream"
}

for scenario in \
  fatiha fatiha_husary fatiha_shuraym fatiha_sudais fatiha_minshawy \
  fatiha_tablaway ikhlas ikhlas_husary rahman kawthar kawthar_sudais \
  nas falaq asr_basit duha qadr nasr masad; do
  run_directory "$scenario"
done

run_file alkahf realmic/alkahf.m4a 18 1-4
run_file fatiha-rm realmic/fatiha.m4a 1 1-7
run_file fatiha-fast realmic/fatiha-fast.m4a 1 1-7
run_file alkahf-missing realmic/alkahf-missingwords.m4a 18 1-4
run_file fatiha-missing realmic/fatiha-missingwords.m4a 1 1-7

if [ "$FAILURES" -ne 0 ]; then
  echo "Corpus failed: $FAILURES of $RAN scenarios produced false red."
  exit 1
fi
echo "Corpus passed: $RAN scenarios, zero false-red verdicts."
