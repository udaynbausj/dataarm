// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CalmQL",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "CalmQL", targets: ["CalmQL"]),
        .library(name: "CalmQLCore", targets: ["CalmQLCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/mysql-nio.git", exact: "1.9.3"),
    ],
    targets: [
        // No UI imports allowed here. Everything in it must be testable headless.
        .target(
            name: "CalmQLCore",
            dependencies: [.product(name: "MySQLNIO", package: "mysql-nio")]
        ),
        .executableTarget(
            name: "CalmQL",
            dependencies: ["CalmQLCore"]
        ),
        .testTarget(
            name: "CalmQLCoreTests",
            dependencies: ["CalmQLCore"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
