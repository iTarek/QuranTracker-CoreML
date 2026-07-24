// swift-tools-version: 6.0
// QuranTrackerCore — pure tracking logic: Arabic text handling, the
// expectation-driven word matcher, and the Quran reference-text store.
// No audio, no ML runtime — builds and tests on macOS so the matcher
// can be developed with `swift test`, no device or microphone needed.
import PackageDescription

let package = Package(
    name: "QuranTrackerCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "QuranTrackerCore", targets: ["QuranTrackerCore"]),
        .executable(name: "CorpusProbe", targets: ["CorpusProbe"]),
    ],
    targets: [
        .target(
            name: "QuranTrackerCore",
            resources: [
                .copy("Resources/quran_reference.json"),
                .copy("Resources/QuranData-LICENSE.txt"),
            ]
        ),
        .testTarget(
            name: "QuranTrackerCoreTests",
            dependencies: ["QuranTrackerCore"]
        ),
        .executableTarget(
            name: "CorpusProbe",
            dependencies: ["QuranTrackerCore"],
            path: "Tools/CorpusProbe"
        ),
    ]
)
