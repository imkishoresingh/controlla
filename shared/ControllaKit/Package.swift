// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ControllaKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ControllaKit", targets: ["ControllaKit"]),
    ],
    targets: [
        .target(name: "ControllaKit"),
        .testTarget(name: "ControllaKitTests", dependencies: ["ControllaKit"]),
    ]
)
