// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "swift-eventdispatch",
    platforms: [.iOS(.v15), .macOS(.v12), .tvOS(.v15), .watchOS(.v8)],
    products: [
        .library(name: "EventDispatch", targets: ["EventDispatch"]),
    ],
    targets: [
        .target(name: "EventDispatch"),
        .testTarget(name: "EventDispatchTests", dependencies: ["EventDispatch"]),
    ]
)
