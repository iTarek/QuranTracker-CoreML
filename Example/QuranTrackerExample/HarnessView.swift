import QuranTrackerKit
import SwiftUI

/// Automated end-to-end test mode: drives the full engine (recognizer +
/// matcher + session) with recorded recitation files instead of the mic.
///
/// Activated by the `HARNESS_AUDIO_DIR` environment variable — a directory
/// of per-ayah audio files named SSSAAA.mp3 (everyayah.com convention).
/// Prints a structured report, optionally writes it to `HARNESS_OUT`,
/// then exits so `simctl launch --console` scripts can capture it.
struct HarnessView: View {
    let audioDir: String
    let outPath: String?
    @State private var status = "Harness running…"

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.badge.magnifyingglass")
                .font(.largeTitle)
            Text(status).font(.headline)
        }
        .task {
            let report = await HarnessRunner(audioDir: audioDir).run()
            status = "Harness finished"
            for line in report {
                print("HARNESS|\(line)")
            }
            if let outPath {
                let text = report.joined(separator: "\n") + "\n"
                try? text.write(toFile: outPath, atomically: true, encoding: .utf8)
            }
            try? await Task.sleep(for: .milliseconds(300))
            exit(report.contains { $0.hasPrefix("RESULT: PASS") } ? 0 : 2)
        }
    }
}

struct HarnessRunner {
    let audioDir: String

