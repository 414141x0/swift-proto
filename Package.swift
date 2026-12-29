// swift-tools-version: 6.2
// swift-proto — High-Performance Pure Embedded Swift Protocol Buffers Ecosystem
// Built exclusively on our modular Swift libraries: SIMDKit, ByteCodecs, Parallel, Executors, GPU.

import Foundation
import PackageDescription

let useLocalDeps = ProcessInfo.processInfo.environment["USE_LOCAL_DEPS"] != nil

let embeddedSettings: [SwiftSetting] = [
    .enableExperimentalFeature("Lifetimes"),
    .enableExperimentalFeature("SafeInteropWrappers"),
    .strictMemorySafety(),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "swift-proto",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "ProtoWire", targets: ["ProtoWire"]),
        .library(name: "ProtoRuntime", targets: ["ProtoRuntime"]),
        .library(name: "ProtoParallel", targets: ["ProtoParallel"]),
        .executable(name: "ProtoTests", targets: ["ProtoTests"]),
    ],
    dependencies: useLocalDeps ? [
        .package(path: "../swift-simd"),
        .package(path: "../swift-cg"),
        .package(path: "../swift-parallel"),
        .package(path: "../swift-executors"),
        .package(path: "../swift-gpu"),
    ] : [
        .package(url: "https://github.com/414141x0/swift-simd.git", branch: "main"),
        .package(url: "https://github.com/414141x0/swift-cg.git", branch: "main"),
        .package(url: "https://github.com/414141x0/swift-parallel.git", branch: "main"),
        .package(url: "https://github.com/414141x0/swift-executors.git", branch: "main"),
        .package(url: "https://github.com/414141x0/swift-gpu.git", branch: "main"),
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
                .product(name: "SIMDKit", package: "swift-simd"),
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
                .product(name: "GPU", package: "swift-gpu"),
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
    ]
)
