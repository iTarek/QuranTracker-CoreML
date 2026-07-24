import QuranTrackerKit
import SwiftUI

struct ContentView: View {
    @State private var model = TrackerViewModel()

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if !model.isRunning {
                    controls
                }
                // Hidden until tracking actually loads an ayah — no empty
                // box on first launch. Stays visible after stopping/
                // finishing so the last ayah's final colors remain readable.
                if !model.words.isEmpty {
                    WordBarView(words: model.words, verseLabel: model.verseLabel)
                }
                // Debug panel and mistake log occupy the same slot — the
                // debug view replaces the log while it is on.
                if !model.mistakes.isEmpty, !model.showDebug {
                    MistakeListView(entries: model.mistakes)
                }
                statusRow
                micButton
                if model.showDebug {
                    DebugPanelView(lines: model.debugLines)
                }
            }
            .padding()
            .navigationTitle("QuranTracker CoreML")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Toggle("Debug", isOn: $model.showDebug)
                }
            }
        }
        .task {
            await model.load()
            await runMicAutotestIfRequested()
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Picker("السورة", selection: $model.selectedSurah) {
                ForEach(model.surahs) { surah in
                    Text("\(surah.number). \(surah.nameAr)").tag(surah.number)
                }
            }
            .pickerStyle(.menu)

            HStack {
                Stepper("من آية \(model.fromAyah)", value: $model.fromAyah,
                        in: 1...model.maxAyah)
                Stepper("إلى \(model.toAyah)", value: $model.toAyah,
                        in: model.fromAyah...model.maxAyah)
            }
            .font(.callout)

            VStack(alignment: .trailing, spacing: 6) {
                Text("التنبيه عند الخطأ")
                Picker("التنبيه عند الخطأ", selection: $model.alertOnMistake) {
                    Text("إيقاف").tag(MistakeAlert.off)
                    Text("سهل").tag(MistakeAlert.easy)
                    Text("عادي").tag(MistakeAlert.normal)
                    Text("صارم").tag(MistakeAlert.strict)
                }
                .pickerStyle(.segmented)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .environment(\.layoutDirection, .rightToLeft)
        .disabled(!model.isReady)
    }

    private var statusRow: some View {
        Group {
            if let error = model.errorMessage {
                Text(error).foregroundStyle(.red).font(.footnote)
            } else if model.isFinished {
                Label("اكتمل التلاوة", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
            } else if !model.isReady {
                ProgressView("تحميل النموذج…")
            }
        }
        .font(.callout)
    }

    /// Automated mic-flow test (`MIC_AUTOSTART=1`): presses the mic button
    /// programmatically through the exact same code path as a user tap —
    /// start, stop, start again — and prints the state after each step.
    private func runMicAutotestIfRequested() async {
        guard ProcessInfo.processInfo.environment["MIC_AUTOSTART"] != nil else { return }
        try? await Task.sleep(for: .seconds(1))
        print("TQApp| AUTOTEST tap 1 (expect: start)")
        model.toggleTracking()
        try? await Task.sleep(for: .seconds(6))
        print("TQApp| AUTOTEST after tap 1: isRunning=\(model.isRunning) words=\(model.words.count) error=\(model.errorMessage ?? "none")")
        print("TQApp| AUTOTEST tap 2 (expect: stop)")
        model.toggleTracking()
        try? await Task.sleep(for: .seconds(2))
        print("TQApp| AUTOTEST tap 3 (expect: start again)")
        model.toggleTracking()
        try? await Task.sleep(for: .seconds(6))
        print("TQApp| AUTOTEST after tap 3: isRunning=\(model.isRunning) words=\(model.words.count) error=\(model.errorMessage ?? "none")")
        print("TQApp| AUTOTEST done")
    }

    private var micButton: some View {
        Button {
            model.toggleTracking()
        } label: {
            ZStack {
                Circle()
                    .fill(model.isRunning ? Color.red : Color.accentColor)
                    .frame(width: 76, height: 76)
                Image(systemName: model.isRunning ? "stop.fill" : "mic.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(.white)
            }
        }
        .disabled(!model.isReady)
        .accessibilityLabel(model.isRunning ? "Stop" : "Start")
    }
}

struct WordBarView: View {
    let words: [TrackerViewModel.WordCell]
    let verseLabel: String

    var body: some View {
        VStack(spacing: 6) {
            if !verseLabel.isEmpty {
                Text(verseLabel)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(words) { word in
                            Text(word.text)
                                .font(.system(size: 26))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(background(for: word.state),
                                            in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(foreground(for: word.state))
                                .id(word.id)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .environment(\.layoutDirection, .rightToLeft)
                .onChange(of: words) {
                    if let target = words.last(where: { $0.state != .pending })?.id {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(target, anchor: .center)
                        }
                    } else if let first = words.first?.id {
                        // New ayah (all words still pending): jump back to
                        // the beginning of the bar.
                        proxy.scrollTo(first, anchor: .leading)
                    }
                }
            }
        }
        .frame(minHeight: 70)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 14))
    }

    private func background(for state: TrackerViewModel.WordState) -> Color {
        switch state {
        case .pending: .gray.opacity(0.15)
        case .active: .blue.opacity(0.25)
        case .correct: .green.opacity(0.3)
        case .notHeard: .gray.opacity(0.35)
        case .mistake: .red.opacity(0.35)
        }
    }

    private func foreground(for state: TrackerViewModel.WordState) -> Color {
        switch state {
        case .pending: .secondary
        case .active: .blue
        case .correct: .green
        case .notHeard: .secondary
        case .mistake: .red
        }
    }
}

/// Running log of mistakes, newest first. Entries are appended for the
/// whole session and never removed — a word the reciter went back and
/// fixed is marked "صُحّحت" in green instead of disappearing, so the
/// history stays honest and reviewable after stopping.
struct MistakeListView: View {
    let entries: [TrackerViewModel.MistakeEntry]

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Label("سجل الأخطاء", systemImage: "exclamationmark.bubble")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(entries.count)")
                    .font(.footnote.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.red.opacity(0.15), in: Capsule())
                    .foregroundStyle(.red)
            }
            .padding(.horizontal, 4)

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(entries) { entry in
                        MistakeRowView(entry: entry)
                    }
                }
            }
        }
        .padding(10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .environment(\.layoutDirection, .rightToLeft)
        .frame(maxHeight: 300)
    }
}

