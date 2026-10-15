// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "dewalt-sound-server",
    products: [
        .library(name: "DewaltSoundServer", targets: ["DewaltSoundServer"]),
    ],
    targets: [
        .target(
            name: "DewaltSoundServer"
        ),
        .testTarget(
            name: "DewaltSoundServerTests",
            dependencies: ["DewaltSoundServer"]
        ),
    ]
)
