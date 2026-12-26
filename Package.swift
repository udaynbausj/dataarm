// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DataArm",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "DataArm", targets: ["DataArm"]),
        .library(name: "DataArmCore", targets: ["DataArmCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/mysql-nio.git", exact: "1.9.3"),
    ],
    targets: [
        // No UI imports allowed here. Everything in it must be testable headless.
        .target(
            name: "DataArmCore",
            dependencies: [.product(name: "MySQLNIO", package: "mysql-nio")]
        ),
        .executableTarget(
            name: "DataArm",
            dependencies: ["DataArmCore"]
        ),
        .testTarget(
            name: "DataArmCoreTests",
            dependencies: ["DataArmCore"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
