// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "BackupManager",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "BackupManager",
            path: "Sources/BackupManager",
            linkerSettings: [.linkedFramework("WebKit"), .linkedFramework("AppKit"), .linkedFramework("IOKit")]
        )
    ]
)
