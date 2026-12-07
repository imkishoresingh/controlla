// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "RemoteScreenKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "RemoteScreenKit", targets: ["RemoteScreenKit"]),
    ],
    targets: [
        .target(name: "RemoteScreenKit"),
        .testTarget(name: "RemoteScreenKitTests", dependencies: ["RemoteScreenKit"]),
    ]
)
