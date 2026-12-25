// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "SecondScreen",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SecondScreen", targets: ["SecondScreen"]),
    ],
    targets: [
        .target(
            name: "VirtualDisplayBridge",
            path: "Sources/VirtualDisplayBridge",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "SecondScreen",
            dependencies: ["VirtualDisplayBridge"],
            path: "Sources/SecondScreen",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOKit"),
                .linkedFramework("Network"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreImage"),
            ]
        ),
    ]
)
