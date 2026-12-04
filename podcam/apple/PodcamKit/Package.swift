// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PodcamKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "PodcamKit", targets: ["PodcamKit"])],
    targets: [
        .target(name: "PodcamKit"),
        .testTarget(name: "PodcamKitTests", dependencies: ["PodcamKit"], resources: [.copy("Resources")]),
    ]
)
