// swift-tools-version: 5.10
// Measures PersonaPlex (soniqo/speech-swift, MLX) on this Mac: whole-clip replies and a simulated live session fed at
// wall-clock pace. Reads and writes WAV files only; plays nothing. See docs/PERSONAPLEX_EVALUATION.md.
import PackageDescription

let package = Package(
    name: "PersonaPlexBench",
    platforms: [.macOS("15.0")],
    dependencies: [
        // Pinned to the revision that was reviewed and measured (13 Dec 2026).
        .package(url: "https://github.com/soniqo/speech-swift", revision: "e2fbb6d3de66ab5cb60440608ce1567e12778e87"),
    ],
    targets: [
        .executableTarget(
            name: "ppbench",
            dependencies: [
                .product(name: "PersonaPlex", package: "speech-swift"),
                .product(name: "AudioCommon", package: "speech-swift"),
            ]
        )
    ]
)
