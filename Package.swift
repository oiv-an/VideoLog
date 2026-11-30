// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "VideoDiary",
    platforms: [.macOS("15.0")],
    dependencies: [
        // Local speech recognition (Fluid Speech Pro, VAD for GigaAM). Same pin as VoiceCapture.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.15.5")
    ],
    targets: [
        .executableTarget(
            name: "VideoDiary",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            path: "Sources/VideoDiary",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreML"),
                .linkedFramework("Accelerate"),
            ]
        )
    ]
)
