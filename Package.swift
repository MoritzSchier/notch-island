// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NotchIsland",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "NotchIsland", path: "Sources/NotchIsland",
                          // ActivityKit gibt es erst ab macOS 27.3 – schwach linken, damit die App auch auf älteren Systemen startet
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-weak_framework", "-Xlinker", "ActivityKit"])]),
        .executableTarget(name: "notch-mcp", path: "Sources/notch-mcp"),
        .testTarget(name: "NotchIslandTests", dependencies: ["NotchIsland"], path: "Tests/NotchIslandTests"),
    ]
)