struct MistakeRowView: View {
    let entry: TrackerViewModel.MistakeEntry

    // Green once redeemed; red while the mistake still stands.
    private var accent: Color {
        entry.redeemed ? .green : .red
    }
    private var icon: String {
        entry.redeemed ? "checkmark.circle.fill" : "xmark.circle.fill"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(accent)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(entry.word)
                        .font(.system(size: 20, weight: .semibold))
                    if entry.redeemed {
                        Text("صُحّحت")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(.green.opacity(0.15), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }
                Text(entry.reasonText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                // The exact sound: الصواب on the right, what was recited on
                // the left. Far clearer than naming the word alone — it
                // shows precisely which letter slipped.
                if let detail = entry.detail {
                    HStack(spacing: 10) {
                        soundChip(detail.expected, tint: .green, caption: "الصواب")
                        Image(systemName: "arrow.left")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        soundChip(detail.heard, tint: .red, caption: "قرأت")
                    }
                    .padding(.top, 2)
                } else if !entry.heardReadable.isEmpty {
                    Text("سُمعت: \(entry.heardReadable)")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 0)

            Text("آية \(entry.ayah)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
        }
        .padding(10)
        .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(accent.opacity(0.25), lineWidth: 1)
        )
    }

    private func soundChip(_ sound: String, tint: Color, caption: String) -> some View {
        VStack(spacing: 1) {
            Text(sound)
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(tint)
            Text(caption)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
    }
}

struct DebugPanelView: View {
    let lines: [String]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .padding(8)
            }
            .onChange(of: lines.count) {
                proxy.scrollTo(lines.count - 1, anchor: .bottom)
            }
        }
        .frame(maxHeight: 220)
        .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
        .foregroundStyle(.green)
    }
}

#Preview {
    ContentView()
}
