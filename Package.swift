// swift-tools-version: 6.4

import PackageDescription

let embeddedSettings: [SwiftSetting] = [
    .enableExperimentalFeature("Lifetimes"),
    .enableExperimentalFeature("SafeInteropWrappers"),
    .strictMemorySafety(),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "swift-proto",
    platforms: [.macOS("27.0"), .iOS("27.0"), .tvOS("27.0"), .visionOS("27.0")],
    products: [
        .library(name: "ProtoWire", targets: ["ProtoWire"]),
        .library(name: "ProtoRuntime", targets: ["ProtoRuntime"]),
        .library(name: "ProtoParallel", targets: ["ProtoParallel"]),
    ],
    dependencies: [
        .package(url: "https://github.com/414141x0/swift-simd.git", .upToNextMinor(from: "0.6.2")),
        .package(url: "https://github.com/414141x0/swift-json.git", .upToNextMinor(from: "0.2.0")),
        .package(url: "https://github.com/414141x0/swift-cg.git", .upToNextMinor(from: "0.4.4")),
        .package(url: "https://github.com/414141x0/swift-parallel.git", .upToNextMinor(from: "0.2.0")),
        .package(url: "https://github.com/414141x0/swift-executors.git", .upToNextMinor(from: "0.2.0")),
    ],
    targets: [
        .target(
            name: "ProtoWire",
            dependencies: [
                .product(name: "SIMDKit", package: "swift-simd"),
            ],
            swiftSettings: embeddedSettings
        ),
        .target(
            name: "ProtoRuntime",
            dependencies: [
                "ProtoWire",
                .product(name: "JSON", package: "swift-json"),
                .product(name: "ByteCodecs", package: "swift-cg"),
            ],
            swiftSettings: embeddedSettings
        ),
        .target(
            name: "ProtoParallel",
            dependencies: [
                "ProtoWire",
                "ProtoRuntime",
                .product(name: "Parallel", package: "swift-parallel"),
                .product(name: "Executors", package: "swift-executors"),
            ],
            swiftSettings: embeddedSettings
        ),
        .executableTarget(
            name: "ProtoTests",
            dependencies: [
                "ProtoWire",
                "ProtoRuntime",
                "ProtoParallel",
                .product(name: "SIMDKit", package: "swift-simd"),
                .product(name: "Parallel", package: "swift-parallel"),
            ],
            swiftSettings: embeddedSettings
        ),
        .testTarget(name: "ProtoRuntimeTests", dependencies: ["ProtoRuntime", "ProtoWire"], swiftSettings: embeddedSettings),
    ]
)
