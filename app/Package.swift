// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Smol",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Smol", path: "Sources/Smol",
            linkerSettings: [.linkedLibrary("sqlite3")]),
    ],
    swiftLanguageModes: [.v5]
)
