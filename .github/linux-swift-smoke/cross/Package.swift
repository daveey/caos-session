// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "CrossSmoke", products: [
    .library(name: "Two", type: .static, targets: ["Two"]),
], targets: [
    .target(name: "One"),
    .target(name: "Two", dependencies: ["One"]),
    .testTarget(name: "TwoTests", dependencies: ["Two"]),
])
