import QuranTrackerKit
import SwiftUI

@main
struct QuranTrackerExampleApp: App {
    var body: some Scene {
        WindowGroup {
            // Harness mode drives the engine with recorded recitation files —
            // used by automated end-to-end tests, never by real users.
            if let audioDir = ProcessInfo.processInfo.environment["HARNESS_AUDIO_DIR"] {
                HarnessView(audioDir: audioDir,
                            outPath: ProcessInfo.processInfo.environment["HARNESS_OUT"])
            } else {
                ContentView()
            }
        }
    }
}
