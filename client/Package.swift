// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Birdcage",
    products: [.library(name: "BirdcageClient", targets: ["BirdcageClient"])],
    targets: [
        .systemLibrary(name: "CBirdcage"),
        .target(name: "BirdcageClient", dependencies: ["CBirdcage"]),
        .testTarget(name: "BirdcageClientTests", dependencies: ["BirdcageClient"]),
    ]
)
