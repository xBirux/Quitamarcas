// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Quitamarcas",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "PDFCleanCore", linkerSettings: [.linkedLibrary("z")]),
        .executableTarget(name: "Quitamarcas", dependencies: ["PDFCleanCore"]),
        .testTarget(name: "PDFCleanCoreTests", dependencies: ["PDFCleanCore"]),
    ]
)
