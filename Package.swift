// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GitScope",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GitScopeCore", targets: ["GitScopeCore"]),
        .executable(name: "GitScope", targets: ["GitScope"])
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "600.0.1")
    ],
    targets: [
        .target(name: "GitScopeCore", dependencies: [
            .product(name: "SwiftParser", package: "swift-syntax"),
            .product(name: "SwiftSyntax", package: "swift-syntax")
        ], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "GitScope", dependencies: ["GitScopeCore"]),
        .testTarget(name: "GitScopeCoreTests", dependencies: ["GitScopeCore"])
    ]
)
