// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "snapdot",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "snapdot", path: "Sources/snapdot")
    ]
)
