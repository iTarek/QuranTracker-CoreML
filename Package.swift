// swift-tools-version: 6.0
// QuranTracker — the word-by-word Quran recitation tracking engine.
//
// Host apps depend on this package and import one product:
// `QuranTrackerKit`. Everything else is internal structure.
//
// Layout:
//   Sources/QuranTrackerKit   the on-device Core ML recognizer, microphone
//                             capture, and `QuranTracker` session facade.
//   QuranTrackerCore/         nested package: pure Arabic matching logic +
//                             Quran reference text. It builds on macOS for a
//                             fast test loop without a simulator.
import PackageDescription

let package = Package(
    name: "QuranTracker",
    platforms: [
        .iOS(.v17),
    ],
    products: [
        .library(name: "QuranTrackerKit", targets: ["QuranTrackerKit"]),
    ],
    dependencies: [
        .package(path: "QuranTrackerCore"),
    ],
    targets: [
        .target(
            name: "QuranTrackerKit",
            dependencies: [
                .product(name: "QuranTrackerCore", package: "QuranTrackerCore"),
            ],
            path: "Sources/QuranTrackerKit",
            resources: [
                // Xcode compiles the model at build time. Host apps receive a
                // ready-to-load `.mlmodelc`; no first-launch model compilation
                // or writable cache directory is required.
                .process("Resources/fastconformer-quran-streaming.mlpackage"),
                .copy("Resources/tokens.txt"),
                .copy("Resources/mel_filters.bin"),
                .copy("Resources/FastConformer-LICENSE.txt"),
            ],
            swiftSettings: [
                // AVFoundation delegates and Core ML buffers remain in v5
                // language mode; strict-concurrency-clean logic lives in Core.
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
