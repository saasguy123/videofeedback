// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Videofeedback",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "VideofeedbackCore",
            targets: ["VideofeedbackCore"]
        ),
        .executable(
            name: "Videofeedback",
            targets: ["VideofeedbackApp"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.7.0"),
    ],
    targets: [
        .target(
            name: "VideofeedbackCore",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            path: "Sources/VideofeedbackCore",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
            ]
        ),
        .executableTarget(
            name: "VideofeedbackApp",
            dependencies: [
                "VideofeedbackCore",
            ],
            path: "Sources/VideofeedbackApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
            ]
        ),
        .testTarget(
            name: "VideofeedbackTests",
            dependencies: [
                "VideofeedbackCore",
            ],
            path: "Tests/VideofeedbackTests"
        ),
    ]
)
