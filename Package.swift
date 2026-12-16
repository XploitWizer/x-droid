// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "XDroid",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "XDroid", path: "Sources/XDroid")
    ]
)
