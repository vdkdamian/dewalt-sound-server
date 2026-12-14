// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "dewalt-sound-server",
    platforms: [
        .macOS("26.2"),
    ],
    products: [
        .library(name: "DewaltSoundServer", targets: ["DewaltSoundServer"]),
        .executable(name: "dewalt-sound-server", targets: ["DewaltSoundServerExecutable"]),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", exact: "5.0.0-beta.4", traits: []),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.16.1"),
        .package(path: "../dewalt-sound-kit"),
    ],
    targets: [
        .target(
            name: "DewaltSoundServer",
            dependencies: [
                .product(name: "Vapor", package: "vapor"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "DeWaltSoundKit", package: "dewalt-sound-kit"),
            ]
        ),
        .executableTarget(
            name: "DewaltSoundServerExecutable",
            dependencies: [
                "DewaltSoundServer",
                .product(name: "Vapor", package: "vapor"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .testTarget(
            name: "DewaltSoundServerTests", dependencies: [
                "DewaltSoundServer",
                .product(name: "VaporTesting", package: "vapor"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
