// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ControllaKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "ControllaKit", targets: ["ControllaKit"]),
        .library(name: "ControllaRFB", targets: ["ControllaRFB"]),
    ],
    targets: [
        .target(name: "ControllaKit"),
        // The number crunching of the Screen Sharing client. Compiled optimised even in Debug builds:
        // without that, the login takes an iPhone over 5 seconds and every video packet 80 times as long.
        .target(name: "ControllaRFB", swiftSettings: [.unsafeFlags(["-O"])]),
        .testTarget(name: "ControllaKitTests", dependencies: ["ControllaKit"]),
        .testTarget(name: "ControllaRFBTests", dependencies: ["ControllaRFB"]),
    ]
)
