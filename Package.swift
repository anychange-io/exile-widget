// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ExileWidget",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "ExileWidget",
            path: "Sources/ExileWidget",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("ServiceManagement")]
        )
    ]
)
