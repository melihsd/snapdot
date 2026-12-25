// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "restic-glyph",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "restic-glyph", path: "Sources/restic-glyph")
    ]
)
