// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SpotflowBleGateway",
    // macOS only so that `swift test` runs on a Mac host; the library is for iOS apps.
    platforms: [.iOS("15.1"), .macOS(.v13)],
    products: [
        .library(name: "SpotflowBleGateway", targets: ["SpotflowBleGateway"]),
    ],
    dependencies: [
        // 2.3.x: 2.4 drops a connection whose CONNACK carries an Assigned Client Identifier although the
        // client supplied one, which the Spotflow broker sends (MqttUplinkBrokerTests pins it).
        .package(url: "https://github.com/emqx/CocoaMQTT.git", "2.3.0"..<"2.4.0"),
        .package(url: "https://github.com/pointfreeco/swift-concurrency-extras.git", from: "1.3.0"),
    ],
    targets: [
        .target(
            name: "SpotflowBleGateway",
            dependencies: [.product(name: "CocoaMQTT", package: "CocoaMQTT")]
        ),
        .testTarget(
            name: "SpotflowBleGatewayTests",
            dependencies: [
                "SpotflowBleGateway",
                .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"),
            ]
        ),
    ]
)
