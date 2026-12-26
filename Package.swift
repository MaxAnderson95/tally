// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "Tally",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "TallyMac", targets: ["TallyMac"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.0")],
    targets: [
        .target(name: "TallyClient"),
        .target(name: "TallyService", dependencies: ["TallyClient"]),
        .executableTarget(name: "TallyMac", dependencies: ["TallyClient", "TallyService", .product(name: "Sparkle", package: "Sparkle")]),
        .testTarget(name: "TallyClientTests", dependencies: ["TallyClient"], resources: [.copy("Fixtures")]),
        .testTarget(name: "TallyServiceTests", dependencies: ["TallyService"]),
        .testTarget(name: "TallyMacTests", dependencies: ["TallyMac", "TallyClient", "TallyService"], resources: [.copy("Fixtures")]),
    ]
)