    func run() async -> [String] {
        let started = Date()
        var report: [String] = []
        var debugTail: [String] = []
        var wordLines: [String] = []
        // Final verdict per word — a redeemed word (mistake later flipped to
        // correct by a repeat) must count as correct in the summary.
        var finalMistake: [String: Bool] = [:]
        var finalUnheard: [String: Bool] = [:]
        var everMistaken = Set<String>()
        var versesCompleted = 0
        var rangeCompleted = false
        var currentWords: [String] = []

        let env = ProcessInfo.processInfo.environment

        // Two input modes:
        //  (a) per-ayah SSSAAA.<ext> files (studio reference recitations)
        //  (b) one continuous file — a whole passage recited in a single take
        //      (HARNESS_FILE=path HARNESS_SURAH=1 HARNESS_AYAHS=1-7). This is
        //      the real-mic case that exposes desync, so it is fed as one
        //      uninterrupted stream, never split at ayah boundaries.
        let surah: Int
        let range: ClosedRange<Int>
        var continuousFile: URL?
        var playlist: [URL] = []
        var ayahFiles: [(surah: Int, ayah: Int, url: URL)] = []

        if let list = env["HARNESS_FILES"] {
            // Playlist mode: several files fed as ONE continuous stream, in
            // the given order — used to sequence ayahs out of order and
            // prove the engine relocates ("never lose the user").
            playlist = list.split(separator: ",").map {
                URL(fileURLWithPath: audioDir).appendingPathComponent(String($0))
            }
            surah = Int(env["HARNESS_SURAH"] ?? "1") ?? 1
            if let raw = env["HARNESS_AYAHS"], let dash = raw.firstIndex(of: "-"),
               let lo = Int(raw[..<dash]), let hi = Int(raw[raw.index(after: dash)...]) {
                range = lo...hi
            } else {
                range = 1...max(1, playlist.count)
            }
            report.append("playlist \(playlist.count) files → surah \(surah) ayahs \(range)")
        } else if let filePath = env["HARNESS_FILE"] {
            continuousFile = URL(fileURLWithPath: filePath)
            surah = Int(env["HARNESS_SURAH"] ?? "1") ?? 1
            if let raw = env["HARNESS_AYAHS"], let dash = raw.firstIndex(of: "-"),
               let lo = Int(raw[..<dash]), let hi = Int(raw[raw.index(after: dash)...]) {
                range = lo...hi
            } else {
                range = 1...7
            }
            report.append("continuous file \(continuousFile!.lastPathComponent) → surah \(surah) ayahs \(range)")
        } else {
            let directory = URL(fileURLWithPath: audioDir)
            let files = (try? FileManager.default.contentsOfDirectory(at: directory,
                                                                      includingPropertiesForKeys: nil)) ?? []
            var entries: [(surah: Int, ayah: Int, url: URL)] = []
            for url in files where ["mp3", "wav", "m4a"].contains(url.pathExtension.lowercased()) {
                let name = url.deletingPathExtension().lastPathComponent
                guard name.count == 6, let s = Int(name.prefix(3)), let a = Int(name.suffix(3)) else {
                    continue
                }
                entries.append((s, a, url))
            }
            guard let firstSurah = entries.map(\.surah).min() else {
                return ["RESULT: FAIL", "no SSSAAA audio files in \(audioDir)"]
            }
            surah = firstSurah
            ayahFiles = entries.filter { $0.surah == surah }.sorted { $0.ayah < $1.ayah }
            range = ayahFiles.first!.ayah...ayahFiles.last!.ayah
            report.append("surah \(surah), ayahs \(range), files \(ayahFiles.count)")
        }

        var configuration = TrackerConfiguration()
        configuration.emitDebugEvents = true
        // A/B knobs so scoring experiments run on real audio without rebuilds.
        var alertMode: MistakeAlert = .normal
        if let raw = env["HARNESS_STRICTNESS"], let mode = MistakeAlert(rawValue: raw) {
            alertMode = mode
            report.append("alert mode: \(raw)")
        }
        if let raw = env["HARNESS_MINLEN"], let minLength = Int(raw) {
            configuration.matcher.minNormalizationLength = minLength
            report.append("minNormalizationLength: \(minLength)")
        }
        let tracker = QuranTracker(configuration: configuration)
        let (sampleStream, sampleContinuation) = AsyncStream<[Float]>.makeStream()

        let events: AsyncStream<TrackerEvent>
        do {
            events = try await tracker.start(surah: surah, ayahs: range,
                                             alertOnMistake: alertMode,
                                             source: .samples(sampleStream))
        } catch {
            return ["RESULT: FAIL", "start failed: \(error.localizedDescription)"]
        }

        // Feed audio as 160 ms batches, like live capture would. A
        // continuous file streams as one take; per-ayah files stream in
        // order (studio files already contain their own natural pauses).
        let sources = !playlist.isEmpty ? playlist
            : (continuousFile.map { [$0] } ?? ayahFiles.map(\.url))
        let feeder = Task.detached {
            for url in sources {
                do {
                    let samples = try AudioFileDecoder.samples16kMono(url: url)
                    var index = 0
                    while index < samples.count {
                        let end = min(index + 2_560, samples.count)
                        sampleContinuation.yield(Array(samples[index..<end]))
                        index = end
                    }
                } catch {
                    sampleContinuation.yield([]) // keep going; report via debug
                }
            }
            sampleContinuation.finish()
        }

        let collector = Task {
            for await event in events {
                switch event {
                case .verseStarted(let info):
                    currentWords = info.words
                case let .wordResult(surah, ayah, wordIndex, verdict, heard):
                    let word = currentWords.indices.contains(wordIndex)
                        ? currentWords[wordIndex] : "?"
                    let key = "\(surah):\(ayah):\(wordIndex)"
                    finalMistake[key] = verdict.isMistake
                    finalUnheard[key] = verdict.isUnheard
                    switch verdict {
                    case .correct(let similarity):
                        let redeemed = everMistaken.contains(key) ? " (redeemed)" : ""
                        wordLines.append("\(surah):\(ayah) w\(wordIndex) \(word) → CORRECT (\(String(format: "%.2f", similarity)))\(redeemed)")
                    case .unheard(let similarity):
                        wordLines.append("\(surah):\(ayah) w\(wordIndex) \(word) → UNHEARD (\(String(format: "%.2f", similarity))) heard=\(heard)")
                    case let .mistake(similarity, reason, _):
                        everMistaken.insert(key)
                        wordLines.append("\(surah):\(ayah) w\(wordIndex) \(word) → MISTAKE (\(String(format: "%.2f", similarity)), \(reason.rawValue)) heard=\(heard)")
                    }
                case let .rewound(surah, ayah, wordIndex):
                    wordLines.append("\(surah):\(ayah) ⟲ rewound to w\(wordIndex)")
                    // (verseStarted already delivered this verse's words)
                    // Words from the anchor onward are unspoken again.
                    for key in finalMistake.keys where key.hasPrefix("\(surah):\(ayah):") {
                        if let idx = Int(key.split(separator: ":")[2]), idx >= wordIndex {
                            finalMistake[key] = nil
                        }
                    }
                case let .verseCompleted(_, ayah):
                    versesCompleted += 1
                    wordLines.append("— verse \(ayah) completed —")
                case .rangeCompleted:
                    rangeCompleted = true
                case .debug(let line):
                    debugTail.append(line)
                    if debugTail.count > 250 { debugTail.removeFirst(debugTail.count - 250) }
                case .failed(let message):
                    wordLines.append("ENGINE ERROR: \(message)")
                default:
                    break
                }
            }
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(240))
            collector.cancel()
        }
        await collector.value
        timeout.cancel()
        feeder.cancel()

        let totalWords = finalMistake.count
        let mistakes = finalMistake.values.filter { $0 }.count
        let unheard = finalUnheard.values.filter { $0 }.count
        let correct = totalWords - mistakes - unheard
        let redeemed = everMistaken.filter { finalMistake[$0] == false }.count
        let expectedVerses = range.count
        report.append("verses completed: \(versesCompleted)/\(expectedVerses)")
        report.append("words: \(totalWords) — correct \(correct), unheard \(unheard), mistakes \(mistakes)"
                      + (redeemed > 0 ? " (redeemed \(redeemed))" : ""))
        // Finite sample streams must resolve pending words grey and close the
        // complete range. The harness treats either missing contract event as
        // a failure even when individual word results look plausible.
        let pass = rangeCompleted && versesCompleted >= expectedVerses
            && totalWords > 0
        report.append(pass ? "RESULT: PASS"
                      : "RESULT: FAIL (rangeCompleted=\(rangeCompleted), verses \(versesCompleted)/\(expectedVerses), words \(totalWords))")
        report.append("elapsed: \(String(format: "%.0f", Date().timeIntervalSince(started)))s")
        report.append("--- word results ---")
        report.append(contentsOf: wordLines)
        report.append("--- debug tail ---")
        report.append(contentsOf: debugTail)
        return report
    }
}
