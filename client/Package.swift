// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Birdcage",
    products: [
        .library(name: "BirdcageClient", targets: ["BirdcageClient"]),
        .executable(name: "birdcage-client", targets: ["birdcage-client"]),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3"),
        .systemLibrary(name: "CBirdcage"),
        .target(name: "BirdcageClient", dependencies: ["CBirdcage", "CSQLite"]),
        .executableTarget(name: "birdcage-client", dependencies: ["BirdcageClient"]),
        .testTarget(name: "BirdcageClientTests", dependencies: ["BirdcageClient"]),
    ]
)
