// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IceMagicPanel",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "IceMagicPanel", targets: ["IceMagicPanel"])
    ],
    targets: [
        .executableTarget(name: "IceMagicPanel"),
        .testTarget(
            name: "IceMagicPanelTests",
            dependencies: ["IceMagicPanel"]
        )
    ]
)
