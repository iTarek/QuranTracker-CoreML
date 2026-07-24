import Foundation
import QuranTrackerCore

let arguments = CommandLine.arguments
guard arguments.count == 4,
      let surah = Int(arguments[1]) else {
    fatalError("usage: CorpusProbe SURAH FIRST-LAST STREAM")
}
let bounds = arguments[2].split(separator: "-")
guard bounds.count == 2,
      let firstAyah = Int(bounds[0]),
      let lastAyah = Int(bounds[1]) else {
    fatalError("ayah range must be FIRST-LAST")
}
let streamText = arguments[3]

let store = try QuranStore.load()
let verses = store.verses(surah: surah, ayahs: firstAyah...lastAyah)
guard !verses.isEmpty else { fatalError("No verses") }

var matcher = WordMatcher(config: .preset(.normal))
var verseIndex = 0
var results: [String: WordVerdict] = [:]
var completed = 0
var stuckWaits = 0
let locator = PassageLocator(verses: verses.map(\.referenceWords))

@MainActor
func configureMatcher(startWord: Int = 0, keepBuffer: Bool,
                      preamble: [String] = []) {
    let verse = verses[verseIndex]
    let next = verseIndex + 1 < verses.count
        ? verses[verseIndex + 1]
        : store.nextVerse(after: verse)
    let previous = verseIndex > 0 ? verses[verseIndex - 1].referenceWords : []
    matcher.setVerse(verse.referenceWords,
                     continuation: next?.referenceWords ?? [],
                     previous: previous,
                     preamble: preamble,
                     startWord: startWord,
                     keepBuffer: keepBuffer)
}

let preamble = surah != 1 && surah != 9
    ? store.verse(surah: 1, ayah: 1)?.referenceWords ?? []
    : []
configureMatcher(keepBuffer: false, preamble: preamble)

var inputs: [(text: String, isFinal: Bool)] = []
let chunks = streamText.components(separatedBy: "\u{001E}")
var settled = true
for chunk in chunks {
    if chunk.isEmpty {
        if !settled { inputs.append(("", true)) }
        settled = true
    } else {
        inputs.append((chunk, false))
        settled = false
    }
}
inputs.append(("", true))

var queue: [MatcherEvent] = []
var safety = 0
while !inputs.isEmpty, safety < 10_000 {
    let input = inputs.removeFirst()
    queue.append(contentsOf: matcher.feed(input.text, isFinal: input.isFinal))
    while !queue.isEmpty, safety < 10_000 {
        safety += 1
        let event = queue.removeFirst()
        let verse = verses[verseIndex]
        switch event {
        case let .committed(wordIndex, verdict, _, _):
            results["\(verse.surah):\(verse.ayah):\(wordIndex)"] = verdict
            stuckWaits = 0

        case .rewound(let wordIndex):
            for index in wordIndex..<verse.referenceWords.count {
                results["\(verse.surah):\(verse.ayah):\(index)"] = nil
            }

        case .rewoundToPreviousVerse:
            if verseIndex > 0 {
                verseIndex -= 1
                configureMatcher(keepBuffer: true)
                queue.append(contentsOf: matcher.feed(""))
            }

        case .verseCompleted(let completion):
            completed += 1
            verseIndex += 1
            if verseIndex < verses.count {
                configureMatcher(keepBuffer: completion.preservesCarryover)
                queue.append(contentsOf: matcher.feed(""))
            }

        case let .waiting(_, _, hasEnoughAudio):
            guard hasEnoughAudio else { break }
            stuckWaits += 1
            guard stuckWaits >= 1,
                  let hit = locator.locate(buffer: matcher.bufferChunks,
                                           minSimilarity: 0.78),
                  hit.verseIndex != verseIndex
                    || hit.wordIndex != matcher.currentWordIndex else { break }
            if hit.verseIndex >= verseIndex {
                let lastPassed = hit.verseIndex == verseIndex
                    ? min(hit.wordIndex, verse.referenceWords.count)
                    : verse.referenceWords.count
                for wordIndex in matcher.currentWordIndex..<max(
                    matcher.currentWordIndex, lastPassed) {
                    results["\(verse.surah):\(verse.ayah):\(wordIndex)"] =
                        .unheard(similarity: 0)
                }
            }
            verseIndex = hit.verseIndex
            configureMatcher(startWord: hit.wordIndex, keepBuffer: true)
            matcher.markAudioDiscarded()
            queue.append(contentsOf: matcher.feed(""))
            stuckWaits = 0
        }
    }
}

let correct = results.values.filter { !$0.isMistake && !$0.isUnheard }.count
let unheard = results.values.filter(\.isUnheard).count
let mistakes = results.values.filter(\.isMistake).count
print("SUMMARY \(correct) \(unheard) \(mistakes) completed \(completed)/\(verses.count)")
