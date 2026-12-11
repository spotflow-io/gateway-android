// swift-tools-version: 6.0
import PackageDescription

// The iOS gateway, whose sources are in ios/. The manifest lives at the root of the repository because
// Swift Package Manager only finds a package there.
let package = Package(
    name: "SpotflowBleGateway",
    // macOS only so that `swift test` runs on a Mac host; the library is for iOS apps.
    platforms: [.iOS("15.1"), .macOS(.v13)],
    products: [
        .library(name: "SpotflowBleGateway", targets: ["SpotflowBleGateway"]),
    ],
    dependencies: [
        // 2.4.x only: the React Native pod requires `~> 2.4.2`, so both build against the same versions.
        .package(url: "https://github.com/emqx/CocoaMQTT.git", .upToNextMinor(from: "2.4.2")),
        .package(url: "https://github.com/pointfreeco/swift-concurrency-extras.git", from: "1.3.0"),
    ],
    targets: [
        .target(
            name: "SpotflowBleGateway",
            dependencies: [.product(name: "CocoaMQTT", package: "CocoaMQTT")],
            path: "ios/Sources/SpotflowBleGateway"
        ),
        .testTarget(
            name: "SpotflowBleGatewayTests",
            dependencies: [
                "SpotflowBleGateway",
                .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"),
            ],
            path: "ios/Tests/SpotflowBleGatewayTests"
        ),
    ]
)
