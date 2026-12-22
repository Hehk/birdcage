// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Birdcage",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "BirdcageClient", targets: ["BirdcageClient"])],
    targets: [
        .target(name: "CBirdcage", exclude: ["generated/licenses"], cSettings: [
            .define("WASM_RT_USE_MMAP", to: "0"),
            .define("WASM_RT_USE_SEGUE", to: "0"),
            .define("WASM_RT_TRAP_HANDLER", to: "bc_wasm_trap"),
        ]),
        .target(name: "BirdcageClient", dependencies: ["CBirdcage"]),
        .testTarget(name: "BirdcageClientTests", dependencies: ["BirdcageClient"]),
    ],
    cLanguageStandard: .c11
)
