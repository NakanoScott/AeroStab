// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AeroStab",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "AeroStab", targets: ["AeroStab"])
    ],
    targets: [
        .target(
            name: "CAeroCore",
            path: "Sources/CAeroCore",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-O3", "-ffast-math", "-Wall"])
            ]
        ),
        .executableTarget(
            name: "AeroStab",
            dependencies: ["CAeroCore"],
            path: "Sources/AeroStab",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Vision"),
                .linkedFramework("Accelerate"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        )
    ]
)
