// swift-tools-version: 6.0
import PackageDescription

// The app compiles these sources directly. SwiftPM runs the device tests without Xcode.
let package = Package(
    name: "RCN3Core",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "RCN3Core"),
        .testTarget(name: "RCN3CoreTests", dependencies: ["RCN3Core"])
    ]
)
