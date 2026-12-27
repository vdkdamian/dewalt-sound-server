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
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0"),
        .package(url: "https://github.com/vapor/vapor.git", exact: "5.0.0-beta.4", traits: []),
        .package(url: "https://github.com/apple/swift-log.git", exact: "1.16.1"),
        .package(url: "https://github.com/swift-server/async-http-client.git", exact: "1.35.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.5.2"),
        .package(url: "https://github.com/vapor/websocket-kit.git", exact: "2.16.2"),
        .package(path: "../dewalt-sound-kit"),
    ],
    targets: [
        .target(
            name: "DewaltSoundServer",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "WebSocketKit", package: "websocket-kit"),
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
