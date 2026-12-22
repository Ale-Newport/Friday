// swift-tools-version: 5.10
// friday-personaplex: runs NVIDIA PersonaPlex (soniqo/speech-swift on MLX) as a separate process for Friday's
// experimental English conversation engine, so MLX and its Metal shaders never enter Friday.app's own build.
// Built by Scripts/build-personaplex.sh against the pinned, patched checkout in Vendor/PersonaPlex/speech-swift.
import PackageDescription

let package = Package(
    name: "FridayPersonaPlex",
    platforms: [.macOS("15.0")],
    dependencies: [
        .package(path: "../../Vendor/PersonaPlex/speech-swift"),
    ],
    targets: [
        .executableTarget(
            name: "friday-personaplex",
            dependencies: [
                .product(name: "PersonaPlex", package: "speech-swift"),
                .product(name: "AudioCommon", package: "speech-swift"),
            ]
        )
    ]
)
