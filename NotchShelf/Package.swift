// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ynotch",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "ynotch", targets: ["ynotch"])
    ],
    targets: [
        .executableTarget(
            name: "ynotch",
            path: "Sources",
            linkerSettings: [.linkedFramework("CoreServices")]
        )
    ]
)
