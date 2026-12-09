// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "GCPilot",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "GCPilot",
            path: "Sources/GCPilot"
        )
    ]
)
